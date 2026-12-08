import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/constants.dart';
import '../core/simulation_build.dart';
import '../models/strings.dart';

enum SosResult {
  sent,
  sentWithoutLocation,
  sendUnconfirmed,
  noContact,
  smsPermissionRequired,
  launchFailed,
  dialerUnavailable,
  error,

  /// The SMS app opened a draft for the user to send.
  composerOpened,

  /// Phone dialer was opened via [tel:] URI but the call has NOT been placed
  /// yet — the user must tap the green call button manually. Do NOT treat
  /// this as a successful delivery and do NOT start the detector lockout.
  dialerOpened;

  bool get smsAccepted => this == sent || this == sentWithoutLocation;
}

enum SosReadiness { ready, noContact, smsPermissionRequired }

enum _NativeSmsStatus {
  accepted,
  retryable,
  rejected,
  permissionRequired,
  unconfirmed,
}

class SosService {
  static const String _prefsKey = 'vg_sos_contact';
  static const MethodChannel _smsChannel = MethodChannel('bagdar/sms');

  static const String emergencyFallbackNumber = '112';

  /// Returns the current step counter total. The H9 fallback uses the
  /// delta between this value at SOS time and the value captured at the
  /// last GPS fix to infer how far the user has walked indoors.
  final int Function()? stepProvider;

  /// Returns the current compass heading in degrees (0–360, 0 = north).
  /// The H9 fallback snapshots this at the last GPS fix so the SMS can
  /// say "+N steps northwest of last known location".
  final double Function()? headingProvider;

  /// Returns an opportunistic snapshot of the device's network context:
  /// `wifiSsid`, `wifiBssid`, `cellId`, `carrier`. Implemented by the
  /// platform layer; missing keys are skipped.
  final Future<Map<String, String>> Function()? networkContextProvider;

  String? _contactNumber;
  Position? _cachedPosition;
  int? _stepsAtCachedPosition;
  double? _headingAtCachedPosition;
  String? _plannedDestination;
  Map<String, String>? _lastNetworkContext;
  DateTime? _lastNetworkContextAt;
  Future<void>? _initialization;

  Timer? _followUpTimer;
  int _pendingFollowUpCount = 0;
  int _followUpGeneration = 0;
  String? _lastAcceptedContact;
  String? _fallFollowUpContact;
  Future<void>? _smsQueue;

  static const Duration kFollowUpDelay = Duration(seconds: 5);
  static const Duration kNetworkContextMaxAge = Duration(minutes: 10);

  SosService({
    this.stepProvider,
    this.headingProvider,
    this.networkContextProvider,
  });

  String? get contactNumber => _contactNumber;
  String? get plannedDestination => _plannedDestination;

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<void> init() => _initialization ??= _loadContact();

  Future<void> _loadContact() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _contactNumber = prefs.getString(_prefsKey);
    } catch (e) {
      debugPrint('SosService: init error: $e');
    }
  }

  void updateCachedPosition(Position pos) {
    _cachedPosition = pos;
    _stepsAtCachedPosition = stepProvider?.call();
    _headingAtCachedPosition = headingProvider?.call();
  }

  /// Caches the destination of the active navigation route so that SOS
  /// SMS can include it as a hint when GPS is unavailable (H9). Pass
  /// `null` when the route is cancelled or arrives.
  void setPlannedDestination(String? destination) {
    _plannedDestination = (destination != null && destination.trim().isNotEmpty)
        ? destination.trim()
        : null;
  }

  /// Opportunistically refreshes the cached Wi-Fi / cell-tower fingerprint
  /// used as an SMS fallback locator when GPS is unavailable. Silently
  /// no-ops if the platform did not return anything within `timeout`.
  Future<void> refreshNetworkContext({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final provider = networkContextProvider;
    if (provider == null) return;
    try {
      final snapshot = await provider().timeout(timeout);
      if (snapshot.isNotEmpty) {
        _lastNetworkContext = Map<String, String>.unmodifiable(snapshot);
        _lastNetworkContextAt = DateTime.now();
      }
    } catch (_) {}
  }

  @visibleForTesting
  Map<String, String>? get cachedNetworkContextForTesting =>
      _lastNetworkContext;

  @visibleForTesting
  void setCachedNetworkContextForTesting(Map<String, String>? ctx) {
    _lastNetworkContext = ctx == null
        ? null
        : Map<String, String>.unmodifiable(ctx);
    _lastNetworkContextAt = ctx == null ? null : DateTime.now();
  }

  Future<bool> setContact(String phoneNumber) async {
    final cleaned = phoneNumber.trim();
    final digits = cleaned.replaceAll(RegExp(r'\D'), '');
    if (digits.length < 7) {
      return false;
    }
    await init();
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_prefsKey, cleaned)) return false;
    _contactNumber = cleaned;
    return true;
  }

  Future<bool> _hasSmsPermission() async {
    if (!_isAndroid || simulationBuild) return false;
    try {
      return await Permission.sms.isGranted;
    } catch (_) {
      return false;
    }
  }

  Future<SosReadiness> checkReadiness({bool requestPermission = false}) async {
    await init();
    if ((_contactNumber ?? '').isEmpty) return SosReadiness.noContact;
    if (await _hasSmsPermission()) return SosReadiness.ready;
    if (requestPermission && _isAndroid && !simulationBuild) {
      try {
        final permission = await Permission.sms.request();
        if (permission.isGranted) return SosReadiness.ready;
        if (permission.isPermanentlyDenied) await openAppSettings();
      } catch (_) {}
    }
    return SosReadiness.smsPermissionRequired;
  }

  Future<SosResult> sendSos({int retries = kSosRetries}) async {
    if (simulationBuild) return SosResult.launchFailed;
    await init();
    final contact = _contactNumber;
    if (contact == null || contact.isEmpty) return SosResult.noContact;
    return _serializeSms(() async {
      final result = await _sendToContact(contact, retries: retries);
      if (result.smsAccepted) _lastAcceptedContact = contact;
      return result;
    });
  }

  Future<SosResult> openEmergencyDialer() async {
    if (simulationBuild) return SosResult.dialerUnavailable;
    return await _launch(buildTelUri(emergencyFallbackNumber))
        ? SosResult.dialerOpened
        : SosResult.dialerUnavailable;
  }

  Future<SosResult> openSmsDraft() async {
    if (simulationBuild) return SosResult.launchFailed;
    await init();
    final contact = _contactNumber;
    if (contact == null || contact.isEmpty) return SosResult.noContact;
    final fix = await _preparePosition();
    final draft = _messageFor(_freshPosition(fix) ? fix : null);
    return await _launch(buildSmsUri(contact, draft))
        ? SosResult.composerOpened
        : SosResult.launchFailed;
  }

  Future<bool> _launch(Uri uri) async {
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  Future<SosResult> _serializeSms(Future<SosResult> Function() send) {
    final queued = _smsQueue;
    final result = queued == null
        ? Future<SosResult>.sync(send)
        : queued.then((_) => send());
    final finished = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _smsQueue = finished;
    unawaited(
      finished.whenComplete(() {
        if (identical(_smsQueue, finished)) _smsQueue = null;
      }),
    );
    return result;
  }

  Future<SosResult> _sendToContact(
    String contact, {
    required int retries,
    String? preamble,
    bool Function()? isCurrent,
  }) async {
    if (!await _hasSmsPermission()) return SosResult.smsPermissionRequired;
    final fix = await _preparePosition();
    for (var attempt = 0; ; attempt++) {
      if (isCurrent?.call() == false) return SosResult.error;
      final position = _freshPosition(fix) ? fix : null;
      final body = _messageFor(position, preamble: preamble);
      switch (await _sendSmsDirect(contact, body)) {
        case _NativeSmsStatus.accepted:
          return position == null
              ? SosResult.sentWithoutLocation
              : SosResult.sent;
        case _NativeSmsStatus.unconfirmed:
          return SosResult.sendUnconfirmed;
        case _NativeSmsStatus.rejected:
          return SosResult.error;
        case _NativeSmsStatus.permissionRequired:
          return SosResult.smsPermissionRequired;
        case _NativeSmsStatus.retryable:
          if (attempt >= retries) return SosResult.error;
          await Future<void>.delayed(kSosRetryDelay);
      }
    }
  }

  Future<Position?> _preparePosition() async {
    final position = await _resolvePosition();
    if (position == null) await refreshNetworkContext();
    return position;
  }

  String _messageFor(Position? position, {String? preamble}) {
    final fallback = _buildFallbackContext(positionMissing: position == null);
    return buildMessageText(
      latitude: position?.latitude,
      longitude: position?.longitude,
      positionTimestamp: position?.timestamp,
      accuracyMeters: position?.accuracy,
      preamble: preamble,
      plannedDestination: fallback.plannedDestination,
      networkContext: fallback.networkContext,
      stepsFromLastFix: fallback.stepsFromLastFix,
      headingFromLastFix: fallback.headingFromLastFix,
    );
  }

  static String buildMessageText({
    double? latitude,
    double? longitude,
    DateTime? positionTimestamp,
    double? accuracyMeters,
    String? preamble,
    String? plannedDestination,
    Map<String, String>? networkContext,
    int? stepsFromLastFix,
    double? headingFromLastFix,
  }) {
    final parts = <String>[];
    if (preamble != null && preamble.isNotEmpty) parts.add(preamble);
    parts.add(S.get('sos_message'));

    if (latitude != null && longitude != null) {
      final lat = latitude.toStringAsFixed(6);
      final lng = longitude.toStringAsFixed(6);
      parts.add('https://maps.google.com/?q=$lat,$lng');

      if (positionTimestamp != null) {
        final ageMin = DateTime.now().difference(positionTimestamp).inMinutes;
        if (ageMin >= 2) {
          parts.add(
            '${S.get('sos_position_stale')} $ageMin '
            '${S.get('sos_position_unit_min')}',
          );
        }
      }
      if (accuracyMeters != null && accuracyMeters > 0) {
        parts.add('±${accuracyMeters.round()}m');
      }
    } else {
      parts.add('(${S.get('sos_no_gps')})');
      if (stepsFromLastFix != null && stepsFromLastFix > 0) {
        final dirKey = headingFromLastFix == null
            ? null
            : _cardinalKey(headingFromLastFix);
        final dir = dirKey == null ? '' : ' ${S.get(dirKey)}';
        parts.add(
          '+$stepsFromLastFix ${S.get('sos_steps_from_last')}$dir '
          '${S.get('sos_of_last_known')}',
        );
      }
    }

    if (plannedDestination != null && plannedDestination.isNotEmpty) {
      parts.add('${S.get('sos_planned_destination')} $plannedDestination');
    }

    if (networkContext != null && networkContext.isNotEmpty) {
      final ssid = networkContext['wifiSsid'];
      final bssid = networkContext['wifiBssid'];
      final cellId = networkContext['cellId'];
      final carrier = networkContext['carrier'];
      if (ssid != null && ssid.isNotEmpty) {
        final bssidSuffix = (bssid != null && bssid.isNotEmpty)
            ? ' ($bssid)'
            : '';
        parts.add('${S.get('sos_near_wifi')} $ssid$bssidSuffix');
      } else if (bssid != null && bssid.isNotEmpty) {
        parts.add('${S.get('sos_near_wifi')} $bssid');
      }
      if (cellId != null && cellId.isNotEmpty) {
        final carrierPrefix = (carrier != null && carrier.isNotEmpty)
            ? '$carrier '
            : '';
        parts.add('${S.get('sos_near_cell')} $carrierPrefix$cellId');
      } else if (carrier != null && carrier.isNotEmpty) {
        parts.add('${S.get('sos_near_cell')} $carrier');
      }
    }

    return parts.join(' ');
  }

  static const List<String> _cardinalKeys = [
    'sos_dir_n',
    'sos_dir_ne',
    'sos_dir_e',
    'sos_dir_se',
    'sos_dir_s',
    'sos_dir_sw',
    'sos_dir_w',
    'sos_dir_nw',
  ];

  static String _cardinalKey(double bearingDeg) {
    final normalized = ((bearingDeg % 360) + 360) % 360;
    final idx = (((normalized + 22.5) / 45).floor()) % 8;
    return _cardinalKeys[idx];
  }

  _FallbackContext _buildFallbackContext({required bool positionMissing}) {
    String? destination = _plannedDestination;
    Map<String, String>? network;
    int? steps;
    double? heading;
    if (positionMissing) {
      final ctx = _lastNetworkContext;
      final ctxAt = _lastNetworkContextAt;
      if (ctx != null && ctxAt != null) {
        final age = DateTime.now().difference(ctxAt);
        if (age <= kNetworkContextMaxAge) {
          network = ctx;
        }
      }
      final stepsNow = stepProvider?.call();
      if (stepsNow != null && _stepsAtCachedPosition != null) {
        final delta = stepsNow - _stepsAtCachedPosition!;
        if (delta > 0) steps = delta;
      }
      heading = _headingAtCachedPosition;
    }
    return _FallbackContext(
      plannedDestination: destination,
      networkContext: network,
      stepsFromLastFix: steps,
      headingFromLastFix: heading,
    );
  }

  static Uri buildSmsUri(String contactNumber, String message) {
    return Uri(
      scheme: 'sms',
      path: _normalizePhoneNumber(contactNumber),
      queryParameters: {'body': message},
    );
  }

  static Uri buildTelUri(String contactNumber) {
    return Uri(scheme: 'tel', path: _normalizePhoneNumber(contactNumber));
  }

  static String _normalizePhoneNumber(String phoneNumber) {
    final trimmed = phoneNumber.trim();
    if (trimmed.isEmpty) {
      return trimmed;
    }
    final digits = trimmed.replaceAll(RegExp(r'\D'), '');
    return trimmed.startsWith('+') ? '+$digits' : digits;
  }

  Future<_NativeSmsStatus> _sendSmsDirect(
    String contact,
    String message,
  ) async {
    try {
      final reply = await _smsChannel
          .invokeMethod<Object>('sendSms', {
            'phoneNumber': _normalizePhoneNumber(contact),
            'message': message,
          })
          .timeout(const Duration(seconds: 12));
      return switch (reply) {
        'accepted' || true => _NativeSmsStatus.accepted,
        'retryable' => _NativeSmsStatus.retryable,
        'rejected' || false => _NativeSmsStatus.rejected,
        _ => _NativeSmsStatus.unconfirmed,
      };
    } on MissingPluginException {
      return _NativeSmsStatus.rejected;
    } on PlatformException catch (e) {
      debugPrint('SosService: native sendSms failed: ${e.code} ${e.message}');
      return switch (e.code) {
        'SMS_PERMISSION_DENIED' => _NativeSmsStatus.permissionRequired,
        'INVALID_ARGUMENT' || 'SMS_FAILED' => _NativeSmsStatus.rejected,
        _ => _NativeSmsStatus.unconfirmed,
      };
    } catch (e) {
      debugPrint('SosService: native sendSms error: $e');
      return _NativeSmsStatus.unconfirmed;
    }
  }

  /// Schedules a follow-up SMS to be sent shortly (after [kFollowUpDelay]) so
  /// it lands after the primary SOS. Each call increments the queued-fall
  /// counter; a single SMS goes out summarising the count. Used by the H7
  /// second-fall-during-SOS-lockout flow in `FallDetector`.
  void queueFollowUpFall({void Function(SosResult)? onResult}) {
    if (simulationBuild) return;
    _pendingFollowUpCount++;
    if (_followUpTimer?.isActive == true) return;
    final generation = _followUpGeneration;
    final contact = _fallFollowUpContact;
    _followUpTimer = Timer(kFollowUpDelay, () async {
      final count = _pendingFollowUpCount;
      _pendingFollowUpCount = 0;
      _followUpTimer = null;
      bool isCurrent() => generation == _followUpGeneration;
      final base = S.get('sos_user_fallen_again');
      var result = SosResult.noContact;
      if (contact != null) {
        try {
          result = await _serializeSms(() async {
            if (!isCurrent()) return SosResult.error;
            return _sendToContact(
              contact,
              retries: kSosRetries,
              preamble: count == 1 ? base : '$base (×$count)',
              isCurrent: isCurrent,
            );
          });
        } catch (_) {
          result = SosResult.error;
        }
      }
      if (isCurrent()) onResult?.call(result);
    });
  }

  void rememberFallSosRecipient() {
    _fallFollowUpContact = _lastAcceptedContact;
  }

  /// Cancels any queued follow-up SMS. Called by the host on cleanup or when
  /// the user explicitly silences SOS handling.
  void cancelQueuedFollowUp() {
    _followUpGeneration++;
    _fallFollowUpContact = null;
    _followUpTimer?.cancel();
    _followUpTimer = null;
    _pendingFollowUpCount = 0;
  }

  bool get hasQueuedFollowUp => (_followUpTimer?.isActive ?? false);
  int get pendingFollowUpCount => _pendingFollowUpCount;

  bool _freshPosition(Position? position) {
    if (position == null ||
        !position.latitude.isFinite ||
        !position.longitude.isFinite ||
        position.latitude.abs() > 90 ||
        position.longitude.abs() > 180) {
      return false;
    }
    final age = DateTime.now().difference(position.timestamp);
    return !age.isNegative && age <= kSosCachedPositionMaxAge;
  }

  Future<Position?> _resolvePosition() async {
    try {
      final current = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 5),
        ),
      );
      if (_freshPosition(current)) return current;
    } catch (_) {}
    Position? lastKnown;
    try {
      lastKnown = await Geolocator.getLastKnownPosition().timeout(
        const Duration(seconds: 1),
      );
    } catch (_) {}
    final cached = _cachedPosition;
    if (!_freshPosition(lastKnown)) {
      return _freshPosition(cached) ? cached : null;
    }
    if (!_freshPosition(cached)) return lastKnown;
    return cached!.timestamp.isAfter(lastKnown!.timestamp) ? cached : lastKnown;
  }
}

class _FallbackContext {
  final String? plannedDestination;
  final Map<String, String>? networkContext;
  final int? stepsFromLastFix;
  final double? headingFromLastFix;

  const _FallbackContext({
    required this.plannedDestination,
    required this.networkContext,
    required this.stepsFromLastFix,
    required this.headingFromLastFix,
  });
}

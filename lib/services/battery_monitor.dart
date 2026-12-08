import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import '../models/constants.dart';

enum ThrottleLevel { normal, moderate, aggressive, critical }

enum BatteryNotice {
  halfway,
  chargeSoon,
  scanLess,
  chargeNow,
  depthPaused,
  critical,
}

class BatteryMonitor {
  final Battery _battery = Battery();
  StreamSubscription<BatteryState>? _stateSub;
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  Timer? _pollTimer;
  int _generation = 0;
  int _readRevision = 0;

  ThrottleLevel _level = ThrottleLevel.normal;
  int _lastBatteryLevel = 100;
  bool _hasReading = false;
  bool _isCharging = false;
  bool _isWifi = false;
  BatteryNotice? _lastNotice;

  ThrottleLevel get level => _level;
  int get batteryLevel => _lastBatteryLevel;
  bool get hasReading => _hasReading;

  /// Battery percentage [0–100].
  int get batteryPct => _lastBatteryLevel;

  /// True when the device is plugged in and charging (or full).
  bool get isCharging => _hasReading && _isCharging;

  /// True when the device has Wi-Fi for optional model-pack downloads.
  bool get isWifi => _isWifi;

  void Function()? onSample;

  bool get limitsDepth => _level.index >= ThrottleLevel.aggressive.index;

  /// Selects the most urgent applicable notice, including on a low-charge
  /// start. Less urgent notices from the same discharge cycle are spent.
  BatteryNotice? takeNotice() {
    if (!_hasReading || _isCharging) return null;
    final notice = switch (_level) {
      ThrottleLevel.critical => BatteryNotice.critical,
      ThrottleLevel.aggressive => BatteryNotice.depthPaused,
      ThrottleLevel.moderate =>
        _lastBatteryLevel <= kBattery15AnnounceThreshold
            ? BatteryNotice.chargeNow
            : BatteryNotice.scanLess,
      ThrottleLevel.normal =>
        _lastBatteryLevel <= kBattery30AnnounceThreshold
            ? BatteryNotice.chargeSoon
            : _lastBatteryLevel <= kBattery50AnnounceThreshold
            ? BatteryNotice.halfway
            : null,
    };
    if (notice == null || notice.index <= (_lastNotice?.index ?? -1)) {
      return null;
    }
    _lastNotice = notice;
    return notice;
  }

  static ThrottleLevel levelForBatteryLevel(int batteryLevel) {
    if (batteryLevel < 5) return ThrottleLevel.critical;
    if (batteryLevel < 15) return ThrottleLevel.aggressive;
    if (batteryLevel < 30) return ThrottleLevel.moderate;
    return ThrottleLevel.normal;
  }

  int get detectIntervalMs {
    switch (_level) {
      case ThrottleLevel.normal:
        return 140;
      case ThrottleLevel.moderate:
        return 220;
      case ThrottleLevel.aggressive:
        return 320;
      case ThrottleLevel.critical:
        return 450;
    }
  }

  int get midasIntervalMs {
    switch (_level) {
      case ThrottleLevel.normal:
        return 500;
      case ThrottleLevel.moderate:
        return 1000;
      case ThrottleLevel.aggressive:
        return 1800;
      case ThrottleLevel.critical:
        return 2500;
    }
  }

  int get ocrIntervalMs {
    switch (_level) {
      case ThrottleLevel.normal:
        return 8000;
      case ThrottleLevel.moderate:
        return 12000;
      case ThrottleLevel.aggressive:
        return 18000;
      case ThrottleLevel.critical:
        return 0;
    }
  }

  Duration get heartbeatInterval {
    switch (_level) {
      case ThrottleLevel.normal:
        return const Duration(minutes: 3);
      case ThrottleLevel.moderate:
        return const Duration(minutes: 5);
      case ThrottleLevel.aggressive:
        return const Duration(minutes: 10);
      case ThrottleLevel.critical:
        return Duration.zero;
    }
  }

  bool get midasEnabled => true;

  Future<void> init({bool monitorConnectivity = false}) async {
    if (_pollTimer != null) return;
    final generation = ++_generation;
    _pollTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      unawaited(_checkLevel());
    });
    await _checkLevel();
    if (generation != _generation) return;
    _stateSub = _battery.onBatteryStateChanged.listen((_) {
      if (generation == _generation) unawaited(_checkLevel());
    }, onError: (Object error) => debugPrint('BatteryMonitor: $error'));
    if (!monitorConnectivity) return;

    try {
      final results = await Connectivity().checkConnectivity().timeout(
        const Duration(seconds: 3),
      );
      if (generation != _generation) return;
      _isWifi = results.contains(ConnectivityResult.wifi);
      _connSub = Connectivity().onConnectivityChanged.listen((results) {
        if (generation == _generation) {
          _isWifi = results.contains(ConnectivityResult.wifi);
        }
      });
    } catch (error) {
      debugPrint('BatteryMonitor: connectivity init error: $error');
    }
  }

  Future<void> _checkLevel() async {
    final generation = _generation;
    final revision = ++_readRevision;
    const timeout = Duration(seconds: 3);
    try {
      final (level, state) = await (
        _battery.batteryLevel.timeout(timeout),
        _battery.batteryState
            .timeout(timeout)
            .catchError((Object _) => BatteryState.unknown),
      ).wait;
      if (generation != _generation || revision != _readRevision) return;
      if (state != BatteryState.unknown) {
        _isCharging =
            state == BatteryState.charging || state == BatteryState.full;
      }
      if (_isCharging) _lastNotice = null;
      _hasReading = level >= 0 && level <= 100;
      if (_hasReading) {
        _lastBatteryLevel = level;
        _level = levelForBatteryLevel(level);
      }
    } catch (error) {
      if (generation != _generation || revision != _readRevision) return;
      _hasReading = false;
      debugPrint('BatteryMonitor: read failed: $error');
    }
    onSample?.call();
  }

  void stop() {
    _generation++;
    unawaited(_stateSub?.cancel());
    unawaited(_connSub?.cancel());
    _stateSub = null;
    _connSub = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _hasReading = false;
    _isWifi = false;
  }

  void dispose() {
    stop();
    onSample = null;
  }
}

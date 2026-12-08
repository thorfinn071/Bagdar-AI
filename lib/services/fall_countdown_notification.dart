import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/simulation_build.dart';

/// An optional Android surface for the active Flutter countdown. The
/// notification can request cancellation but never owns the SOS deadline.
class FallCountdownNotification {
  static const _channel = MethodChannel('bagdar/fall_countdown');

  bool get _available =>
      !simulationBuild &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android;

  void listen(void Function(int incident, int actionVersion) onAction) {
    if (!_available) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'cancelAction') return;
      final arguments = call.arguments;
      if (arguments is! Map) return;
      final incident = arguments['incident'];
      final version = arguments['actionVersion'];
      if (incident is int && version is int) onAction(incident, version);
    });
  }

  Future<bool> hasPermission() async {
    if (!_available) return false;
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> requestPermission() async {
    if (!_available) return;
    try {
      final status = await Permission.notification.request();
      if (status.isPermanentlyDenied ||
          (status.isGranted && !await hasPermission())) {
        await openAppSettings();
      }
    } catch (_) {}
  }

  void show({
    required int incident,
    required int actionVersion,
    required Duration remaining,
    required Duration? confirmationRemaining,
    required String title,
    required String body,
    required String actionLabel,
  }) {
    if (!_available || remaining <= Duration.zero) return;
    unawaited(
      _invoke('show', {
        'incident': incident,
        'actionVersion': actionVersion,
        'remainingMs': remaining.inMilliseconds,
        'confirmationMs': confirmationRemaining?.inMilliseconds,
        'title': title,
        'body': body,
        'actionLabel': actionLabel,
      }),
    );
  }

  void clear(int incident) {
    if (_available) unawaited(_invoke('clear', {'incident': incident}));
  }

  Future<void> _invoke(String method, Map<String, Object?> arguments) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // The in-app cancel control is still available without this surface.
    } on PlatformException catch (error) {
      debugPrint('Fall countdown notification: ${error.code}');
    }
  }

  void dispose() {
    if (_available) _channel.setMethodCallHandler(null);
  }
}

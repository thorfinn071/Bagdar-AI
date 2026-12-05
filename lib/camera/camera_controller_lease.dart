import 'package:camera/camera.dart';

/// Owns the camera shared by the setup probe and the managed inspection.
/// A UI deadline does not release ownership of an outstanding native call.
final class CameraControllerLease {
  static const discoveryTimeout = Duration(seconds: 5);
  static const initializeTimeout = Duration(seconds: 8);
  static const streamTimeout = Duration(seconds: 5);
  static const releaseTimeout = Duration(seconds: 2);

  static CameraControllerLease? _owner;
  static bool get inUse => _owner != null;

  final CameraController controller;
  Future<bool>? _release;

  CameraControllerLease._(this.controller);

  static CameraControllerLease? tryAcquire(CameraController Function() create) {
    if (inUse) return null;
    return _owner = CameraControllerLease._(create());
  }

  Future<bool> release() =>
      (_release ??= _dispose()).timeout(releaseTimeout, onTimeout: () => false);

  Future<bool> _dispose() async {
    if (controller.value.isStreamingImages) {
      try {
        await controller.stopImageStream();
      } catch (_) {
        // Still ask the controller to dispose the native camera.
      }
    }
    try {
      await controller.dispose();
    } catch (_) {
      // A failed dispose cannot establish that the camera was released.
      return false;
    }
    if (identical(_owner, this)) _owner = null;
    return true;
  }
}

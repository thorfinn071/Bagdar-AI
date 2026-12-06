import 'package:camera/camera.dart';

import 'camera_resolution_trial.dart';

/// What the open camera serves, and so which resolution it asks for.
///
/// Hazard detection runs on every frame while the user walks; the YOLO input
/// is 416 px, so a frame much larger only adds per-pixel work and heat.
/// Reading text is short and the user stands still, but OCR needs about
/// 16 px per character: a printed page reaches that near 720x1280.
enum CameraCaptureProfile {
  navigation,
  reading;

  static CameraCaptureProfile forReading({required bool reading}) =>
      reading ? CameraCaptureProfile.reading : CameraCaptureProfile.navigation;

  ResolutionPreset get preset => switch (this) {
    // A debug or profile build may pin the navigation preset for an A/B
    // trial; see docs/bagdar-camera-resolution-trial.md.
    navigation => CameraResolutionTrial.current?.preset ?? ResolutionPreset.medium,
    reading => ResolutionPreset.high,
  };
}

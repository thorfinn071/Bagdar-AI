import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';

import '../core/simulation_build.dart';

enum CameraResolutionTrial {
  low(ResolutionPreset.low),
  medium(ResolutionPreset.medium);

  const CameraResolutionTrial(this.preset);

  final ResolutionPreset preset;

  static final CameraResolutionTrial? current =
      !kReleaseMode &&
          !kIsWeb &&
          !simulationBuild &&
          defaultTargetPlatform == TargetPlatform.android
      ? switch (const String.fromEnvironment('BAGDAR_CAMERA_RESOLUTION')) {
          'low' => low,
          'medium' => medium,
          _ => null,
        }
      : null;
}

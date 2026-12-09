import 'dart:math' as math;

import '../models/constants.dart';
import '../utils/low_obstacle_detector.dart';

/// What the phone knows about its own motion when the tracker judges whether
/// a box grows because the object approaches (audit finding H-07).
///
/// Only live sources: the IMU gives [speedHighMps] (see
/// `EgoMotionEstimator`), the app's accelerometer pitch gives [pitchDeg] and
/// the gyroscope widens [pitchUncertaintyDeg] while the phone tilts.
class EgoMotion {
  /// Upper bound of the phone's speed over the floor, m/s.
  final double speedHighMps;

  /// The app's pitch (`OrientationService.pitch`), degrees, 90 = upright.
  final double pitchDeg;

  /// How far [pitchDeg] may be from the true pitch, degrees.
  final double pitchUncertaintyDeg;

  const EgoMotion({
    required this.speedHighMps,
    required this.pitchDeg,
    required this.pitchUncertaintyDeg,
  });
}

/// How fast the box of a static object can grow while the phone moves.
///
/// A static object at optical-axis depth z grows in height as
/// d(ln h)/dt = v_axis / z, and in area twice as fast. The phone walks
/// horizontally, so v_axis = v cos(theta) <= v, with theta the camera's
/// downward tilt. The depth comes from the floor point under the box bottom,
/// with the camera model of [LowObstacleDetector.analyzeFrame] (camera
/// [LowObstacleDetector.kCameraHeightM] above the floor, focal
/// [kDefaultFocalPerLongSide] of the long side, upright portrait frame).
class StaticGrowth {
  StaticGrowth._();

  /// A box whose bottom is this close to the frame bottom is cut off: its
  /// floor point, and so its depth, is unknown.
  static const double kCutBottomFraction = 0.98;

  /// Optical-axis depth (m) of the floor seen at upright image row [v]
  /// (0 top, 1 bottom) for a phone at [pitchDeg], or null at or above the
  /// horizon.
  static double? floorDepthM(double v, double pitchDeg) {
    if (!v.isFinite || !pitchDeg.isFinite) return null;
    final theta = (90 - pitchDeg) * math.pi / 180;
    final ty = (v - 0.5) / kDefaultFocalPerLongSide;
    final invZ =
        (ty * math.cos(theta) + math.sin(theta)) /
        LowObstacleDetector.kCameraHeightM;
    if (invZ <= 1e-3) return null;
    return 1 / invZ;
  }

  /// Upper bound of d(ln h)/dt (1/s) for a static object whose box bottom is
  /// at upright row [bottomV], or null when the depth is unknown: the bottom
  /// is cut off by the frame, or the floor point lies at or above the horizon
  /// for the flattest pitch [ego] allows.
  ///
  /// The bound takes the highest speed and the nearest depth that [ego]
  /// allows, so it overestimates a static object's growth, never the reverse.
  static double? relativeRateHigh({
    required double bottomV,
    required EgoMotion ego,
  }) {
    if (!bottomV.isFinite || bottomV >= kCutBottomFraction) return null;
    if (!ego.speedHighMps.isFinite || ego.speedHighMps < 0) return null;
    // A steeper tilt puts the same row nearer, so pitch - uncertainty gives
    // the nearest depth. The flattest pitch must still see the floor there.
    final flattest = floorDepthM(
      bottomV,
      ego.pitchDeg + ego.pitchUncertaintyDeg,
    );
    final nearest = floorDepthM(
      bottomV,
      ego.pitchDeg - ego.pitchUncertaintyDeg,
    );
    if (flattest == null || nearest == null) return null;
    return ego.speedHighMps / nearest;
  }
}

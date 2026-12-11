/// The low-obstacle branch of the frozen `flat_plus_continued_low` method.
///
/// Port of the per-frame flow that `tool/research_capture/StrayLowObstacleBenchmark.java`
/// runs in the frozen mode `heading_fitted_low_warnings_independent_fits_continue_low`
/// (`native_options` in `tool/research_capture/corridor_08/frozen.json`):
///
/// 1. check the lane along the camera heading;
/// 2. estimate the walking direction from recent positions;
/// 3. check the lane along the walking direction, keeping low support even
///    when an ordinary obstacle is in the lane;
/// 4. warn about a low obstacle after two fresh frames agree on its position;
/// 5. continue that warning while fresh frames still show the same patch.
///
/// The ordinary-obstacle branch and the YOLO fusion of the frozen method are
/// Python code in the replay tools and are not part of this port.
library;

import 'dart:typed_data';

import 'depth_lane.dart';
import 'walking_heading.dart';

/// One depth frame from a phone depth sensor, in the layout [DepthLane] reads.
class DepthSensorFrame {
  const DepthSensorFrame({
    required this.sourceNs,
    required this.width,
    required this.height,
    required this.depthMm,
    required this.confidence,
    required this.imageCoordinates,
    required this.focalLength,
    required this.principalPoint,
    required this.cameraToWorld,
  });

  /// Capture time on the sensor clock. Must increase from frame to frame.
  final int sourceNs;
  final int width;
  final int height;
  final List<int> depthMm;

  /// 0–255; [DepthLane.minConfidence] and above count as usable.
  final List<int> confidence;
  final Float32List imageCoordinates;
  final Float32List focalLength;
  final Float32List principalPoint;

  /// Column-major, OpenGL camera axes, gravity-aligned world.
  final Float32List cameraToWorld;

  LaneObservation observeLane({
    Float32List? laneDirection,
    bool collectLowWithOrdinary = false,
  }) => DepthLane.observe(
    width: width,
    height: height,
    depthMm: depthMm,
    confidence: confidence,
    imageCoordinates: imageCoordinates,
    focalLength: focalLength,
    principalPoint: principalPoint,
    cameraToWorld: cameraToWorld,
    laneDirection: laneDirection,
    collectLowWithOrdinary: collectLowWithOrdinary,
  );
}

/// A lane state and, for a low-obstacle warning, its evidence.
class WarningDecision {
  const WarningDecision(this.state, [this.lowEvidence, this.lowFloorM]);

  final LaneState state;
  final LowObstacleEvidence? lowEvidence;
  final double? lowFloorM;

  /// A low warning needs a confirmed patch, no ordinary obstacle, and a lane
  /// observation that saw the floor.
  static WarningDecision withLowEvidence(
    LaneObservation ordinary,
    LaneObservation lowObservation,
    bool confirmed,
  ) {
    if (ordinary.state != LaneState.obstacle &&
        confirmed &&
        lowObservation.state == LaneState.noObservation) {
      return WarningDecision(
        LaneState.obstacle,
        lowObservation.lowObstacle,
        lowObservation.floorBelowCameraM,
      );
    }
    return WarningDecision(ordinary.state);
  }
}

/// Confirms low obstacles in the walking-direction lane.
class LowWarningStudy {
  final LowObstacleConfirmation _confirmation = LowObstacleConfirmation();

  WarningDecision observe(
    int sourceNs,
    LaneObservation ordinary,
    LaneObservation? shortMotion,
  ) {
    final lowObservation = shortMotion ?? ordinary;
    final evidence = lowObservation.state == LaneState.noObservation
        ? lowObservation.lowObstacle
        : null;
    return WarningDecision.withLowEvidence(
      ordinary,
      lowObservation,
      _confirmation.observe(sourceNs, evidence),
    );
  }
}

/// Continues a confirmed low warning while fresh frames still show a patch at
/// the confirmed position.
class LowWarningContinuity {
  int _lastNs = 0;
  LowObstacleEvidence? _anchor;

  /// Returns [original] itself unless it continues a warning.
  WarningDecision observe(
    int sourceNs,
    WarningDecision original,
    LaneObservation current,
    LaneObservation? confirmedCameraInLane,
  ) {
    if (sourceNs <= _lastNs) {
      _anchor = null;
      return original;
    }
    final elapsedNs = sourceNs - _lastNs;
    _lastNs = sourceNs;
    if (original.lowEvidence != null) {
      _anchor = original.lowEvidence;
      return original;
    }
    var support = _matches(elapsedNs, current) ? current : null;
    if (support == null && _matches(elapsedNs, confirmedCameraInLane)) {
      support = confirmedCameraInLane;
    }
    if (support != null) {
      // Only a newly confirmed warning may move the anchor. Chained small
      // shifts must not move an existing warning to a different object.
      return WarningDecision(
        LaneState.obstacle,
        support.lowObstacle,
        support.floorBelowCameraM,
      );
    }
    _anchor = null;
    return original;
  }

  bool _matches(int elapsedNs, LaneObservation? observation) =>
      observation != null &&
      observation.state != LaneState.unavailable &&
      LowObstacleConfirmation.agrees(
        elapsedNs,
        _anchor,
        observation.lowObstacle,
      );
}

/// Everything the frozen replay logs for one frame.
class LowObstacleFrameResult {
  const LowObstacleFrameResult({
    required this.camera,
    required this.cameraLowConfirmed,
    required this.motion,
    required this.motionLowConfirmed,
    required this.motionRelativeToCameraDeg,
    required this.fitted,
    required this.corroborated,
    required this.shortHeadingUsed,
    required this.continued,
    required this.lowContinuationUsed,
    required this.lowContinuationCamera,
  });

  /// Lane along the camera heading.
  final LaneObservation camera;
  final bool cameraLowConfirmed;

  /// Lane along the fitted walking direction.
  final LaneObservation motion;
  final bool motionLowConfirmed;
  final double? motionRelativeToCameraDeg;
  final WarningDecision fitted;

  /// The confirmed low warning (`corroboratedWarning` in the replay).
  final WarningDecision corroborated;
  final bool shortHeadingUsed;
  final WarningDecision continued;
  final bool lowContinuationUsed;
  final bool lowContinuationCamera;

  /// The low-obstacle warning this frame, as the frozen method's journal
  /// counts it: a confirmed warning, or else a continued one.
  LowObstacleEvidence? get lowWarning {
    if (corroborated.state == LaneState.obstacle &&
        corroborated.lowEvidence != null) {
      return corroborated.lowEvidence;
    }
    if (lowContinuationUsed && continued.state == LaneState.obstacle) {
      return continued.lowEvidence;
    }
    return null;
  }
}

/// Per-session state of the low-obstacle branch. Create one per camera session
/// and feed frames in capture order.
class LowObstacleWarningPipeline {
  final WalkingHeading _heading = WalkingHeading();
  final LowObstacleConfirmation _cameraLow = LowObstacleConfirmation();
  final LowObstacleConfirmation _motionLow = LowObstacleConfirmation();
  final LowWarningStudy _study = LowWarningStudy();
  final LowWarningContinuity _continuity = LowWarningContinuity();

  LowObstacleFrameResult observe(DepthSensorFrame frame) {
    final sourceNs = frame.sourceNs;
    final pose = frame.cameraToWorld;
    final normal = frame.observeLane();
    final direction = _heading.observePosition(sourceNs, pose[12], pose[14]);
    final scanDirection =
        direction ?? _heading.shortDirectionFromIndependentFits();
    final aligned = scanDirection == null
        ? DepthLane.unavailable('recent_motion_unresolved')
        : frame.observeLane(
            laneDirection: scanDirection,
            collectLowWithOrdinary: true,
          );
    final shortMotion = direction == null && scanDirection != null
        ? aligned
        : null;
    final motion = shortMotion == null
        ? aligned
        : DepthLane.unavailable('recent_motion_unresolved');

    final cameraConfirmed = _cameraLow.observe(sourceNs, normal.lowObstacle);
    final motionConfirmed = _motionLow.observe(
      sourceNs,
      motion.state == LaneState.noObservation ? motion.lowObstacle : null,
    );
    final fitted = WarningDecision.withLowEvidence(
      motion,
      motion,
      motionConfirmed,
    );
    final corroborated = _study.observe(sourceNs, motion, shortMotion);
    final cameraSupport = normal.lowObstacle;
    final cameraInLane =
        cameraConfirmed &&
            cameraSupport != null &&
            scanDirection != null &&
            DepthLane.containsLowSupport(
              cameraSupport,
              pose[12],
              pose[14],
              scanDirection,
            )
        ? normal
        : null;
    final continued = _continuity.observe(
      sourceNs,
      corroborated,
      shortMotion ?? motion,
      cameraInLane,
    );
    final continuedLow = !identical(continued, corroborated);
    return LowObstacleFrameResult(
      camera: normal,
      cameraLowConfirmed: cameraConfirmed,
      motion: motion,
      motionLowConfirmed: motionConfirmed,
      motionRelativeToCameraDeg: WalkingHeading.relativeToCamera(
        pose,
        direction,
      ),
      fitted: fitted,
      corroborated: corroborated,
      shortHeadingUsed: shortMotion != null,
      continued: continued,
      lowContinuationUsed: continuedLow,
      lowContinuationCamera:
          continuedLow && identical(continued.lowEvidence, cameraSupport),
    );
  }
}

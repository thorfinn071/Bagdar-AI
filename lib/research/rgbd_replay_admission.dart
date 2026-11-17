enum RgbdPairStatus {
  accepted,
  wrongSession,
  outOfOrderRgb,
  missingDepth,
  reprojectedDepth,
  mismatchedFrame,
  mismatchedTransform,
  clockMismatch,
  pairSkew,
  reusedDepth,
  stale,
}

/// Frame identity in a common, monotonic replay clock. The transform identifies
/// the coordinate system after alignment, even if RGB and depth sizes differ.
typedef RgbdFrameIdentity = ({
  int generation,
  int frameId,
  int timestampUs,
  String transformId,
});

/// Orders frame pairs before offline analysis. Acceptance describes timing and
/// identity only. Pixel confidence and physical calibration are checked apart.
class RgbdReplayAdmission {
  final int maximumAgeUs;
  final int maximumPairSkewUs;
  int _generation = 0;
  RgbdFrameIdentity? _lastRgb;
  int? _lastDepthTimestampUs;

  RgbdReplayAdmission({
    required this.maximumAgeUs,
    required this.maximumPairSkewUs,
  }) {
    if (maximumAgeUs <= 0 || maximumPairSkewUs < 0) {
      throw ArgumentError('Invalid replay timing limits.');
    }
  }

  void beginSession(int generation) {
    if (generation <= _generation) {
      throw ArgumentError.value(generation, 'generation', 'Must increase.');
    }
    _generation = generation;
    _lastRgb = null;
    _lastDepthTimestampUs = null;
  }

  RgbdPairStatus check({
    required RgbdFrameIdentity rgb,
    required RgbdFrameIdentity? depth,
    required int nowUs,
    bool depthReprojected = false,
  }) {
    if (_generation == 0 || rgb.generation != _generation) {
      return RgbdPairStatus.wrongSession;
    }
    if (rgb.timestampUs < 0 || rgb.timestampUs > nowUs) {
      return RgbdPairStatus.clockMismatch;
    }
    final previousRgb = _lastRgb;
    if (rgb.frameId < 1 ||
        (previousRgb != null &&
            (rgb.frameId <= previousRgb.frameId ||
                rgb.timestampUs <= previousRgb.timestampUs))) {
      return RgbdPairStatus.outOfOrderRgb;
    }
    _lastRgb = rgb;

    if (depth == null) return RgbdPairStatus.missingDepth;
    if (depth.generation != _generation) return RgbdPairStatus.wrongSession;
    if (depth.frameId != rgb.frameId) return RgbdPairStatus.mismatchedFrame;
    if (rgb.transformId.isEmpty || depth.transformId != rgb.transformId) {
      return RgbdPairStatus.mismatchedTransform;
    }
    if (depthReprojected) return RgbdPairStatus.reprojectedDepth;
    if (depth.timestampUs < 0 || depth.timestampUs > nowUs) {
      return RgbdPairStatus.clockMismatch;
    }
    final previousDepth = _lastDepthTimestampUs;
    if (previousDepth != null && depth.timestampUs <= previousDepth) {
      return RgbdPairStatus.reusedDepth;
    }
    if ((rgb.timestampUs - depth.timestampUs).abs() > maximumPairSkewUs) {
      return RgbdPairStatus.pairSkew;
    }
    _lastDepthTimestampUs = depth.timestampUs;
    if (nowUs - rgb.timestampUs > maximumAgeUs ||
        nowUs - depth.timestampUs > maximumAgeUs) {
      return RgbdPairStatus.stale;
    }
    return RgbdPairStatus.accepted;
  }
}

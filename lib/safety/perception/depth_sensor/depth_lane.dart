/// Lane check on one metric depth frame from a phone depth sensor.
///
/// Port of the frozen research detector
/// `android/app/src/research/kotlin/com/example/bagdar/capture/LiveDepthLane.kt`
/// and `LowObstacleConfirmation.kt`, the code behind the `flat_plus_continued_low`
/// low-obstacle branch in `tool/research_capture/corridor_08/frozen.json`. Every
/// single-precision operation is rounded with [f32], so the port gives the same
/// result as the Kotlin code. `tool/lidar_port/compare_java_dart.py` checks
/// that on recorded walks.
///
/// This is research geometry, not a free-path test: a positive return marks a
/// visible surface in a fixed 0.8 m lane, 0.75–2.0 m ahead. Missing or
/// untrusted depth never becomes clear space. The lane does not look above
/// 1.30 m over the floor, so head-height obstacles are out of scope.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'float32.dart';

/// Result of one lane check. The names match the Kotlin enum for replay logs.
enum LaneState {
  obstacle('OBSTACLE'),
  noObservation('NO_OBSERVATION'),
  unavailable('UNAVAILABLE');

  const LaneState(this.wireName);

  /// The Kotlin enum name, used in replay CSV files.
  final String wireName;
}

/// A patch of returns 5–15 cm above the floor inside the lane.
///
/// [worldX] and [worldZ] are horizontal positions in the depth sensor's world
/// frame (ARCore or ARKit), in metres.
class LowObstacleEvidence {
  const LowObstacleEvidence({
    required this.worldX,
    required this.worldZ,
    required this.nearRangeM,
    required this.supportedCells,
  });

  final double worldX;
  final double worldZ;

  /// Distance along the lane to the nearest part of the patch.
  final double nearRangeM;
  final int supportedCells;

  LowObstacleEvidence copyWith({
    double? worldX,
    double? worldZ,
    double? nearRangeM,
    int? supportedCells,
  }) => LowObstacleEvidence(
    worldX: worldX ?? this.worldX,
    worldZ: worldZ ?? this.worldZ,
    nearRangeM: nearRangeM ?? this.nearRangeM,
    supportedCells: supportedCells ?? this.supportedCells,
  );

  @override
  bool operator ==(Object other) =>
      other is LowObstacleEvidence &&
      other.worldX == worldX &&
      other.worldZ == worldZ &&
      other.nearRangeM == nearRangeM &&
      other.supportedCells == supportedCells;

  @override
  int get hashCode => Object.hash(worldX, worldZ, nearRangeM, supportedCells);

  @override
  String toString() =>
      'LowObstacleEvidence(worldX: $worldX, worldZ: $worldZ, '
      'nearRangeM: $nearRangeM, supportedCells: $supportedCells)';
}

/// Outcome of [DepthLane.observe].
class LaneObservation {
  const LaneObservation(
    this.state,
    this.reason, {
    this.floorBelowCameraM,
    this.validFraction,
    this.supportedCells = 0,
    this.nearRangeM,
    this.floorFromReference = false,
    this.lowObstacle,
  });

  final LaneState state;

  /// Machine reason, the same strings as the Kotlin detector.
  final String reason;
  final double? floorBelowCameraM;

  /// Share of lane rays that had usable depth.
  final double? validFraction;

  /// Number of fully supported 2×2 cells of obstacle returns.
  final int supportedCells;

  /// 10th percentile of the forward range of supported obstacle returns.
  final double? nearRangeM;
  final bool floorFromReference;
  final LowObstacleEvidence? lowObstacle;

  /// The same observation with no low-obstacle evidence.
  LaneObservation withoutLowObstacle() => LaneObservation(
    state,
    reason,
    floorBelowCameraM: floorBelowCameraM,
    validFraction: validFraction,
    supportedCells: supportedCells,
    nearRangeM: nearRangeM,
    floorFromReference: floorFromReference,
  );

  @override
  bool operator ==(Object other) =>
      other is LaneObservation &&
      other.state == state &&
      other.reason == reason &&
      other.floorBelowCameraM == floorBelowCameraM &&
      other.validFraction == validFraction &&
      other.supportedCells == supportedCells &&
      other.nearRangeM == nearRangeM &&
      other.floorFromReference == floorFromReference &&
      other.lowObstacle == lowObstacle;

  @override
  int get hashCode => Object.hash(
    state,
    reason,
    floorBelowCameraM,
    validFraction,
    supportedCells,
    nearRangeM,
    floorFromReference,
    lowObstacle,
  );

  @override
  String toString() =>
      'LaneObservation(${state.wireName}, $reason, floor: $floorBelowCameraM, '
      'valid: $validFraction, cells: $supportedCells, near: $nearRangeM, '
      'fromReference: $floorFromReference, low: $lowObstacle)';
}

/// The fixed development lane and its checks.
abstract final class DepthLane {
  static final double _halfWidth = f32(0.40);
  static const double _near = 0.75;
  static const double _far = 2.00;
  static final double _low = f32(0.15);
  static final double _high = f32(1.30);
  static final double _minLowHeightM = f32(0.05);
  static final double _maxPatchDepthChangeM = f32(0.10);
  static const int _minSupportedCells = 8;
  static const double _minDepthCoverage = 0.50;

  /// Confidence on ARCore's 0–255 scale. Map ARKit's low, medium and high to
  /// 0, 127 and 255, as the Stray Scanner replay does.
  static const int minConfidence = 200;

  static final double _f0_1 = f32(0.1);
  static final double _f0_001 = f32(0.001);
  static final double _f0_000001 = f32(0.000001);
  static final double _f0_45 = f32(0.45);
  static const double _f3_5 = 3.5;
  static final double _f0_75 = f32(0.75);
  static final double _fNeg0_23 = f32(-0.23);
  static final double _f0_035 = f32(0.035);
  static final double _f0_4 = f32(0.4);
  static final double _f1_8 = f32(1.8);
  static final double _f0_30 = f32(0.30);
  static final double _f0_10 = f32(0.10);
  static final double _f0_02 = f32(0.02);
  static final double _f0_08 = f32(0.08);
  static final double _f0_25 = f32(0.25);

  static LaneObservation unavailable(String reason) =>
      LaneObservation(LaneState.unavailable, reason);

  /// Whether [evidence] lies inside the lane that starts at the camera
  /// position ([cameraX], [cameraZ]) and points along [laneDirection].
  static bool containsLowSupport(
    LowObstacleEvidence evidence,
    double cameraX,
    double cameraZ,
    Float32List laneDirection,
  ) {
    final length = hypotF(laneDirection[0], laneDirection[1]);
    if (!length.isFinite || length < _f0_001) return false;
    final forwardX = f32(laneDirection[0] / length);
    final forwardZ = f32(laneDirection[1] / length);
    final x = f32(evidence.worldX - cameraX);
    final z = f32(evidence.worldZ - cameraZ);
    final along = f32(f32(x * forwardX) + f32(z * forwardZ));
    final across = f32(f32(-x * forwardZ) + f32(z * forwardX)).abs();
    return along >= _near && along <= _far && across <= _halfWidth;
  }

  /// Checks one depth frame.
  ///
  /// [depthMm] and [confidence] are row-major, [width] × [height]. Depth is
  /// optical-axis depth in millimetres, 0 when missing. [imageCoordinates]
  /// gives each depth pixel's position in the image that [focalLength] and
  /// [principalPoint] describe, as x, y pairs. [cameraToWorld] is the
  /// column-major camera pose with OpenGL camera axes (x right, y up, looking
  /// along −z) and a gravity-aligned world (y up).
  ///
  /// The lane points along the camera's horizontal heading, or along
  /// [laneDirection] (world x, z) when it is given. The floor is always fitted
  /// in the camera's own frame. [floorReferenceM] is a recent floor height
  /// below the camera, used only when the direct fit fails and current returns
  /// still lie on it. [collectLowWithOrdinary] keeps searching for a low
  /// obstacle when an ordinary obstacle is already in the lane.
  static LaneObservation observe({
    required int width,
    required int height,
    required List<int> depthMm,
    required List<int> confidence,
    required Float32List imageCoordinates,
    required Float32List focalLength,
    required Float32List principalPoint,
    required Float32List cameraToWorld,
    double? floorReferenceM,
    Float32List? laneDirection,
    bool collectLowWithOrdinary = false,
  }) {
    final size = width * height;
    if (width < 2 ||
        width > 161 ||
        height < 2 ||
        height > 121 ||
        depthMm.length != size ||
        confidence.length != size) {
      throw ArgumentError(
        'depth frame must be 2..161 × 2..121 with matching planes',
      );
    }
    if (imageCoordinates.length != size * 2 ||
        focalLength.length != 2 ||
        principalPoint.length != 2) {
      throw ArgumentError('projection inputs do not match the depth frame');
    }
    if (cameraToWorld.length != 16) {
      throw ArgumentError('cameraToWorld must be a 4×4 matrix');
    }
    if (focalLength.any((value) => !value.isFinite || value <= 0) ||
        principalPoint.any((value) => !value.isFinite) ||
        cameraToWorld.any((value) => !value.isFinite)) {
      return unavailable('invalid_projection');
    }
    final m = cameraToWorld;
    final focalX = focalLength[0];
    final focalY = focalLength[1];
    final centerX = principalPoint[0];
    final centerY = principalPoint[1];

    // Native image +y points down and optical depth points along -z.
    final headingLength = hypotF(m[8], m[10]);
    if (headingLength < _f0_1) return unavailable('forward_axis_unresolved');
    final cameraForwardX = f32(-m[8] / headingLength);
    final cameraForwardZ = f32(-m[10] / headingLength);
    final double forwardX;
    final double forwardZ;
    if (laneDirection == null) {
      forwardX = cameraForwardX;
      forwardZ = cameraForwardZ;
    } else {
      if (laneDirection.length != 2) {
        throw ArgumentError('laneDirection must have two components');
      }
      final length = hypotF(laneDirection[0], laneDirection[1]);
      if (!length.isFinite || length < _f0_001) {
        return unavailable('lane_direction_unresolved');
      }
      forwardX = f32(laneDirection[0] / length);
      forwardZ = f32(laneDirection[1] / length);
    }

    final reference = floorReferenceM == null ? null : f32(floorReferenceM);
    final lateral = Float32List(size);
    final vertical = Float32List(size);
    final forward = Float32List(size);
    final valid = Uint8List(size);
    final floorCandidates = Float32List(size);
    final nearReference =
        reference != null && reference >= _f0_4 && reference <= _f1_8
        ? Uint8List(size)
        : null;
    var floorCount = 0;
    for (var i = 0; i < size; i++) {
      final px = imageCoordinates[2 * i];
      final py = imageCoordinates[2 * i + 1];
      if (!px.isFinite || !py.isFinite) {
        return unavailable('invalid_projection');
      }
      final cx = f32(f32(px - centerX) / focalX);
      final cy = f32(f32(centerY - py) / focalY);
      final wx = f32(f32(f32(m[0] * cx) + f32(m[4] * cy)) - m[8]);
      final wy = f32(f32(f32(m[1] * cx) + f32(m[5] * cy)) - m[9]);
      final wz = f32(f32(f32(m[2] * cx) + f32(m[6] * cy)) - m[10]);
      lateral[i] = f32(-cameraForwardZ * wx) + f32(cameraForwardX * wz);
      vertical[i] = wy;
      forward[i] = f32(cameraForwardX * wx) + f32(cameraForwardZ * wz);
      final isValid = depthMm[i] > 0 && confidence[i] >= minConfidence;
      if (!isValid) continue;
      valid[i] = 1;
      final depthM = f32(depthMm[i] / 1000);
      final distance = f32(depthM * forward[i]);
      if (distance >= _f0_45 &&
          distance <= _f3_5 &&
          f32(lateral[i] * depthM).abs() < _f0_75 &&
          wy < f32(_fNeg0_23 * forward[i])) {
        final elevation = f32(wy * depthM);
        floorCandidates[floorCount++] = elevation;
        if (nearReference != null) {
          nearReference[i] = f32(elevation + reference!).abs() <= _f0_035
              ? 1
              : 0;
        }
      }
    }
    final directFloor = _estimateFloor(floorCandidates, floorCount);
    var floor = directFloor;
    if (floor == null &&
        reference != null &&
        nearReference != null &&
        _confirmsReference(
          width,
          height,
          nearReference,
          depthMm,
          lateral,
          vertical,
          forward,
        )) {
      floor = reference;
    }
    if (floor == null) return unavailable('floor_unresolved');
    final usedReference = directFloor == null;

    // Keep the floor estimate tied to the visible floor. Only rotate the volume
    // used to count obstacle returns when another heading is supplied.
    if (laneDirection != null) {
      final cosine = f32(
        f32(cameraForwardX * forwardX) + f32(cameraForwardZ * forwardZ),
      );
      final sine = f32(
        f32(-cameraForwardZ * forwardX) + f32(cameraForwardX * forwardZ),
      );
      for (var i = 0; i < size; i++) {
        final oldForward = forward[i];
        forward[i] = f32(cosine * oldForward) + f32(sine * lateral[i]);
        lateral[i] = f32(cosine * lateral[i]) - f32(sine * oldForward);
      }
    }

    var rayCount = 0;
    var validCount = 0;
    final hit = Uint8List(size);
    for (var i = 0; i < size; i++) {
      if (!_intersects(lateral[i], vertical[i], forward[i], floor)) continue;
      rayCount++;
      if (valid[i] == 0) continue;
      validCount++;
      final depthM = f32(depthMm[i] / 1000);
      final along = f32(forward[i] * depthM);
      final heightAboveFloor = f32(f32(vertical[i] * depthM) + floor);
      if (f32(lateral[i] * depthM).abs() <= _halfWidth &&
          along >= _near &&
          along <= _far &&
          heightAboveFloor >= _low &&
          heightAboveFloor <= _high) {
        hit[i] = 1;
      }
    }

    final ranges = Float32List(size);
    var cells = 0;
    for (var y = 0; y < height - 1; y++) {
      for (var x = 0; x < width - 1; x++) {
        final i = y * width + x;
        if (hit[i] != 0 &&
            hit[i + 1] != 0 &&
            hit[i + width] != 0 &&
            hit[i + width + 1] != 0) {
          ranges[cells++] = f32(forward[i] * depthMm[i]) / 1000;
        }
      }
    }
    final coverage = rayCount > 0 ? f32(validCount / rayCount) : 0.0;
    final ordinaryObstacle = cells >= _minSupportedCells;
    final lowObstacle =
        !usedReference &&
            coverage >= _minDepthCoverage &&
            (!ordinaryObstacle || collectLowWithOrdinary)
        ? _findLowObstacle(
            width,
            height,
            depthMm,
            valid,
            lateral,
            vertical,
            forward,
            floor,
            forwardX,
            forwardZ,
            m,
          )
        : null;
    if (ordinaryObstacle) {
      final supported = Float32List.sublistView(ranges, 0, cells)..sort();
      return LaneObservation(
        LaneState.obstacle,
        'positive_depth_returns',
        floorBelowCameraM: floor,
        validFraction: coverage,
        supportedCells: cells,
        nearRangeM: supported[f32((cells - 1) * _f0_10).toInt()],
        floorFromReference: usedReference,
        lowObstacle: lowObstacle,
      );
    }
    if (usedReference) {
      return LaneObservation(
        LaneState.unavailable,
        'reference_without_obstacle',
        floorBelowCameraM: floor,
        validFraction: coverage,
        supportedCells: cells,
        floorFromReference: true,
      );
    }
    final sparse = coverage < _minDepthCoverage;
    return LaneObservation(
      sparse ? LaneState.unavailable : LaneState.noObservation,
      sparse ? 'sparse_depth' : 'no_supported_return',
      floorBelowCameraM: floor,
      validFraction: coverage,
      supportedCells: cells,
      lowObstacle: lowObstacle,
    );
  }

  /// Low returns sit close to the estimated floor. Three measured corners can
  /// support a cell when the fourth corner lacks usable depth. A measured
  /// fourth corner still has to belong to the same surface.
  static LowObstacleEvidence? _findLowObstacle(
    int width,
    int height,
    List<int> depthMm,
    Uint8List valid,
    Float32List lateral,
    Float32List vertical,
    Float32List forward,
    double floor,
    double forwardX,
    double forwardZ,
    Float32List cameraToWorld,
  ) {
    final ranges = Float32List(depthMm.length);
    for (var index = 0; index < ranges.length; index++) {
      if (valid[index] == 0) continue;
      final depthM = f32(depthMm[index] / 1000);
      final range = f32(forward[index] * depthM);
      final heightAboveFloor = f32(f32(vertical[index] * depthM) + floor);
      if (range >= _near &&
          range <= _far &&
          f32(lateral[index] * depthM).abs() <= _halfWidth &&
          heightAboveFloor >= _minLowHeightM &&
          heightAboveFloor <= _low) {
        ranges[index] = range;
      }
    }

    final anchors = Int32List(ranges.length)..fillRange(0, ranges.length, -1);
    final cornerOffsets = [0, 1, width, width + 1];
    var totalCells = 0;
    for (var y = 0; y < height - 1; y++) {
      for (var x = 0; x < width - 1; x++) {
        final index = y * width + x;
        var anchor = -1;
        var nearest = double.infinity;
        var farthest = 0.0;
        var missing = false;
        for (final offset in cornerOffsets) {
          final point = index + offset;
          final range = ranges[point];
          if (range > 0) {
            if (anchor < 0) anchor = point;
            nearest = math.min(nearest, range);
            farthest = math.max(farthest, range);
          } else if (valid[point] == 0 && !missing) {
            missing = true;
          } else {
            // Other measured surfaces and larger gaps cannot support this cell.
            anchor = -1;
            break;
          }
        }
        if (anchor >= 0 && f32(farthest - nearest) <= _maxPatchDepthChangeM) {
          anchors[index] = anchor;
          totalCells++;
        }
      }
    }
    if (totalCells < _minSupportedCells) return null;

    final pending = Int32List(totalCells);
    final visited = Uint8List(anchors.length);
    LowObstacleEvidence? closest;
    for (var first = 0; first < anchors.length; first++) {
      if (anchors[first] < 0 || visited[first] != 0) continue;
      pending[0] = first;
      visited[first] = 1;
      var count = 1;
      var scanned = 0;
      var nearRange = double.infinity;
      var lateralSum = 0.0;
      var forwardSum = 0.0;
      while (scanned < count) {
        final index = pending[scanned++];
        final point = anchors[index];
        final range = ranges[point];
        nearRange = math.min(nearRange, range);
        forwardSum = f32(forwardSum + range);
        lateralSum = f32(
          lateralSum + f32(lateral[point] * f32(depthMm[point] / 1000)),
        );
        void addNeighbor(int neighbor) {
          final anchor = anchors[neighbor];
          if (anchor >= 0 &&
              visited[neighbor] == 0 &&
              f32(ranges[anchor] - range).abs() <= _maxPatchDepthChangeM) {
            visited[neighbor] = 1;
            pending[count++] = neighbor;
          }
        }

        final x = index % width;
        if (x > 0) addNeighbor(index - 1);
        if (x + 1 < width) addNeighbor(index + 1);
        if (index >= width) addNeighbor(index - width);
        if (index + width < anchors.length) addNeighbor(index + width);
      }
      if (count < _minSupportedCells ||
          nearRange >= (closest?.nearRangeM ?? double.infinity)) {
        continue;
      }
      final lateralM = f32(lateralSum / count);
      final forwardM = f32(forwardSum / count);
      closest = LowObstacleEvidence(
        worldX: f32(
          f32(cameraToWorld[12] + f32(forwardM * forwardX)) -
              f32(lateralM * forwardZ),
        ),
        worldZ: f32(
          f32(cameraToWorld[14] + f32(forwardM * forwardZ)) +
              f32(lateralM * forwardX),
        ),
        nearRangeM: nearRange,
        supportedCells: count,
      );
    }
    return closest;
  }

  static double? _estimateFloor(Float32List candidates, int count) {
    if (count < 24) return null;
    final sorted = Float32List.sublistView(candidates, 0, count)..sort();
    final anchor = sorted[f32((count - 1) * _f0_30).toInt()];
    final lower = f32(anchor - _f0_035);
    final upper = f32(anchor + _f0_035);
    var first = 0;
    while (first < count && sorted[first] < lower) {
      first++;
    }
    var end = first;
    while (end < count && sorted[end] <= upper) {
      end++;
    }
    final height = -sorted[(first + end - 1) ~/ 2];
    return end - first >= f32(_f0_30 * count) &&
            height >= _f0_4 &&
            height <= _f1_8
        ? height
        : null;
  }

  /// Looks for current returns extending along a horizontal surface, not just
  /// one line at its height.
  static bool _confirmsReference(
    int width,
    int height,
    Uint8List near,
    List<int> depthMm,
    Float32List lateral,
    Float32List vertical,
    Float32List forward,
  ) {
    final supported = Uint8List(near.length);
    final separation = math.max(2, math.min(width, height) ~/ 16);
    void checkPair(int first, int second) {
      if (near[second] == 0) return;
      final firstM = f32(depthMm[first] / 1000);
      final secondM = f32(depthMm[second] / 1000);
      if (f32(
                f32(vertical[first] * firstM) - f32(vertical[second] * secondM),
              ).abs() <=
              _f0_02 &&
          f32(
                f32(forward[first] * firstM) - f32(forward[second] * secondM),
              ).abs() >=
              _f0_08) {
        supported[first] = 1;
        supported[second] = 1;
      }
    }

    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final i = y * width + x;
        if (near[i] == 0) continue;
        if (x + separation < width) checkPair(i, i + separation);
        if (y + separation < height) checkPair(i, i + separation * width);
      }
    }
    var count = 0;
    var minX = double.infinity;
    var maxX = double.negativeInfinity;
    var minZ = double.infinity;
    var maxZ = double.negativeInfinity;
    for (var i = 0; i < supported.length; i++) {
      if (supported[i] == 0) continue;
      count++;
      final depthM = f32(depthMm[i] / 1000);
      final x = f32(lateral[i] * depthM);
      final z = f32(forward[i] * depthM);
      minX = math.min(minX, x);
      maxX = math.max(maxX, x);
      minZ = math.min(minZ, z);
      maxZ = math.max(maxZ, z);
    }
    return count >= 48 &&
        f32(maxX - minX) >= _f0_30 &&
        f32(maxZ - minZ) >= _f0_25;
  }

  static bool _intersects(double x, double y, double z, double floor) {
    if (z <= 0) return false;
    var start = f32(_near / z);
    var end = f32(_far / z);
    if (x.abs() > _f0_000001) end = math.min(end, f32(_halfWidth / x.abs()));
    final low = f32(_low - floor);
    final high = f32(_high - floor);
    if (y.abs() <= _f0_000001) return start <= end && low <= 0 && high >= 0;
    final a = f32(low / y);
    final b = f32(high / y);
    start = math.max(start, math.min(a, b));
    end = math.min(end, math.max(a, b));
    return start <= end;
  }
}

/// Confirms a low obstacle only when two fresh depth observations agree in
/// world coordinates.
class LowObstacleConfirmation {
  static const int _maxDepthGapNs = 250000000;
  static final double _maxPatchTravelM = f32(0.20);

  int _lastSourceNs = 0;
  LowObstacleEvidence? _lastEvidence;

  /// Returns true when [evidence] agrees with the previous frame's evidence.
  /// A repeated or older [sourceNs] clears the history.
  bool observe(int sourceNs, LowObstacleEvidence? evidence) {
    if (sourceNs <= _lastSourceNs) {
      _lastEvidence = null;
      return false;
    }
    final previous = _lastEvidence;
    final elapsedNs = sourceNs - _lastSourceNs;
    _lastSourceNs = sourceNs;
    _lastEvidence = evidence;
    return agrees(elapsedNs, previous, evidence);
  }

  static bool agrees(
    int elapsedNs,
    LowObstacleEvidence? previous,
    LowObstacleEvidence? evidence,
  ) =>
      previous != null &&
      evidence != null &&
      elapsedNs >= 1 &&
      elapsedNs <= _maxDepthGapNs &&
      hypotF(
            f32(evidence.worldX - previous.worldX),
            f32(evidence.worldZ - previous.worldZ),
          ) <=
          _maxPatchTravelM;
}

/// Keeps a recent floor height when the direct floor fit fails, as long as the
/// phone has not moved far and current returns still lie on that floor.
///
/// Port of `LiveFloorContinuity.kt` (research replay experiment). It is not
/// part of the frozen `flat_plus_continued_low` method. A reference never
/// replaces current-frame floor evidence.
class FloorContinuity {
  static const int _directPairMaxGapNs = 250000000;
  static const int _maxReferenceAgeNs = 3000000000;
  static final double _maxReferenceTravelM = f32(0.75);
  static final double _maxFloorChangeM = f32(0.06);

  int _lastSourceNs = 0;
  _FloorReference? _lastDirect;
  _FloorReference? _confirmed;

  LaneObservation observe(
    int sourceNs, {
    required int width,
    required int height,
    required List<int> depthMm,
    required List<int> confidence,
    required Float32List imageCoordinates,
    required Float32List focalLength,
    required Float32List principalPoint,
    required Float32List cameraToWorld,
  }) {
    if (cameraToWorld.length != 16) {
      throw ArgumentError('cameraToWorld must be a 4×4 matrix');
    }
    if (sourceNs <= 0 ||
        sourceNs <= _lastSourceNs ||
        cameraToWorld.any((v) => !v.isFinite)) {
      _lastDirect = null;
      _confirmed = null;
      return DepthLane.unavailable('invalid_reference_input');
    }
    _lastSourceNs = sourceNs;
    final cameraX = cameraToWorld[12];
    final cameraY = cameraToWorld[13];
    final cameraZ = cameraToWorld[14];
    final previousReference = _confirmed;
    final reference =
        previousReference != null &&
            sourceNs - previousReference.timestampNs <= _maxReferenceAgeNs &&
            hypotF(
                  f32(cameraX - previousReference.cameraX),
                  f32(cameraZ - previousReference.cameraZ),
                ) <=
                _maxReferenceTravelM
        ? previousReference
        : null;
    _confirmed = reference;
    final result = DepthLane.observe(
      width: width,
      height: height,
      depthMm: depthMm,
      confidence: confidence,
      imageCoordinates: imageCoordinates,
      focalLength: focalLength,
      principalPoint: principalPoint,
      cameraToWorld: cameraToWorld,
      floorReferenceM: reference == null
          ? null
          : f32(cameraY - reference.floorY),
    );
    final floor = result.floorBelowCameraM;
    final direct = floor != null && !result.floorFromReference
        ? _FloorReference(sourceNs, f32(cameraY - floor), cameraX, cameraZ)
        : null;
    final previous = _lastDirect;
    if (direct != null &&
        previous != null &&
        sourceNs - previous.timestampNs <= _directPairMaxGapNs &&
        f32(direct.floorY - previous.floorY).abs() <= _maxFloorChangeM) {
      _confirmed = direct;
    } else if (direct != null &&
        reference != null &&
        f32(direct.floorY - reference.floorY).abs() > _maxFloorChangeM) {
      _confirmed = null;
    }
    _lastDirect = direct;
    return result;
  }
}

class _FloorReference {
  const _FloorReference(
    this.timestampNs,
    this.floorY,
    this.cameraX,
    this.cameraZ,
  );

  final int timestampNs;
  final double floorY;
  final double cameraX;
  final double cameraZ;
}

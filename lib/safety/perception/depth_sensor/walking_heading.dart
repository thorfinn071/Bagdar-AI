/// Walking direction from the depth sensor's recent camera positions.
///
/// Port of the parts of `HeadingComparison` in
/// `tool/research_capture/StrayLowObstacleBenchmark.java` that the frozen
/// `flat_plus_continued_low` method uses: the fitted two-second heading and the
/// short heading from two independent fits. The turn and recheck experiments
/// are not ported. Java computes some steps in `float` and some in `double`;
/// the port rounds with [f32] exactly where Java does.
library;

import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'float32.dart';

class _Position {
  const _Position(this.sourceNs, this.x, this.z);

  final int sourceNs;
  final double x;
  final double z;

  double distanceTo(_Position other) =>
      hypotF(f32(x - other.x), f32(z - other.z));
}

/// Estimates the walking direction (world x, z) from camera positions only.
/// Camera yaw is not an input, so looking sideways cannot change the lane.
class WalkingHeading {
  static const int _secondNs = 1000000000;
  static const int _fitWindowNs = 2 * _secondNs;
  static const int _minShortWindowNs = 1500000000;
  static const int _maxSampleGapNs = 250000000;
  static const int _minFitSpanNs = 900000000;
  static const int _shortProgressNs = 400000000;
  static final double _fittedDisplacementM = f32(0.50);
  static final double _minShortDisplacementM = f32(0.35);
  static final double _f0_80 = f32(0.80);

  /// `Math.cos(Math.toRadians(10))` as Java computes it (bits 3fef838b8c811c17).
  static const double _minHeadingCosine = 0.984807753012208;

  final ListQueue<_Position> _recent = ListQueue<_Position>();
  final ListQueue<_Position> _earlier = ListQueue<_Position>();

  /// Adds the camera position at [sourceNs] and returns the fitted walking
  /// direction over the last two seconds, or null without a straight walk of
  /// at least 0.5 m over at least 0.9 s. The direction is not normalized.
  Float32List? observePosition(int sourceNs, double x, double z) {
    if (!x.isFinite || !z.isFinite) {
      clear();
      return null;
    }
    if (_recent.isNotEmpty && sourceNs <= _recent.last.sourceNs) {
      clear();
      return null;
    }
    if (_recent.isNotEmpty &&
        sourceNs - _recent.last.sourceNs > _maxSampleGapNs) {
      clear();
    }
    final position = _Position(sourceNs, x, z);
    _recent.addLast(position);
    while (sourceNs - _recent.first.sourceNs > _fitWindowNs) {
      _earlier.addLast(_recent.removeFirst());
    }
    while (_earlier.isNotEmpty &&
        sourceNs - _earlier.first.sourceNs > 2 * _fitWindowNs) {
      _earlier.removeFirst();
    }
    final first = _recent.first;
    final displacement = first.distanceTo(position);
    // A longer translation keeps startup sway from counting as a stable course.
    if (sourceNs - first.sourceNs < _minFitSpanNs ||
        displacement < _fittedDisplacementM) {
      return null;
    }
    if (!_isStraight(_recent, displacement)) return null;
    return _fitDirection(_recent);
  }

  /// A unit direction for slow walks that have not yet covered 0.5 m: two
  /// disjoint 1.5 s windows must each show straight progress of 0.35 m and
  /// agree within 10°, and the phone must still be moving forward.
  Float32List? shortDirectionFromIndependentFits() {
    if (_recent.isEmpty || _earlier.isEmpty) return null;
    final first = _recent.first;
    final last = _recent.last;
    if (first.distanceTo(last) >= _fittedDisplacementM) return null;
    final direction = _fitShortWindow(_recent);
    final reference = _fitShortWindow(_earlier);
    if (direction == null || reference == null) return null;
    if (f32(
          f32(direction[0] * reference[0]) + f32(direction[1] * reference[1]),
        ) <
        _minHeadingCosine) {
      return null;
    }
    final beforeLatest = _positionAtOrBefore(
      _recent,
      last.sourceNs - _shortProgressNs,
    );
    if (_projection(beforeLatest, last, direction) < 0.04) return null;
    return direction;
  }

  void clear() {
    _recent.clear();
    _earlier.clear();
  }

  /// Angle in degrees from the camera's horizontal heading to [direction], as
  /// the replay logs it. Null when [direction] is null.
  static double? relativeToCamera(Float32List pose, Float32List? direction) {
    if (direction == null) return null;
    final y = f32(f32(pose[10] * direction[0]) - f32(pose[8] * direction[1]));
    final x = f32(f32(-pose[8] * direction[0]) - f32(pose[10] * direction[1]));
    return math.atan2(y, x) * (180 / math.pi);
  }

  static Float32List? _fitShortWindow(ListQueue<_Position> window) =>
      _fitStableWindow(window, _minShortWindowNs, _minShortDisplacementM, 0.12);

  static Float32List? _fitStableWindow(
    ListQueue<_Position> window,
    int minSpanNs,
    double minDisplacementM,
    double minHalfProgressM,
  ) {
    if (window.isEmpty) return null;
    final first = window.first;
    final last = window.last;
    final spanNs = last.sourceNs - first.sourceNs;
    final displacement = first.distanceTo(last);
    if (spanNs < minSpanNs || displacement < minDisplacementM) return null;
    final direction = _fitDirection(window);
    final length = hypotD(direction[0], direction[1]);
    if (!(length > 0) || !length.isFinite) return null;
    direction[0] = direction[0] / length;
    direction[1] = direction[1] / length;
    final middle = _positionAtOrBefore(window, first.sourceNs + spanNs ~/ 2);
    if (_projection(first, middle, direction) < minHalfProgressM ||
        _projection(middle, last, direction) < minHalfProgressM ||
        !_fitsStraightPath(window, direction)) {
      return null;
    }
    return direction;
  }

  static bool _fitsStraightPath(
    ListQueue<_Position> window,
    Float32List direction,
  ) {
    final first = window.first;
    var minimum = 0.0;
    var maximum = 0.0;
    var sum = 0.0;
    var forward = 0.0;
    var alongPathLength = 0.0;
    for (final point in window) {
      final lateral = f32(
        f32(f32(point.z - first.z) * direction[0]) -
            f32(f32(point.x - first.x) * direction[1]),
      );
      minimum = math.min(minimum, lateral);
      maximum = math.max(maximum, lateral);
      sum += lateral;
      final next = _projection(first, point, direction);
      alongPathLength += (next - forward).abs();
      forward = next;
    }
    final mean = sum / window.length;
    return math.max(maximum - mean, mean - minimum) <= 0.06 &&
        forward >= 0.80 * alongPathLength;
  }

  static double _projection(
    _Position from,
    _Position to,
    Float32List direction,
  ) => f32(
    f32(f32(to.x - from.x) * direction[0]) +
        f32(f32(to.z - from.z) * direction[1]),
  );

  static _Position _positionAtOrBefore(
    ListQueue<_Position> window,
    int sourceNs,
  ) {
    var position = window.first;
    for (final point in window) {
      if (point.sourceNs > sourceNs) break;
      position = point;
    }
    return position;
  }

  static bool _isStraight(ListQueue<_Position> window, double displacement) {
    var length = 0.0;
    var last = window.first;
    for (final point in window) {
      length = f32(length + point.distanceTo(last));
      last = point;
    }
    return displacement >= f32(_f0_80 * length);
  }

  /// Least-squares fit of position against capture time. The longer history
  /// averages short hand sway. Only positions already observed enter the fit.
  static Float32List _fitDirection(ListQueue<_Position> window) {
    final first = window.first;
    var meanTime = 0.0;
    var meanX = 0.0;
    var meanZ = 0.0;
    for (final point in window) {
      meanTime += (point.sourceNs - first.sourceNs) / _secondNs;
      meanX += point.x;
      meanZ += point.z;
    }
    meanTime /= window.length;
    meanX /= window.length;
    meanZ /= window.length;
    var sumTimeSquared = 0.0;
    var sumTimeX = 0.0;
    var sumTimeZ = 0.0;
    for (final point in window) {
      final time = (point.sourceNs - first.sourceNs) / _secondNs - meanTime;
      sumTimeSquared += time * time;
      sumTimeX += time * (point.x - meanX);
      sumTimeZ += time * (point.z - meanZ);
    }
    return Float32List.fromList([
      sumTimeX / sumTimeSquared,
      sumTimeZ / sumTimeSquared,
    ]);
  }
}

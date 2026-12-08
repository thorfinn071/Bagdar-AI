import 'dart:math' as math;
import 'dart:typed_data';

import '../models/constants.dart';
import 'depth_hazard.dart';
import 'depth_map_ops.dart';

/// One frame of [LowObstacleDetector] output.
class LowObstacleResult {
  /// Share of the walking lane (0.8-1.8 m ahead, 80 cm wide) that sticks up
  /// from the fitted floor by more than [LowObstacleDetector.kResidual].
  /// Null when this frame gave no decision (floor fit failed, lane not in view).
  final double? laneHitFraction;

  /// This frame alone looks like an obstacle.
  final bool frameHit;

  /// At least [LowObstacleDetector.kConfirmHits] of the last
  /// [LowObstacleDetector.kConfirmWindow] frames were hits: speak it.
  final bool confirmed;

  /// Where the sticking-up pixels are, for the spoken side.
  final HazardZone zone;

  /// Floor distance (m) of the nearest sticking-up lane pixel.
  final double? nearestM;

  const LowObstacleResult({
    required this.laneHitFraction,
    required this.frameHit,
    required this.confirmed,
    this.zone = HazardZone.center,
    this.nearestM,
  });

  static const none = LowObstacleResult(
    laneHitFraction: null,
    frameHit: false,
    confirmed: false,
  );
}

/// Finds objects standing on the floor in the walking lane from one relative
/// depth (MiDaS) frame per call, without YOLO.
///
/// In inverse depth a flat floor is a smooth surface in image coordinates.
/// Something standing on it is nearer than the floor would be at the same
/// pixel, so it shows as a positive relative residual; at the top of an
/// object of height h it is about h / camera height. The floor is fitted per
/// frame as a lower envelope (`d = a*y^2 + b*y + c*x + e`, dropping points
/// that stick up), the lane comes from the phone pitch and the app's default
/// focal length, and a warning needs 3 hits in the last 4 frames.
///
/// Tuned on 2026-12-08 against LiDAR on the 41 dev Stray Scanner walks
/// (output/camera-gap-2026-12-08/lowobs*.py), at 5 depth frames a second and
/// phone pitch 62-89 degrees: no warning on the 8 walks with the obstacle
/// beside the lane, 1 episode in 1.8 min of empty walks, and a warning on
/// 17 of 20 obstacle-ahead walks, typically about 0.9 m before the obstacle.
/// Beyond about 1.7 m MiDaS bends the floor too much to tell, so the lane
/// stops at [kLaneFarM]. It was tuned on walks held at 61-89 degrees; the app
/// advises 60-75. At 30-60 degrees only exact synthetic geometry is checked
/// (test/low_obstacle_detector_test.dart): the lane stays in view and a 30 cm
/// box 1 m ahead is a hit, but real MiDaS output at those angles is not
/// measured. Exact geometry puts a 12 cm object under
/// [kResidual]; the dev walks' 11-12 cm boxes were found through MiDaS
/// exaggerating them.
class LowObstacleDetector {
  static const double kCameraHeightM = 1.35;
  static const double kPortraitAspect = 3 / 4;
  static const double kFitNearM = 0.4;
  static const double kFitFarM = 2.0;
  static const double kFitHalfWidthM = 0.9;
  static const double kLaneHalfWidthM = 0.4;
  static const double kLaneNearM = 0.8;
  static const double kLaneFarM = 1.8;

  /// Relative residual above the floor for a lane pixel to count.
  static const double kResidual = 0.10;

  /// Share of lane pixels that must count for a frame hit.
  static const double kMinLaneHitFraction = 0.20;
  static const int kConfirmHits = 3;
  static const int kConfirmWindow = 4;
  static const int kMinLanePixels = 200;
  static const int _kMaxFitSamples = 5000;
  static const int _kMinFitSamples = 60;
  static const int _kFitIterations = 6;

  final List<bool> _recent = <bool>[];

  void reset() => _recent.clear();

  /// A frame with no usable input (no scaled map, phone rolled too far):
  /// counts as a miss, so stale hits cannot confirm on their own.
  LowObstacleResult skipFrame() {
    _recent.add(false);
    if (_recent.length > kConfirmWindow) _recent.removeAt(0);
    return LowObstacleResult(
      laneHitFraction: null,
      frameHit: false,
      confirmed: _recent.where((hit) => hit).length >= kConfirmHits,
    );
  }

  /// [scaled] is MiDaS inverse depth divided by the frame's 95th percentile
  /// ([DepthMapOps.scaleToPercentile]), row-major, from the upright camera
  /// image with its top [cropTopFraction] dropped and stretched to
  /// [width] x [height]. [pitchDeg] is the app's accelerometer pitch
  /// (90 = phone upright).
  LowObstacleResult update(
    Float32List scaled, {
    required int width,
    required int height,
    required double pitchDeg,
    required double cropTopFraction,
  }) {
    final frame = analyzeFrame(
      scaled,
      width: width,
      height: height,
      pitchDeg: pitchDeg,
      cropTopFraction: cropTopFraction,
    );
    _recent.add(frame.frameHit);
    if (_recent.length > kConfirmWindow) _recent.removeAt(0);
    final confirmed = _recent.where((hit) => hit).length >= kConfirmHits;
    return LowObstacleResult(
      laneHitFraction: frame.laneHitFraction,
      frameHit: frame.frameHit,
      confirmed: confirmed,
      zone: frame.zone,
      nearestM: frame.nearestM,
    );
  }

  /// One frame, no temporal state.
  static LowObstacleResult analyzeFrame(
    Float32List scaled, {
    required int width,
    required int height,
    required double pitchDeg,
    required double cropTopFraction,
  }) {
    if (scaled.length != width * height || width < 8 || height < 8) {
      return LowObstacleResult.none;
    }
    if (!pitchDeg.isFinite || !cropTopFraction.isFinite) {
      return LowObstacleResult.none;
    }
    final theta = (90 - pitchDeg) * math.pi / 180;
    final sinT = math.sin(theta);
    final cosT = math.cos(theta);
    const focal = kDefaultFocalPerLongSide;

    // Floor distance per row (forward) and metres per column unit (lateral).
    final forward = Float64List(height);
    final depthZ = Float64List(height);
    for (var y = 0; y < height; y++) {
      final v = cropTopFraction + (y + 0.5) / height * (1 - cropTopFraction);
      final ty = (v - 0.5) / focal;
      final invZ = (ty * cosT + sinT) / kCameraHeightM;
      if (invZ > 1e-3) {
        final z = 1 / invZ;
        depthZ[y] = z;
        forward[y] = z * (cosT - ty * sinT);
      } else {
        depthZ[y] = double.infinity;
        forward[y] = double.infinity;
      }
    }
    final tx = Float64List(width);
    for (var x = 0; x < width; x++) {
      tx[x] = ((x + 0.5) / width - 0.5) * kPortraitAspect / focal;
    }

    // Columns where |lateral| < limit form one run per row, since |tx| falls
    // then rises across the image. Find each run once instead of per pixel.
    final fitX0 = Int32List(height), fitX1 = Int32List(height);
    final laneX0 = Int32List(height), laneX1 = Int32List(height);
    for (var y = 0; y < height; y++) {
      final z = depthZ[y];
      var a = 0, b = width - 1;
      while (a < width && !((tx[a] * z).abs() < kFitHalfWidthM)) {
        a++;
      }
      while (b >= a && !((tx[b] * z).abs() < kFitHalfWidthM)) {
        b--;
      }
      fitX0[y] = a;
      fitX1[y] = b;
      a = 0;
      b = width - 1;
      while (a < width && (tx[a] * z).abs() > kLaneHalfWidthM) {
        a++;
      }
      while (b >= a && (tx[b] * z).abs() > kLaneHalfWidthM) {
        b--;
      }
      laneX0[y] = a;
      laneX1[y] = b;
    }

    // Floor-fit sample, every step-th mask pixel in row-major order.
    var maskCount = 0;
    for (var y = 0; y < height; y++) {
      final f = forward[y];
      if (!(f > kFitNearM && f < kFitFarM)) continue;
      final rowStart = y * width;
      for (var x = fitX0[y]; x <= fitX1[y]; x++) {
        if (scaled[rowStart + x].isFinite) maskCount++;
      }
    }
    final step = math.max(1, maskCount ~/ _kMaxFitSamples);
    final capacity = maskCount ~/ step + 1;
    final ys = Float64List(capacity), xs = Float64List(capacity);
    final vs = Float64List(capacity);
    var sampled = 0;
    var k = 0;
    for (var y = 0; y < height; y++) {
      final f = forward[y];
      if (!(f > kFitNearM && f < kFitFarM)) continue;
      final rowStart = y * width;
      for (var x = fitX0[y]; x <= fitX1[y]; x++) {
        final d = scaled[rowStart + x];
        if (!d.isFinite) continue;
        if (k % step == 0) {
          ys[sampled] = y / height;
          xs[sampled] = x / width;
          vs[sampled] = d;
          sampled++;
        }
        k++;
      }
    }
    final coef = _fitFloor(ys, xs, vs, sampled);
    if (coef == null) return LowObstacleResult.none;

    var lanePixels = 0;
    var hits = 0;
    var nearest = double.infinity;
    var lateralSum = 0.0;
    for (var y = 0; y < height; y++) {
      final f = forward[y];
      if (!(f >= kLaneNearM && f <= kLaneFarM)) continue;
      final yn = y / height;
      final rowFloor = coef[0] * yn * yn + coef[1] * yn + coef[3];
      final rowStart = y * width;
      for (var x = laneX0[y]; x <= laneX1[y]; x++) {
        final d = scaled[rowStart + x];
        if (!d.isFinite) continue;
        lanePixels++;
        final floor = rowFloor + coef[2] * (x / width);
        if ((d - floor) / math.max(floor, 1e-3) > kResidual) {
          hits++;
          lateralSum += tx[x] * depthZ[y];
          if (f < nearest) nearest = f;
        }
      }
    }
    if (lanePixels < kMinLanePixels) return LowObstacleResult.none;
    final fraction = hits / lanePixels;
    final hit = fraction > kMinLaneHitFraction;
    final meanLateral = hits == 0 ? 0.0 : lateralSum / hits;
    return LowObstacleResult(
      laneHitFraction: fraction,
      frameHit: hit,
      confirmed: false,
      zone: meanLateral < -0.15
          ? HazardZone.centerLeft
          : meanLateral > 0.15
          ? HazardZone.centerRight
          : HazardZone.center,
      nearestM: hits == 0 ? null : nearest,
    );
  }

  /// Lower-envelope least squares of v = a*y^2 + b*y + c*x + e: refit after
  /// dropping points more than 1.5 sigma above (or 3.5 below) the surface.
  static List<double>? _fitFloor(
    Float64List ys,
    Float64List xs,
    Float64List vs,
    int n,
  ) {
    final keep = Uint8List(n)..fillRange(0, n, 1);
    var kept = n;
    List<double>? coef;
    final residual = Float64List(n);
    final scratch = Float64List(n);
    final ata = List.generate(4, (_) => Float64List(4));
    final atv = Float64List(4);
    for (var iter = 0; iter < _kFitIterations; iter++) {
      if (kept < _kMinFitSamples) return null;
      for (var r = 0; r < 4; r++) {
        atv[r] = 0;
        ata[r].fillRange(0, 4, 0);
      }
      for (var i = 0; i < n; i++) {
        if (keep[i] == 0) continue;
        final y = ys[i], x = xs[i], v = vs[i];
        final y2 = y * y;
        atv[0] += y2 * v;
        atv[1] += y * v;
        atv[2] += x * v;
        atv[3] += v;
        ata[0][0] += y2 * y2;
        ata[0][1] += y2 * y;
        ata[0][2] += y2 * x;
        ata[0][3] += y2;
        ata[1][1] += y * y;
        ata[1][2] += y * x;
        ata[1][3] += y;
        ata[2][2] += x * x;
        ata[2][3] += x;
        ata[3][3] += 1;
      }
      for (var r = 1; r < 4; r++) {
        for (var c = 0; c < r; c++) {
          ata[r][c] = ata[c][r];
        }
      }
      coef = _solve4(ata, atv);
      if (coef == null) return null;
      var m = 0;
      for (var i = 0; i < n; i++) {
        final y = ys[i];
        residual[i] =
            vs[i] - (coef[0] * y * y + coef[1] * y + coef[2] * xs[i] + coef[3]);
        if (keep[i] == 1) scratch[m++] = residual[i];
      }
      final median = _medianOf(scratch, m);
      for (var i = 0; i < m; i++) {
        scratch[i] = (scratch[i] - median).abs();
      }
      final sigma = 1.4826 * _medianOf(scratch, m);
      kept = 0;
      for (var i = 0; i < n; i++) {
        final ok = residual[i] < 1.5 * sigma && residual[i] > -3.5 * sigma;
        keep[i] = ok ? 1 : 0;
        if (ok) kept++;
      }
    }
    return coef;
  }

  /// Median of the first [n] values; reorders them.
  static double _medianOf(Float64List values, int n) {
    final sorted = Float64List.sublistView(values, 0, n)..sort();
    final m = n ~/ 2;
    return n.isOdd ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2;
  }

  /// Gaussian elimination with partial pivoting for a 4x4 system.
  static List<double>? _solve4(List<Float64List> a, Float64List b) {
    final m = [
      for (var r = 0; r < 4; r++) [...a[r], b[r]],
    ];
    for (var col = 0; col < 4; col++) {
      var pivot = col;
      for (var r = col + 1; r < 4; r++) {
        if (m[r][col].abs() > m[pivot][col].abs()) pivot = r;
      }
      if (m[pivot][col].abs() < 1e-12) return null;
      final tmp = m[col];
      m[col] = m[pivot];
      m[pivot] = tmp;
      for (var r = col + 1; r < 4; r++) {
        final factor = m[r][col] / m[col][col];
        for (var c = col; c < 5; c++) {
          m[r][c] -= factor * m[col][c];
        }
      }
    }
    final x = List<double>.filled(4, 0);
    for (var r = 3; r >= 0; r--) {
      var s = m[r][4];
      for (var c = r + 1; c < 4; c++) {
        s -= m[r][c] * x[c];
      }
      x[r] = s / m[r][r];
    }
    return x;
  }
}

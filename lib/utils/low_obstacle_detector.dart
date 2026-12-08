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

  /// Largest raised share of one 0.2 m slice of the lane between
  /// [LowObstacleDetector.kBandNearM] and [LowObstacleDetector.kBandFarM],
  /// against the row-corrected floor. Null when this frame gave no decision.
  final double? bandHitFraction;

  /// This frame alone looks like an obstacle to the slice check.
  final bool bandFrameHit;

  const LowObstacleResult({
    required this.laneHitFraction,
    required this.frameHit,
    required this.confirmed,
    this.zone = HazardZone.center,
    this.nearestM,
    this.bandHitFraction,
    this.bandFrameHit = false,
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
///
/// A second check, added on 2026-12-09, looks at 0.2 m slices of the lane
/// from [kBandNearM] to [kBandFarM]. An object entering the far part of the
/// lane covers too little of the whole lane to reach [kMinLaneHitFraction],
/// but it fills a slice. MiDaS bends the far floor, so this check first
/// subtracts each row's median residual over the fit width (smoothed over
/// [kRowSmoothRows] rows each side). A slice counts when more than
/// [kBandMinHitFraction] of it is raised; the slice check confirms on its own
/// 3 of 4 frames, and either check confirming is a warning. Chosen with
/// tool/app_replay/lowobs_bands.py on the dev walks, leaving each corridor
/// out in turn and keeping empty and beside walks 30% under the threshold:
/// on the held-out corridors the first warning moved from a median 1.03 m to
/// 1.15 m, 9 to 15 of 20 obstacle walks were warned at 1 m or more, one more
/// object was caught, and no empty or beside walk was warned. It does not
/// look past 1.8 m.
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

  /// Slice check: lane part searched, slice width and the slice grid, which
  /// starts at [kBandGridStartM] in steps of [kBandGridStepM].
  static const double kBandNearM = 1.2;
  static const double kBandFarM = 1.8;
  static const double kBandWindowM = 0.2;
  static const double kBandGridStartM = 0.5;
  static const double kBandGridStepM = 0.1;

  /// Share of one slice that must be raised by more than [kResidual] above
  /// the row-corrected floor.
  static const double kBandMinHitFraction = 0.35;
  static const int kBandMinPixels = 100;
  static const int kRowSmoothRows = 3;

  /// Rows whose median residual is used for the row correction.
  static const double _kRowNearM = 0.3;
  static const double _kRowFarM = 3.5;
  static const int _kRowMinSamples = 8;

  final List<bool> _recent = <bool>[];
  final List<bool> _recentBand = <bool>[];

  void reset() {
    _recent.clear();
    _recentBand.clear();
  }

  bool _push(List<bool> history, bool hit) {
    history.add(hit);
    if (history.length > kConfirmWindow) history.removeAt(0);
    return history.where((h) => h).length >= kConfirmHits;
  }

  /// A frame with no usable input (no scaled map, phone rolled too far):
  /// counts as a miss, so stale hits cannot confirm on their own.
  LowObstacleResult skipFrame() {
    final lane = _push(_recent, false);
    final band = _push(_recentBand, false);
    return LowObstacleResult(
      laneHitFraction: null,
      frameHit: false,
      confirmed: lane || band,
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
    final lane = _push(_recent, frame.frameHit);
    final band = _push(_recentBand, frame.bandFrameHit);
    return LowObstacleResult(
      laneHitFraction: frame.laneHitFraction,
      frameHit: frame.frameHit,
      confirmed: lane || band,
      zone: frame.zone,
      nearestM: frame.nearestM,
      bandHitFraction: frame.bandHitFraction,
      bandFrameHit: frame.bandFrameHit,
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
    final laneOk = lanePixels >= kMinLanePixels;
    final fraction = laneOk ? hits / lanePixels : null;
    final hit = laneOk && fraction! > kMinLaneHitFraction;
    final band = _sliceCheck(
      scaled,
      width: width,
      height: height,
      coef: coef,
      forward: forward,
      depthZ: depthZ,
      tx: tx,
      fitX0: fitX0,
      fitX1: fitX1,
      laneX0: laneX0,
      laneX1: laneX1,
    );
    // The side comes from whichever check sees the obstacle in this frame.
    final useBand = band.hit && !hit;
    final sideHits = useBand ? band.hits : (laneOk ? hits : 0);
    final sideSum = useBand ? band.lateralSum : lateralSum;
    final meanLateral = sideHits == 0 ? 0.0 : sideSum / sideHits;
    return LowObstacleResult(
      laneHitFraction: fraction,
      frameHit: hit,
      confirmed: false,
      zone: meanLateral < -0.15
          ? HazardZone.centerLeft
          : meanLateral > 0.15
          ? HazardZone.centerRight
          : HazardZone.center,
      nearestM: !laneOk || hits == 0 ? null : nearest,
      bandHitFraction: band.fraction,
      bandFrameHit: band.hit,
    );
  }

  /// The slice check of [analyzeFrame]: row-corrected residuals, counted in
  /// [kBandGridStepM] bands, then the most raised [kBandWindowM] slice
  /// between [kBandNearM] and [kBandFarM].
  static ({double fraction, bool hit, int hits, double lateralSum})
  _sliceCheck(
    Float32List scaled, {
    required int width,
    required int height,
    required List<double> coef,
    required Float64List forward,
    required Float64List depthZ,
    required Float64List tx,
    required Int32List fitX0,
    required Int32List fitX1,
    required Int32List laneX0,
    required Int32List laneX1,
  }) {
    final firstBand = ((kBandNearM - kBandGridStartM) / kBandGridStepM)
        .round();
    final endBand = ((kBandFarM - kBandGridStartM) / kBandGridStepM).round();
    final windowBands = (kBandWindowM / kBandGridStepM).round();
    int bandOf(double f) =>
        f.isFinite ? ((f - kBandGridStartM) / kBandGridStepM).floor() : -1;

    double floorAt(int y, int x) {
      final yn = y / height;
      final rowFloor = coef[0] * yn * yn + coef[1] * yn + coef[3];
      return rowFloor + coef[2] * (x / width);
    }

    // Rows in the searched bands, and the rows around them that the
    // smoothing reads.
    var rowLo = height, rowHi = -1;
    for (var y = 0; y < height; y++) {
      final b = bandOf(forward[y]);
      if (b >= firstBand && b < endBand) {
        if (y < rowLo) rowLo = y;
        if (y > rowHi) rowHi = y;
      }
    }
    if (rowHi < 0) return (fraction: 0.0, hit: false, hits: 0, lateralSum: 0.0);
    final medLo = math.max(0, rowLo - kRowSmoothRows);
    final medHi = math.min(height - 1, rowHi + kRowSmoothRows);
    final rowMedian = Float64List(height);
    final rowValid = List<bool>.filled(height, false);
    final buf = Float64List(width);
    for (var y = medLo; y <= medHi; y++) {
      final f = forward[y];
      if (!(f > _kRowNearM && f < _kRowFarM)) continue;
      var m = 0;
      final rowStart = y * width;
      for (var x = fitX0[y]; x <= fitX1[y]; x++) {
        final d = scaled[rowStart + x];
        if (!d.isFinite) continue;
        final fl = floorAt(y, x);
        buf[m++] = (d - fl) / math.max(fl, 1e-3);
      }
      if (m < _kRowMinSamples) continue;
      final sorted = Float64List.sublistView(buf, 0, m)..sort();
      rowMedian[y] = sorted[m ~/ 2];
      rowValid[y] = true;
    }

    final bands = endBand - firstBand;
    final bandPx = Int32List(bands);
    final bandHits = Int32List(bands);
    final bandLateral = Float64List(bands);
    for (var y = rowLo; y <= rowHi; y++) {
      final b = bandOf(forward[y]) - firstBand;
      if (b < 0 || b >= bands) continue;
      var s = 0.0, c = 0;
      final j0 = math.max(0, y - kRowSmoothRows);
      final j1 = math.min(height - 1, y + kRowSmoothRows);
      for (var j = j0; j <= j1; j++) {
        if (rowValid[j]) {
          s += rowMedian[j];
          c++;
        }
      }
      final shift = c == 0 ? 0.0 : s / c;
      final rowStart = y * width;
      for (var x = laneX0[y]; x <= laneX1[y]; x++) {
        final d = scaled[rowStart + x];
        if (!d.isFinite) continue;
        final fl = floorAt(y, x);
        bandPx[b]++;
        if ((d - fl) / math.max(fl, 1e-3) - shift > kResidual) {
          bandHits[b]++;
          bandLateral[b] += tx[x] * depthZ[y];
        }
      }
    }

    var best = 0.0, bestHits = 0, bestLateral = 0.0;
    for (var s = 0; s + windowBands <= bands; s++) {
      var px = 0, h = 0, lat = 0.0;
      for (var b = s; b < s + windowBands; b++) {
        px += bandPx[b];
        h += bandHits[b];
        lat += bandLateral[b];
      }
      if (px < kBandMinPixels) continue;
      final frac = h / px;
      if (frac > best) {
        best = frac;
        bestHits = h;
        bestLateral = lat;
      }
    }
    return (
      fraction: best,
      hit: best > kBandMinHitFraction,
      hits: bestHits,
      lateralSum: bestLateral,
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

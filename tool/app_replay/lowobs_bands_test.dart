// Per-band features of the low-obstacle check on the exported dev walks.
//
// For every recorded MiDaS frame this fits the floor the way
// LowObstacleDetector does, then counts lane pixels and raised lane pixels in
// 0.1 m floor-distance bands from 0.5 to 3.0 m, for several floor models and
// residual thresholds. lowobs_bands.py then tries look-ahead rules on these
// counts in seconds instead of a 3-minute replay per rule.
//
//     flutter test --no-pub tool/app_replay/lowobs_bands_test.dart
//
// Reads output/app-replay/inputs (see README.md), writes
// output/app-replay/lowobs-bands/features.jsonl. Fails if the default model
// does not reproduce LowObstacleDetector.analyzeFrame on every frame.
// Software replay of iPhone recordings, not a phone result.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/models/constants.dart';
import 'package:bagdar/utils/depth_map_ops.dart';
import 'package:bagdar/utils/low_obstacle_detector.dart';

const _inputs = String.fromEnvironment(
  'BAGDAR_APP_REPLAY_INPUTS',
  defaultValue: 'output/app-replay/inputs',
);
const _outDir = 'output/app-replay/lowobs-bands';

const _bandStartM = 0.5;
const _bandStepM = 0.1;
const _bandCount = 25; // 0.5-3.0 m
const _residuals = <double>[0.06, 0.08, 0.10, 0.12, 0.15, 0.20, 0.30, 0.50];

/// A floor model: fit range and whether y gets a cubic term. [rowCorrect]
/// subtracts each row's median residual over the fit width, smoothed over
/// neighbouring rows, to follow MiDaS bending the far floor.
class _Model {
  final String name;
  final double fitNearM;
  final double fitFarM;
  final bool cubic;
  final bool rowCorrect;
  const _Model(
    this.name,
    this.fitNearM,
    this.fitFarM, {
    this.cubic = false,
    this.rowCorrect = false,
  });
}

const _models = <_Model>[
  _Model('app', 0.4, 2.0), // LowObstacleDetector as shipped
  _Model('q30', 0.4, 3.0),
  _Model('c30', 0.4, 3.0, cubic: true),
  _Model('app_row', 0.4, 2.0, rowCorrect: true),
  _Model('c30_row', 0.4, 3.0, cubic: true, rowCorrect: true),
];

void main() {
  test(
    'low-obstacle band features on the dev walks',
    () async {
      final dir = Directory(_inputs);
      if (!dir.existsSync()) {
        fail('Missing $_inputs. Export the walks first (tool/app_replay/README.md).');
      }
      final metas =
          dir
              .listSync()
              .whereType<File>()
              .where((f) => f.path.endsWith('.json'))
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      expect(metas, isNotEmpty);
      Directory(_outDir).createSync(recursive: true);
      final sink = File('$_outDir/features.jsonl').openWrite();
      sink.writeln(
        jsonEncode({
          'type': 'header',
          'band_start_m': _bandStartM,
          'band_step_m': _bandStepM,
          'band_count': _bandCount,
          'residuals': _residuals,
          'models': [
            for (final m in _models)
              {
                'name': m.name,
                'fit_near_m': m.fitNearM,
                'fit_far_m': m.fitFarM,
                'cubic': m.cubic,
                'row_correct': m.rowCorrect,
              },
          ],
          'detector': {
            'lane_near_m': LowObstacleDetector.kLaneNearM,
            'lane_far_m': LowObstacleDetector.kLaneFarM,
            'residual': LowObstacleDetector.kResidual,
            'min_fraction': LowObstacleDetector.kMinLaneHitFraction,
            'confirm': [
              LowObstacleDetector.kConfirmHits,
              LowObstacleDetector.kConfirmWindow,
            ],
          },
        }),
      );
      var frames = 0;
      var mismatches = 0;
      for (final metaFile in metas) {
        final meta = jsonDecode(metaFile.readAsStringSync()) as Map;
        final size = meta['map_size'] as int;
        final depthCount = meta['depth_frames'] as int;
        final stem = metaFile.path.substring(0, metaFile.path.length - 5);
        final bytes = File('$stem.f32').readAsBytesSync();
        expect(bytes.length, depthCount * size * size * 4, reason: stem);
        final cameraFrames = (meta['frames'] as List).cast<Map>();
        final byDepth = <int, Map>{};
        for (final f in cameraFrames) {
          final depth = f['depth'] as int?;
          if (depth != null) byDepth.putIfAbsent(depth, () => f);
        }
        sink.writeln(
          jsonEncode({
            'type': 'walk',
            'walk': meta['walk'],
            'kind': meta['kind'],
            'depth_frames': depthCount,
            'camera_frames': [
              for (final f in cameraFrames)
                [f['t_us'], f['target_m'], f['walking']],
            ],
          }),
        );
        for (var k = 0; k < depthCount; k++) {
          final f = byDepth[k];
          if (f == null) fail('${meta['walk']}: no camera frame for depth $k');
          final raw = Float32List.fromList(
            bytes.buffer.asFloat32List(
              bytes.offsetInBytes + k * size * size * 4,
              size * size,
            ),
          );
          DepthMapOps.sanitizeInPlace(raw);
          final scaled = DepthMapOps.scaleToPercentile(raw);
          final pitch = (f['pitch'] as num).toDouble();
          final crop = (f['crop'] as num).toDouble();
          final app = LowObstacleDetector.analyzeFrame(
            scaled,
            width: size,
            height: size,
            pitchDeg: pitch,
            cropTopFraction: crop,
          );
          final perModel = <String, Object?>{};
          for (final model in _models) {
            perModel[model.name] = _bands(scaled, size, pitch, crop, model);
          }
          // The shipped model must give the app's own lane fraction.
          final mine = _laneFraction(
            perModel['app'] as Map<String, Object?>?,
          );
          final theirs = app.laneHitFraction;
          if ((mine == null) != (theirs == null) ||
              (mine != null && (mine - theirs!).abs() > 1e-9)) {
            mismatches++;
          }
          // The app's slice check must equal the row-corrected model's
          // most raised slice.
          final slice = _sliceFraction(
            perModel['app_row'] as Map<String, Object?>?,
          );
          final appSlice = app.bandHitFraction;
          if ((slice == null) != (appSlice == null) ||
              (slice != null && (slice - appSlice!).abs() > 1e-9)) {
            mismatches++;
          }
          sink.writeln(
            jsonEncode({
              'type': 'depth',
              'walk': meta['walk'],
              'depth': k,
              't_us': f['t_us'],
              'pitch': pitch,
              'target_m': f['target_m'],
              'walking': f['walking'],
              'app_fraction': theirs,
              'models': perModel,
            }),
          );
          frames++;
        }
      }
      await sink.close();
      // ignore: avoid_print
      print('frames $frames, mismatches with the app detector $mismatches');
      expect(mismatches, 0);
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

/// The shipped lane (0.8-1.8 m) fraction at the shipped residual, rebuilt from
/// the band counts. Bands are 0.1 m wide and the lane edges fall on band
/// edges, so this is exact only if band membership matches the detector's
/// `f >= near && f <= far`; [_bands] records the exact lane counts too.
double? _laneFraction(Map<String, Object?>? bands) {
  if (bands == null) return null;
  final lane = bands['app_lane'] as List;
  final px = lane[0] as int;
  if (px < LowObstacleDetector.kMinLanePixels) return null;
  return (lane[1] as int) / px;
}

/// The slice check's fraction rebuilt from the row-corrected band counts.
double? _sliceFraction(Map<String, Object?>? bands) {
  if (bands == null) return null;
  final px = (bands['px'] as List).cast<int>();
  final hits = ((bands['hits'] as List)[_residuals.indexOf(
    LowObstacleDetector.kResidual,
  )] as List).cast<int>();
  final first =
      ((LowObstacleDetector.kBandNearM - _bandStartM) / _bandStepM).round();
  final end =
      ((LowObstacleDetector.kBandFarM - _bandStartM) / _bandStepM).round();
  final window = (LowObstacleDetector.kBandWindowM / _bandStepM).round();
  var best = 0.0;
  for (var s = first; s + window <= end; s++) {
    var p = 0, h = 0;
    for (var b = s; b < s + window; b++) {
      p += px[b];
      h += hits[b];
    }
    if (p < LowObstacleDetector.kBandMinPixels) continue;
    if (h / p > best) best = h / p;
  }
  return best;
}

Map<String, Object?>? _bands(
  Float32List scaled,
  int size,
  double pitchDeg,
  double crop,
  _Model model,
) {
  final width = size, height = size;
  final theta = (90 - pitchDeg) * math.pi / 180;
  final sinT = math.sin(theta), cosT = math.cos(theta);
  const focal = kDefaultFocalPerLongSide;
  final forward = Float64List(height);
  final depthZ = Float64List(height);
  for (var y = 0; y < height; y++) {
    final v = crop + (y + 0.5) / height * (1 - crop);
    final ty = (v - 0.5) / focal;
    final invZ = (ty * cosT + sinT) / LowObstacleDetector.kCameraHeightM;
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
    tx[x] =
        ((x + 0.5) / width - 0.5) *
        LowObstacleDetector.kPortraitAspect /
        focal;
  }
  final fitX0 = Int32List(height), fitX1 = Int32List(height);
  final laneX0 = Int32List(height), laneX1 = Int32List(height);
  for (var y = 0; y < height; y++) {
    final z = depthZ[y];
    var a = 0, b = width - 1;
    while (a < width &&
        !((tx[a] * z).abs() < LowObstacleDetector.kFitHalfWidthM)) {
      a++;
    }
    while (b >= a &&
        !((tx[b] * z).abs() < LowObstacleDetector.kFitHalfWidthM)) {
      b--;
    }
    fitX0[y] = a;
    fitX1[y] = b;
    a = 0;
    b = width - 1;
    while (a < width &&
        (tx[a] * z).abs() > LowObstacleDetector.kLaneHalfWidthM) {
      a++;
    }
    while (b >= a &&
        (tx[b] * z).abs() > LowObstacleDetector.kLaneHalfWidthM) {
      b--;
    }
    laneX0[y] = a;
    laneX1[y] = b;
  }

  // Same sampling as the detector.
  var maskCount = 0;
  for (var y = 0; y < height; y++) {
    final f = forward[y];
    if (!(f > model.fitNearM && f < model.fitFarM)) continue;
    for (var x = fitX0[y]; x <= fitX1[y]; x++) {
      if (scaled[y * width + x].isFinite) maskCount++;
    }
  }
  final step = math.max(1, maskCount ~/ 5000);
  final capacity = maskCount ~/ step + 1;
  final ys = Float64List(capacity), xs = Float64List(capacity);
  final vs = Float64List(capacity);
  var n = 0, k = 0;
  for (var y = 0; y < height; y++) {
    final f = forward[y];
    if (!(f > model.fitNearM && f < model.fitFarM)) continue;
    for (var x = fitX0[y]; x <= fitX1[y]; x++) {
      final d = scaled[y * width + x];
      if (!d.isFinite) continue;
      if (k % step == 0) {
        ys[n] = y / height;
        xs[n] = x / width;
        vs[n] = d;
        n++;
      }
      k++;
    }
  }
  final coef = _fit(ys, xs, vs, n, model.cubic);
  if (coef == null) return null;
  double floorAt(int y, int x) {
    final yn = y / height;
    // Same evaluation order as the detector for the quadratic model, so the
    // shipped model reproduces its floating-point results exactly.
    if (!model.cubic) {
      final rowFloor = coef[0] * yn * yn + coef[1] * yn + coef[3];
      return rowFloor + coef[2] * (x / width);
    }
    return coef[0] * yn * yn +
        coef[1] * yn +
        coef[2] * (x / width) +
        coef[3] +
        coef[4] * yn * yn * yn;
  }

  // Optional per-row correction: median relative residual over the fit width.
  final rowShift = Float64List(height);
  if (model.rowCorrect) {
    final raw = Float64List(height);
    final valid = List<bool>.filled(height, false);
    final buf = Float64List(width);
    for (var y = 0; y < height; y++) {
      final f = forward[y];
      if (!(f > 0.3 && f < 3.5)) continue;
      var m = 0;
      for (var x = fitX0[y]; x <= fitX1[y]; x++) {
        final d = scaled[y * width + x];
        if (!d.isFinite) continue;
        final fl = floorAt(y, x);
        buf[m++] = (d - fl) / math.max(fl, 1e-3);
      }
      if (m < 8) continue;
      final sorted = Float64List.sublistView(buf, 0, m)..sort();
      raw[y] = sorted[m ~/ 2];
      valid[y] = true;
    }
    for (var y = 0; y < height; y++) {
      var s = 0.0, c = 0;
      for (var j = math.max(0, y - 3); j <= math.min(height - 1, y + 3); j++) {
        if (valid[j]) {
          s += raw[j];
          c++;
        }
      }
      rowShift[y] = c == 0 ? 0 : s / c;
    }
  }

  final bandPx = List<int>.filled(_bandCount, 0);
  final bandHits = List.generate(
    _residuals.length,
    (_) => List<int>.filled(_bandCount, 0),
  );
  var appLanePx = 0, appLaneHits = 0;
  for (var y = 0; y < height; y++) {
    final f = forward[y];
    final inLane =
        f >= LowObstacleDetector.kLaneNearM &&
        f <= LowObstacleDetector.kLaneFarM;
    final band = ((f - _bandStartM) / _bandStepM).floor();
    final inBand = f.isFinite && band >= 0 && band < _bandCount;
    if (!inLane && !inBand) continue;
    for (var x = laneX0[y]; x <= laneX1[y]; x++) {
      final d = scaled[y * width + x];
      if (!d.isFinite) continue;
      final floor = floorAt(y, x);
      var rel = (d - floor) / math.max(floor, 1e-3);
      if (model.rowCorrect) rel -= rowShift[y];
      if (inLane) {
        appLanePx++;
        if (rel > LowObstacleDetector.kResidual) appLaneHits++;
      }
      if (inBand) {
        bandPx[band]++;
        for (var r = 0; r < _residuals.length; r++) {
          if (rel > _residuals[r]) bandHits[r][band]++;
        }
      }
    }
  }
  return {
    'px': bandPx,
    'hits': bandHits,
    'app_lane': [appLanePx, appLaneHits],
  };
}

List<double>? _fit(
  Float64List ys,
  Float64List xs,
  Float64List vs,
  int n,
  bool cubic,
) {
  final p = cubic ? 5 : 4;
  final keep = Uint8List(n)..fillRange(0, n, 1);
  var kept = n;
  List<double>? coef;
  final residual = Float64List(n);
  final scratch = Float64List(n);
  final basis = Float64List(p);
  for (var iter = 0; iter < 6; iter++) {
    if (kept < 60) return null;
    final ata = List.generate(p, (_) => Float64List(p));
    final atv = Float64List(p);
    for (var i = 0; i < n; i++) {
      if (keep[i] == 0) continue;
      final y = ys[i];
      basis[0] = y * y;
      basis[1] = y;
      basis[2] = xs[i];
      basis[3] = 1;
      if (cubic) basis[4] = y * y * y;
      for (var r = 0; r < p; r++) {
        atv[r] += basis[r] * vs[i];
        for (var c = r; c < p; c++) {
          ata[r][c] += basis[r] * basis[c];
        }
      }
    }
    for (var r = 1; r < p; r++) {
      for (var c = 0; c < r; c++) {
        ata[r][c] = ata[c][r];
      }
    }
    coef = _solve(ata, atv);
    if (coef == null) return null;
    var m = 0;
    for (var i = 0; i < n; i++) {
      final y = ys[i];
      var v = coef[0] * y * y + coef[1] * y + coef[2] * xs[i] + coef[3];
      if (cubic) v += coef[4] * y * y * y;
      residual[i] = vs[i] - v;
      if (keep[i] == 1) scratch[m++] = residual[i];
    }
    final median = _median(scratch, m);
    for (var i = 0; i < m; i++) {
      scratch[i] = (scratch[i] - median).abs();
    }
    final sigma = 1.4826 * _median(scratch, m);
    kept = 0;
    for (var i = 0; i < n; i++) {
      final ok = residual[i] < 1.5 * sigma && residual[i] > -3.5 * sigma;
      keep[i] = ok ? 1 : 0;
      if (ok) kept++;
    }
  }
  return coef;
}

double _median(Float64List values, int n) {
  final sorted = Float64List.sublistView(values, 0, n)..sort();
  final m = n ~/ 2;
  return n.isOdd ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2;
}

List<double>? _solve(List<Float64List> a, Float64List b) {
  final p = b.length;
  final m = [
    for (var r = 0; r < p; r++) [...a[r], b[r]],
  ];
  for (var col = 0; col < p; col++) {
    var pivot = col;
    for (var r = col + 1; r < p; r++) {
      if (m[r][col].abs() > m[pivot][col].abs()) pivot = r;
    }
    if (m[pivot][col].abs() < 1e-12) return null;
    final tmp = m[col];
    m[col] = m[pivot];
    m[pivot] = tmp;
    for (var r = col + 1; r < p; r++) {
      final factor = m[r][col] / m[col][col];
      for (var c = col; c <= p; c++) {
        m[r][c] -= factor * m[col][c];
      }
    }
  }
  final x = List<double>.filled(p, 0);
  for (var r = p - 1; r >= 0; r--) {
    var s = m[r][p];
    for (var c = r + 1; c < p; c++) {
      s -= m[r][c] * x[c];
    }
    x[r] = s / m[r][r];
  }
  return x;
}

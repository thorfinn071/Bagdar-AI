// What the depth checks can see at each phone pitch, from exact synthetic
// geometry: a flat floor, optionally with a box on it, rendered as inverse
// depth for the app's crop at that pitch (OrientationService) and camera
// model (LowObstacleDetector.kCameraHeightM, kDefaultFocalPerLongSide).
//
//     flutter test --no-pub tool/app_replay/pitch_sweep_test.dart
//
// Writes output/app-replay/pitch-sweep.json. The view distances are exact
// geometry. Detector results are an upper bound: real MiDaS output is not
// exact inverse depth, and the floor analyser in particular reacts to exact
// synthetic floors in ways real walks do not show, so its column is listed
// only for completeness. See docs/app-pitch-range-2026-12-08.md.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/models/constants.dart';
import 'package:bagdar/services/orientation_service.dart';
import 'package:bagdar/utils/depth_map_ops.dart';
import 'package:bagdar/utils/ground_plane_analyzer.dart';
import 'package:bagdar/utils/low_obstacle_detector.dart';

const _map = 256;
const _pitches = <double>[30, 35, 40, 45, 50, 55, 60, 65, 70, 75, 80, 85, 89];
const _boxHeights = <double>[0.12, 0.30];
const _boxDistances = <double>[0.8, 1.0, 1.2, 1.5, 1.8, 2.2];

/// The view ray of map row [row] (0 = top of the cropped picture).
(double down, double along, double ty) _ray(
  double pitch,
  double crop,
  double row,
) {
  final theta = (90 - pitch) * math.pi / 180;
  final ty =
      (crop + (row + 0.5) / _map * (1 - crop) - 0.5) / kDefaultFocalPerLongSide;
  return (
    ty * math.cos(theta) + math.sin(theta),
    math.cos(theta) - ty * math.sin(theta),
    ty,
  );
}

/// Floor distance ahead of the phone seen at [row], or null above the horizon.
double? _forwardAtRow(double pitch, double crop, double row) {
  final (down, along, _) = _ray(pitch, crop, row);
  if (down <= 1e-3) return null;
  return LowObstacleDetector.kCameraHeightM / down * along;
}

Float32List _scene(
  double pitch,
  double crop, {
  double? boxHeight,
  double boxForward = 1.0,
}) {
  const h = LowObstacleDetector.kCameraHeightM;
  const boxWidth = 0.6, boxDepth = 0.3;
  final out = Float32List(_map * _map);
  for (var y = 0; y < _map; y++) {
    final (down, along, _) = _ray(pitch, crop, y.toDouble());
    for (var x = 0; x < _map; x++) {
      final tx =
          ((x + 0.5) / _map - 0.5) *
          LowObstacleDetector.kPortraitAspect /
          kDefaultFocalPerLongSide;
      var inv = down > 1e-3 ? down / h : double.nan;
      if (boxHeight != null && along > 0) {
        final z = boxForward / along;
        final below = z * down;
        if (below >= h - boxHeight &&
            below <= h &&
            (tx * z).abs() <= boxWidth / 2) {
          inv = math.max(inv.isNaN ? 0 : inv, 1 / z);
        }
      }
      if (boxHeight != null && down > 1e-3) {
        final z = (h - boxHeight) / down;
        final forward = z * along;
        if (forward >= boxForward &&
            forward <= boxForward + boxDepth &&
            (tx * z).abs() <= boxWidth / 2) {
          inv = math.max(inv.isNaN ? 0 : inv, 1 / z);
        }
      }
      out[y * _map + x] = inv * 300; // MiDaS-like arbitrary scale
    }
  }
  return out;
}

Map<String, Object?> _lowObstacle(double pitch, double crop, Float32List raw) {
  final r = LowObstacleDetector.analyzeFrame(
    DepthMapOps.scaleToPercentile(raw),
    width: _map,
    height: _map,
    pitchDeg: pitch,
    cropTopFraction: crop,
  );
  return {
    'lane_fraction': r.laneHitFraction == null
        ? null
        : double.parse(r.laneHitFraction!.toStringAsFixed(3)),
    'hit': r.frameHit,
  };
}

List<String> _floorAnalyser(Float32List raw) {
  final analyzer = GroundPlaneAnalyzer();
  final scaled = DepthMapOps.scaleToPercentile(raw);
  var out = const <String>[];
  for (var i = 0; i < 6; i++) {
    out = [
      for (final h in analyzer.analyze(scaled, userStationary: true))
        '${h.type.name}:${h.zone.name}',
    ];
  }
  return out;
}

double? _round(double? v) =>
    v == null ? null : double.parse(v.toStringAsFixed(2));

void main() {
  test('sweep the phone pitch over synthetic floor scenes', () {
    final rows = <Map<String, Object?>>[];
    for (final pitch in _pitches) {
      final crop = OrientationService.cropTopFracForPitch(pitch);
      var laneRows = 0;
      for (var y = 0; y < _map; y++) {
        final f = _forwardAtRow(pitch, crop, y.toDouble());
        if (f != null &&
            f >= LowObstacleDetector.kLaneNearM &&
            f <= LowObstacleDetector.kLaneFarM) {
          laneRows++;
        }
      }
      rows.add({
        'pitch_deg': pitch,
        'crop_top': double.parse(crop.toStringAsFixed(3)),
        'view_near_m': _round(_forwardAtRow(pitch, crop, _map - 1)),
        'view_far_m': _round(_forwardAtRow(pitch, crop, 0)),
        'floor_analyser_zone_far_m': _round(
          _forwardAtRow(
            pitch,
            crop,
            GroundPlaneAnalyzer.kZoneStartRow.toDouble(),
          ),
        ),
        'low_obstacle_lane_rows': laneRows,
        'low_obstacle_empty_floor': _lowObstacle(
          pitch,
          crop,
          _scene(pitch, crop),
        ),
        'low_obstacle_box': {
          for (final height in _boxHeights)
            for (final distance in _boxDistances)
              '${(height * 100).round()}cm_at_${distance}m': _lowObstacle(
                pitch,
                crop,
                _scene(pitch, crop, boxHeight: height, boxForward: distance),
              ),
        },
        'synthetic_floor_analyser_not_representative': {
          'empty_floor': _floorAnalyser(_scene(pitch, crop)),
          '30cm_at_1.2m': _floorAnalyser(
            _scene(pitch, crop, boxHeight: 0.30, boxForward: 1.2),
          ),
        },
      });
    }
    final out = File('output/app-replay/pitch-sweep.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        '${const JsonEncoder.withIndent(' ').convert(rows)}\n',
      );
    // ignore: avoid_print
    print('wrote ${out.path}');
    expect(rows, hasLength(_pitches.length));
  });
}

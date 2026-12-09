// The cost side of the H-07 prototype, from exact synthetic geometry: how
// close a person who really walks at the user is when the tracker first flags
// them, with today's rule and with Tracker.egoMotion. The dev walks hold only
// static objects, so they cannot show this.
//
//     flutter test --no-pub tool/app_replay/approach_sensitivity_test.dart
//
// Writes output/app-replay/approach-sensitivity.json and prints a table. A
// pinhole camera at the app's model (LowObstacleDetector.kCameraHeightM,
// kDefaultFocalPerLongSide, upright 480 x 640) sees a 1.7 m person, 0.5 m
// wide, every 100 ms, from 8 m. Boxes are exact: no YOLO jitter or misses, so
// real distances are shorter. The speed bound follows the replay's IMU bound:
// 1.8 times the true speed (its median), and the 1.6 m/s cap it falls back to
// when the step rhythm is unclear.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/models/constants.dart';
import 'package:bagdar/services/ego_motion_estimator.dart';
import 'package:bagdar/tracker/ego_motion.dart';
import 'package:bagdar/tracker/raw_det.dart';
import 'package:bagdar/tracker/tracker.dart';
import 'package:bagdar/utils/low_obstacle_detector.dart';

const _w = 480;
const _h = 640;
const _pitch = 70.0;
const _personM = 1.7;
const _personWidthM = 0.5;
const _startM = 8.0;
const _userSpeeds = <double>[0, 0.5, 1.0];
const _personSpeeds = <double>[0, 0.5, 1.0, 1.5];

/// Upright row (0 top, 1 bottom) and optical depth of a point [forward]
/// metres ahead on the floor plane and [up] metres above the floor.
(double, double) _project(double forward, double up) {
  const theta = (90 - _pitch) * math.pi / 180;
  final down = LowObstacleDetector.kCameraHeightM - up;
  final z = forward * math.cos(theta) + down * math.sin(theta);
  final ty = (-forward * math.sin(theta) + down * math.cos(theta)) / z;
  return (0.5 + kDefaultFocalPerLongSide * ty, z);
}

RawDet? _person(double groundM) {
  final (bottom, z) = _project(groundM, 0);
  final (top, _) = _project(groundM, _personM);
  if (bottom >= 1 || top <= 0) return null;
  final halfWidth = _personWidthM / 2 / z * kDefaultFocalPerLongSide * _h;
  return RawDet(
    label: 'person',
    x1: _w / 2 - halfWidth,
    y1: top * _h,
    x2: _w / 2 + halfWidth,
    y2: bottom * _h,
    cx: _w / 2,
    cy: (top + bottom) / 2 * _h,
    conf: 0.9,
    dist: groundM < 2 ? 'close' : 'medium',
    distM: groundM,
  );
}

/// Ground distance (m) at the first `approaching` flag, or null if none
/// before the person leaves the frame.
double? _firstFlag(double user, double person, EgoMotion? ego) {
  final tracker = Tracker()
    ..userWalking = user > 0
    ..isCalibrated = false
    ..egoMotion = ego;
  final t0 = DateTime(2026, 12, 9);
  for (var i = 0; ; i++) {
    final ground = _startM - (user + person) * 0.1 * i;
    if (ground < 0.5 || i > 400) return null;
    final det = _person(ground);
    if (det == null) return null;
    final out = tracker.update(
      [det],
      _w,
      _h,
      t0.add(Duration(milliseconds: 100 * i)),
    );
    if (out.isNotEmpty && out.single.approaching) return ground;
  }
}

EgoMotion _ego(double speedHigh) => EgoMotion(
  speedHighMps: speedHigh,
  pitchDeg: _pitch,
  pitchUncertaintyDeg: EgoMotionEstimator.kPitchUncertaintyDeg,
);

void main() {
  test('approach flag distance, today vs the H-07 prototype', () {
    final rows = <Map<String, Object?>>[];
    for (final user in _userSpeeds) {
      final bound = user == 0
          ? EgoMotionEstimator.kStillSpeedHighMps
          : math.min(EgoMotionEstimator.kMaxSpeedHighMps, 1.8 * user);
      for (final person in _personSpeeds) {
        rows.add({
          'user_mps': user,
          'person_mps': person,
          'today_m': _firstFlag(user, person, null),
          // The true speed as the bound: what a perfect speed would allow.
          'exact_speed_m': _firstFlag(user, person, _ego(user)),
          'bound_mps': bound,
          'prototype_m': _firstFlag(user, person, _ego(bound)),
          'prototype_cap_m': user == 0
              ? null
              : _firstFlag(
                  user,
                  person,
                  _ego(EgoMotionEstimator.kMaxSpeedHighMps),
                ),
        });
      }
    }
    final out = File('output/app-replay/approach-sensitivity.json')
      ..parent.createSync(recursive: true);
    out.writeAsStringSync(
      const JsonEncoder.withIndent(
        ' ',
      ).convert({'pitch_deg': _pitch, 'start_m': _startM, 'rows': rows}),
    );
    String m(Object? v) => v == null ? '-' : (v as double).toStringAsFixed(1);
    final table = [
      'user  person  today  exact  bound  prototype  prototype@1.6',
      for (final r in rows)
        [
          r['user_mps'],
          r['person_mps'],
          m(r['today_m']),
          m(r['exact_speed_m']),
          r['bound_mps'],
          m(r['prototype_m']),
          m(r['prototype_cap_m']),
        ].join('  '),
    ];
    // ignore: avoid_print
    print(table.join('\n'));
    // A person standing still is never flagged by the prototype.
    for (final r in rows.where((r) => r['person_mps'] == 0)) {
      expect(r['prototype_m'], isNull, reason: '$r');
    }
  });
}

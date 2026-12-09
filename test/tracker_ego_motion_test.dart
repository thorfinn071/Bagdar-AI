// Audit finding H-07: box growth from the phone's own walking must not read
// as an approaching object. Tracker.egoMotion (off by default) raises the
// approach thresholds by the growth a static object could show.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/tracker/ego_motion.dart';
import 'package:bagdar/tracker/raw_det.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:bagdar/tracker/tracker.dart';
import 'package:bagdar/utils/low_obstacle_detector.dart';

// The app's upright portrait frame.
const int _w = 480;
const int _h = 640;
const double _pitch = 75;
const double _personM = 1.7;

final _t0 = DateTime(2026, 12, 9, 12);

/// The upright row (0..1) where the floor at optical depth [z] appears.
double _floorRow(double z, double pitchDeg) {
  final theta = (90 - pitchDeg) * math.pi / 180;
  final ty =
      (LowObstacleDetector.kCameraHeightM / z - math.sin(theta)) /
      math.cos(theta);
  return 0.5 + kDefaultFocalPerLongSide * ty;
}

/// A person standing on the floor at optical depth [z], centred.
RawDet _person(double z, {double? bottomRow}) {
  final y2 = (bottomRow ?? _floorRow(z, _pitch)) * _h;
  final height = _personM * kDefaultFocalPerLongSide * _h / z;
  final width = 0.4 * height;
  final x1 = _w / 2 - width / 2;
  return RawDet(
    label: 'person',
    x1: x1,
    y1: y2 - height,
    x2: x1 + width,
    y2: y2,
    cx: _w / 2,
    cy: y2 - height / 2,
    conf: 0.9,
    dist: 'medium',
    distM: z,
  );
}

/// Seven frames 100 ms apart while the optical depth shrinks at
/// [closingMps] (the phone's and the person's speeds together, along the
/// optical axis). Returns the last frame's single track.
Track _run(
  Tracker tracker, {
  required double z0,
  required double closingMps,
  double? bottomRow,
}) {
  late List<Track> out;
  for (var i = 0; i < 7; i++) {
    final z = z0 - closingMps * 0.1 * i;
    out = tracker.update(
      [_person(z, bottomRow: bottomRow)],
      _w,
      _h,
      _t0.add(Duration(milliseconds: 100 * i)),
    );
  }
  return out.single;
}

EgoMotion _ego(double speedHigh) => EgoMotion(
  speedHighMps: speedHigh,
  pitchDeg: _pitch,
  pitchUncertaintyDeg: 5,
);

double _cos(double pitchDeg) => math.cos((90 - pitchDeg) * math.pi / 180);

void main() {
  group('StaticGrowth', () {
    test('floor depth uses the LowObstacleDetector camera model', () {
      // Image centre, 20 degrees down: h / sin(20 degrees).
      expect(
        StaticGrowth.floorDepthM(0.5, 70),
        closeTo(1.35 / math.sin(20 * math.pi / 180), 1e-9),
      );
      expect(
        StaticGrowth.floorDepthM(_floorRow(2.0, 70), 70),
        closeTo(2, 1e-9),
      );
      // Upright phone: the image centre is the horizon.
      expect(StaticGrowth.floorDepthM(0.5, 90), isNull);
      expect(StaticGrowth.floorDepthM(0.3, 90), isNull);
    });

    test('the bound takes the nearest depth the pitch error allows', () {
      final ego = _ego(1.0);
      final v = _floorRow(2.5, _pitch);
      final rate = StaticGrowth.relativeRateHigh(bottomV: v, ego: ego)!;
      expect(rate, closeTo(1.0 / StaticGrowth.floorDepthM(v, 70)!, 1e-9));
      expect(rate, greaterThan(1.0 / 2.5));
    });

    test('no bound for a box cut off at the frame bottom', () {
      expect(
        StaticGrowth.relativeRateHigh(bottomV: 0.99, ego: _ego(1.0)),
        isNull,
      );
    });

    test('no bound when the flattest allowed pitch puts the row above the '
        'horizon', () {
      // 90 + 5 degrees tilts the camera up: row 0.55 then looks above it.
      const ego = EgoMotion(
        speedHighMps: 1,
        pitchDeg: 90,
        pitchUncertaintyDeg: 5,
      );
      expect(StaticGrowth.floorDepthM(0.55, 90), isNotNull);
      expect(StaticGrowth.relativeRateHigh(bottomV: 0.55, ego: ego), isNull);
    });
  });

  group('Tracker.egoMotion', () {
    test('audit reproduction: walking at 1.2 m/s towards a person who stands '
        'still flags them as approaching today', () {
      final tracker = Tracker()
        ..userWalking = true
        ..isCalibrated = false;
      final t = _run(tracker, z0: 2.5, closingMps: 1.2 * _cos(_pitch));
      expect(t.approaching, isTrue);
      expect(t.dynamicThreat, isTrue);
    });

    test('with the IMU speed bound the same static person is not flagged', () {
      final tracker = Tracker()
        ..userWalking = true
        ..isCalibrated = false
        ..egoMotion = _ego(1.4);
      final t = _run(tracker, z0: 2.5, closingMps: 1.2 * _cos(_pitch));
      expect(t.approaching, isFalse);
      expect(t.dynamicThreat, isFalse);
    });

    test('a person running at the walking user is still flagged', () {
      // User 0.6 m/s (bound 0.8), person 2.0 m/s towards them.
      final tracker = Tracker()
        ..userWalking = true
        ..isCalibrated = false
        ..egoMotion = _ego(0.8);
      final t = _run(tracker, z0: 4.0, closingMps: 2.6 * _cos(_pitch));
      expect(t.approaching, isTrue);
    });

    test('a still phone (no allowance) keeps today\'s standing rule', () {
      for (final (closing, flagged) in [(0.5, true), (0.3, false)]) {
        Track run(EgoMotion? ego) => _run(
          Tracker()
            ..userWalking = false
            ..isCalibrated = false
            ..egoMotion = ego,
          z0: 3.0,
          closingMps: closing * _cos(_pitch),
        );
        final today = run(null);
        final prototype = run(_ego(0));
        expect(today.approaching, flagged, reason: 'closing $closing m/s');
        expect(prototype.approaching, today.approaching);
        expect(prototype.dynamicThreat, today.dynamicThreat);
      }
    });

    test('a box cut off at the frame bottom keeps the fixed walking boost', () {
      Track run(EgoMotion? ego) => _run(
        Tracker()
          ..userWalking = true
          ..isCalibrated = false
          ..egoMotion = ego,
        z0: 2.5,
        closingMps: 1.2 * _cos(_pitch),
        bottomRow: 0.995,
      );
      final without = run(null);
      final with_ = run(_ego(1.4));
      expect(with_.approaching, without.approaching);
      expect(with_.dynamicThreat, without.dynamicThreat);
      expect(with_.approaching, isTrue);
    });
  });
}

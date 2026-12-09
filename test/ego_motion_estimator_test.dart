// EgoMotionEstimator: the IMU speed bound and pitch uncertainty behind the
// H-07 approach-flag prototype.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:bagdar/services/ego_motion_estimator.dart';

const double _g = 9.81;
final _t0 = DateTime(2026, 12, 9, 12);

/// Feeds [seconds] of accelerometer every 50 ms: a portrait phone at 70
/// degrees pitch whose acceleration along gravity is g + [bounce](t).
void _feed(
  EgoMotionEstimator e,
  double seconds,
  double Function(double t) bounce, {
  double gyroX = 0,
}) {
  const pitch = 70 * math.pi / 180;
  for (var i = 0; i * 0.05 <= seconds; i++) {
    final t = i * 0.05;
    final a = _g + bounce(t);
    final at = _t0.add(Duration(milliseconds: i * 50));
    e
      ..addAccelerometer(at, 0, a * math.sin(pitch), a * math.cos(pitch))
      ..addGyroscope(at, gyroX, 0, 0);
  }
}

DateTime _after(double seconds) =>
    _t0.add(Duration(microseconds: (seconds * 1e6).round()));

double _sin(double hz, double t) => math.sin(2 * math.pi * hz * t);

/// Feeds [seconds] of still accelerometer and a gyroscope of [gyro](t) every
/// 50 ms, for a portrait phone at 70 degrees pitch.
void _feedGyro(
  EgoMotionEstimator e,
  double seconds,
  (double, double, double) Function(double t) gyro,
) {
  const pitch = 70 * math.pi / 180;
  for (var i = 0; i * 0.05 <= seconds + 1e-9; i++) {
    final t = i * 0.05;
    final at = _t0.add(Duration(milliseconds: i * 50));
    final (x, y, z) = gyro(t);
    e
      ..addAccelerometer(at, 0, _g * math.sin(pitch), _g * math.cos(pitch))
      ..addGyroscope(at, x, y, z);
  }
}

/// A turn about the vertical at [radPerS], in the axes of [_feedGyro]'s phone.
(double, double, double) _aboutGravity(double radPerS) {
  const pitch = 70 * math.pi / 180;
  return (0, radPerS * math.sin(pitch), radPerS * math.cos(pitch));
}

void main() {
  test('no estimate without enough fresh history', () {
    final e = EgoMotionEstimator();
    expect(e.speedHighMps(_t0), isNull);
    _feed(e, 1.0, (_) => 0);
    expect(e.speedHighMps(_after(1.0)), isNull, reason: 'under 1.5 s');
    _feed(e, 4.0, (_) => 0);
    expect(e.speedHighMps(_after(4.0)), isNotNull);
    expect(e.speedHighMps(_after(4.6)), isNull, reason: 'stale');
    expect(e.estimate(_after(4.6), 70), isNull);
  });

  test('a still phone gets no allowance: today\'s standing rule', () {
    final e = EgoMotionEstimator();
    _feed(e, 4.0, (t) => 0.02 * _sin(7, t));
    expect(e.speedHighMps(_after(4.0)), 0);
  });

  test('a steady step rhythm gives step rate times the step length bound', () {
    final e = EgoMotionEstimator();
    _feed(e, 4.0, (t) => 1.0 * _sin(1.25, t));
    expect(
      e.speedHighMps(_after(4.0)),
      closeTo(EgoMotionEstimator.kStepLengthHighM * 1.25, 0.05),
    );
  });

  test('a stride rhythm on top of the steps still reads the step rate', () {
    // 2 steps/s; left and right differ, so the 1 s stride correlates best.
    final e = EgoMotionEstimator();
    _feed(e, 4.0, (t) => _sin(2, t) + 0.5 * _sin(1, t));
    expect(
      e.speedHighMps(_after(4.0)),
      closeTo(EgoMotionEstimator.kStepLengthHighM * 2, 0.1),
    );
  });

  test('motion without a step rhythm gets the brisk-walk bound', () {
    final random = math.Random(7);
    final e = EgoMotionEstimator();
    _feed(e, 4.0, (_) => (random.nextDouble() - 0.5) * 3);
    expect(e.speedHighMps(_after(4.0)), EgoMotionEstimator.kMaxSpeedHighMps);
  });

  test('step-period search finds a clean period', () {
    final x = [for (var i = 0; i < 60; i++) _sin(1.25, i * 0.05)];
    expect(EgoMotionEstimator.stepPeriodS(x, 0.05), closeTo(0.8, 0.051));
    expect(EgoMotionEstimator.stepPeriodS(x, 0), isNull);
  });

  test('the pitch uncertainty grows with the tilt rate', () {
    final e = EgoMotionEstimator();
    _feed(e, 2.0, (_) => 0, gyroX: -0.5);
    const expected =
        EgoMotionEstimator.kPitchUncertaintyDeg +
        0.5 * EgoMotionEstimator.kPitchLagS * 180 / math.pi;
    expect(e.pitchUncertaintyDeg(_after(2.0)), closeTo(expected, 1e-9));
    final motion = e.estimate(_after(2.0), 68)!;
    expect(motion.pitchDeg, 68);
    expect(motion.pitchUncertaintyDeg, closeTo(expected, 1e-9));

    final still = EgoMotionEstimator();
    _feed(still, 2.0, (_) => 0);
    expect(
      still.pitchUncertaintyDeg(_after(2.0)),
      EgoMotionEstimator.kPitchUncertaintyDeg,
    );
  });

  test('without a fresh gyroscope the pitch uncertainty is the cap', () {
    final e = EgoMotionEstimator();
    expect(
      e.pitchUncertaintyDeg(_t0),
      EgoMotionEstimator.kMaxPitchUncertaintyDeg,
    );
  });

  test('the heading change integrates the gyroscope about gravity', () {
    final e = EgoMotionEstimator();
    _feedGyro(e, 2.0, (_) => _aboutGravity(0.5));
    // 0.5 rad/s over the last second.
    expect(e.headingChangeDeg(_after(2.0)), closeTo(0.5 * 180 / math.pi, 1e-6));

    final tilt = EgoMotionEstimator();
    _feedGyro(tilt, 2.0, (_) => (0.5, 0, 0));
    expect(tilt.headingChangeDeg(_after(2.0)), closeTo(0, 1e-9));

    // Side-to-side sway at 1 Hz returns to the same heading each second.
    final sway = EgoMotionEstimator();
    _feedGyro(sway, 2.0, (t) => _aboutGravity(0.5 * _sin(1, t)));
    expect(sway.headingChangeDeg(_after(2.0)), closeTo(0, 0.05));
  });

  test('no heading change without a fresh gyroscope', () {
    final e = EgoMotionEstimator();
    expect(e.headingChangeDeg(_t0), isNull);
    _feedGyro(e, 2.0, (_) => _aboutGravity(0.5));
    expect(e.headingChangeDeg(_after(2.6)), isNull, reason: 'stale');
    e.reset();
    expect(e.headingChangeDeg(_after(2.0)), isNull);
  });
}

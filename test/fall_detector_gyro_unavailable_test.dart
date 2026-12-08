import 'dart:async';

import 'package:bagdar/services/fall_detector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sensors_plus/sensors_plus.dart';

class _Trace {
  var now = DateTime.utc(2026, 1, 1);
  late final detector = FallDetector(clock: () => now)
    ..onFallDetected = falls.add
    ..onStageChange = (stage, {accel, gyro, stillFrames}) => stages.add(stage);
  final falls = <FallClass>[];
  final stages = <String>[];

  void sample(double acceleration, {double? gyro, int ms = 50}) {
    now = now.add(Duration(milliseconds: ms));
    if (gyro != null) {
      detector.onGyroForTesting(GyroscopeEvent(0, 0, gyro, now));
    }
    detector.onAccelForTesting(AccelerometerEvent(0, 0, acceleration, now));
  }

  void quiet(int samples, {bool hasGyro = false}) {
    for (var i = 0; i < samples; i++) {
      sample(9.81, gyro: hasGyro ? 0 : null);
    }
  }

  void walk() {
    for (var i = 0; i < 24; i++) {
      sample(13, gyro: 0.1);
    }
    expect(detector.motionState, MotionState.walking);
  }
}

void main() {
  test('degraded tumble requires three seconds of fresh quiet samples', () {
    final trace = _Trace();
    trace.sample(2);
    trace.sample(42);
    trace.quiet(60);
    expect(trace.falls, isEmpty);
    trace.quiet(1);
    expect(trace.falls, [FallClass.tumble]);
  });

  test('full tumble still requires rotation with a working gyroscope', () {
    final trace = _Trace();
    trace.sample(2, gyro: 0.1);
    trace.sample(42, gyro: 0.1);
    trace.quiet(41, hasGyro: true);
    expect(trace.falls, isEmpty);
    expect(trace.stages, contains('aborted_no_rotation'));
  });

  test('the impact itself cannot satisfy the movement gate from rest', () {
    for (final withGyro in [false, true]) {
      final trace = _Trace();
      trace.sample(9.81, gyro: withGyro ? 0 : null);
      trace.sample(42, gyro: withGyro ? 0 : null);
      if (withGyro) trace.sample(9.81, gyro: 3);
      trace.quiet(61, hasGyro: withGyro);
      expect(trace.falls, isEmpty);
      expect(trace.stages, contains('aborted_stationary_no_freefall'));
    }
  });

  test('collapse needs walking before the first high sample', () {
    for (final walked in [false, true]) {
      final trace = _Trace();
      if (walked) trace.walk();
      for (var i = 0; i < 5; i++) {
        trace.sample(30, gyro: 0);
      }
      trace.quiet(101, hasGyro: true);
      expect(trace.falls, walked ? [FallClass.collapse] : isEmpty);
      if (!walked) {
        expect(trace.stages, contains('class_b_aborted_not_walking'));
      }
    }
  });

  test('an expired high gyro reading does not block the degraded path', () {
    final trace = _Trace();
    var unavailable = 0;
    trace.detector.onGyroUnavailable = () => unavailable++;
    trace.sample(2, gyro: 0.1);
    trace.sample(42, gyro: 3);
    trace.quiet(61);
    expect(unavailable, 1);
    expect(trace.detector.isGyroAvailable, isFalse);
    expect(trace.falls, [FallClass.tumble]);
    trace.sample(9.81, gyro: 0);
    expect(trace.detector.isGyroAvailable, isTrue);
  });

  test('bursts, duplicates and old or gapped samples are insufficient', () {
    final trace = _Trace();
    trace.sample(2);
    trace.sample(42);
    trace.quiet(80, hasGyro: false);
    expect(trace.falls, [FallClass.tumble]);

    final burst = _Trace();
    burst.sample(2);
    burst.sample(42);
    burst.sample(9.81);
    for (var i = 0; i < 100; i++) {
      burst.sample(9.81, ms: 1);
      burst.detector.onAccelForTesting(
        AccelerometerEvent(0, 0, 9.81, burst.now),
      );
      burst.detector.onAccelForTesting(
        AccelerometerEvent(
          0,
          0,
          9.81,
          burst.now.subtract(const Duration(seconds: 3)),
        ),
      );
    }
    expect(burst.falls, isEmpty);
    burst.sample(9.81, ms: 500);
    burst.quiet(62);
    expect(burst.falls, isEmpty);
  });

  test('a new free fall can rearm promptly after an explicit cancellation', () {
    final trace = _Trace()..walk();
    trace.detector.notifyCancelled();
    trace.sample(42, gyro: 0);
    trace.sample(9.81, gyro: 3);
    trace.quiet(41, hasGyro: true);
    expect(trace.falls, isEmpty);
    trace.sample(2, gyro: 0);
    trace.sample(42, gyro: 3);
    trace.quiet(41, hasGyro: true);
    expect(trace.falls, [FallClass.tumble]);
  });

  test('accelerometer silence and recovery update availability', () async {
    var now = DateTime.utc(2026, 1, 1);
    final accelerometer = StreamController<AccelerometerEvent>(sync: true);
    final gyroscope = StreamController<GyroscopeEvent>(sync: true);
    final engine = FallDetector(clock: () => now);
    addTearDown(engine.dispose);
    final availability = <bool>[];
    final missing = Completer<void>();
    engine.onAccelerometerAvailabilityChanged = (available) {
      availability.add(available);
      if (!available && !missing.isCompleted) missing.complete();
    };
    await engine.init(
      accelerometer: accelerometer.stream,
      gyroscope: gyroscope.stream,
    );
    expect(engine.isReady, isFalse);
    accelerometer.add(AccelerometerEvent(0, 0, 9.81, now));
    expect(engine.isReady, isTrue);
    now = now.add(const Duration(milliseconds: 2250));
    await missing.future.timeout(const Duration(seconds: 3));
    expect(engine.isReady, isFalse);
    accelerometer.add(AccelerometerEvent(0, 0, 9.81, now));
    expect(availability, [true, false, true]);
    engine.dispose();
    await accelerometer.close();
    await gyroscope.close();
  });

  test('a second confirmed fall during lockout requests one follow-up', () {
    final trace = _Trace();
    var followUps = 0;
    trace.detector.onSecondFallDuringLockout = () => followUps++;
    trace.sample(2);
    trace.sample(42);
    trace.quiet(61);
    expect(trace.falls, [FallClass.tumble]);
    trace.detector.notifyFallSosSent();

    trace.sample(2);
    trace.sample(42);
    trace.quiet(61);
    expect(followUps, 1);
    expect(trace.falls, [FallClass.tumble]);
  });
}

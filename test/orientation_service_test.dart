import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:sensors_plus/sensors_plus.dart';

import 'package:bagdar/services/orientation_service.dart';

/// Gravity as the accelerometer reports it at [pitchDeg] (90 = upright).
AccelerometerEvent _gravityAt(double pitchDeg) {
  final rad = pitchDeg * math.pi / 180;
  return AccelerometerEvent(
    0,
    9.81 * math.sin(rad),
    9.81 * math.cos(rad),
    DateTime(2026, 12, 8),
  );
}

Future<DevicePitch> _stateAt(double pitchDeg) async {
  final sensor = StreamController<AccelerometerEvent>();
  final service = OrientationService();
  await service.init(accelerometer: sensor.stream);
  sensor.add(_gravityAt(pitchDeg));
  await Future<void>.delayed(Duration.zero);
  expect(service.pitch, closeTo(pitchDeg, 1e-6));
  final state = service.state;
  service.dispose();
  await sensor.close();
  return state;
}

void main() {
  group('the advised pitch band follows the tested range '
      '(docs/app-pitch-range-2026-12-08.md)', () {
    for (final (pitch, expected) in [
      (5.0, DevicePitch.tooLow),
      (20.0, DevicePitch.flat),
      (45.0, DevicePitch.flat), // the old advice; never recorded
      // Just inside each edge: the sensor round trip is not exact.
      (59.9, DevicePitch.flat),
      (60.1, DevicePitch.optimal),
      (70.0, DevicePitch.optimal),
      (74.9, DevicePitch.optimal),
      (75.1, DevicePitch.tooHigh),
      (89.0, DevicePitch.tooHigh),
    ]) {
      test('$pitch degrees is ${expected.name}', () async {
        expect(await _stateAt(pitch), expected);
      });
    }

    test('the depth crop is the recorded walks\' 0.55 across the band', () {
      for (
        var p = OrientationService.kAdvisedPitchMin;
        p <= OrientationService.kAdvisedPitchMax;
        p += 0.5
      ) {
        expect(OrientationService.cropTopFracForPitch(p), closeTo(0.55, 1e-9));
      }
    });
  });
}

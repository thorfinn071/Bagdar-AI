import 'package:flutter_test/flutter_test.dart';

import 'lidar_gate.dart';

void main() {
  late LidarGate gate;
  setUp(() => gate = LidarGate()..begin(1));

  LidarDecision read(
    int frame, {
    int? t,
    int? sourceTime,
    int delay = 0,
    int generation = 1,
    int? depthGeneration,
    int rotation = 90,
    String tracking = 'normal',
    bool missing = false,
    bool reprojected = false,
    LidarRow change = const {},
  }) {
    final time = t ?? frame * 100000;
    return gate.observe(
      rgb: (
        generation: generation,
        frameId: frame + 1,
        timestampUs: time,
        transformId: 'native-rgb/90',
      ),
      nowUs: time + delay,
      sample: missing
          ? null
          : {
              'frame': frame,
              't_us': sourceTime ?? time,
              'state': 'NO_OBSERVATION',
              'valid_high': 200,
              'floor_m': 1.2,
              'coverage': 0.7,
              'cells': 0,
              'low_xzr': [0.0, 1.0, 1.3],
              ...change,
            },
      rotation: rotation,
      depthGeneration: depthGeneration ?? generation,
      tracking: tracking,
      reprojected: reprojected,
    );
  }

  test(
    'two fresh matching world patches are required and gaps expire support',
    () {
      expect(read(0).key, isNull);
      expect(read(1, t: 250000).key, 'hazard_low_obstacle');
      expect(read(2, t: 500001).key, isNull);
      expect(
        read(
          3,
          t: 600000,
          change: {
            'low_xzr': [0.3, 1, 1.5],
          },
        ).key,
        isNull,
      );
      expect(
        read(
          4,
          t: 700000,
          change: {
            'low_xzr': [0.3, 1, 1.4],
          },
        ).supportFrame,
        3,
      );
    },
  );
  test('ordinary and low support cannot confirm one another', () {
    const ordinary = {
      'state': 'OBSTACLE',
      'cells': 9,
      'range_m': 1.2,
      'low_xzr': null,
    };
    read(0);
    expect(read(1, change: ordinary).key, isNull);
    expect(read(2, change: ordinary).key, 'generic_obstacle_ahead');
    expect(read(3).key, isNull);
    expect(read(4, change: {'low_xzr': null}).reason, 'noSupportedReturn');
    expect(read(5).key, isNull);
  });
  test('session restart and late frames cannot resurrect a pair', () {
    read(0);
    gate.begin(2);
    expect(read(0, generation: 2).key, isNull);
    expect(read(1, generation: 2, depthGeneration: 1).reason, 'wrongSession');
    expect(read(2, generation: 2).key, isNull);
    expect(read(3, generation: 2).key, isNotNull);
  });
  for (final fault in <String, LidarDecision Function()>{
    'missingDepth': () => read(2, missing: true),
    'wrongSession': () => read(2, generation: 2),
    'outOfOrderRgb': () => read(1),
    'mismatchedFrame': () => read(2, change: {'frame': 4}),
    'reusedDepth': () => read(2, sourceTime: 100000),
    'reprojectedDepth': () => read(2, reprojected: true),
    'mismatchedTransform': () => read(2, rotation: 270),
    'trackingLost': () => read(2, tracking: 'limited'),
    'clockMismatch': () => read(2, sourceTime: 200001),
    'pairSkew': () => read(2, sourceTime: 199999),
    'stale': () => read(2, delay: 250001),
    'floor_unresolved': () =>
        read(2, change: {'state': 'UNAVAILABLE', 'reason': 'floor_unresolved'}),
    'invalidGeometry': () => read(2, change: {'valid_high': 0}),
  }.entries) {
    test('${fault.key} clears confirmation and forces new support', () {
      read(0);
      expect(read(1).key, isNotNull);
      final rejected = fault.value();
      expect(rejected.reason, fault.key);
      expect(rejected.unavailable, isTrue);
      expect(rejected.key, isNull);
      expect(read(3).key, isNull);
      expect(read(4).key, isNotNull);
    });
  }
}

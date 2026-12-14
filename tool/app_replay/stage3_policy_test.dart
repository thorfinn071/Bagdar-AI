import 'package:flutter_test/flutter_test.dart';

import 'lidar_gate.dart';
import 'stage3_policy.dart';

Point? tick(
  ChairPair pair,
  int frame, {
  int? time,
  LidarRow chair = const {},
  LidarRow feature = const {},
  LidarRow depth = const {},
}) {
  final stamp = time ?? frame * 100000;
  return pair.observe(
    {
      'frame': frame,
      't_us': stamp,
      'heading': 'travel',
      'floor_cells': 8,
      'chair': {
        'label': 'chair',
        'cells': 8,
        'xz': [0, -1.7],
        'range': 1.7,
        'lateral': .23,
        'optical_side': .4,
        ...chair,
      },
      ...feature,
    },
    {
      'frame': frame,
      't_us': stamp,
      'unavailable': false,
      'reason': 'ordinaryPair',
      'metric': 'generic_obstacle_ahead',
      'support_frame': frame - 1,
      ...depth,
    },
  );
}

const point = (x: 0.0, z: -1.7, range: 1.7);
const stop = (key: 'hazard_low_obstacle', critical: true, pan: 0.0);
const ordinary = (key: 'generic_obstacle_ahead', critical: false, pan: 0.0);

RepeatGuard started([Response cue = stop]) => RepeatGuard()
  ..observe(0, point)
  ..speechStarted(0, cue);

void main() {
  test(
    'travel loss invalidates the continuous-lane reminder during a pause',
    () {
      for (final policy in ReminderPolicy.values) {
        final filter = ReminderFilter(policy);
        RepeatGuard? guard() =>
            filter.guard(stop, chairAdded: false, singleLowInLane: true);
        filter.lowTick(0, point, inLane: true);
        guard()?.speechStarted(0, stop);
        for (var time = 200000; time <= 2200000; time += 200000) {
          filter.lowTick(time, point, inLane: false);
        }
        filter.lowTick(2400000, point, inLane: true);
        expect(
          guard()?.redundant(2400000, stop) ?? false,
          policy == ReminderPolicy.original,
        );
      }
    },
  );

  test(
    'chair-only policy leaves all critical and non-chair cues to the arbiter',
    () {
      final filter = ReminderFilter(ReminderPolicy.chairOnly);
      expect(
        filter.guard(stop, chairAdded: false, singleLowInLane: true),
        isNull,
      );
      expect(
        filter.guard(ordinary, chairAdded: false, singleLowInLane: false),
        isNull,
      );
      expect(
        filter.guard(
          (key: ordinary.key, critical: true, pan: 0.0),
          chairAdded: true,
          singleLowInLane: false,
        ),
        isNull,
      );
      expect(
        filter.guard(ordinary, chairAdded: true, singleLowInLane: false),
        same(filter.chair),
      );
    },
  );

  test(
    'measured point needs two finite coordinates and in-band forward range',
    () {
      expect(measuredPoint([0, -1.7], 1.7), point);
      for (final range in [null, double.nan, -1, .74, 2.01, double.infinity]) {
        expect(measuredPoint([0, 1], range), isNull);
      }
      for (final xz in [
        null,
        [],
        [0],
        [0, double.nan],
        ['0', 1],
      ]) {
        expect(measuredPoint(xz, 1), isNull);
      }
    },
  );

  test(
    'stationary chair needs two matching observations and matching depth support',
    () {
      final pair = ChairPair(requireOptical: true);
      const scan = {'heading': 'stationary'};
      expect(
        tick(pair, 1, feature: scan, depth: {'reason': 'awaitingConfirmation'}),
        isNull,
      );
      expect(tick(pair, 2, feature: scan, time: 350000), point);
      expect(tick(pair, 3, time: 600001), isNull);
      expect(
        tick(
          pair,
          4,
          time: 700000,
          chair: {
            'xz': [.21, -1.7],
          },
        ),
        isNull,
      );
      expect(
        tick(
          pair,
          5,
          time: 800000,
          chair: {
            'xz': [.21, -1.7],
          },
        ),
        isNotNull,
      );
    },
  );

  test(
    'travel-only comparison admits the side chair that dual agreement rejects',
    () {
      for (final requireOptical in [true, false]) {
        final pair = ChairPair(requireOptical: requireOptical);
        const side = {'optical_side': .66};
        expect(tick(pair, 1, chair: side), isNull);
        expect(
          tick(pair, 2, chair: side),
          requireOptical ? isNull : equals(point),
        );
        expect(tick(pair, 3, chair: {'lateral': -.401}), isNull);
      }
    },
  );

  test('a missing or ambiguous localization breaks continuity', () {
    for (final override in <LidarRow>[
      {'chair': null},
      {'floor_cells': 7},
      {'heading': 'turn'},
      {'heading': 'unavailable'},
      {'heading': 'short'},
    ]) {
      final pair = ChairPair(requireOptical: true);
      tick(pair, 1);
      expect(tick(pair, 2, feature: override), isNull);
      expect(tick(pair, 3), isNull);
    }
    for (final override in <LidarRow>[
      {'cells': 7},
      {'label': 'person'},
      {'optical_side': double.nan},
      {'xz': null},
      {'lateral': null},
    ]) {
      final pair = ChairPair(requireOptical: true);
      tick(pair, 1);
      expect(tick(pair, 2, chair: override), isNull);
      expect(tick(pair, 3), isNull);
    }
  });

  test('unaligned, unavailable or unrelated depth cannot confirm the pair', () {
    for (final override in <LidarRow>[
      {'frame': 4},
      {'t_us': 200001},
      {'unavailable': true},
      {'support_frame': 0},
      {'reason': 'lowPair'},
      {'metric': null},
    ]) {
      final pair = ChairPair(requireOptical: true);
      tick(pair, 1);
      expect(tick(pair, 2, depth: override), isNull);
    }
  });

  test('duplicate and out-of-order observations cannot seed the next pair', () {
    for (final time in [90000, 100000]) {
      final pair = ChairPair(requireOptical: true);
      tick(pair, 1);
      expect(tick(pair, 2, time: time), isNull);
      expect(tick(pair, 3), isNull);
      expect(tick(pair, 4), point);
      expect(tick(pair, 4, time: 410000), isNull);
      expect(tick(pair, 5), isNull);
    }
  });

  test(
    'only speech acknowledged at the observed time can suppress a repeat',
    () {
      final guard = RepeatGuard()
        ..observe(0, point)
        ..speechStarted(1, stop);
      guard.observe(100000, point);
      expect(guard.redundant(100000, stop), isFalse);
      guard.speechStarted(100000, stop);
      expect(guard.redundant(100000, stop), isFalse);
      guard.observe(200000, point);
      expect(guard.redundant(200000, stop), isTrue);
      expect(guard.redundant(200001, stop), isFalse);
    },
  );

  test('changed cue, direction, escalation or entry into near zone passes', () {
    final guard = started(ordinary)..observe(200000, point);
    for (final cue in [
      (key: 'other', critical: false, pan: 0.0),
      (key: ordinary.key, critical: true, pan: 0.0),
      (key: ordinary.key, critical: false, pan: .7),
      stop,
    ]) {
      expect(guard.redundant(200000, cue), isFalse);
    }
    const near = (x: 0.0, z: -1.7, range: 1.0);
    guard.observe(400000, near);
    expect(guard.redundant(400000, ordinary), isFalse);
    guard.speechStarted(400000, ordinary);
    guard.observe(600000, near);
    expect(guard.redundant(600000, ordinary), isTrue);
  });

  test('lost, stale, reversed or drifting support releases the reminder', () {
    for (final t in [-1, 0, 250001]) {
      final guard = started()
        ..observe(t, point)
        ..observe(t + 100000, point);
      expect(guard.redundant(t + 100000, stop), isFalse);
    }
    for (final changed in [null, (x: .21, z: -1.7, range: 1.7)]) {
      final guard = started()
        ..observe(100000, (x: .11, z: -1.7, range: 1.7))
        ..observe(200000, changed)
        ..observe(300000, point);
      expect(guard.redundant(300000, stop), isFalse);
    }
  });

  test(
    'blocked repeats never extend the window after the actual speech start',
    () {
      for (final cue in [stop, ordinary]) {
        final guard = started(cue);
        final end = cue.critical ? 4000000 : 6000000;
        for (var t = 250000; t <= end; t += 250000) {
          guard.observe(t, point);
          expect(guard.redundant(t, cue), t < end);
        }
      }
    },
  );
}

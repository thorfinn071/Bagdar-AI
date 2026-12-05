// Regressions for safety audit 2026-11-12 findings H-15 (lost-track history
// handed to another object) and H-08 (confirmation of brief detections).
import 'package:flutter_test/flutter_test.dart';
import 'package:bagdar/tracker/raw_det.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:bagdar/tracker/tracker.dart';

const int _w = 640;
const int _h = 480;

RawDet _det(
  String label,
  double x1,
  double y1,
  double x2,
  double y2, {
  double conf = 0.9,
  String dist = 'far',
  double distM = 0.0,
}) => RawDet(
  label: label,
  x1: x1,
  y1: y1,
  x2: x2,
  y2: y2,
  cx: (x1 + x2) / 2,
  cy: (y1 + y2) / 2,
  conf: conf,
  dist: dist,
  distM: distM,
);

/// A 100 px wide box centred at (250, 200) with the given height, so only
/// the height grows and the area stays below the absolute danger ratio.
RawDet _tall(String label, double height) =>
    _det(label, 200, 200 - height / 2, 300, 200 + height / 2);

final _t0 = DateTime(2025, 1, 1, 12);
DateTime _at(int ms) => _t0.add(Duration(milliseconds: ms));

/// A car whose height grows 0.31 frame-heights per second: approaching.
List<Track> _approachingCar(Tracker tracker) {
  late List<Track> out;
  for (final (ms, height) in [
    (0, 100.0),
    (200, 120.0),
    (400, 150.0),
    (600, 180.0),
  ]) {
    out = tracker.update([_tall('car', height)], _w, _h, _at(ms));
  }
  return out;
}

/// Empty updates until every track has aged out, [stepMs] apart.
void _loseAll(Tracker tracker, {required int fromMs, required int stepMs}) {
  for (var i = 1; i <= 7; i++) {
    tracker.update(const [], _w, _h, _at(fromMs + i * stepMs));
  }
}

void main() {
  group('H-15 lost-track history', () {
    test('the setup really produces an approaching car that is then lost', () {
      final tracker = Tracker();
      final out = _approachingCar(tracker);
      expect(out.single.approaching, isTrue);
      _loseAll(tracker, fromMs: 600, stepMs: 10);
      expect(tracker.update(const [], _w, _h, _at(680)), isEmpty);
    });

    test(
      'audit reproduction: a stationary truck 10 s later is not approaching',
      () {
        final tracker = Tracker();
        _approachingCar(tracker);
        _loseAll(tracker, fromMs: 600, stepMs: 10);

        tracker.update([_tall('truck', 180)], _w, _h, _at(10000));
        tracker.predict();
        final out = tracker.update([_tall('truck', 180)], _w, _h, _at(10100));

        expect(out.single.label, 'truck');
        expect(out.single.approaching, isFalse);
      },
    );

    test(
      'another class at the same place inherits nothing, even within TTL',
      () {
        final tracker = Tracker();
        _approachingCar(tracker);
        _loseAll(tracker, fromMs: 600, stepMs: 10);

        tracker.update([_tall('truck', 180)], _w, _h, _at(700));
        tracker.predict();
        final out = tracker.update([_tall('truck', 180)], _w, _h, _at(800));

        expect(out.single.label, 'truck');
        expect(out.single.approaching, isFalse);
        expect(out.single.dynamicThreat, isFalse);
      },
    );

    test(
      'the same class standing still after an ID switch is not approaching',
      () {
        final tracker = Tracker();
        _approachingCar(tracker);
        _loseAll(tracker, fromMs: 600, stepMs: 10);

        // Over the whole inherited window the height still grew fast enough;
        // only the fresh detections show the car has stopped.
        tracker.update([_tall('car', 180)], _w, _h, _at(700));
        tracker.predict();
        final out = tracker.update([_tall('car', 180)], _w, _h, _at(800));

        expect(out.single.approaching, isFalse);
        expect(out.single.dynamicThreat, isFalse);
      },
    );

    test('the same car still growing after an ID switch keeps its ramp-up', () {
      final tracker = Tracker();
      _approachingCar(tracker);
      _loseAll(tracker, fromMs: 600, stepMs: 10);

      // Growth continues at the earlier pace across the gap.
      tracker.update([_tall('car', 210)], _w, _h, _at(700));
      final out = tracker.update([_tall('car', 240)], _w, _h, _at(800));

      expect(out.single.approaching, isTrue);
    });

    test('TTL counts from the last detection, not from the track removal', () {
      final tracker = Tracker();
      _approachingCar(tracker);
      // Slow updates: the track lingers 3.5 s after its last detection.
      _loseAll(tracker, fromMs: 600, stepMs: 500);

      // A growing car right after removal would have inherited the stale
      // history; with its own single sample it cannot be approaching yet.
      tracker.update([_tall('car', 300)], _w, _h, _at(4200));
      tracker.predict();
      final out = tracker.update([_tall('car', 320)], _w, _h, _at(4300));

      expect(out.single.approaching, isFalse);
    });
  });

  group('H-08 confirmation of brief detections', () {
    RawDet person() => _det(
      'person',
      235,
      90,
      405,
      390,
      conf: 0.98,
      dist: 'very close',
      distM: 0.9,
    );

    test('a single detection followed by empty frames is never released', () {
      final tracker = Tracker();
      expect(tracker.update([person()], _w, _h, _t0), isEmpty);
      for (var i = 1; i <= 10; i++) {
        tracker.predict();
        expect(tracker.update(const [], _w, _h, _at(i * 150)), isEmpty);
      }
    });

    for (final gap in [1, 2, 3]) {
      test(
        're-detection after $gap missed frame(s) confirms the same track',
        () {
          final tracker = Tracker();
          expect(tracker.update([person()], _w, _h, _t0), isEmpty);
          for (var i = 1; i <= gap; i++) {
            tracker.predict();
            expect(tracker.update(const [], _w, _h, _at(i * 150)), isEmpty);
          }
          final out = tracker.update([person()], _w, _h, _at((gap + 1) * 150));
          expect(out.single.id, 1);
          expect(out.single.seenCount, 2);
        },
      );
    }

    test('a slow second detection under load still confirms the track', () {
      final tracker = Tracker();
      tracker.update([person()], _w, _h, _t0);
      final out = tracker.update([person()], _w, _h, _at(900));
      expect(out.single.seenCount, 2);
    });

    test('acoustic corroboration is judged on the frame clock', () {
      // Replayed frames carry their own timestamps, far from wall time.
      final tracker = Tracker()
        ..userWalking = true
        ..lastVehicleApproachingAcousticAt = _at(-500);
      final out = tracker.update(
        [
          _det(
            'car',
            256,
            150,
            384,
            400,
            conf: 0.9,
            dist: 'very close',
            distM: 1.0,
          ),
        ],
        _w,
        _h,
        _t0,
      );
      expect(out.single.fastTrack, isTrue);
    });

    test('a stale acoustic event does not fast-track a walking user', () {
      final tracker = Tracker()
        ..userWalking = true
        ..lastVehicleApproachingAcousticAt = _at(-1500);
      final out = tracker.update(
        [
          _det(
            'car',
            256,
            150,
            384,
            400,
            conf: 0.9,
            dist: 'very close',
            distM: 1.0,
          ),
        ],
        _w,
        _h,
        _t0,
      );
      expect(out, isEmpty);
    });
  });
}

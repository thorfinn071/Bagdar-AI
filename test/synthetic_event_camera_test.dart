import 'dart:typed_data';

import 'package:bagdar/camera/yuv420_frame.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:bagdar/services/motion_prealert.dart';
import 'package:bagdar/simulation/simulation_bundle.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _uniformGrid(int value) {
  const n = kEventGridW * kEventGridH;
  final g = Uint8List(n);
  for (int i = 0; i < n; i++) {
    g[i] = value;
  }
  return g;
}

Uint8List _gridWithRect({
  required int baseValue,
  required int rectValue,
  required int x0,
  required int y0,
  required int w,
  required int h,
}) {
  final grid = _uniformGrid(baseValue);
  for (int y = y0; y < y0 + h && y < kEventGridH; y++) {
    for (int x = x0; x < x0 + w && x < kEventGridW; x++) {
      grid[y * kEventGridW + x] = rectValue;
    }
  }
  return grid;
}

FrameTransform _sensorTransform(int rotation, {bool mirrored = false}) {
  final swapsAxes = rotation == 90 || rotation == 270;
  return FrameTransform.forSensor(
    sensorRotationDeg: rotation,
    mirrored: mirrored,
    sourceSize: FrameSize(
      2 * (swapsAxes ? kEventGridH : kEventGridW),
      2 * (swapsAxes ? kEventGridW : kEventGridH),
    ),
  );
}

Yuv420Frame _sensorFrame(Uint8List grid, FrameTransform sensor, DateTime at) {
  final size = sensor.sourceSize;
  final pixels = Uint8List(size.area * 3 ~/ 2);
  for (var y = 0; y < size.height; y++) {
    for (var x = 0; x < size.width; x++) {
      final upright = sensor.mapSourcePointToUpright(
        Offset((x + 0.5) / size.width, (y + 0.5) / size.height),
      );
      final gx = (upright.dx * kEventGridW).toInt();
      final gy = (upright.dy * kEventGridH).toInt();
      pixels[y * size.width + x] = grid[gy * kEventGridW + gx];
    }
  }
  return Yuv420Frame(
    SimulationImage(
      sourceFrameId: 1,
      capturedAt: at,
      width: size.width,
      height: size.height,
      i420: pixels,
    ),
  );
}

void main() {
  group('MotionPreAlert camera frame orientation', () {
    final t0 = DateTime.utc(2025);
    final quiet = _uniformGrid(50);
    final centerIntrusion = _gridWithRect(
      baseValue: 50,
      rectValue: 200,
      x0: 30,
      y0: 20,
      w: 20,
      h: 20,
    );

    for (final rotation in [0, 90, 180, 270]) {
      final sensor = _sensorTransform(rotation);
      for (final mirrored in [false, true]) {
        final transform = _sensorTransform(rotation, mirrored: mirrored);
        test(
          '$rotation°, mirrored=$mirrored gives upright sides and velocity',
          () {
            for (final startColumn in [10, 62]) {
              final alert = MotionPreAlert();
              alert.feed(
                _sensorFrame(quiet, sensor, t0),
                t0,
                transform: transform,
              );
              MotionIntrusionEvent? event;
              for (var step = 0; step < 6 && event == null; step++) {
                final at = t0.add(Duration(milliseconds: 100 * (step + 1)));
                final grid = _gridWithRect(
                  baseValue: 50,
                  rectValue: 200,
                  x0: startColumn + step,
                  y0: 30,
                  w: 1,
                  h: 10,
                );
                event = alert.feed(
                  _sensorFrame(grid, sensor, at),
                  at,
                  transform: transform,
                );
              }
              final isLeft = (startColumn == 10) != mirrored;
              expect(event, isNotNull);
              expect(event!.classGuess, MotionEventClass.personLike);
              expect(
                event.side,
                isLeft ? MotionIntrusionSide.left : MotionIntrusionSide.right,
              );
              expect(event.vxPxS, closeTo(mirrored ? -10 : 10, 1e-6));
              expect(event.vyPxS, 0);
            }
          },
        );

        test(
          '$rotation°, mirrored=$mirrored preserves the center corridor',
          () {
            final alert = MotionPreAlert();
            alert.feed(
              _sensorFrame(quiet, sensor, t0),
              t0,
              transform: transform,
            );
            final at = t0.add(const Duration(milliseconds: 100));
            final event = alert.feed(
              _sensorFrame(centerIntrusion, sensor, at),
              at,
              transform: transform,
            );
            expect(event?.side, MotionIntrusionSide.center);
            expect(event?.isCritical, isFalse);
          },
        );
      }
    }

    test('after rotation, a stationary scene starts a new motion history', () {
      final alert = MotionPreAlert();
      final before = _sensorTransform(0);
      final after = _sensorTransform(90);
      MotionIntrusionEvent? feed(
        Uint8List grid,
        FrameTransform transform,
        int ms,
      ) {
        final at = t0.add(Duration(milliseconds: ms));
        return alert.feed(
          _sensorFrame(grid, transform, at),
          at,
          transform: transform,
        );
      }

      expect(feed(quiet, before, 0), isNull);
      alert.clearFrameHistory();
      expect(feed(centerIntrusion, after, 100), isNull);
      expect(feed(centerIntrusion, after, 200), isNull);
      expect(feed(quiet, after, 300)?.side, MotionIntrusionSide.center);

      alert.clearFrameHistory();
      expect(feed(quiet, before, 400), isNull);
      expect(feed(centerIntrusion, before, 500), isNull);
    });
  });

  group('MotionPreAlert synthetic event camera', () {
    test('first frame returns null (warm-up)', () {
      final pa = MotionPreAlert();
      final t0 = DateTime(2025, 1, 1, 12);
      final ev = pa.feedDownsampledGrid(_uniformGrid(50), t0);
      expect(ev, isNull);
    });

    test('static frames produce no event', () {
      final pa = MotionPreAlert();
      final t0 = DateTime(2025, 1, 1, 12);
      pa.feedDownsampledGrid(_uniformGrid(50), t0);
      for (int i = 1; i < 6; i++) {
        final ev = pa.feedDownsampledGrid(
          _uniformGrid(50),
          t0.add(Duration(milliseconds: 20 * i)),
        );
        expect(ev, isNull, reason: 'frame $i');
      }
    });

    test('global luma shift suppressed by panning guard', () {
      final pa = MotionPreAlert();
      final t0 = DateTime(2025, 1, 1, 12);
      pa.feedDownsampledGrid(_uniformGrid(50), t0);
      final ev = pa.feedDownsampledGrid(
        _uniformGrid(200),
        t0.add(const Duration(milliseconds: 20)),
      );
      expect(ev, isNull);
    });

    test('single-frame flash does not fire critical', () {
      final pa = MotionPreAlert();
      final t0 = DateTime(2025, 1, 1, 12);
      pa.feedDownsampledGrid(_uniformGrid(50), t0);
      final ev1 = pa.feedDownsampledGrid(
        _gridWithRect(
          baseValue: 50,
          rectValue: 200,
          x0: 30,
          y0: 22,
          w: 10,
          h: 4,
        ),
        t0.add(const Duration(milliseconds: 20)),
      );
      expect(ev1?.isCritical ?? false, isFalse);
      final ev2 = pa.feedDownsampledGrid(
        _uniformGrid(50),
        t0.add(const Duration(milliseconds: 40)),
      );
      expect(ev2?.isCritical ?? false, isFalse);
    });

    test('fast horizontal growing blob fires critical at persist >= 3', () {
      final pa = MotionPreAlert();
      final t0 = DateTime(2025, 1, 1, 12);
      pa.feedDownsampledGrid(_uniformGrid(50), t0);

      final widths = [8, 18, 30, 42];
      MotionIntrusionEvent? critical;
      for (int i = 0; i < widths.length; i++) {
        final w = widths[i];
        final grid = _gridWithRect(
          baseValue: 50,
          rectValue: 200,
          x0: 20,
          y0: 22,
          w: w,
          h: 4,
        );
        final ev = pa.feedDownsampledGrid(
          grid,
          t0.add(Duration(milliseconds: 20 * (i + 1))),
        );
        if (ev?.isCritical == true) {
          critical = ev;
          break;
        }
      }
      expect(critical, isNotNull);
      expect(critical!.classGuess, MotionEventClass.vehicleLike);
      expect(critical.isCritical, isTrue);
      expect(critical.vxPxS, greaterThanOrEqualTo(kEventCriticalVxPxS));
    });

    test('slow vertical thin blob is personLike, not critical', () {
      final pa = MotionPreAlert();
      final t0 = DateTime(2025, 1, 1, 12);
      pa.feedDownsampledGrid(_uniformGrid(50), t0);

      MotionIntrusionEvent? person;
      for (int i = 0; i < 6; i++) {
        final col = 30 + i;
        final grid = _gridWithRect(
          baseValue: 50,
          rectValue: 200,
          x0: col,
          y0: 30,
          w: 1,
          h: 10,
        );
        final ev = pa.feedDownsampledGrid(
          grid,
          t0.add(Duration(milliseconds: 100 * (i + 1))),
        );
        if (ev?.classGuess == MotionEventClass.personLike) {
          person = ev;
          break;
        }
      }
      expect(person, isNotNull);
      expect(person!.classGuess, MotionEventClass.personLike);
      expect(person.isCritical, isFalse);
    });

    test('extended event fields default safely on legacy constructor', () {
      final ev = MotionIntrusionEvent(
        side: MotionIntrusionSide.left,
        strength: 0.5,
        at: DateTime(2025, 1, 1),
      );
      expect(ev.classGuess, MotionEventClass.unknown);
      expect(ev.vxPxS, 0.0);
      expect(ev.vyPxS, 0.0);
      expect(ev.isCritical, isFalse);
    });
  });
}

// Regressions for safety audit 2026-11-12 finding H-12: OCR sent ML Kit an
// unsupported format, held the YOLO slot while awaited, and spoke late text.
import 'dart:async';
import 'dart:typed_data';

import 'package:bagdar/camera/ocr_read_session.dart';
import 'package:bagdar/camera/yuv420_frame.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:bagdar/services/ocr_service.dart';
import 'package:bagdar/simulation/simulation_bundle.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

/// A 4x2 sensor frame with distinct luma and chroma values, rotated 90°.
UprightYuv420Frame _frame() {
  const width = 4;
  const height = 2;
  final i420 = Uint8List.fromList([
    // Y, row by row.
    10, 11, 12, 13,
    20, 21, 22, 23,
    // U (2x1), then V (2x1).
    100, 101,
    200, 201,
  ]);
  final transform = FrameTransform.forSensor(
    sourceSize: const FrameSize(width, height),
    sensorRotationDeg: 90,
    mirrored: false,
  );
  return Yuv420Frame(
    SimulationImage(
      sourceFrameId: 1,
      capturedAt: DateTime.utc(2026, 12, 5),
      width: width,
      height: height,
      i420: i420,
    ),
  ).toUpright(transform);
}

void main() {
  group('ML Kit input', () {
    test('is upright NV21 with a supported format tag', () {
      final frame = _frame();
      final input = OcrService.buildInputImage(frame);
      final metadata = input.metadata!;

      expect(metadata.format, InputImageFormat.nv21);
      expect(metadata.rotation, InputImageRotation.rotation0deg);
      expect(metadata.size.width, 2);
      expect(metadata.size.height, 4);
      expect(metadata.bytesPerRow, 2);
      // Rotated luma, then V and U interleaved: no plane concatenation.
      expect(input.bytes, [20, 10, 21, 11, 22, 12, 23, 13, 200, 100, 201, 101]);
    });
  });

  group('OcrReadSession', () {
    late List<String> spoken;
    late int timeouts;
    late int currentGeneration;
    late List<Completer<String?>> calls;

    OcrReadSession session({
      Duration deadline = const Duration(seconds: 10),
      Duration attemptTimeout = const Duration(seconds: 4),
    }) => OcrReadSession(
      deadline: deadline,
      attemptTimeout: attemptTimeout,
      recognize: (_) {
        final call = Completer<String?>();
        calls.add(call);
        return call.future;
      },
      speakText: spoken.add,
      onTimeout: () => timeouts++,
      generationIsCurrent: (generation) => generation == currentGeneration,
    );

    setUp(() {
      spoken = [];
      timeouts = 0;
      currentGeneration = 1;
      calls = [];
    });

    test(
      'offering a frame does not wait, and one recognition runs at a time',
      () {
        final ocr = session()..start();
        expect(ocr.offer(_frame(), generation: 1), isTrue);
        expect(ocr.inFlight, isTrue);
        expect(ocr.offer(_frame(), generation: 1), isFalse);
        expect(calls, hasLength(1));
      },
    );

    test('a recognized text is spoken once and ends the request', () async {
      final ocr = session()..start();
      ocr.offer(_frame(), generation: 1);
      calls.single.complete('EXIT');
      await Future<void>.delayed(Duration.zero);

      expect(spoken, ['EXIT']);
      expect(ocr.active, isFalse);
      expect(ocr.offer(_frame(), generation: 1), isFalse);
    });

    test('text from an ended camera session is not spoken', () async {
      final ocr = session()..start();
      ocr.offer(_frame(), generation: 1);
      currentGeneration = 2;
      calls.single.complete('EXIT');
      await Future<void>.delayed(Duration.zero);

      expect(spoken, isEmpty);
      expect(ocr.active, isTrue, reason: 'a fresh frame may still be read');
    });

    test('text for a cancelled or replaced request is not spoken', () async {
      final ocr = session()..start();
      ocr.offer(_frame(), generation: 1);
      ocr.cancel();
      calls.single.complete('OLD');
      await Future<void>.delayed(Duration.zero);
      expect(spoken, isEmpty);

      ocr.start();
      ocr.offer(_frame(), generation: 1);
      ocr.start();
      calls.last.complete('STALE');
      await Future<void>.delayed(Duration.zero);
      expect(spoken, isEmpty);
    });

    test('a stuck backend frees the slot after the attempt timeout', () async {
      final ocr = session(attemptTimeout: const Duration(milliseconds: 60))
        ..start();
      ocr.offer(_frame(), generation: 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ocr.inFlight, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ocr.inFlight, isFalse);
      expect(ocr.offer(_frame(), generation: 1), isTrue);
    });

    test('the deadline ends the request even when no frames arrive', () async {
      final ocr = session(deadline: const Duration(milliseconds: 60))..start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(timeouts, 0);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(timeouts, 1);
      expect(ocr.active, isFalse);
    });

    test('reports each begin and end of reading, not replacements', () async {
      var changes = 0;
      final ocr = OcrReadSession(
        deadline: const Duration(milliseconds: 60),
        recognize: (_) {
          final call = Completer<String?>();
          calls.add(call);
          return call.future;
        },
        speakText: spoken.add,
        onTimeout: () => timeouts++,
        generationIsCurrent: (_) => true,
        onActiveChanged: () => changes++,
      );

      ocr.start();
      expect((ocr.active, changes), (true, 1));
      ocr.start();
      expect(changes, 1, reason: 'a replaced request keeps reading');
      ocr.offer(_frame(), generation: 1);
      calls.single.complete('EXIT');
      await Future<void>.delayed(Duration.zero);
      expect((ocr.active, changes), (false, 2));

      ocr.cancel();
      expect(changes, 2, reason: 'nothing was active');

      ocr.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((ocr.active, timeouts, changes), (false, 1, 4));

      ocr.start();
      ocr.dispose();
      expect((ocr.active, changes), (false, 6));
    });

    test('a failing backend is treated as no text', () async {
      final ocr = OcrReadSession(
        recognize: (_) async => throw StateError('mlkit'),
        speakText: spoken.add,
        onTimeout: () => timeouts++,
        generationIsCurrent: (_) => true,
      )..start();
      ocr.offer(_frame(), generation: 1);
      await Future<void>.delayed(Duration.zero);

      expect(spoken, isEmpty);
      expect(ocr.inFlight, isFalse);
      expect(ocr.active, isTrue);
    });
  });
}

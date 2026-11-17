import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bagdar/research/image_quality_observer_v2.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/simulation/quality_observer_v2_benchmark.dart' as benchmark;

void main() {
  const observer = ImageQualityObserverV2();
  const w = 96, h = 128;
  Uint8List image(double Function(int, int) pixel, {int padding = 0}) {
    final values = Uint8List((w + padding) * h)
      ..fillRange(0, (w + padding) * h, 255);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        values[y * (w + padding) + x] = pixel(x, y).round().clamp(0, 255);
      }
    }
    return values;
  }

  QualityV2Observation observe(Uint8List pixels, {int padding = 0}) =>
      observer.observe(pixels, width: w, height: h, rowStride: w + padding);

  test('invalid buffers and unsupported layouts remain unknown', () {
    for (final layout in [
      (0, h, w),
      (w, h, w - 1),
      (w, h, 9000),
      (2049, h, 2049),
    ]) {
      expect(
        observer
            .observe(
              Uint8List(0),
              width: layout.$1,
              height: layout.$2,
              rowStride: layout.$3,
            )
            .reason,
        'invalid_input',
      );
    }
    expect(observe(Uint8List(w * h - 1)).reason, 'invalid_input');
  });
  test('flat and clipped images cannot become structured', () {
    expect(
      observe(image((x, y) => 128)).evidence,
      QualityV2Evidence.insufficientStructure,
    );
    expect(observe(image((x, y) => 0)).reason, 'substantial_clipping');
    expect(observe(image((x, y) => 255)).reason, 'substantial_clipping');
  });
  test(
    'local sharp step is stable through all sampling phases and padding',
    () {
      for (var phase = 0; phase < 8; phase++) {
        double pixel(int x, int y) => x < 42 + phase ? 60 : 190;
        final plain = observe(image(pixel));
        final padded = image(pixel, padding: 13);
        final original = Uint8List.fromList(padded);
        expect(plain.evidence, QualityV2Evidence.structured);
        expect(observe(padded, padding: 13).toJson(), plain.toJson());
        expect(padded, original);
      }
    },
  );
  test('broad evidence and directional contradictions survive pooling', () {
    final broad = observe(image((x, y) => 60 + 120 / (1 + exp(-(x - 48) / 6))));
    expect(broad.evidence, QualityV2Evidence.blurSuspected);
    final conflict = observe(
      image((x, y) => 40 + (x < 48 ? 0 : 60) + 60 / (1 + exp(-(y - 64) / 6))),
    );
    expect(conflict.evidence, QualityV2Evidence.unknown);
    expect(conflict.reason, 'conflicting_profile_or_direction_evidence');
  });
  test('thin curved structure uses absolute local profile energy', () {
    final curve = observe(
      image((x, y) => (y - (40 + 25 * sin(x / 22))).abs() < 2 ? 45 : 128),
    );
    expect(
      curve.evidence,
      QualityV2Evidence.structured,
      reason: jsonEncode(curve.toJson()),
    );
  });
  test(
    'diffuse correlated texture retains uncertainty despite low mixed residual',
    () {
      final texture = observe(
        image((x, y) => 128 + 20 * sin(x / 3) + 20 * cos(y / 4)),
      );
      expect(texture.residualProxy, lessThan(2.5));
      expect(texture.evidence, QualityV2Evidence.unknown);
      expect(texture.reason, 'diffuse_multiscale_variation_texture_or_noise');
    },
  );
  test('arbitrary inputs have finite diagnostics and no authority', () {
    final random = Random(2822);
    for (var i = 0; i < 5; i++) {
      final result = observe(image((x, y) => random.nextInt(256).toDouble()));
      expect(() => jsonEncode(result.toJson()), returnsNormally);
      expect(result.toJson()['promotionAllowed'], false);
      expect(result.toJson()['canAuthorizeMovement'], false);
      expect(() => result.tileVariation.add(1), throwsUnsupportedError);
    }
  });
  test(
    'first attempt and even partial failed results are never overwritten',
    () async {
      for (final name in [
        'attempt.json',
        'results.json',
        'partial-results.jsonl',
      ]) {
        final root = await Directory.systemTemp.createTemp(
          'bagdar-v2-preserve-',
        );
        try {
          final file = File('${root.path}/$name');
          await file.writeAsString('preserved failed or complete receipt');
          await expectLater(benchmark.main([root.path]), throwsStateError);
          expect(
            await file.readAsString(),
            'preserved failed or complete receipt',
          );
        } finally {
          await root.delete(recursive: true);
        }
      }
    },
  );
}

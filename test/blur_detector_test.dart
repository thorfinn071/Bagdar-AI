import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bagdar/utils/blur_detector.dart';

void main() {
  group('BlurDetector.sharpnessScore', () {
    test('uniform gray frame scores ~0 and is treated as blurry', () {
      const w = 64;
      const h = 48;
      final buf = Uint8List(w * h)..fillRange(0, w * h, 128);
      final score = BlurDetector.sharpnessScore(
        buf,
        width: w,
        height: h,
        rowStride: w,
        stride: 4,
      );
      expect(score, closeTo(0.0, 1e-9));
      expect(BlurDetector.isBlurry(score), isTrue);
    });

    test('sharp random noise scores strictly higher than its 3x3 box-'
        'blurred version', () {
      const w = 128;
      const h = 96;
      final rng = math.Random(11);
      final sharp = Uint8List(w * h);
      for (int i = 0; i < sharp.length; i++) {
        sharp[i] = rng.nextInt(256);
      }
      final blurred = Uint8List(w * h);
      for (int y = 1; y < h - 1; y++) {
        for (int x = 1; x < w - 1; x++) {
          int s = 0;
          for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
              s += sharp[(y + dy) * w + (x + dx)];
            }
          }
          blurred[y * w + x] = (s ~/ 9);
        }
      }
      final sharpScore = BlurDetector.sharpnessScore(
        sharp,
        width: w,
        height: h,
        rowStride: w,
        stride: 2,
      );
      final blurredScore = BlurDetector.sharpnessScore(
        blurred,
        width: w,
        height: h,
        rowStride: w,
        stride: 2,
      );
      expect(sharpScore, greaterThan(blurredScore * 2));
      expect(BlurDetector.isBlurry(sharpScore), isFalse);
    });

    test('random high-contrast noise scores above the blur threshold', () {
      const w = 128;
      const h = 96;
      final rng = math.Random(42);
      final buf = Uint8List(w * h);
      for (int i = 0; i < buf.length; i++) {
        buf[i] = rng.nextInt(256);
      }
      final score = BlurDetector.sharpnessScore(
        buf,
        width: w,
        height: h,
        rowStride: w,
        stride: 4,
      );
      expect(score, greaterThan(BlurDetector.kBlurThreshold));
      expect(BlurDetector.isBlurry(score), isFalse);
    });

    test('tiny frame returns 0 without crashing', () {
      final buf = Uint8List(3 * 3)..fillRange(0, 9, 128);
      final score = BlurDetector.sharpnessScore(
        buf,
        width: 3,
        height: 3,
        rowStride: 3,
      );
      expect(score, 0.0);
    });

    test('buffer shorter than rowStride*height returns 0 defensively', () {
      final buf = Uint8List(10);
      final score = BlurDetector.sharpnessScore(
        buf,
        width: 64,
        height: 48,
        rowStride: 64,
      );
      expect(score, 0.0);
    });

    test('rowStride smaller than width is rejected', () {
      final buf = Uint8List(64 * 48)..fillRange(0, 64 * 48, 128);
      final score = BlurDetector.sharpnessScore(
        buf,
        width: 64,
        height: 48,
        rowStride: 32,
      );
      expect(score, 0.0);
    });

    test('stride < 1 is clamped internally and does not infinite-loop', () {
      const w = 16;
      const h = 12;
      final buf = Uint8List(w * h);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          buf[y * w + x] = ((x + y) & 1) == 0 ? 0 : 255;
        }
      }
      final score = BlurDetector.sharpnessScore(
        buf,
        width: w,
        height: h,
        rowStride: w,
        stride: 0,
      );
      expect(score, greaterThan(0));
    });
  });

  group('BlurDetector at higher resolutions', () {
    Uint8List noise(int w, int h, int seed) {
      final rng = math.Random(seed);
      return Uint8List.fromList(List.generate(w * h, (_) => rng.nextInt(256)));
    }

    Uint8List replicate(Uint8List src, int w, int h, int k) {
      final out = Uint8List(w * k * h * k);
      for (var y = 0; y < h * k; y++) {
        for (var x = 0; x < w * k; x++) {
          out[y * w * k + x] = src[(y ~/ k) * w + x ~/ k];
        }
      }
      return out;
    }

    Uint8List bilinear(Uint8List src, int w, int h, int k) {
      final ow = w * k;
      final oh = h * k;
      final out = Uint8List(ow * oh);
      for (var y = 0; y < oh; y++) {
        final fy = math.min(y / k, h - 1.0);
        final y0 = fy.floor();
        final y1 = math.min(y0 + 1, h - 1);
        final ty = fy - y0;
        for (var x = 0; x < ow; x++) {
          final fx = math.min(x / k, w - 1.0);
          final x0 = fx.floor();
          final x1 = math.min(x0 + 1, w - 1);
          final tx = fx - x0;
          final top = src[y0 * w + x0] * (1 - tx) + src[y0 * w + x1] * tx;
          final bottom = src[y1 * w + x0] * (1 - tx) + src[y1 * w + x1] * tx;
          out[y * ow + x] = (top * (1 - ty) + bottom * ty).round();
        }
      }
      return out;
    }

    test('scale maps each preset to the 320 px reference', () {
      expect(BlurDetector.scaleFor(320, 240), 1);
      expect(BlurDetector.scaleFor(176, 144), 1);
      expect(BlurDetector.scaleFor(640, 480), 2);
      expect(BlurDetector.scaleFor(720, 480), 2);
      expect(BlurDetector.scaleFor(480, 720), 2);
      expect(BlurDetector.scaleFor(1280, 720), 4);
    });

    test('a frame of k x k blocks scores exactly like its source', () {
      const w = 80;
      const h = 60;
      final src = noise(w, h, 7);
      final base = BlurDetector.sharpnessScore(
        src,
        width: w,
        height: h,
        rowStride: w,
        stride: 3,
      );
      for (final k in [2, 3, 4]) {
        final big = replicate(src, w, h, k);
        final scaled = BlurDetector.sharpnessScore(
          big,
          width: w * k,
          height: h * k,
          rowStride: w * k,
          stride: 3,
          scale: k,
        );
        expect(scaled, closeTo(base, 1e-6), reason: 'k=$k');
      }
    });

    test('a sharp scene stays sharp when captured with more pixels', () {
      const w = 160;
      const h = 120;
      const k = 4;
      final big = bilinear(noise(w, h, 3), w, h, k);
      double score(int scale) => BlurDetector.sharpnessScore(
        big,
        width: w * k,
        height: h * k,
        rowStride: w * k,
        scale: scale,
      );
      expect(BlurDetector.isBlurry(score(1)), isTrue);
      expect(BlurDetector.isBlurry(score(k)), isFalse);
    });

    test('block scale respects a row stride wider than the frame', () {
      const w = 64;
      const h = 48;
      const stride = 80;
      final src = noise(w, h, 5);
      final padded = Uint8List(stride * h);
      for (var y = 0; y < h; y++) {
        padded.setRange(y * stride, y * stride + w, src, y * w);
      }
      double score(Uint8List bytes, int rowStride) =>
          BlurDetector.sharpnessScore(
            bytes,
            width: w,
            height: h,
            rowStride: rowStride,
            stride: 2,
            scale: 2,
          );
      expect(score(padded, stride), score(src, w));
    });
  });
}

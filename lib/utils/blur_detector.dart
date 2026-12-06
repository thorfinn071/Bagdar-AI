import 'dart:math' as math;
import 'dart:typed_data';

class BlurDetector {
  BlurDetector._();

  /// Long side of the frames [kBlurThreshold] was tuned on (the 320x240
  /// `ResolutionPreset.low` stream).
  static const int kReferenceLongSide = 320;

  /// Block size that brings a [width] x [height] frame to the reference
  /// scale. The Laplacian of the same scene falls as its pixels get finer,
  /// so a larger frame is measured on block averages, not raw pixels.
  static int scaleFor(int width, int height) =>
      math.max(1, (math.max(width, height) / kReferenceLongSide).round());

  /// Variance of the Laplacian, sampled every [stride] blocks of
  /// [scale] x [scale] pixels. A [scale] of 1 reads single pixels.
  static double sharpnessScore(
    Uint8List yBytes, {
    required int width,
    required int height,
    required int rowStride,
    int stride = 8,
    int scale = 1,
  }) {
    if (width < 4 || height < 4) return 0.0;
    if (rowStride < width) return 0.0;
    if (yBytes.length < rowStride * height) return 0.0;
    if (stride < 1) stride = 1;
    if (scale > 1) {
      return _blockScore(yBytes, width, height, rowStride, stride, scale);
    }

    final xEnd = width - 1;
    final yEnd = height - 1;
    double sumL = 0.0;
    double sumL2 = 0.0;
    int n = 0;

    for (int y = 1; y < yEnd; y += stride) {
      final rowPrev = (y - 1) * rowStride;
      final row = y * rowStride;
      final rowNext = (y + 1) * rowStride;
      for (int x = 1; x < xEnd; x += stride) {
        final c = yBytes[row + x];
        final l = yBytes[row + x - 1];
        final r = yBytes[row + x + 1];
        final u = yBytes[rowPrev + x];
        final d = yBytes[rowNext + x];
        final lap = (c << 2) - l - r - u - d;
        sumL += lap;
        sumL2 += lap * lap;
        n++;
      }
    }
    if (n == 0) return 0.0;
    final mean = sumL / n;
    final v = (sumL2 / n) - mean * mean;
    return v < 0 ? 0.0 : v;
  }

  static double _blockScore(
    Uint8List yBytes,
    int width,
    int height,
    int rowStride,
    int stride,
    int k,
  ) {
    int block(int x0, int y0) {
      var sum = 0;
      for (var y = y0; y < y0 + k; y++) {
        final row = y * rowStride;
        for (var x = x0; x < x0 + k; x++) {
          sum += yBytes[row + x];
        }
      }
      return sum;
    }

    // Each tap is a block mean; neighbors sit one block away, so the
    // samples match the single-pixel Laplacian of a frame downscaled by k.
    final area = k * k;
    final step = stride * k;
    final xLast = width - 2 * k;
    final yLast = height - 2 * k;
    double sumL = 0.0;
    double sumL2 = 0.0;
    int n = 0;
    for (int y = k; y <= yLast; y += step) {
      for (int x = k; x <= xLast; x += step) {
        final lap =
            ((block(x, y) << 2) -
                block(x - k, y) -
                block(x + k, y) -
                block(x, y - k) -
                block(x, y + k)) /
            area;
        sumL += lap;
        sumL2 += lap * lap;
        n++;
      }
    }
    if (n == 0) return 0.0;
    final mean = sumL / n;
    final v = (sumL2 / n) - mean * mean;
    return v < 0 ? 0.0 : v;
  }

  static const double kBlurThreshold = 60.0;

  static bool isBlurry(double score) => score < kBlurThreshold;
}

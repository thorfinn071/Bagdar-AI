import 'dart:math' as math;
import 'dart:typed_data';

/// Diagnostic evidence only; never grants frame admission or movement authority.
enum QualityV2Evidence {
  noiseDominated,
  insufficientStructure,
  blurSuspected,
  structured,
  unknown,
}

class QualityV2Observation {
  final QualityV2Evidence evidence;
  final String reason;
  final double? residualProxy, clippedFraction;
  final bool profilesMeasured;
  final List<double> tileVariation;
  final List<int> supportedByDirection, sharpByDirection, broadByDirection;

  QualityV2Observation({
    required this.evidence,
    required this.reason,
    this.residualProxy,
    this.clippedFraction,
    this.profilesMeasured = false,
    List<double> tileVariation = const [],
    List<int> supportedByDirection = const [0, 0],
    List<int> sharpByDirection = const [0, 0],
    List<int> broadByDirection = const [0, 0],
  }) : tileVariation = List.unmodifiable(tileVariation),
       supportedByDirection = List.unmodifiable(supportedByDirection),
       sharpByDirection = List.unmodifiable(sharpByDirection),
       broadByDirection = List.unmodifiable(broadByDirection);

  Map<String, Object?> toJson() => {
    'evidence': evidence.name,
    'reason': reason,
    'residualProxy': residualProxy,
    'clippedFraction': clippedFraction,
    'profilesMeasured': profilesMeasured,
    'tileVariation': tileVariation,
    'supportedByDirection': supportedByDirection,
    'sharpByDirection': sharpByDirection,
    'broadByDirection': broadByDirection,
    'promotionAllowed': false,
    'canAuthorizeMovement': false,
  };
}

/// Original fixed engineering hypotheses, not a calibrated blur/noise estimator.
/// Self-contained so a single source snapshot binds the whole candidate.
/// No generator labels, learned parameters or production imports enter this API.
class ImageQualityObserverV2 {
  const ImageQualityObserverV2();

  static const version = 'tile-multiscale-directional-profile-v2';
  static const distances = [1, 2, 4, 8];
  static const diffuseLimits = [2.0, 3.0, 4.0, 6.0];

  QualityV2Observation observe(
    Uint8List luma, {
    required int width,
    required int height,
    required int rowStride,
  }) {
    if (width < 32 ||
        height < 32 ||
        width > 2048 ||
        height > 2048 ||
        rowStride < width ||
        rowStride > 8192 ||
        luma.length < rowStride * height) {
      return QualityV2Observation(
        evidence: QualityV2Evidence.unknown,
        reason: 'invalid_input',
      );
    }
    final mixedHistogram = Uint32List(511);
    var clipped = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final p = y * rowStride + x, v = luma[p];
        if (v <= 2 || v >= 253) clipped++;
        if (x + 1 < width && y + 1 < height) {
          mixedHistogram[(v -
                  luma[p + 1] -
                  luma[p + rowStride] +
                  luma[p + rowStride + 1])
              .abs()]++;
        }
      }
    }
    var cumulative = 0, median = 0;
    for (var i = 0; i < mixedHistogram.length; i++) {
      cumulative += mixedHistogram[i];
      if (2 * cumulative >= (width - 1) * (height - 1)) {
        median = i;
        break;
      }
    }
    final residual = median / 2.0, clipFraction = clipped / (width * height);
    // Once a preceding signal fixes the state, avoid expensive edge scans on
    // noisy pixels. Empty metrics and profilesMeasured=false mean unmeasured.
    if (clipFraction > .25 || residual >= 2.5) {
      return QualityV2Observation(
        evidence: clipFraction > .25
            ? QualityV2Evidence.unknown
            : QualityV2Evidence.noiseDominated,
        reason: clipFraction > .25
            ? 'substantial_clipping'
            : 'large_mixed_residual_texture_can_confound',
        residualProxy: residual,
        clippedFraction: clipFraction,
      );
    }
    // A low tile percentile asks whether variation is spatially diffuse. Texture
    // can produce the same signal as noise; this is never labelled noise sigma.
    final variations = <double>[];
    for (final distance in distances) {
      final tiles = <double>[];
      for (var top = 0; top + 16 <= height; top += 16) {
        for (var left = 0; left + 16 <= width; left += 16) {
          var total = 0, count = 0;
          for (var y = top; y < top + 16 - distance; y++) {
            for (var x = left; x < left + 16 - distance; x++) {
              final p = y * rowStride + x;
              total +=
                  (luma[p] - luma[p + distance]).abs() +
                  (luma[p] - luma[p + distance * rowStride]).abs();
              count += 2;
            }
          }
          tiles.add(total / count);
        }
      }
      tiles.sort();
      variations.add(tiles[(tiles.length * .20).floor()]);
    }
    if (List.generate(
      distances.length,
      (i) => variations[i] >= diffuseLimits[i],
    ).any((v) => v)) {
      return QualityV2Observation(
        evidence: QualityV2Evidence.unknown,
        reason: 'diffuse_multiscale_variation_texture_or_noise',
        residualProxy: residual,
        clippedFraction: clipFraction,
        tileVariation: variations,
      );
    }
    final smooth = Float32List(width * height);
    for (var y = 1; y < height - 1; y++) {
      for (var x = 1; x < width - 1; x++) {
        var sum = 0;
        for (var dy = -1; dy <= 1; dy++) {
          final p = (y + dy) * rowStride + x;
          sum += luma[p - 1] + luma[p] + luma[p + 1];
        }
        smooth[y * width + x] = sum / 9;
      }
    }
    final gradients = [
      Float32List(width * height),
      Float32List(width * height),
    ];
    for (var y = 2; y < height - 2; y++) {
      for (var x = 2; x < width - 2; x++) {
        final p = y * width + x;
        gradients[0][p] = smooth[p + 1] - smooth[p - 1];
        gradients[1][p] = smooth[p + width] - smooth[p - width];
      }
    }
    final supported = [0, 0], sharp = [0, 0], broad = [0, 0];
    for (var axis = 0; axis < 2; axis++) {
      final gradient = gradients[axis], step = axis == 0 ? 1 : width;
      for (var y = 10; y < height - 10; y++) {
        for (var x = 10; x < width - 10; x++) {
          final p = y * width + x, peak = gradient[p].abs();
          if (peak < 1 ||
              peak < gradient[p - step].abs() ||
              peak <= gradient[p + step].abs()) {
            continue;
          }
          var inner = 0.0, total = 0.0;
          for (var offset = -8; offset <= 8; offset++) {
            // The opposite lobe belongs to the other side of a thin line.
            // Pooling both lobes would mislabel narrow strokes as broad.
            final value = math.max(
              0.0,
              gradient[p + offset * step] * gradient[p].sign,
            );
            total += value;
            if (offset.abs() <= 2) inner += value;
          }
          if (total < 8) continue;
          supported[axis]++;
          final concentration = inner / total;
          if (concentration >= .70) sharp[axis]++;
          if (concentration <= .42) broad[axis]++;
        }
      }
    }
    final support = supported[0] + supported[1];
    var conflict = false;
    final sharpFraction = (sharp[0] + sharp[1]) / math.max(1, support);
    final broadFraction = (broad[0] + broad[1]) / math.max(1, support);
    // Detect conflicts both within and across directions; a global median can
    // hide broad edges behind numerous concentrated profiles.
    if (sharpFraction >= .20 && broadFraction >= .20) conflict = true;
    for (var axis = 0; axis < 2; axis++) {
      final other = 1 - axis;
      if (supported[axis] >= 12 &&
          supported[other] >= 12 &&
          sharp[axis] / supported[axis] >= .60 &&
          broad[other] / supported[other] >= .40) {
        conflict = true;
      }
    }
    QualityV2Evidence evidence;
    String reason;
    if (support < 24) {
      evidence = QualityV2Evidence.insufficientStructure;
      reason = 'too_few_local_profiles';
    } else if (conflict) {
      evidence = QualityV2Evidence.unknown;
      reason = 'conflicting_profile_or_direction_evidence';
    } else if (broadFraction >= .75) {
      evidence = QualityV2Evidence.blurSuspected;
      reason = 'broad_local_profiles';
    } else if (sharpFraction >= .75) {
      evidence = QualityV2Evidence.structured;
      reason = 'concentrated_local_profiles_not_global_blur_absence';
    } else {
      evidence = QualityV2Evidence.unknown;
      reason = 'ambiguous_profile_concentration';
    }
    return QualityV2Observation(
      evidence: evidence,
      reason: reason,
      residualProxy: residual,
      clippedFraction: clipFraction,
      profilesMeasured: true,
      tileVariation: variations,
      supportedByDirection: supported,
      sharpByDirection: sharp,
      broadByDirection: broad,
    );
  }
}

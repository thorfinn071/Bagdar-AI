import 'package:flutter/foundation.dart';
import 'package:vibration/vibration.dart';

import '../safety/alerts/alert_cues.dart';
import '../safety/alerts/haptic_policy.dart';

class HapticService {
  HapticService._();

  static bool? _hasVibrator;
  static bool? _hasAmplitude;
  static double _strengthMultiplier = 1.0;

  static const double _kCriticalFloorMultiplier = 1.0;

  /// Shortest vibration a phone motor renders so it can be felt through a
  /// pocket or a glove. A weaker setting never shortens a pulse below this.
  static const int kMinPerceptiblePulseMs = 40;

  /// A critical pattern owns the motor until it has finished. A later
  /// non-critical request (beacon tick, UI tap) would otherwise replace it
  /// and cut a STOP short.
  static DateTime _criticalUntil = DateTime.fromMillisecondsSinceEpoch(0);
  static AlertCue? _protectedCue;

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  @visibleForTesting
  static void resetForTest() {
    _hasVibrator = null;
    _hasAmplitude = null;
    _strengthMultiplier = 1.0;
    _criticalUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _protectedCue = null;
    clock = DateTime.now;
  }

  static Future<void> init() async {
    try {
      _hasVibrator = await Vibration.hasVibrator();
      _hasAmplitude = await Vibration.hasAmplitudeControl();
    } catch (_) {
      _hasVibrator = false;
      _hasAmplitude = false;
    }
  }

  /// Applies to both pulse durations (ms) and amplitudes (0–255).
  /// Range: 0.3–2.0. 1.0 = no change.
  static void setStrengthMultiplier(double m) {
    _strengthMultiplier = m.clamp(0.3, 2.0);
  }

  static double get strengthMultiplier => _strengthMultiplier;

  static Future<HapticDeviceCapabilities> safetyCapabilities() async {
    if (_hasVibrator == null) await init();
    return HapticDeviceCapabilities(
      hasVibrator: _hasVibrator ?? false,
      hasAmplitudeControl: _hasAmplitude ?? false,
    );
  }

  static Future<bool> emitSafetyCue(
    HapticCue cue, {
    bool Function()? isCurrent,
  }) async {
    if (_hasVibrator == null) await init();
    if (!(_hasVibrator ?? false)) return false;
    if (isCurrent?.call() == false) return false;
    return _vibrateWithReply(
      cue.pattern,
      intensities: cue.intensities,
      isCritical: cue.critical,
      yieldToCritical: true,
      protectedCue: _criticalCueFor(cue),
    );
  }

  static AlertCue? _criticalCueFor(HapticCue cue) => switch (cue.semantic) {
    HapticSemantic.immediateStop => AlertCue.stop,
    HapticSemantic.sos => AlertCue.sos,
    HapticSemantic.sensingDegraded when cue.critical => AlertCue.problem,
    _ => null,
  };

  static Duration safetyCueDelay(HapticCue cue) {
    final requestedCue = _criticalCueFor(cue);
    final wait = _criticalUntil.difference(clock());
    return requestedCue != null &&
            _protectedCue != requestedCue &&
            wait > Duration.zero
        ? wait
        : Duration.zero;
  }

  /// Plays one cue of Bagdar's vibration vocabulary. Use this for anything
  /// the user must learn to recognise; see [AlertCue].
  ///
  /// [urgent] is for a cue that is the only remaining way to reach the user,
  /// such as [AlertCue.problem] after speech has failed: it plays at full
  /// strength and is not cut short.
  static Future<bool> playCue(AlertCue cue, {bool urgent = false}) {
    final haptic = cue.haptic;
    final intensities = urgent && cue == AlertCue.problem
        ? kCueProblemUrgentIntensities
        : haptic.intensities;
    return _vibrateWithReply(
      haptic.pattern,
      intensities: intensities,
      isCritical: haptic.critical || urgent,
      yieldToCritical: true,
      protectedCue: cue,
    );
  }

  /// Vibration outside the cue vocabulary: the object finder's direction
  /// patterns and UI detents. A non-critical request is dropped while a
  /// critical pattern is still playing.
  static Future<void> vibrate(
    List<int> pattern, {
    List<int>? intensities,
    bool isCritical = false,
  }) async {
    await _vibrateWithReply(
      pattern,
      intensities: intensities,
      isCritical: isCritical,
      yieldToCritical: true,
    );
  }

  /// Applies the user's strength setting without changing the rhythm.
  ///
  /// [pattern] alternates off/on segments starting with a delay, as Android
  /// waveforms do. Gaps and the initial delay are never scaled, and a gap
  /// keeps intensity 0, so the pulses stay countable. With amplitude control
  /// the setting changes amplitude, and only a stronger setting lengthens
  /// pulses. Without it, pulse length is the only lever, floored at
  /// [kMinPerceptiblePulseMs].
  @visibleForTesting
  static (List<int>, List<int>?) scalePattern(
    List<int> pattern,
    List<int>? intensities, {
    required double multiplier,
    required bool amplitudeControl,
  }) {
    if (multiplier == 1.0) return (pattern, intensities);
    final useAmplitude =
        amplitudeControl &&
        intensities != null &&
        intensities.length == pattern.length;
    final durationFactor = useAmplitude && multiplier < 1.0 ? 1.0 : multiplier;
    final scaledPattern = <int>[
      for (var i = 0; i < pattern.length; i++)
        i.isOdd ? _scalePulse(pattern[i], durationFactor) : pattern[i],
    ];
    if (!useAmplitude) return (scaledPattern, intensities);
    final scaledIntensities = <int>[
      for (var i = 0; i < intensities.length; i++)
        i.isOdd && intensities[i] > 0
            ? (intensities[i] * multiplier).round().clamp(1, 255)
            : intensities[i],
    ];
    return (scaledPattern, scaledIntensities);
  }

  static int _scalePulse(int ms, double factor) {
    if (ms <= 0 || factor == 1.0) return ms;
    final floor = ms < kMinPerceptiblePulseMs ? ms : kMinPerceptiblePulseMs;
    return (ms * factor).round().clamp(floor, 5000);
  }

  /// Success means a software platform reply, not measured physical vibration.
  static Future<bool> _vibrateWithReply(
    List<int> pattern, {
    List<int>? intensities,
    bool isCritical = false,
    bool yieldToCritical = false,
    AlertCue? protectedCue,
  }) async {
    if (_hasVibrator == null) await init();
    if (!(_hasVibrator ?? false)) return false;

    final isCriticalPattern = isCritical;
    if (yieldToCritical &&
        !isCriticalPattern &&
        clock().isBefore(_criticalUntil)) {
      return false;
    }
    final effectiveMultiplier = isCriticalPattern
        ? (_strengthMultiplier < _kCriticalFloorMultiplier
              ? _kCriticalFloorMultiplier
              : _strengthMultiplier)
        : _strengthMultiplier;
    if (!isCriticalPattern && effectiveMultiplier <= 0.05) return false;
    try {
      final amplitude = _hasAmplitude ?? false;
      final (scaledPattern, scaledIntensities) = scalePattern(
        pattern,
        intensities,
        multiplier: effectiveMultiplier,
        amplitudeControl: amplitude,
      );
      if (amplitude && scaledIntensities != null) {
        await Vibration.vibrate(
          pattern: scaledPattern,
          intensities: scaledIntensities,
        );
      } else {
        await Vibration.vibrate(pattern: scaledPattern);
      }
      if (isCriticalPattern) {
        final total = scaledPattern.fold<int>(0, (sum, ms) => sum + ms);
        _criticalUntil = clock().add(Duration(milliseconds: total));
        _protectedCue = protectedCue;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> cancel({bool keepCritical = false}) async {
    if (keepCritical && clock().isBefore(_criticalUntil)) return;
    _criticalUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _protectedCue = null;
    try {
      await Vibration.cancel();
    } catch (_) {}
  }
}

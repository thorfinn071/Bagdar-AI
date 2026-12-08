import 'alert_cues.dart';
import 'feedback_command.dart';

/// Safety-feedback haptics. Each semantic plays one [AlertCue] rhythm.
enum HapticSemantic {
  immediateStop,
  sos,
  caution,
  sensingDegraded,
  confirmation,
}

class HapticDeviceCapabilities {
  final bool hasVibrator;
  final bool hasAmplitudeControl;

  const HapticDeviceCapabilities({
    required this.hasVibrator,
    required this.hasAmplitudeControl,
  });
}

class HapticCue {
  final HapticSemantic semantic;
  final List<int> pattern;
  final List<int>? intensities;
  final bool critical;

  HapticCue({
    required this.semantic,
    required List<int> pattern,
    required List<int>? intensities,
    required this.critical,
  }) : pattern = List.unmodifiable(pattern),
       intensities = intensities == null
           ? null
           : List.unmodifiable(intensities);

  int get activeDurationMs {
    var total = 0;
    for (var index = 1; index < pattern.length; index += 2) {
      total += pattern[index];
    }
    return total;
  }
}

class HapticPolicyDecision {
  final HapticCue? cue;
  final String reason;

  const HapticPolicyDecision({required this.cue, required this.reason});
}

class _DutySample {
  final DateTime at;
  final int activeDurationMs;

  const _DutySample(this.at, this.activeDurationMs);
}

/// Haptic policy for Core safety feedback, using the [AlertCue] rhythms.
///
/// It deliberately has no direction input: left/right is not encoded on a
/// single vibration motor before user validation.
class HapticPolicy {
  final Duration dutyWindow;
  final int maxActiveMsPerWindow;
  final Duration criticalCooldown;
  final Duration criticalEscalationCooldown;
  final Duration cautionCooldown;
  final Duration degradedCooldown;
  final Duration confirmationCooldown;

  final Map<HapticSemantic, DateTime> _lastEmittedAt =
      <HapticSemantic, DateTime>{};
  final List<_DutySample> _dutySamples = <_DutySample>[];

  HapticPolicy({
    this.dutyWindow = const Duration(seconds: 10),
    this.maxActiveMsPerWindow = 1800,
    this.criticalCooldown = const Duration(milliseconds: 1200),
    this.criticalEscalationCooldown = const Duration(milliseconds: 300),
    this.cautionCooldown = const Duration(seconds: 1),
    this.degradedCooldown = const Duration(seconds: 5),
    this.confirmationCooldown = const Duration(milliseconds: 600),
  }) : assert(maxActiveMsPerWindow > 0);

  HapticPolicyDecision decide(
    FeedbackHapticPattern pattern, {
    required DateTime now,
    required HapticDeviceCapabilities device,
    bool riskIncreased = false,
    bool urgentProblem = false,
  }) {
    if (pattern == FeedbackHapticPattern.none) {
      return const HapticPolicyDecision(cue: null, reason: 'no_haptic');
    }
    if (!device.hasVibrator) {
      return const HapticPolicyDecision(cue: null, reason: 'no_vibrator');
    }
    if (urgentProblem && pattern == FeedbackHapticPattern.sensingDegraded) {
      return HapticPolicyDecision(
        cue: HapticCue(
          semantic: HapticSemantic.sensingDegraded,
          pattern: kCueProblemPattern,
          intensities: device.hasAmplitudeControl
              ? kCueProblemUrgentIntensities
              : null,
          critical: true,
        ),
        reason: 'emit',
      );
    }

    final semantic = switch (pattern) {
      FeedbackHapticPattern.immediateStop => HapticSemantic.immediateStop,
      FeedbackHapticPattern.sos => HapticSemantic.sos,
      FeedbackHapticPattern.caution => HapticSemantic.caution,
      FeedbackHapticPattern.sensingDegraded => HapticSemantic.sensingDegraded,
      FeedbackHapticPattern.confirmation => HapticSemantic.confirmation,
      FeedbackHapticPattern.none => throw StateError('handled above'),
    };
    final last = _lastEmittedAt[semantic];
    final cooldown = switch (semantic) {
      HapticSemantic.immediateStop =>
        riskIncreased ? criticalEscalationCooldown : criticalCooldown,
      HapticSemantic.sos => criticalCooldown,
      HapticSemantic.caution => cautionCooldown,
      HapticSemantic.sensingDegraded => degradedCooldown,
      HapticSemantic.confirmation => confirmationCooldown,
    };
    if (last != null && now.difference(last) < cooldown) {
      return const HapticPolicyDecision(cue: null, reason: 'semantic_cooldown');
    }

    // SOS is separately rate limited and leaves the collision budget available.
    if (semantic == HapticSemantic.sos) {
      _lastEmittedAt[semantic] = now;
      return HapticPolicyDecision(
        cue: _cueFor(semantic, device.hasAmplitudeControl),
        reason: 'emit',
      );
    }

    _pruneDuty(now);
    var cue = _cueFor(semantic, device.hasAmplitudeControl);
    final used = _dutySamples.fold<int>(
      0,
      (sum, sample) => sum + sample.activeDurationMs,
    );
    if (used + cue.activeDurationMs > maxActiveMsPerWindow) {
      if (semantic != HapticSemantic.immediateStop) {
        return const HapticPolicyDecision(
          cue: null,
          reason: 'duty_cycle_budget_exhausted',
        );
      }
      // Keep three pulses so a budget-limited STOP still reads as STOP.
      cue = HapticCue(
        semantic: semantic,
        pattern: kCueStopShortPattern,
        intensities: device.hasAmplitudeControl
            ? kCueStopShortIntensities
            : null,
        critical: true,
      );
      if (used + cue.activeDurationMs > maxActiveMsPerWindow) {
        return const HapticPolicyDecision(
          cue: null,
          reason: 'duty_cycle_budget_exhausted',
        );
      }
    }

    _lastEmittedAt[semantic] = now;
    _dutySamples.add(_DutySample(now, cue.activeDurationMs));
    return HapticPolicyDecision(cue: cue, reason: 'emit');
  }

  HapticCue _cueFor(HapticSemantic semantic, bool amplitudeControl) {
    final haptic = switch (semantic) {
      HapticSemantic.immediateStop => AlertCue.stop.haptic,
      HapticSemantic.sos => AlertCue.sos.haptic,
      HapticSemantic.caution => AlertCue.caution.haptic,
      HapticSemantic.sensingDegraded => AlertCue.problem.haptic,
      HapticSemantic.confirmation => AlertCue.done.haptic,
    };
    return HapticCue(
      semantic: semantic,
      pattern: haptic.pattern,
      intensities: amplitudeControl ? haptic.intensities : null,
      critical: haptic.critical,
    );
  }

  void _pruneDuty(DateTime now) {
    _dutySamples.removeWhere(
      (sample) => now.difference(sample.at) >= dutyWindow,
    );
  }
}

import 'package:bagdar/safety/alerts/alert_cues.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/safety/alerts/haptic_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const amplitudeDevice = HapticDeviceCapabilities(
    hasVibrator: true,
    hasAmplitudeControl: true,
  );
  const basicDevice = HapticDeviceCapabilities(
    hasVibrator: true,
    hasAmplitudeControl: false,
  );

  test('Core haptics expose the safety cue semantics', () {
    expect(HapticSemantic.values.toSet(), <HapticSemantic>{
      HapticSemantic.immediateStop,
      HapticSemantic.sos,
      HapticSemantic.caution,
      HapticSemantic.sensingDegraded,
      HapticSemantic.confirmation,
    });
  });

  test('critical and caution cues keep their pulse counts', () {
    int pulses(FeedbackHapticPattern pattern) {
      final cue = HapticPolicy()
          .decide(
            pattern,
            now: DateTime.utc(2026, 9, 20),
            device: amplitudeDevice,
          )
          .cue!;
      return [
        for (var i = 1; i < cue.pattern.length; i += 2)
          if (cue.pattern[i] > 0) i,
      ].length;
    }

    expect(pulses(FeedbackHapticPattern.immediateStop), 3);
    expect(pulses(FeedbackHapticPattern.sos), 2);
    expect(pulses(FeedbackHapticPattern.caution), 2);
    expect(pulses(FeedbackHapticPattern.sensingDegraded), 1);
    expect(pulses(FeedbackHapticPattern.confirmation), 1);
  });

  test('SOS keeps its rhythm and leaves the collision budget available', () {
    final now = DateTime.utc(2026, 9, 20);
    final policy = HapticPolicy(maxActiveMsPerWindow: 600);
    final sos = policy.decide(
      FeedbackHapticPattern.sos,
      now: now,
      device: amplitudeDevice,
    );
    final stop = policy.decide(
      FeedbackHapticPattern.immediateStop,
      now: now,
      device: amplitudeDevice,
    );
    expect(sos.cue?.pattern, kCueSosPattern);
    expect(stop.cue?.pattern, kCueStopPattern);
  });

  test('a failed SOS can request the protected PROBLEM rhythm', () {
    final result = HapticPolicy(maxActiveMsPerWindow: 1).decide(
      FeedbackHapticPattern.sensingDegraded,
      now: DateTime.utc(2026, 9, 20),
      device: amplitudeDevice,
      urgentProblem: true,
    );
    expect(result.cue?.pattern, kCueProblemPattern);
    expect(result.cue?.intensities, kCueProblemUrgentIntensities);
    expect(result.cue?.critical, isTrue);
  });

  test('device without amplitude control gets a timing-only fallback', () {
    final result = HapticPolicy().decide(
      FeedbackHapticPattern.immediateStop,
      now: DateTime.utc(2026, 9, 20),
      device: basicDevice,
    );

    expect(result.cue, isNotNull);
    expect(result.cue?.intensities, isNull);
    expect(result.cue?.critical, isTrue);
  });

  test('cooldown suppresses repeats but permits faster risk escalation', () {
    final now = DateTime.utc(2026, 9, 20);
    final policy = HapticPolicy();
    final first = policy.decide(
      FeedbackHapticPattern.immediateStop,
      now: now,
      device: amplitudeDevice,
    );
    final duplicate = policy.decide(
      FeedbackHapticPattern.immediateStop,
      now: now.add(const Duration(milliseconds: 400)),
      device: amplitudeDevice,
    );
    final escalated = policy.decide(
      FeedbackHapticPattern.immediateStop,
      now: now.add(const Duration(milliseconds: 400)),
      device: amplitudeDevice,
      riskIncreased: true,
    );

    expect(first.reason, 'emit');
    expect(duplicate.reason, 'semantic_cooldown');
    expect(escalated.reason, 'emit');
  });

  test('duty-cycle budget suppresses non-critical cues', () {
    final now = DateTime.utc(2026, 9, 20);
    final policy = HapticPolicy(
      maxActiveMsPerWindow: 200,
      confirmationCooldown: Duration.zero,
    );
    expect(
      policy
          .decide(
            FeedbackHapticPattern.confirmation,
            now: now,
            device: amplitudeDevice,
          )
          .reason,
      'emit',
    );
    expect(
      policy
          .decide(
            FeedbackHapticPattern.sensingDegraded,
            now: now.add(const Duration(milliseconds: 1)),
            device: amplitudeDevice,
          )
          .reason,
      'duty_cycle_budget_exhausted',
    );
  });

  test('a budget-limited STOP keeps three short pulses', () {
    final now = DateTime.utc(2026, 9, 20);
    final policy = HapticPolicy(maxActiveMsPerWindow: 300);
    final result = policy.decide(
      FeedbackHapticPattern.immediateStop,
      now: now,
      device: amplitudeDevice,
    );

    expect(result.reason, 'emit');
    expect(result.cue?.pattern, kCueStopShortPattern);
    expect(result.cue?.intensities?.last, 255);
  });

  test('missing vibrator is explicit and emits no cue', () {
    final result = HapticPolicy().decide(
      FeedbackHapticPattern.sensingDegraded,
      now: DateTime.utc(2026, 9, 20),
      device: const HapticDeviceCapabilities(
        hasVibrator: false,
        hasAmplitudeControl: false,
      ),
    );

    expect(result.cue, isNull);
    expect(result.reason, 'no_vibrator');
  });
}

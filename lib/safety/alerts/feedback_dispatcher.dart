import '../../core/core_health_coordinator.dart';
import '../../core/performance/feedback_delivery_performance.dart';
import '../../services/field_logger.dart';
import '../planning/safety_action.dart';
import 'feedback_command.dart';
import 'haptic_policy.dart';

abstract interface class FeedbackOutputPort {
  bool get ttsAvailable;
  bool get hapticAvailable;
  bool get earconAvailable;
  HapticDeviceCapabilities get hapticCapabilities;

  Future<bool> speak(FeedbackCommand command);
  Future<bool> playEarcon(FeedbackEarcon earcon);
  Future<bool> vibrate(HapticCue cue);
  Future<void> interruptCurrent();
  Future<void> awaitCompletion(FeedbackCommand command);
}

class FeedbackDispatchResult {
  final bool speechDelivered;
  final bool earconDelivered;
  final bool hapticDelivered;
  final bool fallbackUsed;
  final bool dropped;
  final String reason;
  final CoreHealthSnapshot healthSnapshot;

  const FeedbackDispatchResult({
    required this.speechDelivered,
    required this.earconDelivered,
    required this.hapticDelivered,
    required this.fallbackUsed,
    required this.dropped,
    required this.reason,
    required this.healthSnapshot,
  });
}

/// Executes an already-arbitrated command and records output-channel health.
/// It does not inspect scene geometry or change action priority.
class FeedbackDispatcher {
  final CoreHealthCoordinator healthCoordinator;
  final HapticPolicy hapticPolicy;
  final FeedbackDeliveryPerformance _delivery;

  FeedbackDispatcher({
    required this.healthCoordinator,
    HapticPolicy? hapticPolicy,
    FeedbackDeliveryPerformance? deliveryPerformance,
  }) : hapticPolicy = hapticPolicy ?? HapticPolicy(),
       _delivery = deliveryPerformance ?? FeedbackDeliveryPerformance.instance;

  Future<FeedbackDispatchResult> dispatch(
    FeedbackCommand command, {
    required FeedbackOutputPort output,
    required DateTime now,
    bool riskIncreased = false,
    DateTime Function()? clock,
    bool Function()? isCurrent,
  }) async {
    DateTime currentTime() => clock?.call() ?? now;
    bool stillCurrent() => isCurrent?.call() ?? true;

    var speechDelivered = false;
    var hapticDelivered = false;
    var earconDelivered = false;
    FeedbackDispatchResult result(DateTime at, String reason) =>
        FeedbackDispatchResult(
          speechDelivered: speechDelivered,
          earconDelivered: earconDelivered,
          hapticDelivered: hapticDelivered,
          fallbackUsed: !speechDelivered && hapticDelivered,
          dropped: !speechDelivered && !earconDelivered && !hapticDelivered,
          reason: reason,
          healthSnapshot: healthCoordinator.snapshot(at),
        );

    var at = currentTime();
    if (!stillCurrent()) {
      return result(at, 'superseded_before_dispatch');
    }
    if (command.isExpiredAt(at)) {
      return result(at, 'expired_before_dispatch');
    }

    final delivery = _delivery;
    final dispatchAtUs = delivery.nowUs;
    delivery.count('feedbackCommands');
    if (output.ttsAvailable) {
      speechDelivered = await output.speak(command);
    }
    at = currentTime();
    if (!stillCurrent()) return result(at, 'superseded_after_speech_request');
    if (command.isExpiredAt(at)) {
      return result(at, 'expired_after_speech_request');
    }
    final ttsHealthy = output.ttsAvailable && speechDelivered;
    if (!ttsHealthy ||
        healthCoordinator.component(CoreComponent.alertAudio) == null) {
      healthCoordinator.note(
        component: CoreComponent.alertAudio,
        state: ttsHealthy
            ? ComponentState.degraded
            : ComponentState.unavailable,
        reasonCode: ttsHealthy
            ? 'tts_request_accepted'
            : 'tts_unavailable_feedback_fallback',
        now: at,
        announce: false,
      );
    }

    final effectiveHaptic =
        !ttsHealthy && command.hapticPattern == FeedbackHapticPattern.none
        ? command.priority == SafetyPriority.p0Emergency
              ? FeedbackHapticPattern.immediateStop
              : FeedbackHapticPattern.sensingDegraded
        : command.hapticPattern;
    final hapticDecision = hapticPolicy.decide(
      effectiveHaptic,
      now: at,
      device: output.hapticCapabilities,
      riskIncreased: riskIncreased,
    );
    final hapticAttempted =
        output.hapticAvailable && hapticDecision.cue != null;
    if (hapticAttempted) {
      delivery.count('hapticRequested');
      delivery.record('dispatchToHapticRequest', delivery.nowUs - dispatchAtUs);
      FieldLogger.instance.log('feedback_haptic_request', {
        'action_id': command.actionId,
        'at_us': delivery.nowUs,
        'clock': 'dart_feedback_elapsed',
        'actual_vibration_measured': false,
      });
      hapticDelivered = await output.vibrate(hapticDecision.cue!);
      delivery.count(
        hapticDelivered ? 'hapticReplyAccepted' : 'hapticReplyUnavailable',
      );
      delivery.record('dispatchToHapticReply', delivery.nowUs - dispatchAtUs);
    }
    at = currentTime();
    if (!stillCurrent()) return result(at, 'superseded_after_haptic_request');
    if (command.isExpiredAt(at)) {
      return result(at, 'expired_after_haptic_request');
    }
    if (effectiveHaptic != FeedbackHapticPattern.none) {
      final previous = healthCoordinator
          .snapshot(at)
          .components[CoreComponent.haptics];
      final failed = hapticAttempted && !hapticDelivered;
      final retainFailure =
          output.hapticAvailable &&
          !hapticAttempted &&
          previous?.state == ComponentState.unavailable;
      healthCoordinator.note(
        component: CoreComponent.haptics,
        state: !output.hapticAvailable || failed || retainFailure
            ? ComponentState.unavailable
            : hapticDelivered
            ? ComponentState.available
            : previous?.state ?? ComponentState.degraded,
        reasonCode: hapticDelivered
            ? 'haptic_request_accepted'
            : failed
            ? 'haptic_platform_failed'
            : retainFailure
            ? previous!.reasonCode
            : output.hapticAvailable
            ? 'haptic_policy_suppressed'
            : 'haptic_fallback_unavailable',
        now: at,
        announce: false,
      );
    }

    if (command.earcon != FeedbackEarcon.none && output.earconAvailable) {
      earconDelivered = await output.playEarcon(command.earcon);
      if (stillCurrent() && !command.isExpiredAt(currentTime())) {
        healthCoordinator.note(
          component: CoreComponent.alertEarcon,
          state: earconDelivered
              ? ComponentState.available
              : ComponentState.unavailable,
          reasonCode: earconDelivered
              ? 'earcon_request_accepted'
              : 'earcon_play_failed',
          now: currentTime(),
          announce: false,
        );
      }
    }

    final fallbackUsed = !ttsHealthy && hapticDelivered;
    final noOutput = !speechDelivered && !hapticDelivered && !earconDelivered;
    return result(
      currentTime(),
      noOutput
          ? 'no_feedback_output_available'
          : fallbackUsed
          ? 'tts_unavailable_haptic_fallback'
          : 'delivered',
    );
  }
}

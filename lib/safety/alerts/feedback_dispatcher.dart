import '../../core/core_health_coordinator.dart';
import '../../core/performance/feedback_delivery_performance.dart';
import '../../models/speech_job.dart';
import '../../services/field_logger.dart';
import '../planning/safety_action.dart';
import 'feedback_command.dart';
import 'haptic_policy.dart';

abstract interface class FeedbackOutputPort {
  bool get ttsAvailable;
  bool get hapticAvailable;
  bool get earconAvailable;
  HapticDeviceCapabilities get hapticCapabilities;

  SpeechPlayback speak(FeedbackCommand command);
  Future<bool> playEarcon(
    FeedbackEarcon earcon, {
    required bool Function() isCurrent,
  });
  Future<bool> vibrate(HapticCue cue, {required bool Function() isCurrent});

  /// Begins cancelling the current output. Each channel owns its stop reply.
  Future<void> interruptCurrent();
}

class FeedbackDispatchResult {
  /// The engine reported playback start for this command.
  final bool speechDelivered;
  final Future<bool>? speechCompletion;
  final bool earconDelivered;
  final bool hapticDelivered;
  final bool fallbackUsed;
  final bool dropped;
  final String reason;
  final CoreHealthSnapshot healthSnapshot;

  const FeedbackDispatchResult({
    required this.speechDelivered,
    this.speechCompletion,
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
  static const _fallbackTime = Duration(milliseconds: 250);

  final CoreHealthCoordinator healthCoordinator;
  final HapticPolicy hapticPolicy;
  final bool logCommands;
  final FeedbackDeliveryPerformance _delivery;

  FeedbackDispatcher({
    required this.healthCoordinator,
    HapticPolicy? hapticPolicy,
    this.logCommands = false,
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
    void Function()? onSpeechStarted,
    bool includeSpeech = true,
    bool includeCues = true,
  }) async {
    DateTime currentTime() => clock?.call() ?? now;
    bool stillCurrent() => isCurrent?.call() ?? true;
    bool canDeliverAt(DateTime at) =>
        stillCurrent() && !command.isExpiredAt(at);

    SpeechPlayback? speech;
    var speechDelivered = false;
    var hapticDelivered = false;
    var earconDelivered = false;
    FeedbackDispatchResult result(DateTime at, String reason) =>
        FeedbackDispatchResult(
          speechDelivered: speechDelivered,
          speechCompletion: speechDelivered ? speech?.completed : null,
          earconDelivered: earconDelivered,
          hapticDelivered: hapticDelivered,
          fallbackUsed: !speechDelivered && hapticDelivered,
          dropped: !speechDelivered && !earconDelivered && !hapticDelivered,
          reason: reason,
          healthSnapshot: healthCoordinator.snapshot(at),
        );

    final at = currentTime();
    if (!stillCurrent()) {
      return result(at, 'superseded_before_dispatch');
    }
    if (command.isExpiredAt(at)) {
      return result(at, 'expired_before_dispatch');
    }

    final delivery = _delivery;
    final dispatchAtUs = delivery.nowUs;
    delivery.count('feedbackCommands');
    if (logCommands && FieldLogger.instance.active) {
      FieldLogger.instance.log('feedback_command_dispatch', {
        'action_id': command.actionId,
        'source': command.source.name,
        'speech_key': command.speechKey,
        'rule_id': command.ruleId,
        'priority': command.priority.name,
        'action_kind': command.actionKind?.name,
        'hazard_ids': command.hazardIds,
        'pan': command.pan,
        'at_us': dispatchAtUs,
        'clock': 'dart_feedback_elapsed',
      });
    }
    Future<bool> deliverHaptic(FeedbackHapticPattern pattern) async {
      final requestedAt = currentTime();
      if (!canDeliverAt(requestedAt)) return false;
      final available = output.hapticAvailable;
      final cue = available
          ? hapticPolicy
                .decide(
                  pattern,
                  now: requestedAt,
                  device: output.hapticCapabilities,
                  riskIncreased: riskIncreased,
                  urgentProblem:
                      command.source == FeedbackCommandSource.emergency,
                )
                .cue
          : null;
      var accepted = false;
      if (cue != null) {
        delivery.count('hapticRequested');
        delivery.record(
          'dispatchToHapticRequest',
          delivery.nowUs - dispatchAtUs,
        );
        FieldLogger.instance.log('feedback_haptic_request', {
          'action_id': command.actionId,
          'at_us': delivery.nowUs,
          'clock': 'dart_feedback_elapsed',
          'actual_vibration_measured': false,
        });
        accepted = await _request(
          () =>
              output.vibrate(cue, isCurrent: () => canDeliverAt(currentTime())),
        );
        delivery.count(
          accepted ? 'hapticReplyAccepted' : 'hapticReplyUnavailable',
        );
        delivery.record('dispatchToHapticReply', delivery.nowUs - dispatchAtUs);
      }
      final repliedAt = currentTime();
      if (!canDeliverAt(repliedAt)) return accepted;
      final previous = healthCoordinator
          .snapshot(repliedAt)
          .components[CoreComponent.haptics];
      final failed = cue != null && !accepted;
      final retainFailure =
          available &&
          cue == null &&
          previous?.state == ComponentState.unavailable;
      healthCoordinator.note(
        component: CoreComponent.haptics,
        state: !available || failed || retainFailure
            ? ComponentState.unavailable
            : accepted
            ? ComponentState.available
            : previous?.state ?? ComponentState.degraded,
        reasonCode: accepted
            ? 'haptic_request_accepted'
            : failed
            ? 'haptic_platform_failed'
            : retainFailure
            ? previous!.reasonCode
            : available
            ? 'haptic_policy_suppressed'
            : 'haptic_fallback_unavailable',
        now: repliedAt,
        announce: false,
      );
      return accepted;
    }

    Future<bool> deliverEarcon() async {
      if (command.earcon == FeedbackEarcon.none ||
          !output.earconAvailable ||
          !canDeliverAt(currentTime())) {
        return false;
      }
      final accepted = await _request(
        () => output.playEarcon(
          command.earcon,
          isCurrent: () => canDeliverAt(currentTime()),
        ),
      );
      final repliedAt = currentTime();
      if (canDeliverAt(repliedAt)) {
        healthCoordinator.note(
          component: CoreComponent.alertEarcon,
          state: accepted
              ? ComponentState.available
              : ComponentState.unavailable,
          reasonCode: accepted
              ? 'earcon_request_accepted'
              : 'earcon_play_failed',
          now: repliedAt,
          announce: false,
        );
      }
      return accepted;
    }

    if (includeSpeech && output.ttsAvailable) {
      try {
        speech = output.speak(command);
      } catch (_) {
        // The other output channels can still deliver this command.
      }
    }
    final earcon = includeCues ? deliverEarcon() : Future.value(false);
    final needsHapticFallback =
        includeCues && command.hapticPattern == FeedbackHapticPattern.none;
    final haptic = !includeCues || needsHapticFallback
        ? null
        : deliverHaptic(command.hapticPattern);
    final playback = speech;
    if (playback != null) {
      // Leave time to request vibration when speech is the only planned cue.
      final reserve = needsHapticFallback && output.hapticAvailable
          ? _fallbackTime
          : Duration.zero;
      final startBudget = command.expiresAt.difference(currentTime()) - reserve;
      speechDelivered = await playback.started.timeout(
        startBudget.isNegative ? Duration.zero : startBudget,
        onTimeout: () {
          playback.cancel();
          return false;
        },
      );
      if (speechDelivered && stillCurrent()) onSpeechStarted?.call();
    }

    final speechReplyAt = currentTime();
    if (includeSpeech &&
        canDeliverAt(speechReplyAt) &&
        (!speechDelivered ||
            healthCoordinator.component(CoreComponent.alertAudio) == null)) {
      healthCoordinator.note(
        component: CoreComponent.alertAudio,
        state: speechDelivered
            ? ComponentState.available
            : ComponentState.unavailable,
        reasonCode: speechDelivered
            ? 'tts_playback_started'
            : 'tts_unavailable_feedback_fallback',
        now: speechReplyAt,
        announce: false,
      );
    }
    if (haptic != null) {
      hapticDelivered = await haptic;
    } else if (needsHapticFallback && !speechDelivered) {
      hapticDelivered = await deliverHaptic(fallbackHapticFor(command));
    }
    earconDelivered = await earcon;
    final completedAt = currentTime();
    if (!stillCurrent()) {
      return result(completedAt, 'superseded_after_dispatch');
    }
    final noOutput = !speechDelivered && !hapticDelivered && !earconDelivered;
    return result(
      completedAt,
      noOutput
          ? command.isExpiredAt(completedAt)
                ? 'expired_during_dispatch'
                : 'no_feedback_output_available'
          : !speechDelivered && hapticDelivered
          ? 'tts_unavailable_haptic_fallback'
          : 'delivered',
    );
  }

  /// Vibration for a command whose speech did not start and that has no
  /// vibration of its own. It keeps the command's meaning: a hazard is a
  /// CAUTION, not a system PROBLEM.
  static FeedbackHapticPattern fallbackHapticFor(FeedbackCommand command) {
    if (command.source == FeedbackCommandSource.emergency) {
      return FeedbackHapticPattern.sos;
    }
    if (command.priority == SafetyPriority.p0Emergency) {
      return FeedbackHapticPattern.immediateStop;
    }
    return switch (command.source) {
      FeedbackCommandSource.spatialAction ||
      FeedbackCommandSource.objectHazard ||
      FeedbackCommandSource.depthHazard => FeedbackHapticPattern.caution,
      FeedbackCommandSource.coreHealth ||
      FeedbackCommandSource.cameraHealth ||
      FeedbackCommandSource.emergency ||
      FeedbackCommandSource.onDemand => FeedbackHapticPattern.sensingDegraded,
    };
  }

  Future<bool> _request(Future<bool> Function() request) async {
    try {
      return await request();
    } catch (_) {
      return false;
    }
  }
}

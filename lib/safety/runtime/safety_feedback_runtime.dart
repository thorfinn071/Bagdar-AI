import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/core_health.dart';
import '../alerts/alert_arbiter.dart';
import '../alerts/feedback_command.dart';
import '../alerts/feedback_dispatcher.dart';
import '../planning/safety_action.dart';

enum FeedbackDeliveryEventType {
  admitted,
  interrupted,
  delivered,
  failed,
  completed,
  promoted,
  reset,
}

class FeedbackDeliveryTrace {
  final DateTime at;
  final FeedbackDeliveryEventType type;
  final String actionId;
  final String reason;
  final FeedbackCommandSource source;

  const FeedbackDeliveryTrace({
    required this.at,
    required this.type,
    required this.actionId,
    required this.reason,
    required this.source,
  });

  Map<String, Object?> toDiagnosticMap() => <String, Object?>{
    'atUs': at.microsecondsSinceEpoch,
    'type': type.name,
    'actionId': actionId,
    'reason': reason,
    'source': source.name,
  };
}

/// The single production owner of safety admission and output delivery.
///
/// Risk remains owned by producers. This runtime only arbitrates typed
/// commands, interrupts lower-priority output, advances exactly one pending
/// command after completion, and keeps a bounded delivery trace.
class SafetyFeedbackRuntime {
  final AlertArbiter arbiter;
  final FeedbackDispatcher dispatcher;
  final FeedbackOutputPort output;
  final int maxTraceEntries;
  final DateTime Function() _clock;

  final List<FeedbackDeliveryTrace> _traces = <FeedbackDeliveryTrace>[];
  int _deliveryGeneration = 0;
  int _cameraFeedbackGeneration = 0;
  DateTime? _lastStopCueDuringSos;
  final Map<String, DateTime> _stopCuesDuringSos = {};
  String? _dispatchingActionId;
  Future<void>? _interruption;
  void Function(FeedbackCommand)? onDispatch;

  SafetyFeedbackRuntime({
    required this.arbiter,
    required this.dispatcher,
    required this.output,
    this.maxTraceEntries = 128,
    DateTime Function()? clock,
  }) : assert(maxTraceEntries > 0),
       _clock = clock ?? DateTime.now;

  List<FeedbackDeliveryTrace> get traces => List.unmodifiable(_traces);
  String? get dispatchingActionId => _dispatchingActionId;

  AlertArbiterEvent submitCommand(
    FeedbackCommand command, {
    required DateTime now,
  }) {
    final admissionAt = _clock();
    final event = switch (command.source) {
      FeedbackCommandSource.emergency => arbiter.submitEmergency(
        command,
        now: admissionAt,
      ),
      FeedbackCommandSource.onDemand => arbiter.submitOnDemand(
        command,
        now: admissionAt,
      ),
      FeedbackCommandSource.coreHealth => throw ArgumentError(
        'Use submitHealth for core-health snapshots.',
      ),
      _ => arbiter.admitTyped(command, now: admissionAt),
    };
    _record(
      now,
      FeedbackDeliveryEventType.admitted,
      command,
      '${event.type.name}:${event.reason}',
    );
    _synchronizeDelivery(event);
    return event;
  }

  AlertArbiterEvent submitHealth(
    CoreHealthSnapshot snapshot, {
    required bool userMoving,
    required DateTime now,
  }) {
    final event = arbiter.submitHealth(
      snapshot,
      userMoving: userMoving,
      now: _clock(),
    );
    final command = event.command;
    if (command != null) {
      _record(
        now,
        FeedbackDeliveryEventType.admitted,
        command,
        '${event.type.name}:${event.reason}',
      );
    }
    _synchronizeDelivery(event);
    return event;
  }

  AlertArbiterEvent submitSpatialAction(
    SafetyAction action, {
    required DateTime now,
  }) {
    final event = arbiter.submitAction(action, now: _clock());
    final command = event.command;
    if (command != null) {
      _record(now, FeedbackDeliveryEventType.admitted, command, event.reason);
    }
    _synchronizeDelivery(event);
    return event;
  }

  Future<void> resetSession({
    required DateTime now,
    bool preserveEmergency = false,
  }) async {
    final hadActiveDelivery =
        _dispatchingActionId != null || arbiter.bufferedCount > 0;
    _cameraFeedbackGeneration++;
    _lastStopCueDuringSos = null;
    _stopCuesDuringSos.clear();
    if (!preserveEmergency) {
      _deliveryGeneration++;
      _dispatchingActionId = null;
    }
    arbiter.reset(preserveEmergency: preserveEmergency);
    final synthetic = FeedbackCommand(
      actionId: 'feedback-reset-${now.microsecondsSinceEpoch}',
      sceneRevision: -1,
      speechKey: 'spatial_analysis_limited',
      earcon: FeedbackEarcon.none,
      hapticPattern: FeedbackHapticPattern.none,
      priority: SafetyPriority.p3Information,
      source: FeedbackCommandSource.cameraHealth,
      actionKind: null,
      direction: null,
      urgency: 0,
      canInterrupt: false,
      replaceKey: 'feedback:reset',
      createdAt: now,
      expiresAt: now,
      ruleId: 'FEEDBACK-SESSION-RESET',
      hazardIds: const <String>[],
    );
    _record(now, FeedbackDeliveryEventType.reset, synthetic, 'session_reset');
    if (preserveEmergency) {
      _synchronizeDelivery(
        const AlertArbiterEvent(
          type: AlertArbiterEventType.dropped,
          command: null,
          reason: 'camera_session_reset',
        ),
      );
      await _interruption;
      return;
    }
    await (hadActiveDelivery ? _interruptOutput() : _interruption);
  }

  // An admission can expire the active command and promote a different one.
  // Only the arbiter's active command owns the output, even after replacement
  // of a pending command or a dropped incoming submission.
  void _synchronizeDelivery(AlertArbiterEvent event) {
    final command = arbiter.active;
    final incoming = event.command;
    if (command?.source == FeedbackCommandSource.emergency &&
        incoming != null &&
        incoming.source != FeedbackCommandSource.emergency &&
        incoming.actionKind == SafetyActionKind.stopNow &&
        incoming.priority == SafetyPriority.p0Emergency &&
        (event.type == AlertArbiterEventType.queued ||
            event.type == AlertArbiterEventType.replaced ||
            event.reason == 'bounded_queue_drop_incoming')) {
      _playStopCueDuringSos(incoming);
    }
    final previous = _dispatchingActionId;
    if (previous == command?.actionId) return;
    final generation = ++_deliveryGeneration;
    _dispatchingActionId = command?.actionId;
    if (previous != null) unawaited(_interruptOutput());
    if (command != null) {
      if (command.actionId != event.command?.actionId) {
        _record(
          _clock(),
          FeedbackDeliveryEventType.promoted,
          command,
          'promote_after_active_expiry',
        );
      }
      unawaited(
        _dispatch(command, generation: generation, reason: event.reason),
      );
    }
  }

  void _playStopCueDuringSos(FeedbackCommand command) {
    final now = _clock();
    final last = _lastStopCueDuringSos;
    if (command.isExpiredAt(now) ||
        (last != null &&
            now.difference(last) < const Duration(milliseconds: 350))) {
      return;
    }
    _lastStopCueDuringSos = now;
    _stopCuesDuringSos.removeWhere((_, expiry) => expiry.isBefore(now));
    _stopCuesDuringSos[command.actionId] = command.expiresAt;
    final generation = _cameraFeedbackGeneration;
    unawaited(() async {
      final result = await dispatcher.dispatch(
        command,
        output: output,
        now: now,
        clock: _clock,
        isCurrent: () => generation == _cameraFeedbackGeneration,
        includeSpeech: false,
      );
      if (generation != _cameraFeedbackGeneration) return;
      if (result.dropped) _stopCuesDuringSos.remove(command.actionId);
      _record(
        _clock(),
        result.dropped
            ? FeedbackDeliveryEventType.failed
            : FeedbackDeliveryEventType.delivered,
        command,
        'stop_cue_during_sos',
      );
    }());
  }

  Future<void> _interruptOutput() {
    final inProgress = _interruption;
    if (inProgress != null) return inProgress;
    final completion = Completer<void>();
    _interruption = completion.future;
    unawaited(() async {
      try {
        await output.interruptCurrent();
      } catch (error) {
        debugPrint('Safety feedback interruption failed: $error');
      } finally {
        _interruption = null;
        completion.complete();
      }
    }());
    return completion.future;
  }

  bool _owns(FeedbackCommand command, int generation) =>
      _deliveryGeneration == generation &&
      _dispatchingActionId == command.actionId &&
      arbiter.active?.actionId == command.actionId;

  Future<void> _dispatch(
    FeedbackCommand command, {
    required int generation,
    required String reason,
  }) async {
    final interruption = _interruption;
    if (interruption != null) {
      await interruption;
      if (!_owns(command, generation)) return;
      _record(_clock(), FeedbackDeliveryEventType.interrupted, command, reason);
    }
    if (!_owns(command, generation)) return;

    var delivered = false;
    bool? speechCompleted;
    try {
      if (!command.isExpiredAt(_clock()) && onDispatch != null) {
        try {
          onDispatch?.call(command);
        } catch (error) {
          debugPrint('Safety feedback observer failed: $error');
        }
      }
      final result = await dispatcher.dispatch(
        command,
        output: output,
        now: _clock(),
        clock: _clock,
        isCurrent: () => _owns(command, generation),
        includeCues: !_stopCuesDuringSos.containsKey(command.actionId),
        onSpeechStarted: () {
          arbiter.noteSpeechStarted(command.actionId);
          command.onSpeechStarted?.call();
        },
      );
      if (!_owns(command, generation)) return;
      delivered = !result.dropped;
      if (result.hapticDelivered || result.earconDelivered) {
        arbiter.noteOutputAccepted(command.actionId);
      }
      _record(
        _clock(),
        delivered
            ? FeedbackDeliveryEventType.delivered
            : FeedbackDeliveryEventType.failed,
        command,
        result.reason,
      );
      speechCompleted = await result.speechCompletion;
    } catch (error) {
      if (_owns(command, generation)) {
        _record(
          _clock(),
          FeedbackDeliveryEventType.failed,
          command,
          'output_exception',
        );
        debugPrint('Safety feedback delivery failed: $error');
      }
    }

    if (!_owns(command, generation)) return;
    _dispatchingActionId = null;
    final now = _clock();
    _record(
      now,
      FeedbackDeliveryEventType.completed,
      command,
      !delivered
          ? 'delivery_failed_complete'
          : speechCompleted == false
          ? 'speech_ended_early'
          : 'output_complete',
    );
    final next = arbiter.completeCurrent(
      actionId: command.actionId,
      now: now,
      delivered: delivered,
    );
    if (next == null) return;
    _record(
      now,
      FeedbackDeliveryEventType.promoted,
      next,
      'promote_exactly_one_pending',
    );
    _dispatchingActionId = next.actionId;
    final nextGeneration = ++_deliveryGeneration;
    unawaited(
      _dispatch(next, generation: nextGeneration, reason: 'completion'),
    );
  }

  void _record(
    DateTime at,
    FeedbackDeliveryEventType type,
    FeedbackCommand command,
    String reason,
  ) {
    if (_traces.length >= maxTraceEntries) _traces.removeAt(0);
    _traces.add(
      FeedbackDeliveryTrace(
        at: at,
        type: type,
        actionId: command.actionId,
        reason: reason,
        source: command.source,
      ),
    );
  }
}

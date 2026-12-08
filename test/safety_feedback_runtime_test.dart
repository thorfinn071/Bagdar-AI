import 'dart:async';

import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/camera/inspection_system_status.dart';
import 'package:bagdar/camera/inspection_observation_warnings.dart';
import 'package:bagdar/core/core_health_coordinator.dart';
import 'package:bagdar/core/performance/observation_freshness.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/safety/alerts/alert_arbiter.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/safety/alerts/feedback_dispatcher.dart';
import 'package:bagdar/safety/alerts/haptic_policy.dart';
import 'package:bagdar/safety/planning/corridor_candidate.dart';
import 'package:bagdar/safety/planning/safety_action.dart';
import 'package:bagdar/safety/runtime/safety_feedback_runtime.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:bagdar/utils/alert_filter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControlledOutput implements FeedbackOutputPort {
  @override
  bool ttsAvailable = true;
  @override
  bool hapticAvailable = true;
  @override
  bool earconAvailable = true;
  @override
  HapticDeviceCapabilities hapticCapabilities = const HapticDeviceCapabilities(
    hasVibrator: true,
    hasAmplitudeControl: true,
  );

  final List<String> spoken = <String>[];
  final List<String> speechKeys = <String>[];
  final List<FeedbackEarcon> earcons = <FeedbackEarcon>[];
  final List<HapticCue> haptics = <HapticCue>[];
  final Map<String, SpeechPlayback> playbacks = <String, SpeechPlayback>{};
  final Map<String, Completer<bool>> speechReplies =
      <String, Completer<bool>>{};
  Completer<void>? interruption;
  int interrupts = 0;

  @override
  SpeechPlayback speak(FeedbackCommand command) {
    spoken.add(command.actionId);
    speechKeys.add(command.speechKey);
    final playback = SpeechPlayback();
    playbacks[command.actionId] = playback;
    final reply = speechReplies[command.actionId];
    if (reply == null) {
      playback.markStarted();
    } else {
      unawaited(
        reply.future.then((started) {
          if (started) {
            playback.markStarted();
          } else {
            playback.finish();
          }
        }),
      );
    }
    return playback;
  }

  @override
  Future<bool> playEarcon(
    FeedbackEarcon earcon, {
    required bool Function() isCurrent,
  }) async {
    earcons.add(earcon);
    return true;
  }

  @override
  Future<bool> vibrate(
    HapticCue cue, {
    required bool Function() isCurrent,
  }) async {
    haptics.add(cue);
    return true;
  }

  @override
  Future<void> interruptCurrent() async {
    interrupts++;
    await interruption?.future;
    for (final playback in playbacks.values) {
      playback.finish();
    }
  }

  void complete(String actionId) {
    playbacks[actionId]?.finish(playedToEnd: true);
  }
}

FeedbackCommand _command(
  DateTime now, {
  required String id,
  required String key,
  required FeedbackCommandSource source,
  SafetyPriority priority = SafetyPriority.p3Information,
  SafetyActionKind? kind,
  CorridorDirection? direction,
  double urgency = 0.3,
  bool? canInterrupt,
  Duration ttl = const Duration(seconds: 5),
  String speechKey = 'generic_obstacle_ahead',
  bool Function()? isRelevant,
  void Function()? onSpeechStarted,
}) => FeedbackCommand(
  actionId: id,
  sceneRevision: -1,
  speechKey: speechKey,
  earcon: priority == SafetyPriority.p0Emergency
      ? FeedbackEarcon.stop
      : FeedbackEarcon.none,
  hapticPattern: priority == SafetyPriority.p0Emergency
      ? FeedbackHapticPattern.immediateStop
      : FeedbackHapticPattern.none,
  priority: priority,
  source: source,
  actionKind: kind,
  direction: direction,
  urgency: urgency,
  canInterrupt: canInterrupt ?? priority == SafetyPriority.p0Emergency,
  replaceKey: key,
  createdAt: now,
  expiresAt: now.add(ttl),
  ruleId: 'TEST-${priority.name}',
  hazardIds: <String>[key],
  isRelevant: isRelevant,
  onSpeechStarted: onSpeechStarted,
);

Future<void> _settle() => Future<void>.delayed(Duration.zero);

SafetyFeedbackRuntime _runtimeFor(
  _ControlledOutput output,
  DateTime Function() clock,
) => SafetyFeedbackRuntime(
  arbiter: AlertArbiter(),
  dispatcher: FeedbackDispatcher(healthCoordinator: CoreHealthCoordinator()),
  output: output,
  clock: clock,
);

void main() {
  test(
    'a fresh STOP gets its cue while SOS retains the speech channel',
    () async {
      final now = DateTime.utc(2026, 12, 7);
      final output = _ControlledOutput();
      final runtime = _runtimeFor(output, () => now);
      final sos =
          _command(
            now,
            id: 'fall',
            key: 'fall',
            source: FeedbackCommandSource.emergency,
            priority: SafetyPriority.p0Emergency,
          ).copyWith(
            earcon: FeedbackEarcon.none,
            hapticPattern: FeedbackHapticPattern.sos,
          );
      final stop = _command(
        now,
        id: 'depth-stop',
        key: 'depth-stop',
        source: FeedbackCommandSource.depthHazard,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
        ttl: const Duration(seconds: 2),
      );

      runtime.submitCommand(sos, now: now);
      await _settle();
      final event = runtime.submitCommand(stop, now: now);
      await _settle();
      expect(event.type, AlertArbiterEventType.queued);
      expect(output.spoken, ['fall']);
      expect(output.earcons, [FeedbackEarcon.stop]);
      expect(output.haptics.map((cue) => cue.semantic), [
        HapticSemantic.sos,
        HapticSemantic.immediateStop,
      ]);

      output.complete('fall');
      await _settle();
      expect(output.spoken, ['fall', 'depth-stop']);
      expect(output.earcons, [FeedbackEarcon.stop]);
      expect(output.interrupts, 0);
      output.complete('depth-stop');
    },
  );

  test(
    'camera reset keeps SOS speech and retires the queued camera alert',
    () async {
      final now = DateTime.utc(2026, 12, 7);
      final output = _ControlledOutput();
      final runtime = _runtimeFor(output, () => now);
      runtime.submitCommand(
        _command(
          now,
          id: 'fall',
          key: 'fall',
          source: FeedbackCommandSource.emergency,
          priority: SafetyPriority.p0Emergency,
        ),
        now: now,
      );
      runtime.submitCommand(
        _command(
          now,
          id: 'camera',
          key: 'camera',
          source: FeedbackCommandSource.cameraHealth,
        ),
        now: now,
      );
      await runtime.resetSession(now: now, preserveEmergency: true);
      expect(runtime.dispatchingActionId, 'fall');
      expect(output.interrupts, 0);
      output.complete('fall');
      await _settle();
      expect(output.spoken, ['fall']);
    },
  );

  test(
    'a lost-camera warning with no output is spoken after recovery, then every 15 s',
    () async {
      var elapsedUs = 0;
      DateTime clock() => DateTime.fromMicrosecondsSinceEpoch(elapsedUs);
      final observations = ObservationFreshness(() => elapsedUs)
        ..beginSession(1);
      observations.configure(
        ObservationSource.rgb,
        freshness: const Duration(seconds: 2),
        missingAfter: const Duration(seconds: 2),
        unavailableReason: 'test_camera_unavailable',
      );
      final warnings = InspectionObservationWarnings(observations);
      final output = _ControlledOutput()
        ..ttsAvailable = false
        ..hapticAvailable = false
        ..earconAvailable = false;
      final runtime = _runtimeFor(output, clock);
      var started = 0;

      void publish() => warnings.publish((key, current, speechStarted) {
        final now = clock();
        runtime.submitCommand(
          _command(
            now,
            id: 'camera-$elapsedUs',
            key: key,
            speechKey: key,
            source: FeedbackCommandSource.cameraHealth,
            priority: SafetyPriority.p2Degraded,
            isRelevant: current,
            onSpeechStarted: () {
              started++;
              speechStarted();
            },
          ),
          now: now,
        );
      }, speechAvailable: output.ttsAvailable);
      publish();
      elapsedUs = 750000;
      publish();
      await _settle();
      expect(runtime.traces.last.reason, 'delivery_failed_complete');
      expect(started, 0);
      output.ttsAvailable = true;
      elapsedUs = 32000000;
      publish();
      await _settle();
      expect(output.speechKeys, ['observation_camera_unavailable']);
      expect(started, 1);
      output.complete('camera-$elapsedUs');
      await _settle();
      // The camera is still lost, so the app cannot warn about anything:
      // InspectionObservationWarnings.repeatInterval, not before.
      elapsedUs = 46000000;
      publish();
      await _settle();
      expect(output.speechKeys, hasLength(1));
      elapsedUs = 47000000;
      publish();
      await _settle();
      expect(output.speechKeys, [
        'observation_camera_unavailable',
        'observation_camera_unavailable',
      ]);
    },
  );

  test(
    '16 verified P0 outranks observation status and recovery drops the waiting message',
    () async {
      final now = DateTime.utc(2026, 11, 17);
      final output = _ControlledOutput();
      final runtime = _runtimeFor(output, () => now);
      var stillUnavailable = true;
      runtime.submitCommand(
        _command(
          now,
          id: 'hazard',
          key: 'depth-obstacle',
          source: FeedbackCommandSource.depthHazard,
          priority: SafetyPriority.p0Emergency,
          kind: SafetyActionKind.stopNow,
        ),
        now: now,
      );
      runtime.submitCommand(
        _command(
          now,
          id: 'model-status',
          key: 'model-status',
          source: FeedbackCommandSource.cameraHealth,
          priority: SafetyPriority.p2Degraded,
          speechKey: 'observation_objects_unavailable',
          isRelevant: () => stillUnavailable,
        ),
        now: now,
      );
      await _settle();
      expect(output.spoken, ['hazard']);
      expect(runtime.arbiter.bufferedCount, 2);
      stillUnavailable = false;
      output.complete('hazard');
      await _settle();
      expect(output.spoken, ['hazard']);
      expect(output.earcons, [FeedbackEarcon.stop]);
      expect(runtime.arbiter.bufferedCount, 0);
    },
  );

  test('17 unavailable feedback leaves the sensor rows ready', () async {
    final now = DateTime.utc(2026, 11, 17);
    final health = CoreHealthCoordinator();
    const sensors = [
      CoreComponent.cameraPermission,
      CoreComponent.cameraSession,
      CoreComponent.imageStream,
      CoreComponent.semanticObjects,
      CoreComponent.relativeDepth,
      CoreComponent.genericGeometry,
    ];
    for (final component in sensors) {
      health.note(
        component: component,
        state: ComponentState.available,
        reasonCode: 'fixture_fresh',
        now: now,
        announce: false,
      );
    }
    final output = _ControlledOutput()
      ..ttsAvailable = false
      ..hapticAvailable = false
      ..earconAvailable = false;
    final result = await FeedbackDispatcher(healthCoordinator: health).dispatch(
      _command(
        now,
        id: 'hazard',
        key: 'depth-obstacle',
        source: FeedbackCommandSource.depthHazard,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
      ),
      output: output,
      now: now,
    );
    expect(result.reason, 'no_feedback_output_available');
    expect(result.dropped, isTrue);
    final snapshot = result.healthSnapshot;
    expect(snapshot.runState, CoreRunState.unavailable);
    expect(snapshot.reasonCode, 'output_unavailable');
    for (final sensor in sensors) {
      expect(snapshot.components[sensor]?.state, ComponentState.available);
    }
    final status = InspectionSystemStatus.fromHealth(
      snapshot,
      cameraReady: true,
      permissionDenied: false,
    );
    expect(
      status.details,
      contains(
        '${S.get('inspection_relative_depth')}: ${S.get('inspection_state_available')}',
      ),
    );
    expect(
      status.details,
      contains(
        '${S.get('inspection_audio')}: ${S.get('inspection_state_unavailable')}',
      ),
    );
    expect(output.spoken, isEmpty);
    expect(output.haptics, isEmpty);
  });

  test('object P0 interrupts active informational speech', () async {
    final now = DateTime.now();
    final output = _ControlledOutput();
    final runtime = SafetyFeedbackRuntime(
      arbiter: AlertArbiter(),
      dispatcher: FeedbackDispatcher(
        healthCoordinator: CoreHealthCoordinator(),
      ),
      output: output,
    );

    runtime.submitCommand(
      _command(
        now,
        id: 'info',
        key: 'on-demand:info',
        source: FeedbackCommandSource.onDemand,
      ),
      now: now,
    );
    await _settle();
    runtime.submitCommand(
      _command(
        now.add(const Duration(milliseconds: 10)),
        id: 'object-stop',
        key: 'object:7',
        source: FeedbackCommandSource.objectHazard,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
        urgency: 1,
      ),
      now: now.add(const Duration(milliseconds: 10)),
    );
    await _settle();

    expect(output.interrupts, 1);
    expect(output.spoken, containsAllInOrder(<String>['info', 'object-stop']));
    expect(runtime.arbiter.active?.actionId, 'object-stop');
  });

  test('depth P0 preempts object warning across sources', () async {
    final now = DateTime.now();
    final output = _ControlledOutput();
    final runtime = SafetyFeedbackRuntime(
      arbiter: AlertArbiter(),
      dispatcher: FeedbackDispatcher(
        healthCoordinator: CoreHealthCoordinator(),
      ),
      output: output,
    );
    runtime.submitCommand(
      _command(
        now,
        id: 'object-warning',
        key: 'object:3',
        source: FeedbackCommandSource.objectHazard,
        priority: SafetyPriority.p1Correction,
        urgency: 0.6,
      ),
      now: now,
    );
    await _settle();
    runtime.submitCommand(
      _command(
        now.add(const Duration(milliseconds: 5)),
        id: 'depth-stop',
        key: 'depth:stepDown',
        source: FeedbackCommandSource.depthHazard,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
        urgency: 0.95,
      ),
      now: now.add(const Duration(milliseconds: 5)),
    );
    await _settle();

    expect(output.interrupts, 1);
    expect(runtime.arbiter.active?.actionId, 'depth-stop');
  });

  test(
    'fall announcement interrupts a maximum-urgency obstacle alert',
    () async {
      final now = DateTime.utc(2026, 11, 17);
      final output = _ControlledOutput();
      final runtime = _runtimeFor(output, () => now);

      runtime.submitCommand(
        _command(
          now,
          id: 'obstacle',
          key: 'object:7',
          source: FeedbackCommandSource.objectHazard,
          priority: SafetyPriority.p0Emergency,
          kind: SafetyActionKind.stopNow,
          urgency: 1,
        ),
        now: now,
      );
      await _settle();
      expect(output.spoken, ['obstacle']);

      final event = runtime.submitCommand(
        _command(
          now,
          id: 'fall',
          key: 'emergency:fall_detected',
          source: FeedbackCommandSource.emergency,
          priority: SafetyPriority.p0Emergency,
          kind: SafetyActionKind.stopNow,
          urgency: 1,
          speechKey: 'sos_fall_detected',
        ),
        now: now,
      );
      await _settle();

      expect(event.interruptCurrent, isTrue);
      expect(output.interrupts, 1);
      expect(output.spoken, ['obstacle', 'fall']);
      expect(runtime.arbiter.pending.single.actionId, 'obstacle');

      output.complete('fall');
      await _settle();
      expect(output.spoken, ['obstacle', 'fall', 'obstacle']);
    },
  );

  test('completion promotes exactly one pending independent P0', () async {
    final now = DateTime.now();
    final output = _ControlledOutput();
    final runtime = SafetyFeedbackRuntime(
      arbiter: AlertArbiter(),
      dispatcher: FeedbackDispatcher(
        healthCoordinator: CoreHealthCoordinator(),
      ),
      output: output,
    );
    runtime.submitCommand(
      _command(
        now,
        id: 'left-stop',
        key: 'hazard:left',
        source: FeedbackCommandSource.emergency,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
        direction: CorridorDirection.left,
        urgency: 0.9,
      ),
      now: now,
    );
    await _settle();
    runtime.submitCommand(
      _command(
        now.add(const Duration(milliseconds: 5)),
        id: 'right-stop',
        key: 'hazard:right',
        source: FeedbackCommandSource.emergency,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
        direction: CorridorDirection.right,
        urgency: 0.8,
      ),
      now: now.add(const Duration(milliseconds: 5)),
    );
    await _settle();
    expect(runtime.arbiter.pending, hasLength(1));

    output.complete('left-stop');
    await _settle();
    await _settle();

    expect(output.spoken.where((id) => id == 'right-stop'), hasLength(1));
    expect(runtime.arbiter.active?.actionId, 'right-stop');
    expect(runtime.arbiter.pending, isEmpty);
  });

  test('session reset drops pending commands and bounds trace', () async {
    final now = DateTime.now();
    final output = _ControlledOutput();
    final runtime = SafetyFeedbackRuntime(
      arbiter: AlertArbiter(maxBufferedCommands: 4),
      dispatcher: FeedbackDispatcher(
        healthCoordinator: CoreHealthCoordinator(),
      ),
      output: output,
      maxTraceEntries: 8,
    );
    for (var i = 0; i < 10; i++) {
      runtime.submitCommand(
        _command(
          now.add(Duration(milliseconds: i)),
          id: 'object-$i',
          key: 'object:$i',
          source: FeedbackCommandSource.objectHazard,
          priority: SafetyPriority.p1Correction,
          urgency: 0.5,
        ),
        now: now.add(Duration(milliseconds: i)),
      );
    }
    await _settle();
    expect(runtime.arbiter.bufferedCount, lessThanOrEqualTo(4));

    await runtime.resetSession(now: now.add(const Duration(seconds: 1)));
    expect(runtime.arbiter.bufferedCount, 0);
    expect(runtime.dispatchingActionId, isNull);
    expect(runtime.traces.length, lessThanOrEqualTo(8));
    expect(runtime.traces.last.reason, 'session_reset');
  });

  test('an interrupted old session cannot dispatch after reset', () async {
    final now = DateTime.utc(2026, 11, 17);
    final interruption = Completer<void>();
    final output = _ControlledOutput()..interruption = interruption;
    final runtime = _runtimeFor(output, () => now);
    void submit(String id, SafetyPriority priority) {
      runtime.submitCommand(
        _command(
          now,
          id: id,
          key: id,
          source: FeedbackCommandSource.objectHazard,
          priority: priority,
        ),
        now: now,
      );
    }

    submit('old-warning', SafetyPriority.p1Correction);
    await _settle();
    submit('old-stop', SafetyPriority.p0Emergency);
    await _settle();
    expect(output.interrupts, 1);
    final reset = runtime.resetSession(now: now);
    submit('new-stop', SafetyPriority.p0Emergency);
    await _settle();
    expect(output.spoken, ['old-warning']);

    interruption.complete();
    await reset;
    await _settle();
    expect(output.interrupts, 1);
    expect(output.spoken, ['old-warning', 'new-stop']);
    expect(runtime.arbiter.active?.actionId, 'new-stop');
    output.complete('new-stop');
    await _settle();
  });

  test(
    'a fresh clock drops a stop that expired while awaiting interruption',
    () async {
      var now = DateTime.utc(2026, 11, 17);
      final interruption = Completer<void>();
      final output = _ControlledOutput()..interruption = interruption;
      final runtime = _runtimeFor(output, () => now);
      runtime.submitCommand(
        _command(
          now,
          id: 'info',
          key: 'info',
          source: FeedbackCommandSource.onDemand,
        ),
        now: now,
      );
      await _settle();
      runtime.submitCommand(
        _command(
          now,
          id: 'expired-stop',
          key: 'stop',
          source: FeedbackCommandSource.objectHazard,
          priority: SafetyPriority.p0Emergency,
          ttl: const Duration(milliseconds: 150),
        ),
        now: now,
      );
      now = now.add(const Duration(milliseconds: 151));
      interruption.complete();
      await _settle();

      expect(output.spoken, ['info']);
      expect(output.haptics, isEmpty);
      expect(output.earcons, isEmpty);
      expect(runtime.arbiter.active, isNull);
      expect(
        runtime.traces.map((entry) => entry.reason),
        contains('expired_before_dispatch'),
      );
    },
  );

  test(
    'late speech reply from a reset session cannot repeat other channels',
    () async {
      final now = DateTime.utc(2026, 11, 17);
      final reply = Completer<bool>();
      final output = _ControlledOutput()..speechReplies['old-stop'] = reply;
      final runtime = _runtimeFor(output, () => now);
      runtime.submitCommand(
        _command(
          now,
          id: 'old-stop',
          key: 'stop',
          source: FeedbackCommandSource.depthHazard,
          priority: SafetyPriority.p0Emergency,
        ),
        now: now,
      );
      await _settle();
      expect(output.spoken, ['old-stop']);
      expect(output.haptics, hasLength(1));
      expect(output.earcons, [FeedbackEarcon.stop]);
      await runtime.resetSession(now: now);
      reply.complete(true);
      await _settle();

      expect(output.haptics, hasLength(1));
      expect(output.earcons, [FeedbackEarcon.stop]);
      expect(runtime.arbiter.active, isNull);
    },
  );

  test(
    'admission after active expiry dispatches the promoted command once',
    () async {
      var now = DateTime.utc(2026, 11, 17);
      final output = _ControlledOutput();
      final runtime = _runtimeFor(output, () => now);
      AlertArbiterEvent submit(
        String id, {
        Duration ttl = const Duration(seconds: 5),
      }) {
        return runtime.submitCommand(
          _command(
            now,
            id: id,
            key: id,
            source: FeedbackCommandSource.objectHazard,
            priority: SafetyPriority.p1Correction,
            ttl: ttl,
          ),
          now: now,
        );
      }

      submit('active', ttl: const Duration(milliseconds: 50));
      submit('pending');
      await _settle();
      expect(output.spoken, ['active']);

      now = now.add(const Duration(milliseconds: 60));
      expect(submit('third').type, AlertArbiterEventType.queued);
      await _settle();
      expect(output.spoken, ['active', 'pending']);
      expect(runtime.arbiter.active?.actionId, 'pending');

      output.complete('pending');
      await _settle();
      expect(output.spoken, ['active', 'pending', 'third']);
      output.complete('third');
      await _settle();
    },
  );

  test('replacing a pending command does not dispatch it early', () async {
    final now = DateTime.utc(2026, 11, 17);
    final output = _ControlledOutput();
    final runtime = _runtimeFor(output, () => now);
    AlertArbiterEvent submit(String id, String key, double urgency) =>
        runtime.submitCommand(
          _command(
            now,
            id: id,
            key: key,
            source: FeedbackCommandSource.objectHazard,
            priority: SafetyPriority.p1Correction,
            urgency: urgency,
          ),
          now: now,
        );

    submit('active', 'active', 0.6);
    submit('pending', 'object:7', 0.6);
    expect(
      submit('replacement', 'object:7', 0.8).type,
      AlertArbiterEventType.replaced,
    );
    await _settle();
    expect(output.spoken, ['active']);
    expect(runtime.arbiter.pending.single.actionId, 'replacement');

    output.complete('active');
    await _settle();
    expect(output.spoken, ['active', 'replacement']);
    output.complete('replacement');
    await _settle();
  });

  test('an unacknowledged stop cannot cover an independent threat', () async {
    final now = DateTime.utc(2026, 11, 17);
    final reply = Completer<bool>();
    final output = _ControlledOutput()
      ..hapticAvailable = false
      ..earconAvailable = false
      ..speechReplies['first'] = reply;
    final runtime = _runtimeFor(output, () => now);
    AlertArbiterEvent submit(String id) => runtime.submitCommand(
      _command(
        now,
        id: id,
        key: id,
        source: FeedbackCommandSource.depthHazard,
        priority: SafetyPriority.p0Emergency,
        kind: SafetyActionKind.stopNow,
      ),
      now: now,
    );
    submit('first');
    expect(submit('second').type, AlertArbiterEventType.queued);
    reply.complete(false);
    await _settle();
    expect(output.spoken, ['first', 'second']);
    output.complete('second');
    await _settle();
  });

  group('critical camera producers', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Settings.instance.init();
    });

    AlertManager managerFor(SafetyFeedbackRuntime runtime) => AlertManager(
      tts: TtsService.forTesting(),
      earcon: EarconService(),
      spatialArbiter: runtime.arbiter,
    )..attachSafetyFeedback(runtime);

    test(
      'confirmed identical cross-source cues merge and distinct depth cues survive',
      () async {
        var now = DateTime.utc(2026, 11, 17);
        final output = _ControlledOutput();
        final runtime = _runtimeFor(output, () => now);
        final manager = managerFor(runtime);
        manager.submitFilteredObjectAlert(
          const AlertCandidate(
            text: 'STOP',
            priority: SpeechPriority.critical,
            pan: 0.0,
            category: AlertCategory.obstacleClose,
            urgency: 1,
            trackId: 31,
            // A centred track; a STOP with no known side would not match.
            side: HazardSide.ahead,
          ),
          now: now,
        );
        await _settle();
        now = now.add(const Duration(milliseconds: 100));

        void depth(String speechKey) => manager.handleDepthHazard(
          text: speechKey,
          speechKey: speechKey,
          priority: SpeechPriority.critical,
          pan: 0.0,
          category: AlertCategory.obstacleClose,
          now: now,
        );

        depth('generic_obstacle_stop');
        expect(runtime.arbiter.pending, isEmpty);
        expect(
          runtime.arbiter.traces.last.reason,
          'independent_p0_same_response_covered',
        );
        expect(
          runtime.arbiter.active?.hazardIds,
          containsAll(['object:31', 'depth:generic_obstacle_stop:ahead']),
        );

        depth('hazard_near_field');
        expect(runtime.arbiter.pending.single.speechKey, 'hazard_near_field');
        output.complete(output.spoken.single);
        await _settle();
        expect(output.speechKeys, [
          'generic_obstacle_stop',
          'hazard_near_field',
        ]);
        output.complete(output.spoken.last);
        await _settle();
      },
    );

    test(
      'different depth hazards bypass the shared category cooldown',
      () async {
        var now = DateTime.utc(2026, 11, 17);
        final output = _ControlledOutput();
        final runtime = _runtimeFor(output, () => now);
        final manager = managerFor(runtime);
        void hazard(String speechKey) {
          manager.handleDepthHazard(
            text: speechKey,
            speechKey: speechKey,
            priority: SpeechPriority.critical,
            pan: 0.0,
            category: AlertCategory.obstacleClose,
            now: now,
          );
        }

        hazard('hazard_stairs_down');
        await _settle();
        now = now.add(const Duration(milliseconds: 100));
        hazard('hazard_overhead');
        hazard('hazard_overhead');
        expect(runtime.arbiter.pending.single.speechKey, 'hazard_overhead');
        output.complete(output.spoken.single);
        await _settle();
        expect(output.speechKeys, ['hazard_stairs_down', 'hazard_overhead']);
        output.complete(output.spoken.last);
        await _settle();
      },
    );

    test(
      'a second very-close track is admitted while the first is repeating',
      () async {
        var now = DateTime.utc(2026, 11, 17);
        final output = _ControlledOutput();
        final runtime = _runtimeFor(output, () => now);
        final manager = managerFor(runtime);
        Track closeTrack(int id, double cx) => Track(
          id: id,
          label: 'person',
          cx: cx,
          cy: 230,
          x1: cx - 65,
          x2: cx + 65,
          y1: 70,
          y2: 390,
          dist: 'very close',
          distM: 0.7,
          initialConf: 0.92,
        )..fastTrack = true;

        void frame(List<Track> tracks) => manager.processObjectFrame(
          tracks: tracks,
          imgW: 640,
          imgH: 480,
          now: now,
          isCalibrated: true,
          frameCount: 1,
        );

        final first = closeTrack(1, 140);
        frame([first]);
        await _settle();
        now = now.add(const Duration(milliseconds: 100));
        frame([first, closeTrack(2, 500)]);
        expect(runtime.arbiter.pending.single.replaceKey, 'object:2');
        output.complete(output.spoken.single);
        await _settle();
        expect(runtime.arbiter.active?.replaceKey, 'object:2');
        expect(output.spoken, hasLength(2));
        output.complete(output.spoken.last);
        await _settle();
      },
    );
  });
}

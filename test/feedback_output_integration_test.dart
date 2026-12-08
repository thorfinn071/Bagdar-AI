import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/camera/fall_countdown_controller.dart';
import 'package:bagdar/core/core_health_coordinator.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/camera/sos_ui_state.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/safety/alerts/alert_arbiter.dart';
import 'package:bagdar/safety/alerts/bagdar_feedback_output.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/safety/alerts/feedback_dispatcher.dart';
import 'package:bagdar/safety/alerts/haptic_policy.dart';
import 'package:bagdar/safety/planning/safety_action.dart';
import 'package:bagdar/safety/runtime/safety_feedback_runtime.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/haptic_service.dart';
import 'package:bagdar/services/native_tts_bridge.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/services/sos_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/services/voice_command_service.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibration/vibration.dart';

class _AudioFocus implements AudioSession {
  final activations = <bool>[];
  final interruptions = StreamController<AudioInterruptionEvent>.broadcast(
    sync: true,
  );
  final noisy = StreamController<void>.broadcast(sync: true);
  bool grantFocus = true;

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      interruptions.stream;

  @override
  Stream<void> get becomingNoisyEventStream => noisy.stream;

  void pause() => interruptions.add(
    AudioInterruptionEvent(true, AudioInterruptionType.pause),
  );

  void resume() => interruptions.add(
    AudioInterruptionEvent(false, AudioInterruptionType.pause),
  );

  @override
  Future<bool> setActive(
    bool active, {
    AVAudioSessionSetActiveOptions? avAudioSessionSetActiveOptions,
    AndroidAudioFocusGainType? androidAudioFocusGainType,
    AndroidAudioAttributes? androidAudioAttributes,
    bool? androidWillPauseWhenDucked,
    AudioSessionConfiguration fallbackConfiguration =
        const AudioSessionConfiguration.music(),
  }) async {
    activations.add(active);
    return active && grantFocus;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Vibration extends VibrationPlatform {
  Completer<void>? cancelGate;
  int requests = 0;
  int cancellations = 0;

  @override
  Future<bool> hasVibrator() async => true;

  @override
  Future<bool> hasAmplitudeControl() async => false;

  @override
  Future<void> vibrate({
    int duration = 500,
    List<int> pattern = const [],
    int repeat = -1,
    List<int> intensities = const [],
    int amplitude = -1,
  }) async {
    requests++;
  }

  @override
  Future<void> cancel() async {
    cancellations++;
    await cancelGate?.future;
  }
}

class _Earcon extends EarconService {
  final played = <FeedbackEarcon>[];

  @override
  bool get isReady => true;

  @override
  Future<bool> playFeedback(FeedbackEarcon feedback) async {
    played.add(feedback);
    return true;
  }
}

FeedbackCommand _obstacle(
  DateTime now,
  String id, {
  bool critical = false,
  bool vibrate = false,
  Duration ttl = const Duration(seconds: 2),
  bool Function()? isRelevant,
}) => FeedbackCommand(
  actionId: id,
  sceneRevision: 1,
  speechKey: critical ? 'generic_obstacle_stop' : 'generic_obstacle_left',
  earcon: critical ? FeedbackEarcon.stop : FeedbackEarcon.none,
  hapticPattern: critical
      ? FeedbackHapticPattern.immediateStop
      : vibrate
      ? FeedbackHapticPattern.sensingDegraded
      : FeedbackHapticPattern.none,
  priority: critical ? SafetyPriority.p0Emergency : SafetyPriority.p1Correction,
  source: FeedbackCommandSource.objectHazard,
  actionKind: critical ? SafetyActionKind.stopNow : null,
  direction: null,
  urgency: critical ? 1 : 0.7,
  canInterrupt: critical,
  replaceKey: 'object:$id',
  createdAt: now,
  expiresAt: now.add(ttl),
  ruleId: 'TEST-OBSTACLE',
  hazardIds: ['object:$id'],
  isRelevant: isRelevant,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_tts');
  late DateTime now;
  late FlutterTts bridge;
  late TtsService tts;
  late FeedbackDispatcher dispatcher;
  late BagdarFeedbackOutput output;
  late SafetyFeedbackRuntime runtime;
  late _Vibration vibration;
  late _AudioFocus focus;
  late VibrationPlatform originalVibration;
  late _Earcon earcon;
  late List<Map<dynamic, dynamic>> requests;
  late bool rejectSpeech;

  Future<void> event(String type, Map<dynamic, dynamic> request) =>
      bridge.platformCallHandler(
        MethodCall('bagdar.speechEvent', {
          'type': type,
          'requestId': request['requestId'],
        }),
      );

  void configureOutput({bool listenToAudioSession = false}) {
    tts = TtsService.forPlaybackTesting(
      tts: bridge,
      now: () => now,
      audioSession: focus,
      useRequestIds: true,
      listenToAudioSession: listenToAudioSession,
    );
    earcon = _Earcon();
    output = BagdarFeedbackOutput(
      tts: tts,
      earcon: earcon,
      hapticCapabilities: const HapticDeviceCapabilities(
        hasVibrator: true,
        hasAmplitudeControl: false,
      ),
    );
    dispatcher = FeedbackDispatcher(healthCoordinator: CoreHealthCoordinator());
    runtime = SafetyFeedbackRuntime(
      arbiter: AlertArbiter(),
      dispatcher: dispatcher,
      output: output,
      clock: () => now,
    );
  }

  void routeTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      configureOutput(listenToAudioSession: true);
      try {
        await body(tester);
      } finally {
        tts.dispose();
        await tester.pump();
      }
    });
  }

  setUp(() async {
    AppStrings.setLanguage(AppLanguage.en);
    now = DateTime.utc(2026, 11, 23, 12);
    vibration = _Vibration();
    originalVibration = VibrationPlatform.instance;
    VibrationPlatform.instance = vibration;
    HapticService.resetForTest();
    HapticService.clock = () => now;
    await HapticService.init();
    requests = [];
    rejectSpeech = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'bagdarSpeak') {
            requests.add(call.arguments as Map);
            return rejectSpeech ? 0 : 1;
          }
          return 1;
        });
    bridge = FlutterTts();
    focus = _AudioFocus();
    configureOutput();
  });

  tearDown(() async {
    await focus.interruptions.close();
    await focus.noisy.close();
    HapticService.resetForTest();
    VibrationPlatform.instance = originalVibration;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    NativeTtsBridge.debugResetInstance();
  });

  routeTest('focus recovery restarts only the interrupted critical alert', (
    tester,
  ) async {
    var speechRequests = 0;
    tts.addSpeechRequestListener(() => speechRequests++);
    final stop = _obstacle(now, 'stop', critical: true);
    runtime.submitCommand(stop, now: now);
    await tester.pump();
    final original = requests.single;
    await event('start', original);
    await tester.pump();

    focus.pause();
    await tester.pump();
    await event('complete', original);
    expect(runtime.dispatchingActionId, stop.actionId);
    expect(requests, hasLength(1));

    focus.resume();
    focus.resume();
    await tester.pump();
    expect(requests, hasLength(2));
    final replay = requests.last;
    expect(replay['requestId'], isNot(original['requestId']));
    expect(replay['text'], original['text']);
    expect(earcon.played, [FeedbackEarcon.stop]);
    expect(vibration.requests, 1);
    expect(speechRequests, 2);
    await event('complete', original);
    expect(runtime.dispatchingActionId, stop.actionId);
    await event('start', replay);
    await event('complete', replay);
    await tester.pump();
    expect(runtime.dispatchingActionId, isNull);
    expect(runtime.traces.last.reason, 'output_complete');

    focus.pause();
    focus.resume();
    await tester.pump();
    expect(requests, hasLength(2));
    await tts.stop();
  });

  routeTest('headphone loss can recover without a separate focus event', (
    tester,
  ) async {
    runtime.submitCommand(_obstacle(now, 'stop', critical: true), now: now);
    await tester.pump();
    final original = requests.single;
    await event('start', original);
    focus.noisy.add(null);
    focus.noisy.add(null);
    await tester.pump(const Duration(milliseconds: 49));
    expect(requests, hasLength(1));

    await tester.pump(const Duration(milliseconds: 1));
    expect(requests, hasLength(2));
    expect(requests.last['text'], original['text']);
    await tts.stop();
  });

  routeTest('expiry during a pause completes the receipt without replay', (
    tester,
  ) async {
    final stop = _obstacle(now, 'stop', critical: true);
    runtime.submitCommand(stop, now: now);
    await tester.pump();
    await event('start', requests.single);
    focus.pause();
    final remaining = stop.expiresAt.difference(now);
    now = now.add(remaining);
    await tester.pump(remaining);
    expect(runtime.dispatchingActionId, isNull);
    expect(runtime.traces.last.reason, 'speech_ended_early');

    focus.resume();
    await tester.pump();
    expect(requests, hasLength(1));
    await tts.stop();
  });

  routeTest('session reset discards a held alert before focus returns', (
    tester,
  ) async {
    runtime.submitCommand(_obstacle(now, 'old', critical: true), now: now);
    await tester.pump();
    await event('start', requests.single);
    focus.pause();
    await runtime.resetSession(now: now);

    focus.resume();
    await tester.pump();
    expect(requests, hasLength(1));
    expect(runtime.dispatchingActionId, isNull);
    await tts.stop();
  });

  routeTest(
    'a held alert that is no longer relevant is discarded on recovery',
    (tester) async {
      var relevant = true;
      final stop = _obstacle(
        now,
        'stop',
        critical: true,
        isRelevant: () => relevant,
      );
      runtime.submitCommand(stop, now: now);
      await tester.pump();
      await event('start', requests.single);
      focus.pause();
      relevant = false;

      focus.resume();
      await tester.pump();
      expect(requests, hasLength(1));
      expect(runtime.dispatchingActionId, isNull);
      await tts.stop();
    },
  );

  routeTest('a denied focus request cannot start a recovered alert', (
    tester,
  ) async {
    runtime.submitCommand(_obstacle(now, 'stop', critical: true), now: now);
    await tester.pump();
    await event('start', requests.single);
    focus.pause();
    focus.grantFocus = false;
    focus.resume();
    await tester.pump();
    expect(requests, hasLength(1));
    expect(runtime.dispatchingActionId, isNull);
    expect(runtime.traces.last.reason, 'speech_ended_early');
    await tts.stop();
  });

  testWidgets('native speech rejection triggers the haptic fallback', (
    tester,
  ) async {
    rejectSpeech = true;
    final result = dispatcher.dispatch(
      _obstacle(now, 'near'),
      output: output,
      now: now,
      clock: () => now,
    );
    await tester.pump();
    expect(requests, hasLength(1));
    expect(tts.playbackErrors, 1);
    final outcome = await result;
    expect(outcome.speechDelivered, isFalse);
    expect(outcome.speechCompletion, isNull);
    expect(outcome.fallbackUsed, isTrue);
    expect(vibration.requests, 1);
    await tts.stop();
  });

  testWidgets('an accepted request without start leaves time for fallback', (
    tester,
  ) async {
    final result = dispatcher.dispatch(
      _obstacle(now, 'near'),
      output: output,
      now: now,
      clock: () => now,
    );
    await tester.pump();
    expect(requests, hasLength(1));
    const startBudget = Duration(milliseconds: 1750);
    now = now.add(startBudget);
    await tester.pump(startBudget);

    final outcome = await result;
    expect(outcome.speechDelivered, isFalse);
    expect(outcome.fallbackUsed, isTrue);
    expect(vibration.requests, 1);
    await event('start', requests.single);
    expect(tts.speaking, isFalse);
    expect(focus.activations, [true, false]);
    await tts.stop();
  });

  testWidgets('a hanging vibration cancel leaves speech and earcon available', (
    tester,
  ) async {
    runtime.submitCommand(_obstacle(now, 'near', vibrate: true), now: now);
    await tester.pump();
    await event('start', requests.single);
    expect(vibration.requests, 1);

    vibration.cancelGate = Completer<void>();
    final stop = _obstacle(now, 'stop', critical: true);
    expect(runtime.submitCommand(stop, now: now).interruptCurrent, isTrue);
    await tester.pump();
    expect(vibration.cancellations, 1);
    expect(vibration.requests, 1);
    expect(earcon.played, [FeedbackEarcon.stop]);
    expect(requests.last['text'], S.get('generic_obstacle_stop'));
    await event('start', requests.last);
    await event('complete', requests.last);
    const replyTimeout = Duration(milliseconds: 250);
    now = now.add(replyTimeout);
    await tester.pump(replyTimeout);
    expect(runtime.dispatchingActionId, isNull);

    vibration.cancelGate!.complete();
    await tester.pump();
    expect(vibration.requests, 1);
    expect(
      runtime.traces.where((trace) => trace.actionId == 'stop').last.reason,
      'output_complete',
    );
    now = now.add(const Duration(seconds: 2));
    runtime.submitCommand(
      _obstacle(now, 'fresh-stop', critical: true),
      now: now,
    );
    await tester.pump();
    expect(vibration.requests, 2);
    await tts.stop();
  });

  testWidgets('countdown speech retains priority until the phrase completes', (
    tester,
  ) async {
    final controller = FallCountdownController(
      tts: tts,
      voice: VoiceCommandService(),
      sos: SosService(),
      onSafetyFeedback: (command) {
        now = command.createdAt;
        runtime.submitCommand(command, now: now);
      },
    );
    addTearDown(controller.dispose);
    controller.initForTesting(secondsLeft: 11);
    controller.processTickForTesting();
    await tester.pump();
    final countdown = requests.single;
    final countdownText = fallCountdownPhrase(10);
    expect(countdown['text'], countdownText);
    await event('start', countdown);
    await tester.pump();

    now = now.add(const Duration(milliseconds: 1200));
    final obstacle = _obstacle(now, 'stop', critical: true);
    final admission = runtime.submitCommand(obstacle, now: now);
    expect(admission.type, AlertArbiterEventType.queued);
    expect(runtime.arbiter.active?.source, FeedbackCommandSource.emergency);
    await tester.pump();
    expect(requests, hasLength(1));

    await event('complete', countdown);
    await tester.pump();
    expect(requests.map((request) => request['text']), [
      countdownText,
      S.get('generic_obstacle_stop'),
    ]);
    await tts.stop();
  });

  testWidgets('a direct critical phrase cannot barge into emergency speech', (
    tester,
  ) async {
    final emergency = _obstacle(now, 'sos', critical: true).copyWith(
      source: FeedbackCommandSource.emergency,
      speechKey: 'sos_fall_detected',
    );
    final playback = output.speak(emergency);
    await tester.pump();
    await event('start', requests.single);
    expect(await playback.started, isTrue);

    tts.say('direct critical', SpeechPriority.critical, barge: true);
    await tester.pump();
    expect(requests.single['text'], S.get('sos_fall_detected'));
    expect(tts.queueSnapshot.single.text, 'direct critical');

    await event('complete', requests.single);
    await tester.pump();
    expect(await playback.completed, isTrue);
    expect(requests.last['text'], 'direct critical');
    await tts.stop();
  });

  testWidgets('new countdown ticks and cancellation revoke old phrases', (
    tester,
  ) async {
    final commands = <FeedbackCommand>[];
    final controller = FallCountdownController(
      tts: tts,
      voice: VoiceCommandService(),
      sos: SosService(),
      onSafetyFeedback: commands.add,
    );
    addTearDown(controller.dispose);
    controller.initForTesting(secondsLeft: 4);
    controller.processTickForTesting();
    final three = commands.single;
    expect(three.isExpiredAt(three.createdAt), isFalse);

    controller.processTickForTesting();
    final two = commands.last;
    expect(two.replaceKey, three.replaceKey);
    expect(two.localizedText, isNot(three.localizedText));
    expect(three.isExpiredAt(three.createdAt), isTrue);
    expect(two.isExpiredAt(two.createdAt), isFalse);

    controller.cancel();
    expect(two.isExpiredAt(two.createdAt), isTrue);
    expect(commands.last.speechKey, 'sos_fall_cancelled');
    expect(requests, isEmpty);
  });

  testWidgets(
    'a larger distant object cannot outrank an imminent object warning',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await Settings.instance.init();
      final manager = AlertManager(
        tts: tts,
        earcon: earcon,
        spatialArbiter: runtime.arbiter,
      )..attachSafetyFeedback(runtime);
      Track track(
        int id,
        String label,
        double width,
        double height,
        String proximity,
        double distance,
      ) => Track(
        id: id,
        label: label,
        cx: 320,
        cy: 200,
        x1: 320 - width / 2,
        x2: 320 + width / 2,
        y1: 200 - height / 2,
        y2: 200 + height / 2,
        dist: proximity,
        distM: distance,
        initialConf: 0.95,
      )..nearFrameCount = 5;

      final person = track(1, 'person', 75, 85, 'very close', 1.1);
      final truck = track(2, 'truck', 340, 290, 'far', 5.0);
      manager.processObjectFrame(
        tracks: [truck, person],
        imgW: 640,
        imgH: 480,
        now: now,
        isCalibrated: false,
        frameCount: 1,
      );
      await tester.pump();
      expect(runtime.arbiter.active?.replaceKey, 'object:1');
      expect(requests.single['text'], S.get('generic_obstacle_stop'));
      await tts.stop();
    },
  );
}

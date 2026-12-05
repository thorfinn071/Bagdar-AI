// Regressions for safety audit 2026-11-12 findings H-09 (Cane ordering can
// silence a STOP) and H-14 (a critical STOP loses or misstates its side).

import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/core/core_health_coordinator.dart';
import 'package:bagdar/models/app_mode.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/safety/alerts/alert_arbiter.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/safety/alerts/feedback_dispatcher.dart';
import 'package:bagdar/safety/alerts/haptic_policy.dart';
import 'package:bagdar/safety/runtime/safety_feedback_runtime.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/motion_prealert.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/tracker/track.dart';
import 'package:bagdar/utils/alert_filter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const int _w = 640;
const int _h = 480;

class _RecordingTts extends TtsService {
  final List<({String text, SpeechPriority priority, int? trackId})> calls = [];
  _RecordingTts() : super.forTesting();

  @override
  void say(
    String text,
    SpeechPriority priority, {
    double pan = 0.0,
    int? trackId,
    String? actionId,
    String? hazardId,
    DateTime? expiresAt,
    bool barge = false,
    bool skipHaptic = false,
  }) {
    calls.add((text: text, priority: priority, trackId: trackId));
  }
}

class _RecordingOutput implements FeedbackOutputPort {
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

  final List<FeedbackCommand> spoken = [];

  @override
  SpeechPlayback speak(FeedbackCommand command) {
    spoken.add(command);
    return SpeechPlayback()..markStarted();
  }

  @override
  Future<bool> playEarcon(
    FeedbackEarcon earcon, {
    required bool Function() isCurrent,
  }) async => true;

  @override
  Future<bool> vibrate(
    HapticCue cue, {
    required bool Function() isCurrent,
  }) async => true;

  @override
  Future<void> interruptCurrent() async {}
}

Track _track(
  int id,
  String label,
  double x1,
  double y1,
  double x2,
  double y2, {
  required String dist,
  double distM = -1,
  bool approaching = false,
  DateTime? lastSpoken,
}) {
  final t =
      Track(
          id: id,
          label: label,
          cx: (x1 + x2) / 2,
          cy: (y1 + y2) / 2,
          x1: x1,
          y1: y1,
          x2: x2,
          y2: y2,
          dist: dist,
          distM: distM,
          initialConf: 0.9,
        )
        ..nearFrameCount = 5
        ..reliableFrames = 5
        ..avgConf = 0.9
        ..approaching = approaching;
  if (lastSpoken != null) t.lastSpoken = lastSpoken;
  return t;
}

final _now = DateTime(2025, 1, 1, 12);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
  });

  group('H-09 Cane ordering', () {
    List<({String text, SpeechPriority priority, int? trackId})> cane(
      List<Track> tracks,
    ) {
      final tts = _RecordingTts();
      AlertManager(tts: tts, earcon: EarconService()).processFrame(
        tracks: tracks,
        imgW: _w,
        imgH: _h,
        now: _now,
        mode: AppMode.cane,
        isCalibrated: true,
        frameCount: 1,
      );
      return tts.calls;
    }

    test(
      'a small close object outranks a large far one that is not coming',
      () {
        // The truck's class weight and size give it the higher threat score.
        final calls = cane([
          _track(1, 'truck', 60, 40, 580, 380, dist: 'far'),
          _track(2, 'person', 290, 200, 350, 320, dist: 'close'),
        ]);
        expect(calls.single.trackId, 2);
      },
    );

    test('a very close person next to a large far truck still gets STOP', () {
      final calls = cane([
        _track(1, 'truck', 60, 40, 580, 380, dist: 'far'),
        _track(2, 'person', 240, 100, 400, 460, dist: 'very close'),
      ]);
      expect(calls.single.trackId, 2);
      expect(calls.single.priority, SpeechPriority.critical);
    });

    test(
      'a second STOP-level object is not silenced by the first one pause',
      () {
        final calls = cane([
          _track(
            1,
            'person',
            240,
            100,
            400,
            460,
            dist: 'very close',
            lastSpoken: _now.subtract(const Duration(milliseconds: 50)),
          ),
          _track(2, 'person', 20, 100, 160, 460, dist: 'very close'),
        ]);
        expect(calls.single.trackId, 2);
        expect(calls.single.priority, SpeechPriority.critical);
      },
    );

    test('a less urgent object does not speak right after a STOP', () {
      final calls = cane([
        _track(
          1,
          'person',
          240,
          100,
          400,
          460,
          dist: 'very close',
          lastSpoken: _now.subtract(const Duration(milliseconds: 50)),
        ),
        _track(2, 'person', 20, 200, 120, 400, dist: 'close'),
      ]);
      expect(calls, isEmpty);
    });

    test(
      'among equally urgent objects the one blocking the way comes first',
      () {
        // The car at the side scores higher on class weight and size.
        final calls = cane([
          _track(1, 'car', 0, 100, 200, 400, dist: 'close'),
          _track(2, 'person', 290, 200, 350, 320, dist: 'close'),
        ]);
        expect(calls.single.trackId, 2);
      },
    );
  });

  group('H-14 side of a critical STOP', () {
    late _RecordingOutput output;
    late AlertManager manager;

    setUp(() {
      output = _RecordingOutput();
      final runtime = SafetyFeedbackRuntime(
        arbiter: AlertArbiter(),
        dispatcher: FeedbackDispatcher(
          healthCoordinator: CoreHealthCoordinator(),
        ),
        output: output,
        clock: () => _now,
      );
      manager = AlertManager(
        tts: TtsService.forTesting(),
        earcon: EarconService(),
        spatialArbiter: runtime.arbiter,
      )..attachSafetyFeedback(runtime);
    });

    Future<FeedbackCommand> streetStop(double x1, double x2) async {
      manager.processFrame(
        tracks: [_track(1, 'person', x1, 100, x2, 460, dist: 'very close')],
        imgW: _w,
        imgH: _h,
        now: _now,
        mode: AppMode.street,
        isCalibrated: true,
        frameCount: 1,
      );
      await Future<void>.delayed(Duration.zero);
      return output.spoken.single;
    }

    test('an obstacle wholly on the left says STOP on the left', () async {
      final command = await streetStop(10, 180);
      expect(command.speechKey, 'generic_obstacle_stop_left');
      expect(command.pan, lessThan(0));
    });

    test('an obstacle wholly on the right says STOP on the right', () async {
      final command = await streetStop(460, 630);
      expect(command.speechKey, 'generic_obstacle_stop_right');
      expect(command.pan, greaterThan(0));
    });

    test('an obstacle reaching the middle third is ahead', () async {
      // Centre at 0.29 of the width, right edge inside the middle third.
      final command = await streetStop(100, 270);
      expect(command.speechKey, 'generic_obstacle_stop');
    });

    test(
      'a hazard without a known side gets a STOP with no direction',
      () async {
        manager.submitFilteredObjectAlert(
          const AlertCandidate(
            text: 'STOP',
            priority: SpeechPriority.critical,
            pan: -0.8,
            category: AlertCategory.acousticEvent,
            urgency: 1,
          ),
          now: _now,
        );
        await Future<void>.delayed(Duration.zero);
        final command = output.spoken.single;
        expect(command.speechKey, 'generic_obstacle_stop_unplaced');
        expect(command.pan, 0.0);
      },
    );

    test('a critical motion intrusion keeps the side it was seen on', () async {
      final winner = manager.handleMotionIntrusion(
        MotionIntrusionEvent(
          side: MotionIntrusionSide.left,
          isCritical: true,
          strength: 1,
          classGuess: MotionEventClass.unknown,
          at: _now,
        ),
        text: 'STOP',
      );
      manager.submitFilteredObjectAlert(winner!, now: _now);
      await Future<void>.delayed(Duration.zero);
      expect(output.spoken.single.speechKey, 'generic_obstacle_stop_left');
    });

    test('a non-critical warning keeps its side', () async {
      manager.submitFilteredObjectAlert(
        const AlertCandidate(
          text: 'close',
          priority: SpeechPriority.warning,
          pan: 0.0,
          category: AlertCategory.obstacleClose,
          urgency: 0.7,
          trackId: 4,
          side: HazardSide.right,
        ),
        now: _now,
      );
      await Future<void>.delayed(Duration.zero);
      expect(output.spoken.single.speechKey, 'generic_obstacle_right');
    });
  });
}

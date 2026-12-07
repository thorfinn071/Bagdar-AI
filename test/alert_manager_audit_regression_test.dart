// Regressions for safety audit 2026-11-12 findings H-09 (Cane ordering can
// silence a STOP) and H-14 (a critical STOP loses or misstates its side).

import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/core/core_health_coordinator.dart';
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
  return t;
}

final _now = DateTime(2025, 1, 1, 12);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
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
      manager.processObjectFrame(
        tracks: [_track(1, 'person', x1, 100, x2, 460, dist: 'very close')],
        imgW: _w,
        imgH: _h,
        now: _now,
        isCalibrated: true,
        frameCount: 1,
      );
      await Future<void>.delayed(Duration.zero);
      return output.spoken.single;
    }

    test('an obstacle wholly on the left says STOP on the left', () async {
      final command = await streetStop(10, 180);
      expect(command.speechKey, 'object_stop_left:alert_what_person');
      expect(command.pan, lessThan(0));
    });

    test('an obstacle wholly on the right says STOP on the right', () async {
      final command = await streetStop(460, 630);
      expect(command.speechKey, 'object_stop_right:alert_what_person');
      expect(command.pan, greaterThan(0));
    });

    test('an obstacle reaching the middle third is ahead', () async {
      // Centre at 0.29 of the width, right edge inside the middle third.
      final command = await streetStop(100, 270);
      expect(command.speechKey, 'object_stop_ahead:alert_what_person');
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

import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/camera/camera_lifecycle_controller.dart';
import 'package:bagdar/services/fall_detector.dart' show MotionState;
import 'package:bagdar/services/field_logger.dart';
import 'package:bagdar/services/indoor_gate.dart';
import 'package:bagdar/services/tts_service.dart';

class _FakeHost implements CameraLifecycleHost {
  @override
  CameraController? cameraController;

  @override
  bool isCameraReady = true;

  int initCameraCalls = 0;
  int background = 0;
  int foreground = 0;
  int sessionStarts = 0;

  @override
  Future<void> initCamera() async {
    initCameraCalls++;
  }

  @override
  void onFrame(CameraImage image) {}

  @override
  void onBackgroundEntered() => background++;

  @override
  void onCameraSessionStarting() => sessionStarts++;

  @override
  void onForegroundResumed() => foreground++;
}

class _FakeController extends CameraController {
  _FakeController()
    : super(
        const CameraDescription(
          name: '0',
          lensDirection: CameraLensDirection.back,
          sensorOrientation: 90,
        ),
        ResolutionPreset.low,
      ) {
    value = value.copyWith(isInitialized: true);
  }

  Completer<void>? startGate;
  Object? startError;
  int starts = 0;
  int stops = 0;

  @override
  Future<void> startImageStream(onLatestImageAvailable onAvailable) async {
    starts++;
    if (startError case final error?) throw error;
    await startGate?.future;
  }

  @override
  Future<void> stopImageStream() async => stops++;

  // The real dispose talks to the camera platform, which tests do not have.
  @override
  // ignore: must_call_super
  Future<void> dispose() async {}
}

class _RecordingLog implements FieldLogger {
  final List<Map<String, Object?>> lifecycle = [];
  final List<String> events = [];

  @override
  void logLifecycle(String event, {String? resumeType, int? blindMs}) {
    lifecycle.add({
      'action': event,
      'resumeType': resumeType,
      'blindMs': blindMs,
    });
  }

  @override
  void log(String event, [Map<String, dynamic>? data]) => events.add(event);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('warm resume (audit H-05, L-01)', () {
    late _FakeHost host;
    late _FakeController ctrl;
    late _RecordingLog log;
    late CameraLifecycleController life;
    var nowUs = 0;

    setUp(() {
      nowUs = 0;
      ctrl = _FakeController();
      host = _FakeHost()..cameraController = ctrl;
      log = _RecordingLog();
      life = CameraLifecycleController(
        host: host,
        tts: TtsService.forTesting(),
        fieldLog: log,
        indoorGate: IndoorGate(),
        monotonicMicros: () => nowUs,
      );
      life.handleStateChange(AppLifecycleState.paused);
      expect(host.isCameraReady, isFalse);
    });

    tearDown(() => life.dispose());

    test('logs the real time until the stream restarts', () async {
      ctrl.startGate = Completer<void>();
      life.handleStateChange(AppLifecycleState.resumed);
      nowUs = 180000;
      ctrl.startGate!.complete();
      await Future<void>.delayed(Duration.zero);

      expect(host.isCameraReady, isTrue);
      expect(life.sessionGeneration, 1);
      expect(host.foreground, 1);
      expect(log.lifecycle.last, {
        'action': 'resumed',
        'resumeType': 'warm',
        'blindMs': 180,
      });
    });

    test(
      'a pause while the stream starts keeps the camera not ready',
      () async {
        ctrl.startGate = Completer<void>();
        life.handleStateChange(AppLifecycleState.resumed);
        await Future<void>.delayed(Duration.zero);
        life.handleStateChange(AppLifecycleState.paused);
        final stopsAtPause = ctrl.stops;
        ctrl.startGate!.complete();
        await Future<void>.delayed(Duration.zero);

        expect(host.isCameraReady, isFalse);
        expect(life.sessionGeneration, 0);
        expect(host.foreground, 0);
        expect(
          ctrl.stops,
          stopsAtPause + 1,
          reason: 'the late start releases the stream it opened',
        );
        expect(log.lifecycle.where((e) => e['resumeType'] == 'warm'), isEmpty);
      },
    );

    test('a failed warm start is logged apart from the cold restart', () async {
      ctrl.startError = CameraException('start', 'failed');
      life.handleStateChange(AppLifecycleState.resumed);
      nowUs = 40000;
      await Future<void>.delayed(Duration.zero);

      expect(host.initCameraCalls, 1);
      expect(host.cameraController, isNull);
      expect(log.lifecycle.map((e) => e['resumeType']).skip(1), [
        'warm_failed',
        'cold',
      ]);
    });
  });

  test('paused then resumed with no controller uses cold initCamera', () async {
    final host = _FakeHost()..isCameraReady = false;
    var motion = MotionState.running;
    final life = CameraLifecycleController(
      host: host,
      tts: TtsService.forTesting(),
      fieldLog: FieldLogger.instance,
      indoorGate: IndoorGate(),
      motionStateProvider: () => motion,
    );

    life.handleStateChange(AppLifecycleState.paused);
    expect(host.background, 1);
    expect(host.isCameraReady, isFalse);

    await Future<void>.delayed(Duration.zero);
    life.handleStateChange(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(host.foreground, 1);
    expect(host.initCameraCalls, 1);
    life.dispose();
  });
}

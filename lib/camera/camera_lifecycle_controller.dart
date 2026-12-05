import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, VoidCallback;

import '../models/speech_job.dart';
import '../models/strings.dart';
import '../services/fall_detector.dart' show MotionState;
import '../services/field_logger.dart';
import '../services/haptic_service.dart';
import '../services/indoor_gate.dart';
import '../services/tts_service.dart';

abstract class CameraLifecycleHost {
  CameraController? get cameraController;
  set cameraController(CameraController? value);

  bool get isCameraReady;
  set isCameraReady(bool value);

  Future<void> initCamera();
  void onFrame(CameraImage image);

  void onBackgroundEntered();
  void onCameraSessionStarting();
  void onForegroundResumed();
}

class CameraLifecycleController {
  static const Duration kLazyDisposeDuration = Duration(seconds: 10);
  static const Duration kReinitHeartbeatPeriod = Duration(seconds: 2);
  static const Duration kPausedWarnRepeatPeriod = Duration(seconds: 15);
  static const Duration kPausedEarconPeriod = Duration(seconds: 30);

  final CameraLifecycleHost host;
  final TtsService tts;
  final FieldLogger fieldLog;
  final IndoorGate indoorGate;
  final VoidCallback? onBackgroundVibrate;
  final MotionState Function()? motionStateProvider;
  final Future<void> Function()? onPausedWalkingEarcon;

  Timer? _lazyDisposeTimer;
  bool _streamPaused = false;
  Timer? _reinitHeartbeat;
  bool _backgroundWarned = false;
  int sessionGeneration = 0;
  Timer? _pausedRepeatTimer;
  Timer? _pausedEarconTimer;
  int _pausedRepeatCount = 0;

  /// Bumped by every pause, resume and dispose. An async resume step that
  /// finds a different value was superseded and must not publish readiness.
  int _lifecycleEpoch = 0;
  final int Function() _nowUs;

  static final Stopwatch _monotonic = Stopwatch()..start();

  CameraLifecycleController({
    required this.host,
    required this.tts,
    required this.fieldLog,
    required this.indoorGate,
    this.onBackgroundVibrate,
    this.motionStateProvider,
    this.onPausedWalkingEarcon,
    int Function()? monotonicMicros,
  }) : _nowUs = monotonicMicros ?? (() => _monotonic.elapsedMicroseconds);

  bool get backgroundWarned => _backgroundWarned;

  void handleStateChange(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _handlePaused();
    } else if (state == AppLifecycleState.resumed) {
      _handleResumed();
    }
  }

  void _handlePaused() {
    _lifecycleEpoch++;
    host.onBackgroundEntered();
    indoorGate.reset();

    final ctrl = host.cameraController;
    if (ctrl != null && ctrl.value.isInitialized && !_streamPaused) {
      try {
        ctrl.stopImageStream();
      } catch (_) {}
      _streamPaused = true;
      host.isCameraReady = false;

      _lazyDisposeTimer?.cancel();
      _lazyDisposeTimer = Timer(kLazyDisposeDuration, () {
        host.cameraController?.dispose();
        host.cameraController = null;
        _streamPaused = false;
      });
    }

    fieldLog.logLifecycle('paused');

    if (!_backgroundWarned) {
      _backgroundWarned = true;
      tts.say(S.get('lifecycle_background'), SpeechPriority.critical, pan: 0.0);
      HapticService.vibrate(const [0, 200, 100, 200, 100, 200]);
      onBackgroundVibrate?.call();
      _startPausedWalkingTimers();
    }
  }

  void _startPausedWalkingTimers() {
    _pausedRepeatCount = 0;
    _pausedRepeatTimer?.cancel();
    _pausedRepeatTimer = Timer.periodic(
      kPausedWarnRepeatPeriod,
      (_) => _firePausedRepeat(),
    );
    _pausedEarconTimer?.cancel();
    _pausedEarconTimer = Timer.periodic(
      kPausedEarconPeriod,
      (_) => _firePausedEarcon(),
    );
  }

  void _cancelPausedWalkingTimers() {
    _pausedRepeatTimer?.cancel();
    _pausedRepeatTimer = null;
    _pausedEarconTimer?.cancel();
    _pausedEarconTimer = null;
    _pausedRepeatCount = 0;
  }

  void _firePausedRepeat() {
    if (!_backgroundWarned) return;
    final motion = motionStateProvider?.call();
    // Safety audit 2026-06 fix C-5a: include running in paused warnings
    if (motion == MotionState.stationary || motion == null) return;
    _pausedRepeatCount++;
    final (pattern, intensities) = _escalatedPausedPattern(_pausedRepeatCount);
    tts.say(S.get('lifecycle_background'), SpeechPriority.critical, pan: 0.0);
    HapticService.vibrate(pattern, intensities: intensities);
    fieldLog.log('lifecycle_paused_walking_repeat', {
      'count': _pausedRepeatCount,
    });
  }

  void _firePausedEarcon() {
    if (!_backgroundWarned) return;
    final motion = motionStateProvider?.call();
    // Safety audit 2026-06 fix C-5a: include running in paused warnings
    if (motion == MotionState.stationary || motion == null) return;
    onPausedWalkingEarcon?.call();
  }

  static (List<int>, List<int>) _escalatedPausedPattern(int repeat) {
    if (repeat <= 1) {
      return (
        const [0, 220, 100, 220, 100, 220],
        const [0, 200, 0, 200, 0, 200],
      );
    }
    if (repeat == 2) {
      return (
        const [0, 250, 90, 250, 90, 250, 90, 250],
        const [0, 230, 0, 230, 0, 230, 0, 230],
      );
    }
    return (
      const [0, 280, 80, 280, 80, 280, 80, 280, 80, 280],
      const [0, 255, 0, 255, 0, 255, 0, 255, 0, 255],
    );
  }

  // Safety audit 2026-06 fix A-7: made async so startImageStream errors are caught
  Future<void> _handleResumed() async {
    final epoch = ++_lifecycleEpoch;
    final resumedAtUs = _nowUs();
    int sinceResumeMs() => (_nowUs() - resumedAtUs) ~/ 1000;
    _cancelPausedWalkingTimers();
    if (_backgroundWarned) {
      _backgroundWarned = false;
      tts.say(S.get('lifecycle_resumed'), SpeechPriority.info, pan: 0.0);
    }

    _lazyDisposeTimer?.cancel();
    _lazyDisposeTimer = null;

    final ctrl = host.cameraController;
    if (ctrl != null && ctrl.value.isInitialized && _streamPaused) {
      _streamPaused = false;
      var firstFrameSeen = false;
      void onFrame(CameraImage image) {
        if (!firstFrameSeen) {
          firstFrameSeen = true;
          if (epoch == _lifecycleEpoch) {
            fieldLog.log('lifecycle_first_frame', {
              'resumeType': 'warm',
              'sinceResumeMs': sinceResumeMs(),
            });
          }
        }
        host.onFrame(image);
      }

      try {
        // Establish the new generation before the first resumed callback.
        host.onCameraSessionStarting();
        // Safety audit 2026-06 fix A-7: await the Future to catch async errors
        await ctrl.startImageStream(onFrame);
      } catch (error) {
        if (epoch != _lifecycleEpoch) return;
        fieldLog.logLifecycle(
          'resumed',
          resumeType: 'warm_failed',
          blindMs: sinceResumeMs(),
        );
        // The warm stream could not start: a cold restart follows.
        host.cameraController?.dispose();
        host.cameraController = null;
        fieldLog.logLifecycle('resumed', resumeType: 'cold');
        unawaited(host.initCamera());
        host.onForegroundResumed();
        return;
      }
      if (epoch != _lifecycleEpoch) {
        // Paused or disposed while the stream was starting. That transition
        // already owns readiness; only release the stream this step started.
        if (_streamPaused && identical(host.cameraController, ctrl)) {
          try {
            await ctrl.stopImageStream();
          } catch (_) {}
        }
        return;
      }
      host.isCameraReady = true;
      sessionGeneration += 1;
      // Time from resume until frames were requested again; the first frame
      // itself is logged separately as lifecycle_first_frame.
      fieldLog.logLifecycle(
        'resumed',
        resumeType: 'warm',
        blindMs: sinceResumeMs(),
      );
    } else if (ctrl == null || !ctrl.value.isInitialized) {
      _streamPaused = false;
      tts.say(S.alert('camera_reinit'), SpeechPriority.warning, pan: 0.0);
      _reinitHeartbeat?.cancel();
      _reinitHeartbeat = Timer.periodic(
        kReinitHeartbeatPeriod,
        (_) => HapticService.vibrate(const [0, 60]),
      );
      fieldLog.logLifecycle('resumed', resumeType: 'cold');
      unawaited(host.initCamera());
    }
    host.onForegroundResumed();
  }

  void cancelReinitHeartbeat() {
    if (_reinitHeartbeat == null) return;
    _reinitHeartbeat?.cancel();
    _reinitHeartbeat = null;
  }

  void dispose() {
    _lifecycleEpoch++;
    _lazyDisposeTimer?.cancel();
    _lazyDisposeTimer = null;
    _reinitHeartbeat?.cancel();
    _reinitHeartbeat = null;
    _cancelPausedWalkingTimers();
  }
}

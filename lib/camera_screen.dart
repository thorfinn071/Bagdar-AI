import 'dart:async';
import 'dart:ui' show FrameTiming;

import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:flutter_native_contact_picker/flutter_native_contact_picker.dart';

import 'core/core_feature_policy.dart';
import 'core/core_health_coordinator.dart';
import 'features/onboarding_v2/bagdar_product_copy.dart';
import 'models/strings.dart';
import 'models/speech_job.dart';
import 'models/constants.dart';
import 'models/frame_packet.dart';
import 'services/settings_service.dart';
import 'models/a11y_prefs.dart';
import 'models/spoken_numbers.dart';
import 'services/thermal_monitor.dart';
import 'services/haptic_service.dart';
import 'services/earcon_service.dart';
import 'services/navigation_service.dart' show NavState;
import 'models/nav_models.dart';
import 'tracker/track.dart';
import 'tracker/tracker.dart' show isVehicle;
import 'widgets/status_panel.dart';
import 'widgets/track_painter.dart';
import 'widgets/camera_controls_sheet.dart';
import 'widgets/quick_shelf.dart';
import 'widgets/inspection_surface.dart';
import 'widgets/inspection_voice_panel.dart';
import 'widgets/voice_settings_dialog.dart';
import 'services/voice/voice_settings_coordinator.dart';
import 'services/voice/native_voice_settings_gateway.dart';
import 'services/voice/inspection_voice_coordinator.dart';
import 'services/voice/vosk_wake_word_input.dart';
import 'services/voice/wake_word_probe.dart';
import 'widgets/wake_word_probe_panel.dart';
import 'services/voice/inspection_voice_commands.dart';
import 'services/voice/on_device_voice_input.dart';
import 'services/voice_command_service.dart' show VoiceCommand;
import 'widgets/sos_contact_dialog.dart';
import 'widgets/sos_controls.dart';
import 'services/sos_service.dart';
import 'services/fall_countdown_notification.dart';
import 'widgets/inspection_utility_routes.dart';
import 'camera/alert_phrases.dart';
import 'camera/inspection_system_status.dart';
import 'camera/ocr_read_session.dart';
import 'camera/inspection_observation_warnings.dart';
import 'widgets/a11y/voice_layer.dart';
import 'viewmodels/camera_view_model.dart';
import 'services/model_service.dart';
import 'services/battery_monitor.dart';
import 'services/device_capability.dart';
import 'services/depth_provider.dart';
import 'services/motion_prealert.dart'
    show MotionIntrusionEvent, MotionIntrusionSide;
import 'services/traffic_light_analyzer.dart' show TrafficLightKind;
import 'utils/blur_detector.dart';
import 'utils/alert_filter.dart';
import 'utils/depth_hazard.dart';
import 'utils/distance_utils.dart';
import 'services/fall_detector.dart' show MotionState;
import 'models/tts_engine.dart' show KkTtsEngine;
import 'services/feature_usage_tracker.dart';
import 'services/field_logger.dart';
import 'services/indoor_gate.dart';
import 'services/orientation_service.dart' show DevicePitch;
import 'services/misalignment_watchdog.dart';
import 'services/phone_abandoned_detector.dart';
import 'camera/frame_quality_guard.dart';
import 'camera/depth_pipeline_controller.dart';
import 'camera/yolo_detection.dart';
import 'camera/yuv420_frame.dart';
import 'camera/inspection_scene_status.dart';
import 'camera/stall_watchdog.dart';
import 'camera/fall_countdown_controller.dart';
import 'camera/sos_ui_state.dart';
import 'camera/voice_command_dispatcher.dart';
import 'camera/camera_lifecycle_controller.dart';
import 'camera/camera_controller_lease.dart';
import 'camera/camera_capture_profile.dart';
import 'camera/camera_resolution_trial.dart';
import 'safety/world/local_scene_snapshot.dart';
import 'safety/alerts/alert_cues.dart';
import 'safety/alerts/feedback_command.dart';
import 'safety/planning/safety_action.dart';
import 'services/scene_narrator.dart';
import 'gesture_tutorial_screen.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

import 'models/language_pack.dart';
import 'screens/language_packs_screen.dart';
import 'screens/settings_qr_export_screen.dart';
import 'screens/settings_qr_import_screen.dart';
import 'services/language_pack_manager.dart';
import 'theme/bagdar_theme.dart';
import 'theme/bagdar_tokens.dart';

import 'core/performance/perception_performance.dart';
import 'core/performance/observation_freshness.dart';
import 'core/performance/perception_scheduler.dart';
import 'core/performance/feedback_delivery_performance.dart';
import 'services/ncnn_depth_provider.dart';
import 'core/simulation_build.dart';
import 'simulation/simulation_bundle.dart';
import 'simulation/simulation_session.dart';
import 'package:crypto/crypto.dart';

class AiCameraScreen extends StatefulWidget {
  final SimulationSession? simulation;
  final bool simulationAutoClose;
  final bool managedInspection;
  const AiCameraScreen({
    super.key,
    this.simulation,
    this.simulationAutoClose = false,
    this.managedInspection = false,
  });

  @override
  State<AiCameraScreen> createState() => _AiCameraScreenState();
}

class _AiCameraScreenState extends State<AiCameraScreen>
    with WidgetsBindingObserver
    implements CameraLifecycleHost {
  late final CameraViewModel _vm;
  CameraController? _controller;
  bool _isCameraReady = false;
  final PerceptionScheduler _perceptionScheduler = PerceptionScheduler();
  bool get _isDetecting => _perceptionScheduler.isBusy(PerceptionLane.yolo);

  final ModelService _models = ModelService.instance;
  final FieldLogger _fieldLog = FieldLogger.instance;
  ({int width, int height})? _cameraFrameSize;

  bool _useGpu = false;
  int _numThreads = 2;

  Duration _detectInterval = const Duration(milliseconds: 140);
  int? _lastDetectStartUs;
  int? _lastDepthStartUs;
  final Stopwatch _observationClock = Stopwatch()..start();
  final DateTime _cadenceEpoch = DateTime.now();
  late final _observations = ObservationFreshness(
    () => _observationClock.elapsedMicroseconds,
  );
  late final _observationWarnings = InspectionObservationWarnings(
    _observations,
  );
  ({Duration? interval, String? reason})? _scheduledDepth;
  DepthProvider? _observationDepthProvider;
  DepthTier? _observationDepthTier;
  int _depthBackendRevision = 0;
  int _observedYoloBackendRevision = 0;
  final Map<CoreComponent, ComponentHealth?> _publishedOutputHealth = {};
  DateTime _lastUiAt = DateTime.fromMillisecondsSinceEpoch(0);

  FrameTransform? _frameTransform;
  int get _imgW => _frameTransform?.uprightSize.width ?? 0;
  int get _imgH => _frameTransform?.uprightSize.height ?? 0;
  StreamSubscription<Object?>? _displayRotationSubscription;
  int? _displayRotationDegrees;
  bool _isCalibrated = false;
  bool _isCalibrating = false;
  Timer? _calibrationTimeoutTimer;
  bool _useHardwareDepthMode = false;
  final bool _exclusiveDepthTransition = false;
  late final OcrReadSession _ocrSession = OcrReadSession(
    recognize: (frame) => _vm.ocr.recognizeFromFrame(frame, stabilize: true),
    speakText: (text) => _vm.tts.say(text, SpeechPriority.info, pan: 0.0),
    onTimeout: () {
      if (!mounted) return;
      _vm.earcon.playCue(AlertCue.problem);
      HapticService.playCue(AlertCue.problem);
      _vm.tts.say(S.say('ocr_timeout'), SpeechPriority.info, pan: 0.0);
    },
    generationIsCurrent: (generation) =>
        mounted && _vm.cameraSession.accepts(generation),
    onActiveChanged: _syncCameraProfile,
  );

  /// The preset the open controller was created with; null while none is.
  ResolutionPreset? _openCameraPreset;
  bool _cameraProfileSwitching = false;
  bool _cameraProfileSyncQueued = false;
  bool _cameraInitFailureSpoken = false;
  Future<void> _cameraProfileOperation = Future<void>.value();
  CameraCaptureProfile get _wantedCameraProfile =>
      CameraCaptureProfile.forReading(reading: _ocrSession.active);
  TrafficLightColor? _lastAnnouncedLight;

  ShelfTask _shelfTask = ShelfTask.camera;
  bool _isVoiceListening = false;
  bool _exitingInspection = false;
  bool _scanPaused = false;
  bool _scanOpening = true;
  bool _scanPermissionBusy = false;
  bool _inspectionPrepared = false;
  bool _ownsModels = false;
  int _scanRevision = 0;
  Future<void> _scanOperation = Future<void>.value();
  CameraControllerLease? _managedCameraLease;
  PermissionStatus? _scanPermission;
  FeedbackCommand? _inspectionWarning;
  Timer? _inspectionWarningTimer;
  bool _scannerNeedsRetry = false;
  bool _scannerRetryBusy = false;
  bool get _canOpenInspectionUtility =>
      mounted &&
      !_exitingInspection &&
      _fallCountdown.uiState.phase == SosUiPhase.idle;
  late final InspectionUtilityRoutes _inspectionUtilities =
      InspectionUtilityRoutes(
        canOpen: () => _canOpenInspectionUtility,
        releaseVoiceInput: _interruptVoiceInputs,
      );
  bool _voiceEnqueue = false;
  VoiceSettingsCoordinator? _settingsVoice;
  WakeWordProbe? _wakeProbe;
  late final InspectionVoiceCoordinator _inspectionVoice =
      InspectionVoiceCoordinator(
        input: OnDeviceVoiceInput(),
        language: () => S.current,
        canInteract: () =>
            _canOpenInspectionUtility &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed &&
            ModalRoute.of(context)?.isCurrent == true,
        speak: _speakInspectionVoice,
        execute: _executeInspectionVoice,
        prepareInput: () => _vm.voice.releaseMicrophone(),
        isAllowed: (command) =>
            command != InspectionVoiceCommand.finish ||
            Navigator.of(context).canPop(),
        privacyNoticeHeard: () => Settings.instance.voicePrivacyNoticeHeard,
        onPrivacyNoticeHeard: () =>
            unawaited(Settings.instance.setVoicePrivacyNoticeHeard(true)),
      );

  Timer? _heartbeatTimer;
  final PerceptionPerformance _performance = PerceptionPerformance();
  late final EventLoopLagProbe _eventLoopLag = EventLoopLagProbe(
    (us) => _performance.record(PerceptionStage.eventLoopLag, us),
  );
  Timer? _spatialSafetyTickTimer;
  static const Duration _kSpatialSafetyTickPeriod = Duration(milliseconds: 250);

  Timer? _twoFingerSosTimer;
  bool _twoFingerSosArmed = false;

  final List<DateTime> _recentTaps = [];
  static const Duration _tripleTapWindow = Duration(milliseconds: 800);

  StreamSubscription<AccelerometerEvent>? _shakeSub;

  /// Connectivity listener for the onboarding "remind me when online" path.
  /// Subscribed in initState, cancelled in dispose. One-shot: fires the
  /// announcement at most once per app process via `_onlineKkPromptDone`.
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  bool _onlineKkPromptDone = false;
  final List<DateTime> _shakeSpikes = [];
  static const double _shakeMagnitudeThreshold = 25.0;
  static const Duration _shakeWindow = Duration(milliseconds: 1500);
  DateTime _lastShakeSosAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _sosContactPromptedThisSession = false;
  Timer? _nativeWatchdogTimer;

  late final FallCountdownController _fallCountdown;
  final _fallNotification = FallCountdownNotification();
  SosReadiness? _sosReadiness;
  bool? _fallNotificationsAvailable;
  int _sosReadinessRevision = 0;
  late final VoiceCommandDispatcher _voiceDispatcher;
  late final CameraLifecycleController _lifecycle;
  late final SceneNarrator _sceneNarrator;

  List<DepthHazard> _lastDepthHazards = [];
  DateTime _lastNarrationAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _kNarrationCooldown = Duration(seconds: 5);

  int _frameCount = 0;
  late FrameQualityGuard _qualityGuard;
  late final DepthPipelineController _depthController;
  final _inspectionScene = ValueNotifier<InspectionSceneStatus>(
    const InspectionSceneStatus.notChecked(),
  );
  late final StallWatchdog _stallWatchdog;

  Timer? _indoorPollTimer;
  static const Duration _kIndoorPollPeriod = Duration(seconds: 5);

  int _blurryStreak = 0;
  DateTime _lastShakeWarnAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const int _kShakeWarnStreak = 15;
  static const Duration _kShakeWarnCooldown = Duration(seconds: 6);

  DateTime _stallStartedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _initCompletedAt = DateTime.fromMillisecondsSinceEpoch(0);

  DateTime? _lastAudioRouteNoticeAt;

  final Map<FrameQualityEventType, DateTime> _lastQualityTtsAt = {};
  static const Duration _kQualityEventCooldown = Duration(seconds: 30);

  final MisalignmentWatchdog _misalignmentWatchdog = MisalignmentWatchdog();
  Timer? _misalignmentTickTimer;
  static const Duration _kMisalignmentTickInterval = Duration(seconds: 1);

  final PhoneAbandonedDetector _phoneAbandoned = PhoneAbandonedDetector();

  DateTime _lastWinterHeartbeatAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _kWinterHeartbeatInterval = Duration(seconds: 60);

  DateTime _lastWeatherDepthHeartbeatAt = DateTime.fromMillisecondsSinceEpoch(
    0,
  );
  static const Duration _kWeatherDepthHeartbeatInterval = Duration(seconds: 60);

  DateTime _lastGyroDegradedAnnounceAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _kGyroDegradedAnnounceCooldown = Duration(seconds: 60);

  bool _cameraPermissionDenied = false;
  Timer? _cameraPermissionTimer;
  Timer? _cameraInitRetryTimer;

  @override
  void initState() {
    super.initState();
    _vm = CameraViewModel(cadenceClock: _cadenceNow);
    _qualityGuard = FrameQualityGuard(weatherGate: _vm.weatherGate)
      ..setMode(scanModeActive: widget.simulation == null);
    _depthController = DepthPipelineController(vm: _vm, models: _models);
    _depthController.onPerformanceSample = (sample) {
      _performance.recordDepth(sample);
      widget.simulation?.record('depth_result', {
        'sourceTimestampUs': sample.sourceTimestampUs,
        'providerCalled': sample.providerCalled,
        'accepted': sample.accepted,
        'rejectionReason': sample.rejectionReason,
        'providerRoundTripUs': sample.providerRoundTripUs,
        'captureToDecisionUs': sample.callbackToDecisionUs,
      });
    };
    WidgetsBinding.instance.addTimingsCallback(_onUiFrameTimings);

    _depthController.onStatusChanged = _onDepthStatusChanged;
    _vm.tts.onPlaybackStarted = () => _noteOutputHealth(
      CoreComponent.alertAudio,
      ComponentState.available,
      'tts_start_observed',
    );
    _vm.tts.onPlaybackFailed = () => _noteOutputHealth(
      CoreComponent.alertAudio,
      ComponentState.unavailable,
      'tts_playback_failed',
    );
    _lifecycle = CameraLifecycleController(
      host: this,
      tts: _vm.tts,
      fieldLog: _fieldLog,
      indoorGate: _vm.indoorGate,
      motionStateProvider: () => _vm.fallDetector.motionState,
      onPausedWalkingEarcon: () => _vm.earcon.playCue(AlertCue.problem),
      onReinitHeartbeat: () => _vm.earcon.play(Earcon.heartbeat),
    );
    _stallWatchdog = StallWatchdog(
      thresholdProvider: () => _vm.throttler.stallWatchdogThreshold(),
      isActive: () => mounted && !_lifecycle.backgroundWarned && _isCameraReady,
      onStall: () {
        final now = DateTime.now();
        _stallStartedAt = now;
        final threshold = _vm.throttler.stallWatchdogThreshold();

        debugPrint(
          '[BAGDAR_STALL] onStall fired @ ${now.toIso8601String()} '
          'threshold=${threshold.inMilliseconds}ms '
          'bg=${_lifecycle.backgroundWarned} '
          'detectInterval=${_detectInterval.inMilliseconds}ms',
        );
        _fieldLog.logCameraStall(
          stalled: true,
          thresholdMs: threshold.inMilliseconds,
        );
      },
    );
    _fallCountdown = FallCountdownController(
      tts: _vm.tts,
      sos: _vm.sos,
      voice: _vm.voice,
      prepareVoiceInput: _interruptVoiceInputs,
      onCancelled: () {
        _vm.fallDetector.notifyCancelled();
        _vm.sos.cancelQueuedFollowUp();
      },
      onSosSent: () => _vm.fallDetector.notifyFallSosSent(),
      onSafetyFeedback: (command) {
        _vm.safetyFeedback.submitCommand(command, now: command.createdAt);
      },
      notification: widget.simulation == null ? _fallNotification : null,
      deliberateTapThresholdProvider: () =>
          Settings.instance.tapSensitivity.accelThresholdMps2,
    );
    _inspectionVoice.addListener(_onInspectionVoiceChanged);
    if (wakeWordProbeEnabled(
      BuildProfile.current,
      const bool.fromEnvironment('BAGDAR_WAKE_PROBE'),
    )) {
      _wakeProbe = WakeWordProbe(
        input: VoskWakeWordInput(),
        language: () => S.current,
        canInteract: () =>
            _canOpenInspectionUtility &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed &&
            ModalRoute.of(context)?.isCurrent == true,
        releaseOtherInputs: () async =>
            await _releaseOrdinaryVoiceInputs() &&
            await _vm.voice.releaseMicrophone(),
        speak: _speakInspectionVoice,
      )..addListener(_onInspectionVoiceChanged);
    }
    _vm.tts.addSpeechRequestListener(_onRuntimeSpeechRequested);
    _voiceDispatcher = VoiceCommandDispatcher(
      vm: _vm,
      fallCountdown: _fallCountdown,
      onReadTextRequested: () {
        if (!_isCameraReady && !_cameraProfileSwitching) {
          _vm.tts.say(
            S.say('ocr_camera_not_ready'),
            SpeechPriority.warning,
            pan: 0.0,
          );
          _vm.earcon.playCue(AlertCue.problem);
          HapticService.playCue(AlertCue.problem);
          return;
        }
        _ocrSession.start();
        _vm.tts.say(S.say('ocr_reading'), SpeechPriority.info, pan: 0.0);
      },
      onSosRequested: _triggerSos,
      onDescribeSceneRequested: _describeScene,
      onShowLanguagePacks: _openLanguagePacks,
    );

    _vm.addListener(() {
      if (mounted) setState(() {});
    });
    _fallCountdown.addListener(() {
      if (_fallCountdown.uiState.phase != SosUiPhase.idle) {
        _disarmTwoFingerSos();
        _shakeSpikes.clear();
        _recentTaps.clear();
        // Retire the research capture even if emergency output is haptic-only.
        unawaited(_wakeProbe?.interrupt());
        _inspectionUtilities.close();
      }
      if (mounted) setState(() {});
    });
    _vm.tracksNotifier.addListener(_onTracksUpdatedForWatchdog);
    WidgetsBinding.instance.addObserver(this);
    if (widget.simulation != null) {
      requireSimulationBuild();
      widget.simulation!.addListener(_onSimulationChanged);
      unawaited(_initSimulation());
    } else {
      unawaited(_refreshSosReadiness());
      if (widget.managedInspection) {
        _vm.safetyFeedback.onDispatch = _showInspectionWarning;
        unawaited(_startManagedInspection());
      } else {
        _initAll();
      }
      _applySosTriggerListener();
      _startConnectivityKkPromptListener();
    }
  }

  void _onSimulationChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _initSimulation() async {
    final session = widget.simulation!;
    _vm.alertMgr.onObjectAlertCandidate = (candidate, sourceTime) {
      session.record('yolo_alert_candidate', {
        'sourceTimestampUs': sourceTime.microsecondsSinceEpoch,
        'trackId': candidate.trackId,
        'category': candidate.category.name,
        'priority': candidate.priority.name,
        'pan': candidate.pan,
        'distanceM': candidate.distanceM,
      });
    };
    session.runtimeSnapshot = () => {
      'activeModelLanes': _perceptionScheduler.activeCount,
      'queuedCameraFrames': _perceptionScheduler.queuedFrames,
      'yoloBusy': _perceptionScheduler.isBusy(PerceptionLane.yolo),
      'depthBusy': _perceptionScheduler.isBusy(PerceptionLane.depth),
      'depthWorkerOwnedInputs': _models.depthProvider is NcnnDepthProvider
          ? (_models.depthProvider as NcnnDepthProvider).queuedInputs
          : null,
      'depthWorkerQueueScope':
          'Dart owner active plus newest pending, not native internal queue',
      'nativeInferenceQueue': 'not_instrumented',
    };
    // What the user would hear and feel: every command the arbiter admits.
    _vm.safetyFeedback.onDispatch = (command) =>
        session.record('feedback_dispatch', {
          'speechKey': command.speechKey,
          'priority': command.priority.name,
          'source': command.source.name,
          'ruleId': command.ruleId,
          'earcon': command.earcon.name,
          'haptic': command.hapticPattern.name,
        });
    try {
      _vm.setStatus('Симуляция: проверка кадров и загрузка штатных моделей');
      await session.prepare();
      await _vm.initSimulation(
        accelerometer: session.accelerometer,
        gyroscope: session.gyroscope,
      );
      AppStrings.setLanguage(AppLanguage.values[Settings.instance.language]);
      _numThreads = Settings.instance.numThreads;
      final depthReady = await _models.loadMidas(numThreads: _numThreads);
      if (!depthReady) {
        throw StateError(
          'Live NCNN unavailable; simulation cannot substitute a model',
        );
      }
      await _models.loadYolo(useGpu: false, numThreads: _numThreads);
      final hashes = <String, String>{};
      for (final asset in [
        'assets/yolov8n_int8.tflite',
        'assets/midas_small.ncnn.param',
        'assets/midas_small.ncnn.bin',
      ]) {
        final bytes = await rootBundle.load(asset);
        hashes[asset] = sha256
            .convert(
              bytes.buffer.asUint8List(
                bytes.offsetInBytes,
                bytes.lengthInBytes,
              ),
            )
            .toString();
      }
      session.record('models_loaded', {
        'modelHashes': hashes,
        'liveYolo': _models.yoloLoaded,
        'liveDepth': depthReady,
        'depthTier': _models.depthProvider!.tier.name,
      });
      if (!mounted || _exitingInspection) return;
      _depthController.setProviderReady(true);
      _vm.cameraSensorRotationDeg = session.sequence.rotation;
      _vm.cameraMirrored = session.sequence.mirrored;
      _initCompletedAt = DateTime.now();
      await _initCamera();
      unawaited(
        session.finished.then((_) async {
          await Future<void>.delayed(const Duration(seconds: 3));
          if (!mounted) return;
          await session.writeReport(
            extra: {
              'liveModels': true,
              'physicalDeviceValidation': 'not_run',
              'controlledWalking': 'not_run',
              'genericObstacleMode': Settings.instance.genericObstacleMode.name,
            },
          );
          if (mounted) {
            _vm.setStatus('Симуляция завершена · отчёт сохранён');
            if (widget.simulationAutoClose) Navigator.of(context).pop();
          }
        }),
      );
    } catch (error) {
      session.record('startup_error', {'error': error.toString()});
      await session.writeReport(extra: {'liveModels': false});
      if (mounted) _vm.setStatus('Ошибка симуляции: $error');
      if (mounted && widget.simulationAutoClose) Navigator.of(context).pop();
    }
  }

  void _onTracksUpdatedForWatchdog() {
    if (_vm.tracksNotifier.value.isNotEmpty) {
      _misalignmentWatchdog.noteDetection();
    }
  }

  void _misalignmentTick() {
    if (!mounted || (widget.managedInspection && !_isCameraReady)) return;
    _misalignmentWatchdog.notePitchState(_vm.orientation.state);
    _misalignmentWatchdog.noteMotionState(_vm.fallDetector.motionState);
    final result = _misalignmentWatchdog.tick();
    if (result.fireHaptic && !result.shouldAnnounce) {
      HapticService.playCue(AlertCue.problem);
    }
    if (result.shouldAnnounce) {
      _vm.submitCameraSafety(
        speechKey: result.announceKey!,
        replaceKey: 'misalignment',
        now: DateTime.now(),
        critical: result.announcePriority == SpeechPriority.critical,
        urgency: result.announcePriority == SpeechPriority.critical
            ? 0.95
            : 0.7,
      );
      _fieldLog.log('misalignment_announced', {
        'priority': result.announcePriority!.name,
        'sustained_since': _misalignmentWatchdog.sustainedSinceAt
            ?.toIso8601String(),
      });
    }
    if (CoreFeaturePolicy.current.mayInitialize(CoreFeature.phoneAbandoned)) {
      _phoneAbandonedTick();
    }
    _winterHeartbeatTick();
    _weatherDepthHeartbeatTick();
  }

  void _weatherDepthHeartbeatTick() {
    if (!_vm.weatherGate.degraded) return;

    if (_vm.fallDetector.motionState != MotionState.walking) return;

    if (widget.simulation == null) return;
    final now = DateTime.now();
    if (now.difference(_lastWeatherDepthHeartbeatAt) <
        _kWeatherDepthHeartbeatInterval) {
      return;
    }
    _lastWeatherDepthHeartbeatAt = now;
    _vm.tts.say(
      S.say('weather_depth_off_walking'),
      SpeechPriority.warning,
      pan: 0.0,
    );
    _fieldLog.log('weather_depth_heartbeat', const {});
  }

  /// Winter Mode: while weather is degraded AND winter mode is active, speak
  /// a brief "плохая видимость — аккуратно" heartbeat every 60 s. Reminds
  /// the user that degradation is sustained (not a one-shot warning) and
  /// keeps them in slow-walk mental state.
  void _winterHeartbeatTick() {
    if (!_vm.winterMode.active) return;
    if (!_vm.weatherGate.degraded) return;
    final now = DateTime.now();
    if (now.difference(_lastWinterHeartbeatAt) < _kWinterHeartbeatInterval) {
      return;
    }
    _lastWinterHeartbeatAt = now;
    _vm.tts.say(
      S.say('winter_visibility_heartbeat'),
      SpeechPriority.warning,
      pan: 0.0,
    );
    _fieldLog.log('winter_heartbeat', const {});
  }

  /// M12: detect the "phone left on a bench / table" failure mode. Pulls the
  /// already-computed signals from FallDetector and FrameQualityGuard, ticks
  /// the detector, and dispatches the resulting alert / soft heartbeat.
  void _phoneAbandonedTick() {
    if (!_vm.fallDetector.isReady ||
        _fallCountdown.active ||
        _fallCountdown.uiState.phase == SosUiPhase.sending) {
      _phoneAbandoned.reset();
      return;
    }
    _phoneAbandoned.noteMotionState(_vm.fallDetector.motionState);
    _phoneAbandoned.noteCameraFrozen(_qualityGuard.cameraFrozenWarned);

    final lumaNormal =
        !_qualityGuard.cameraBlockedWarned && !_qualityGuard.aeTransitioning;
    _phoneAbandoned.noteLumaNormal(lumaNormal);

    final result = _phoneAbandoned.tick();
    if (result.fireCriticalAlert) {
      _vm.tts.say(
        S.say(PhoneAbandonedDetector.kAnnounceKey),
        SpeechPriority.warning,
        pan: 0.0,
      );
      final pattern = result.hapticPattern;
      if (pattern != null) {
        HapticService.vibrate(pattern);
      }
      _vm.earcon.play(Earcon.problem);
      _fieldLog.log('phone_abandoned_critical', {
        'haptic_level': result.hapticEscalationLevel,
        'stationary_since': _phoneAbandoned.stationarySinceAt
            ?.toIso8601String(),
      });
    }
    if (result.fireSoftHeartbeat) {
      _vm.earcon.play(
        Earcon.heartbeat,
        volume: PhoneAbandonedDetector.kSoftHeartbeatVolume,
      );
    }
  }

  @override
  void dispose() {
    _ocrSession.dispose();
    widget.simulation?.noteHostDisposal('entered');
    widget.simulation?.removeListener(_onSimulationChanged);
    widget.simulation?.dispose();
    _settingsVoice?.dispose();
    _vm.tts.removeSpeechRequestListener(_onRuntimeSpeechRequested);
    _inspectionVoice.removeListener(_onInspectionVoiceChanged);
    _wakeProbe?.removeListener(_onInspectionVoiceChanged);
    _wakeProbe?.dispose();
    _inspectionVoice.dispose();
    _inspectionUtilities.dispose();
    widget.simulation?.noteHostDisposal('voice_and_utilities_disposed');
    _perceptionScheduler.suspend();
    _observations.suspend();
    _observationWarnings.reset();
    _eventLoopLag.stop();
    WidgetsBinding.instance.removeTimingsCallback(_onUiFrameTimings);
    _stopNativeWatchdog();
    WidgetsBinding.instance.removeObserver(this);
    _cameraPermissionTimer?.cancel();
    _cameraInitRetryTimer?.cancel();
    _stopCameraTimers();
    _stopSpatialSafetyCadence();
    _twoFingerSosTimer?.cancel();
    _tripleTapStatusTimer?.cancel();
    _shakeSub?.cancel();
    _connSub?.cancel();
    _fallCountdown.dispose();
    _stallWatchdog.stop();
    _indoorPollTimer?.cancel();
    _calibrationTimeoutTimer?.cancel();
    _vm.tracksNotifier.removeListener(_onTracksUpdatedForWatchdog);
    _inspectionWarningTimer?.cancel();
    _vm.safetyFeedback.onDispatch = null;
    _vm.sos.cancelQueuedFollowUp();
    _lifecycle.dispose();
    widget.simulation?.noteHostDisposal('timers_and_lifecycle_disposed');
    final ctrl = _controller;
    cameraController = null;
    final lease = _managedCameraLease;
    if (lease != null) {
      unawaited(lease.release());
    } else {
      ctrl?.dispose();
    }
    if (_ownsModels) unawaited(_models.dispose());
    unawaited(_fieldLog.stopSession());
    unawaited(FeatureUsageTracker.instance.flush());
    widget.simulation?.noteHostDisposal('before_view_model_dispose');
    _vm.dispose();
    widget.simulation?.noteHostDisposal('view_model_disposed');
    _inspectionScene.dispose();
    super.dispose();
    widget.simulation?.acknowledgeHostDisposal();
    widget.simulation?.noteHostDisposal('completed');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    _fallCountdown.setForeground(foreground);
    if (foreground) unawaited(_refreshSosReadiness());
    final simulation = widget.simulation;
    if (simulation != null) {
      simulation.record('lifecycle_state', {'state': state.name});
      if (state == AppLifecycleState.resumed) {
        if (_isCameraReady && !simulation.completed) {
          onCameraSessionStarting();
          simulation.start(_onFrame);
          _startSpatialSafetyCadence();
          _startCameraTimers();
        }
      } else {
        simulation.pause();
        onBackgroundEntered();
      }
      return;
    }
    if (widget.managedInspection) {
      if (state != AppLifecycleState.resumed &&
          !_scanPaused &&
          !_exitingInspection &&
          (_isCameraReady || _scanOpening)) {
        unawaited(
          _pauseManagedInspection(announce: _isCameraReady, background: true),
        );
      } else if (state == AppLifecycleState.resumed &&
          _scanPermission != null &&
          !_isCameraReady) {
        unawaited(_refreshManagedPermission());
      }
      return;
    }
    if (state != AppLifecycleState.resumed) {
      unawaited(_interruptVoiceInputs());
    }
    _lifecycle.handleStateChange(state);
  }

  @override
  CameraController? get cameraController => _controller;

  @override
  set cameraController(CameraController? value) {
    unawaited(_displayRotationSubscription?.cancel());
    _displayRotationSubscription = null;
    _displayRotationDegrees = null;
    _controller = value;
    if (value == null) {
      _openCameraPreset = null;
      return;
    }
    _displayRotationSubscription =
        const EventChannel(
          'bagdar/camera_display_rotation',
        ).receiveBroadcastStream().listen(
          (rotation) => _syncCameraOrientation(value, rotation),
          onError: (Object _) => _syncCameraOrientation(value, null),
        );
  }

  @override
  bool get isCameraReady => _isCameraReady;

  @override
  set isCameraReady(bool value) {
    if (_isCameraReady == value) return;
    if (mounted) {
      setState(() => _isCameraReady = value);
      _refreshInspectionScene(DateTime.now());
    } else {
      _isCameraReady = value;
    }
    final now = DateTime.now();
    _vm.health.note(
      component: CoreComponent.cameraSession,
      state: value ? ComponentState.available : ComponentState.unavailable,
      reasonCode: value ? 'camera_stream_started' : 'camera_stream_stopped',
      now: now,
      announce: false,
    );
    if (value) {
      _vm.health.note(
        component: CoreComponent.cameraPermission,
        state: ComponentState.available,
        reasonCode: 'camera_permission_granted',
        now: now,
        announce: false,
      );
      _startCameraTimers();
      if (widget.simulation == null) {
        _announceBattery();
        _announceThermal();
      }
    } else {
      _stopCameraTimers();
    }
  }

  @override
  Future<void> initCamera() {
    if (!_cameraProfileSwitching) return _initCamera();
    // A cold resume during a profile switch: open after the switch, and
    // only if it left no camera.
    return _cameraProfileOperation = _cameraProfileOperation.then((_) async {
      if (_controller == null && !_isCameraReady) await _initCamera();
    });
  }

  @override
  void onFrame(CameraImage image) => _onFrame(image);

  @override
  void onBackgroundEntered() {
    unawaited(_interruptVoiceInputs());
    _vm.stopDeviceMonitoring();
    _endCameraSession();
    _stopNativeWatchdog();
  }

  /// Stops perception for the open camera session, so nothing computed from
  /// its frames reaches fusion or alerts once the camera closes.
  void _endCameraSession() {
    _perceptionScheduler.suspend();
    _observations.suspend();
    _observationWarnings.reset();
    _cameraFrameSize = null;
    _lastDepthHazards = [];
    _inspectionWarningTimer?.cancel();
    _inspectionWarning = null;
    _eventLoopLag.stop();
    _stopCameraTimers();
    _stopSpatialSafetyCadence();
    _vm.endCameraSession(DateTime.now());
    _publishObservationHealth(DateTime.now(), warn: false);
    _refreshInspectionScene(DateTime.now());
    _stallWatchdog.stop();
    _indoorPollTimer?.cancel();
    _indoorPollTimer = null;
  }

  @override
  void onCameraSessionStarting() {
    _eventLoopLag.start();
    final sessionGeneration = _vm.beginCameraSession(DateTime.now());
    _perceptionScheduler.beginSession(sessionGeneration);
    _observations.beginSession(sessionGeneration);
    _observationWarnings.reset();
    _cameraFrameSize = null;
    _lastDepthHazards = [];
    _frameTransform = null;
    _vm.motionPreAlert.reset();
    _vm.updateTracks(const []);
    _lastDetectStartUs = _lastDepthStartUs = null;
    _qualityGuard = FrameQualityGuard(weatherGate: _vm.weatherGate)
      ..setMode(scanModeActive: widget.simulation == null);
    _depthController.beginSession(sessionGeneration);
    final now = DateTime.now();
    _configureObservations();
    _publishObservationHealth(now, warn: false);
    _refreshInspectionScene(DateTime.now());
  }

  @override
  void onForegroundResumed() {
    if (_isCameraReady) _eventLoopLag.start();
    _stallWatchdog.start();
    if (_isCameraReady) {
      unawaited(_vm.startDeviceMonitoring());
      _startNativeWatchdog();
      _startSpatialSafetyCadence();
      _startIndoorPoll();
    }
    // A warm resume keeps the controller; reading may have ended meanwhile.
    _syncCameraProfile();
  }

  Future<void> _loadInspectionYolo() async {
    final timer = Stopwatch()..start();
    Object? failure;
    try {
      await _models.loadYolo(
        useGpu: _useGpu,
        numThreads: _numThreads,
        thermalSeverity: _vm.throttler.effectiveSeverity,
      );
    } catch (error) {
      failure = error;
    }
    if (!mounted || _exitingInspection) return;
    _fieldLog.logModelLoad(
      model: 'yolo',
      loadMs: timer.elapsedMilliseconds,
      success: failure == null && _models.yoloLoaded,
      tier: _models.currentYoloTier.name,
      gpu: _models.yoloOnGpu,
      gpuRequested: _useGpu,
      gpuFallbackReason: _models.yoloGpuFallbackReason,
      threads: _numThreads,
      error: failure?.toString(),
    );
    if (failure == null && _vm.thermal.isReady) {
      unawaited(_models.adjustForThermal(_vm.throttler.effectiveSeverity));
    }
  }

  Future<void> _loadInspectionDepth() async {
    final timer = Stopwatch()..start();
    var ready = false;
    Object? failure;
    try {
      ready = await _models.loadMidas(numThreads: _numThreads);
    } catch (error) {
      failure = error;
    }
    if (!mounted || _exitingInspection) return;
    _fieldLog.logModelLoad(
      model: 'midas',
      loadMs: timer.elapsedMilliseconds,
      success: ready,
      tier: _models.depthProvider?.tier.name,
      threads: _numThreads,
      error: failure?.toString(),
    );
  }

  Future<void> _initAll({int? managedRevision}) async {
    try {
      _vm.tracker.ttsService = _vm.tts;

      _isCalibrated = Settings.instance.isCalibrated;
      _useGpu = Settings.instance.useGpu;
      _useHardwareDepthMode = Settings.instance.useHardwareDepthMode;
      _numThreads = Settings.instance.numThreads;
      AppStrings.setLanguage(AppLanguage.values[Settings.instance.language]);
      loadFocalLength();

      // V1.2: Announce when the user starts running to prompt them to slow down.
      _vm.onMotionStateChanged = (state) {
        if (!mounted || _exitingInspection) return;
        if (state == MotionState.running) {
          _vm.tts.say(
            S.say('running_detected'),
            SpeechPriority.warning,
            pan: 0.0,
          );
        }
      };

      _vm.setStatus(S.get('status_initializing'));
      await _vm.init();
      if (!mounted || _exitingInspection) return;
      if (widget.managedInspection) {
        final warnPitch = _vm.orientation.onPitchChanged;
        _vm.orientation.onPitchChanged = (pitch) {
          if (_isCameraReady) warnPitch?.call(pitch);
        };
      }

      final granted =
          widget.managedInspection || await _requestCameraPermission();
      if (!mounted || _exitingInspection) return;
      if (!granted) {
        if (mounted) {
          setState(() {
            _cameraPermissionDenied = true;
          });
          _speakCameraPermissionDeniedLoop();
        }
        return;
      } else {
        if (mounted) {
          setState(() {
            _cameraPermissionDenied = false;
          });
        }
      }

      // F-18: Proactive SOS Contact Check on first run
      if ((_vm.sos.contactNumber ?? '').isEmpty &&
          !Settings.instance.sosContactPrompted &&
          !widget.managedInspection &&
          !_sosContactPromptedThisSession) {
        _sosContactPromptedThisSession = true;
        await Settings.instance.setSosContactPrompted(true);
        if (!mounted || _exitingInspection) return;
        _vm.tts.say(
          S.say('sos_setup_prompt_tts'),
          SpeechPriority.info,
          pan: 0.0,
        );
        _showSosContactDialog();
      }

      if (Settings.instance.fieldLogging) {
        await DeviceCapabilityProbe.probe();
        if (!mounted || _exitingInspection) return;
        final caps = DeviceCapabilityProbe.cached;
        await _fieldLog.startSession(
          deviceModel: caps.deviceInfo.model,
          androidSdk: caps.androidSdkInt,
          depthTier: caps.bestDepthTier.name,
        );
        if (!mounted || _exitingInspection) {
          await _fieldLog.stopSession();
          return;
        }
      }

      if (!mounted || _exitingInspection) return;
      _vm.setStatus(S.get('status_camera_starting'));
      await _initCamera(managedRevision: managedRevision);
      if (!mounted || _exitingInspection) return;

      _vm.fallDetector.onFallDetected = (fallClass) =>
          _fallCountdown.start(fallClass: fallClass);
      _vm.fallDetector.onSecondFallDuringLockout = () {
        _vm.sos.queueFollowUpFall(onResult: _fallCountdown.reportFollowUp);
        _fieldLog.log('second_fall_during_lockout', {
          'pending': _vm.sos.pendingFollowUpCount,
        });
      };
      _vm.fallDetector.onStageChange = (stage, {accel, gyro, stillFrames}) {
        _fieldLog.logFallStage(
          stage,
          accel: accel,
          gyro: gyro,
          stillFrames: stillFrames,
        );
      };
      _vm.fallDetector.onGyroUnavailable = _announceGyroDegraded;
      _vm.fallDetector.onGyroAvailable = () {
        if (!mounted) return;
        _vm.health.note(
          component: CoreComponent.gyroscope,
          state: ComponentState.available,
          reasonCode: 'gyro_ok',
          now: DateTime.now(),
          announce: false,
        );
      };
      _vm.fallDetector.onAccelerometerAvailabilityChanged = (available) {
        if (!mounted) return;
        _vm.health.note(
          component: CoreComponent.accelerometer,
          state: available
              ? ComponentState.available
              : ComponentState.unavailable,
          reasonCode: available ? 'accel_ok' : 'accel_missing',
          now: DateTime.now(),
          announce: false,
        );
        if (!available && _scanHasForeground) {
          _vm.tts.say(
            S.say('fall_detector_unavailable'),
            SpeechPriority.warning,
            pan: 0.0,
          );
        }
      };
      await _vm.fallDetector.init();
      if (!mounted || _exitingInspection) return;

      _vm.tts.onKazakhVoiceMissing = () {
        _vm.tts.say(S.say('tts_fallback_ru'), SpeechPriority.warning, pan: 0.0);
      };

      _vm.tts.onAudioRouteInterrupted = () {
        _noteOutputHealth(
          CoreComponent.alertAudio,
          ComponentState.unavailable,
          'audio_route_interrupted',
        );
        final now = DateTime.now();
        final elapsed = now.difference(_initCompletedAt);
        if (elapsed < const Duration(seconds: 15)) return;
        if (CoreFeaturePolicy.current.mayInitialize(CoreFeature.sonar)) {
          unawaited(
            _vm.sonar.pauseForAudioInterruption('tts_audio_route_interrupted'),
          );
        }
        _fieldLog.logTtsEvent('audio_interrupted');
        final lastNotice = _lastAudioRouteNoticeAt;
        if (lastNotice == null ||
            now.difference(lastNotice) >= const Duration(seconds: 15)) {
          _lastAudioRouteNoticeAt = now;
          _vm.earcon.play(Earcon.problem);
        }
      };
      _vm.tts.onAudioRouteResumed = () {
        if (!mounted || _exitingInspection) return;
        _noteOutputHealth(
          CoreComponent.alertAudio,
          ComponentState.degraded,
          'audio_route_resumed_awaiting_playback',
        );
        _fieldLog.logTtsEvent('audio_resumed');
        _vm.tts.say(S.say('audio_resumed'), SpeechPriority.info, pan: 0.0);
      };
      _vm.tts.onTtsStall = () {
        _noteOutputHealth(
          CoreComponent.alertAudio,
          ComponentState.unavailable,
          'tts_stalled',
        );
        _vm.earcon.playCue(AlertCue.problem);
        HapticService.playCue(AlertCue.problem, urgent: true);
        _fieldLog.logTtsEvent('tts_stall');
        try {
          const MethodChannel('bagdar/watchdog').invokeMethod('ping');
        } catch (_) {}
      };

      _vm.tts.onTtsUnavailable = () {
        _noteOutputHealth(
          CoreComponent.alertAudio,
          ComponentState.unavailable,
          'tts_unavailable',
        );
        try {
          _vm.earcon.play(Earcon.problem);
        } catch (_) {}
        _fieldLog.logTtsEvent('tts_unavailable');

        unawaited(_vm.tts.init());
      };

      // Legacy ASR belongs only to the unchanged fall cancellation/escalation
      // contract. Late ordinary/navigation results cannot execute in Core.
      _vm.voice.onCommand = (command) {
        if (_fallCountdown.active &&
            (command == VoiceCommand.cancelFall ||
                command == VoiceCommand.sos)) {
          _voiceDispatcher.handleCommand(command);
        }
      };
      _vm.voice.onNavCommand = null;
      _vm.voice.onListeningStateChanged = (listening) {
        if (mounted) {
          setState(() => _isVoiceListening = listening);
        }
        if (listening) {
          _vm.awm.pause();
        } else {
          _vm.earcon.play(Earcon.done);
          _vm.awm.resume();
        }
      };
      _vm.voice.onError = (_) {
        if (_fallCountdown.active) return;
        _vm.earcon.play(Earcon.problem);
        _vm.tts.say(
          S.say('voice_listen_error'),
          SpeechPriority.warning,
          pan: 0.0,
        );
      };

      if (!_vm.tts.languageAvailable || _vm.tts.usingEnglishFallback) {
        _vm.tts.say(S.say('tts_fallback_en'), SpeechPriority.warning, pan: 0.0);
      } else if (_vm.tts.activeKkEngine == KkTtsEngine.russianFallback) {
        _vm.tts.say(S.say('tts_fallback_ru'), SpeechPriority.warning, pan: 0.0);
      }

      final healthNow = DateTime.now();
      _vm.health.note(
        component: CoreComponent.cameraPermission,
        state: _cameraPermissionDenied
            ? ComponentState.unavailable
            : ComponentState.available,
        reasonCode: _cameraPermissionDenied ? 'denied' : 'granted',
        now: healthNow,
        announce: false,
      );
      _vm.health.note(
        component: CoreComponent.cameraSession,
        state: _isCameraReady
            ? ComponentState.available
            : ComponentState.unavailable,
        reasonCode: _isCameraReady ? 'session_ok' : 'session_failed',
        now: healthNow,
        announce: false,
      );
      _publishObservationHealth(healthNow, warn: false);
      _initCompletedAt = healthNow;
      _inspectionPrepared = true;
    } catch (e) {
      if (!mounted || _exitingInspection) return;
      _fieldLog.logError('initAll', e.toString());
      _vm.setStatus(S.get('status_start_failed'));

      try {
        _vm.tts.say(S.say('init_failed'), SpeechPriority.warning, pan: 0.0);
      } catch (_) {}
      try {
        HapticService.playCue(AlertCue.problem, urgent: true);
      } catch (_) {}
      try {
        _vm.earcon.playCue(AlertCue.problem);
      } catch (_) {}
    }
  }

  void _startCameraTimers() {
    _misalignmentTickTimer ??= Timer.periodic(
      _kMisalignmentTickInterval,
      (_) => _misalignmentTick(),
    );
    if (widget.simulation == null) {
      _heartbeatTimer ??= Timer.periodic(
        kHeartbeatInterval,
        (_) => _heartbeatTick(),
      );
      _logResources();
    }
  }

  void _stopCameraTimers() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _misalignmentTickTimer?.cancel();
    _misalignmentTickTimer = null;
  }

  /// The "still running" heartbeat, one of the two sounds outside the six
  /// alert cues (docs/bagdar-speech-policy.md). One timer serves every
  /// mode, pitch-black included, so the heartbeat is never doubled.
  void _heartbeatTick() {
    if (!mounted || !_isCameraReady || !_scanHasForeground) return;
    final now = DateTime.now();
    final lastCriticalAt = _vm.alertMgr.lastCriticalAt;
    final recentCritical =
        lastCriticalAt.millisecondsSinceEpoch != 0 &&
        now.difference(lastCriticalAt) < const Duration(seconds: 10);
    if (!recentCritical) {
      _vm.earcon.play(Earcon.heartbeat);
    }
    try {
      const MethodChannel('bagdar/watchdog').invokeMethod('ping');
    } catch (_) {}

    final performanceWindow = _performance.takeWindow();
    performanceWindow['cameraInput'] = {
      'requestedPreset': _openCameraPreset?.name,
      'generation': _vm.cameraSession.generation,
      'width': _cameraFrameSize?.width,
      'height': _cameraFrameSize?.height,
    };
    performanceWindow['observationFreshness'] = _observations.takeWindow();
    performanceWindow['observationRuntime'] = {
      'yoloLoaded': _models.yoloLoaded,
      'yoloGpu': _models.yoloOnGpu,
      'yoloGpuFallback': _models.yoloGpuFallbackReason,
      'yoloQuarantined': _models.yoloQuarantined,
      'yoloLateReplies': _models.yoloLateReplies,
      'yoloPeriodUs': _detectInterval.inMicroseconds,
      'depthTier': _models.depthProvider?.tier.name,
      'depthProviderReady': _depthController.providerReady,
      'depthPeriodUs': _scheduledDepth?.interval?.inMicroseconds,
      'depthPolicy': _scheduledDepth?.reason,
      if (_models.depthProvider case final NcnnDepthProvider ncnn)
        'depthLateReplies': ncnn.lateReplyCount,
    };
    final effFps = performanceWindow['yoloCompletionFps'] as double? ?? 0.0;
    _fieldLog.log('perception_performance_window', performanceWindow);
    _fieldLog.log(
      'feedback_delivery_window',
      FeedbackDeliveryPerformance.instance.takeWindow(),
    );
    _fieldLog.log('effective_fps', {
      'fps': (effFps * 10).round() / 10.0,
      'scope': 'completed_yolo_calls',
      'simulation': widget.simulation != null,
      'thermal': _vm.thermal.severity.name,
      'completions': (performanceWindow['counts'] as Map)['yoloCompleted'],
    });

    _logResources();
  }

  Timer? _tripleTapStatusTimer;

  void _handleTap() {
    FeatureUsageTracker.instance.increment(FeatureUsageKeys.gesture('tap'));
    if (_fallCountdown.active) {
      _fallCountdown.notifyTouch();
      return;
    }
    if (Settings.instance.sosTrigger == SosTrigger.tripleTap) {
      final now = DateTime.now();
      _recentTaps.removeWhere((t) => now.difference(t) > _tripleTapWindow);
      _recentTaps.add(now);
      if (_recentTaps.length >= 3) {
        _recentTaps.clear();
        _tripleTapStatusTimer?.cancel();
        _tripleTapStatusTimer = null;
        FeatureUsageTracker.instance.increment(
          FeatureUsageKeys.gesture('triple_tap'),
        );
        _triggerSos();
        return;
      }

      _tripleTapStatusTimer?.cancel();
      _tripleTapStatusTimer = Timer(_tripleTapWindow, () {
        if (!mounted) return;
        _announceQuickStatus();
      });
      return;
    }
    _announceQuickStatus();
  }

  void _announceQuickStatus() {
    if (_exitingInspection || _fallCountdown.uiState.phase != SosUiPhase.idle) {
      return;
    }
    final status = _inspectionStatus.spokenTextFor(Settings.instance.verbosity);
    final message = Settings.instance.batteryAnnounce && _vm.battery.hasReading
        ? '$status ${batteryStatusPhrase(_vm.battery.batteryLevel)}'
        : status;
    _vm.tts.say(message, SpeechPriority.info, pan: 0.0);
    HapticService.playCue(AlertCue.done);
  }

  void _applySosTriggerListener() {
    _shakeSub?.cancel();
    _shakeSub = null;
    if (Settings.instance.sosTrigger != SosTrigger.shake) return;
    _shakeSub = accelerometerEventStream(
      samplingPeriod: const Duration(milliseconds: 80),
    ).listen(_onShake, onError: (_) {});
  }

  void _onShake(AccelerometerEvent e) {
    if (_fallCountdown.uiState.phase != SosUiPhase.idle) return;
    final m = math.sqrt(e.x * e.x + e.y * e.y + e.z * e.z);
    if (m < _shakeMagnitudeThreshold) return;
    final now = DateTime.now();
    if (now.difference(_lastShakeSosAt) < const Duration(seconds: 10)) return;
    _shakeSpikes.removeWhere((t) => now.difference(t) > _shakeWindow);
    _shakeSpikes.add(now);
    if (_shakeSpikes.length >= 3) {
      _shakeSpikes.clear();
      _lastShakeSosAt = now;
      FeatureUsageTracker.instance.increment(FeatureUsageKeys.gesture('shake'));
      _triggerSos();
    }
  }

  void _triggerSos({String source = 'manual'}) async {
    if (widget.simulation != null) {
      widget.simulation!.record('external_action_blocked', {
        'action': 'sos',
        'source': source,
      });
      return;
    }
    if (!mounted) return;
    if (_fallCountdown.uiState.phase == SosUiPhase.sending) {
      return;
    }
    FeatureUsageTracker.instance.increment(FeatureUsageKeys.sosTriggered);
    _fieldLog.logSosTrigger(source);
    if (_vm.isIndoor) {
      _vm.tts.say(
        S.say('sos_indoor_warning'),
        SpeechPriority.warning,
        pan: 0.0,
      );
    }

    final result = await _fallCountdown.sendManually();
    if (!mounted) return;
    if (result != null) _fieldLog.logSosTrigger(source, result: result.name);
  }

  Future<void> _startVoiceCommand() async {
    FeatureUsageTracker.instance.increment(
      FeatureUsageKeys.gesture('long_press'),
    );
    final wake = _wakeProbe;
    if (wake != null && !await wake.interrupt()) return;
    await _inspectionVoice.start();
  }

  void _onInspectionVoiceChanged() {
    if (mounted) setState(() {});
  }

  void _onRuntimeSpeechRequested() {
    if (!_voiceEnqueue &&
        (_inspectionVoice.active ||
            (_settingsVoice?.active ?? false) ||
            (_wakeProbe?.active ?? false))) {
      unawaited(_interruptVoiceInputs());
      _vm.tts.cancelInteractionSpeech();
    }
  }

  Future<bool> _interruptVoiceInputs() async {
    final wake = _wakeProbe?.interrupt();
    final ordinaryClosed = await _releaseOrdinaryVoiceInputs();
    final wakeClosed = wake == null ? true : await wake;
    return ordinaryClosed && wakeClosed;
  }

  Future<bool> _releaseOrdinaryVoiceInputs() async {
    // Invalidate both synchronously, then await teardown. Emergency output
    // and countdown deadlines never wait on this Future.
    final ordinary = _inspectionVoice.interrupt();
    final settings = _settingsVoice?.interrupt();
    final ordinaryClosed = await ordinary;
    final settingsClosed = settings == null ? true : await settings;
    return ordinaryClosed && settingsClosed;
  }

  void _openVoiceSettings({bool autoStart = false}) {
    unawaited(
      _inspectionUtilities.open(
        context,
        builder: (_) => VoiceSettingsDialog(
          autoStart: autoStart,
          screenCurtain: _vm.isPitchBlack,
          createController: (routeCanInteract) {
            final controller = VoiceSettingsCoordinator(
              input: OnDeviceVoiceInput(),
              gateway: NativeVoiceSettingsGateway(
                settings: Settings.instance,
                tts: _vm.tts,
                earconEnabled: () => _vm.earcon.isEnabled,
              ),
              language: () => S.current,
              canInteract: () =>
                  _canOpenInspectionUtility && routeCanInteract(),
              speak: _speakInspectionVoice,
              prepareInput: () => _vm.voice.releaseMicrophone(),
            );
            _settingsVoice = controller;
            return controller;
          },
          onDisposed: (controller) {
            if (identical(_settingsVoice, controller)) _settingsVoice = null;
          },
        ),
      ),
    );
  }

  Future<bool> _speakInspectionVoice(String text) async {
    bool voiceReady() =>
        _vm.tts.isReady &&
        _vm.tts.languageAvailable &&
        !_vm.tts.usingEnglishFallback &&
        !(S.current == AppLanguage.kk &&
            _vm.tts.activeKkEngine == KkTtsEngine.russianFallback);
    if (!voiceReady()) return false;
    // Ordinary interaction never barges into the safety queue.
    late final Future<bool> playback;
    _voiceEnqueue = true;
    try {
      playback = _vm.tts.speakInteraction(text);
    } finally {
      _voiceEnqueue = false;
    }
    return await playback && mounted && voiceReady();
  }

  Future<String?> _executeInspectionVoice(
    InspectionVoiceCommand command,
  ) async {
    switch (command) {
      case InspectionVoiceCommand.status:
        return _inspectionStatus.spokenTextFor(Settings.instance.verbosity);
      case InspectionVoiceCommand.slower:
      case InspectionVoiceCommand.faster:
        final delta = command == InspectionVoiceCommand.slower ? -.1 : .1;
        final rate = (Settings.instance.speechRate + delta).clamp(
          kSpeechRateMin,
          kSpeechRateMax,
        );
        await Settings.instance.setSpeechRate(rate);
        await _vm.tts.setUserRate(Settings.instance.speechRate);
        return inspectionVoiceText(
          command == InspectionVoiceCommand.slower
              ? InspectionVoiceCopy.slower
              : InspectionVoiceCopy.faster,
          S.current,
        );
      case InspectionVoiceCommand.settings:
        _openVoiceSettings(autoStart: true);
        return null;
      case InspectionVoiceCommand.finish:
        await _finishInspection();
        return null;
      case InspectionVoiceCommand.help:
      case InspectionVoiceCommand.repeat:
      case InspectionVoiceCommand.micOff:
        return null;
    }
  }

  /// Quick Shelf is hidden when the camera surface needs to stay
  /// visually empty: pitch-black UI (blind-user mode), an active
  /// fall countdown that already covers the screen, or while
  /// turn-by-turn navigation owns the layout.
  bool _shouldShowShelf() {
    if (_vm.isPitchBlack) return false;
    if (_fallCountdown.active) return false;
    if (_vm.nav.state != NavState.idle) return false;
    return true;
  }

  void _onShelfTaskSelected(ShelfTask task) {
    FeatureUsageTracker.instance.increment(
      FeatureUsageKeys.gesture('shelf_${task.name}'),
    );
    HapticService.playCue(AlertCue.done);
    setState(() => _shelfTask = task);
    switch (task) {
      case ShelfTask.camera:
        _ocrSession.cancel();
        break;
      case ShelfTask.read:
        _ocrSession.start();
        _vm.tts.say(S.say('shelf_read_started'), SpeechPriority.info, pan: 0.0);
        break;
      case ShelfTask.navigate:
        _vm.tts.say(
          S.say('shelf_navigate_started'),
          SpeechPriority.warning,
          pan: 0.0,
          barge: true,
        );
        unawaited(_startVoiceCommand());
        break;
    }
  }

  Future<void> _pollIndoorState() async {
    if (!mounted) return;
    Position? pos;
    try {
      pos = await Geolocator.getLastKnownPosition();
    } catch (_) {
      pos = null;
    }
    if (!mounted) return;
    final now = DateTime.now();
    final accuracyM = pos?.accuracy;
    final ageSec = pos == null ? null : now.difference(pos.timestamp).inSeconds;
    final transition = _vm.indoorGate.feed(
      gpsAccuracyM: accuracyM,
      gpsAgeSec: ageSec,
      motion: _vm.fallDetector.motionState,
      now: now,
    );
    if (transition != IndoorTransition.none) {
      _fieldLog.logIndoorGate(transition.name, gpsAccuracy: accuracyM);
    }
    _vm.applyIndoorTransition(transition);
  }

  void _startIndoorPoll() {
    _indoorPollTimer?.cancel();
    _indoorPollTimer = Timer.periodic(
      _kIndoorPollPeriod,
      (_) => _pollIndoorState(),
    );
  }

  bool _qualityCooldownOk(FrameQualityEventType type, DateTime now) {
    final last = _lastQualityTtsAt[type];
    if (last != null && now.difference(last) < _kQualityEventCooldown) {
      return false;
    }
    _lastQualityTtsAt[type] = now;
    return true;
  }

  /// Announces the degraded-accuracy fall-detection profile (gyroscope
  /// unavailable) with a 60 s cooldown so a flaky gyro stream does not spam
  /// the user. Critical: without this the user believes full fall detection
  /// is active when rotational confirmation is actually off.
  void _announceGyroDegraded() {
    if (!mounted) return;
    final now = DateTime.now();
    _vm.health.note(
      component: CoreComponent.gyroscope,
      state: ComponentState.degraded,
      reasonCode: 'gyro_unavailable',
      now: now,
      announce: false,
    );
    if (!_vm.fallDetector.isReady ||
        !_scanHasForeground ||
        now.difference(_lastGyroDegradedAnnounceAt) <
            _kGyroDegradedAnnounceCooldown) {
      return;
    }
    _lastGyroDegradedAnnounceAt = now;
    _fieldLog.log('gyro_unavailable', {'degraded': true});
    _vm.tts.say(
      S.say('fall_detector_degraded'),
      SpeechPriority.warning,
      pan: 0.0,
    );
  }

  void _handleQualityEvents(List<FrameQualityEvent> events) {
    final now = DateTime.now();
    for (final e in events) {
      switch (e.type) {
        case FrameQualityEventType.aeTransitionStarted:
          _fieldLog.logAeTransition(started: true);
          break;
        case FrameQualityEventType.aeTransitionEnded:
          _fieldLog.logAeTransition(started: false, frames: e.frames);
          break;
        case FrameQualityEventType.weatherDegraded:
          _fieldLog.logWeatherGate(
            'degraded',
            variance: e.variance,
            avgLuma: e.avgLuminosity,
          );
          if (_qualityCooldownOk(e.type, now)) {
            _vm.submitCameraSafety(
              speechKey: 'weather_low_vis',
              replaceKey: 'visibility',
              now: now,
            );
          }
          break;
        case FrameQualityEventType.weatherRecovered:
          _fieldLog.logWeatherGate(
            'recovered',
            variance: e.variance,
            avgLuma: e.avgLuminosity,
          );
          if (_qualityCooldownOk(e.type, now)) {
            _vm.submitCameraSafety(
              speechKey: 'weather_restored',
              replaceKey: 'visibility',
              now: now,
              recovered: true,
            );
          }
          break;
        case FrameQualityEventType.cameraBlocked:
          _fieldLog.logCameraQuality('blocked');
          break;
        case FrameQualityEventType.cameraPartiallyBlocked:
          _fieldLog.logCameraQuality('partial_block');
          if (_qualityCooldownOk(e.type, now)) {
            _vm.submitCameraSafety(
              speechKey: 'camera_partial_blocked',
              replaceKey: 'lens',
              now: now,
            );
          }
          break;
        case FrameQualityEventType.dropletDetected:
          _fieldLog.logDroplet(dirtyRegions: e.dirtyRegions ?? 0, warned: true);
          if (_qualityCooldownOk(e.type, now)) {
            _vm.submitCameraSafety(
              speechKey: 'camera_droplet',
              replaceKey: 'lens',
              now: now,
              urgency: 0.4,
            );
          }
          break;
        case FrameQualityEventType.lensSmearDetected:
          _fieldLog.logCameraQuality('lens_smear');
          if (_qualityCooldownOk(e.type, now)) {
            _vm.submitCameraSafety(
              speechKey: 'camera_smear',
              replaceKey: 'lens',
              now: now,
            );
          }
          break;
        case FrameQualityEventType.cameraFrozen:
          _fieldLog.logFrozenFrame();
          break;
      }
    }
  }

  Future<bool> _requestCameraPermission() async {
    final status = await Permission.camera.request();
    if (status.isGranted) return true;
    // Every caller follows a refusal with _speakCameraPermissionDeniedLoop,
    // which says what to do; speaking here too would say it twice.
    _vm.setStatus(S.get('camera_perm_title'));
    return false;
  }

  bool _mayOpenManagedCamera(int revision) =>
      mounted &&
      !_exitingInspection &&
      !_scanPaused &&
      revision == _scanRevision &&
      _scanHasForeground;

  bool get _scanHasForeground =>
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
      AppLifecycleState.resumed;

  Future<PermissionStatus> _readManagedPermission({
    bool request = false,
  }) async {
    try {
      return request
          ? await Permission.camera.request()
          : await Permission.camera.status.timeout(const Duration(seconds: 5));
    } catch (_) {
      return PermissionStatus.restricted;
    }
  }

  void _applyManagedPermission(PermissionStatus permission) {
    if (!mounted || _exitingInspection) return;
    setState(() {
      _scanPermission = permission;
      _cameraPermissionDenied = !permission.isGranted;
    });
  }

  Future<void> _refreshManagedPermission() async {
    final revision = _scanRevision;
    final permission = await _readManagedPermission();
    if (!mounted ||
        revision != _scanRevision ||
        _scanOpening ||
        _exitingInspection) {
      return;
    }
    if (permission.isGranted && _cameraPermissionDenied) _scanPaused = true;
    _applyManagedPermission(permission);
  }

  Future<void> _startManagedInspection() {
    if (!mounted || _exitingInspection) return Future<void>.value();
    if (!_scanHasForeground) return _pauseManagedInspection();
    final revision = ++_scanRevision;
    setState(() {
      _scanOpening = true;
      _scanPaused = false;
    });
    return _scanOperation = _scanOperation.then((_) async {
      try {
        if (!_mayOpenManagedCamera(revision)) return;
        final permission = await _readManagedPermission();
        if (!_mayOpenManagedCamera(revision)) return;
        _applyManagedPermission(permission);
        if (!permission.isGranted) return;
        if (_inspectionPrepared) {
          await _initCamera(managedRevision: revision);
        } else {
          await _initAll(managedRevision: revision);
        }
      } catch (error) {
        _fieldLog.logError('inspection_start', error.toString());
      } finally {
        if (mounted && !_exitingInspection && revision == _scanRevision) {
          setState(() => _scanOpening = false);
        }
      }
    });
  }

  Future<void> _pauseManagedInspection({
    bool announce = false,
    bool background = false,
  }) {
    final revision = ++_scanRevision;
    _scanPaused = true;
    _scanOpening = false;
    _cameraPermissionTimer?.cancel();
    _cameraInitRetryTimer?.cancel();
    onBackgroundEntered();
    _vm.indoorGate.reset();
    isCameraReady = false;
    if (mounted) setState(() {});
    if (announce && background && mounted && !_exitingInspection) {
      _vm.submitCameraSafety(
        speechKey: 'inspection_background_paused',
        replaceKey: 'inspection_background',
        now: DateTime.now(),
        isRelevant: () => mounted && _scanPaused && revision == _scanRevision,
      );
    }
    return _scanOperation = _scanOperation.then((_) async {
      await _releaseCameraForExternalScanner();
      if (announce &&
          !background &&
          mounted &&
          revision == _scanRevision &&
          !_exitingInspection) {
        _speakScanState(scanPausedLabel);
      }
    });
  }

  void _speakScanState(String text) {
    if (MediaQuery.maybeOf(context)?.accessibleNavigation != true) {
      _vm.tts.say(text, SpeechPriority.info, pan: 0);
    }
  }

  Future<void> _recoverManagedPermission() async {
    if (_scanOpening || _scanPermissionBusy || _exitingInspection) return;
    setState(() => _scanPermissionBusy = true);
    try {
      if (_scanPermission?.isPermanentlyDenied == true) {
        await openAppSettings();
        return;
      }
      final permission = await _readManagedPermission(request: true);
      if (!mounted || _exitingInspection) return;
      if (permission.isGranted) _scanPaused = true;
      _applyManagedPermission(permission);
    } catch (error) {
      _fieldLog.logError('inspection_camera_settings', error.toString());
    } finally {
      if (mounted) setState(() => _scanPermissionBusy = false);
    }
  }

  InspectionScanPhase get _managedScanPhase {
    if (_cameraPermissionDenied) {
      if (_scanPermission?.isPermanentlyDenied == true) {
        return InspectionScanPhase.permissionPermanent;
      }
      if (_scanPermission?.isRestricted == true) {
        return InspectionScanPhase.permissionRestricted;
      }
      return InspectionScanPhase.permissionDenied;
    }
    if (_isCameraReady) return InspectionScanPhase.scanning;
    if (_scanPaused) return InspectionScanPhase.paused;
    if (_scanOpening) return InspectionScanPhase.starting;
    return InspectionScanPhase.cameraUnavailable;
  }

  void _showInspectionWarning(FeedbackCommand command) {
    if (!mounted ||
        !_isCameraReady ||
        _exitingInspection ||
        (command.source != FeedbackCommandSource.objectHazard &&
            command.source != FeedbackCommandSource.depthHazard) ||
        command.priority.index < SafetyPriority.p1Correction.index) {
      return;
    }
    final now = DateTime.now();
    final active = _inspectionWarning;
    if (active != null &&
        !active.isExpiredAt(now) &&
        active.priority.index > command.priority.index) {
      return;
    }
    _inspectionWarningTimer?.cancel();
    setState(() => _inspectionWarning = command);
    _inspectionWarningTimer = Timer(command.expiresAt.difference(now), () {
      if (mounted) setState(() => _inspectionWarning = null);
    });
  }

  Future<void> _initCamera({int? managedRevision}) async {
    if (!mounted || _exitingInspection) return;
    final revision = managedRevision ?? _scanRevision;
    bool canOpen() =>
        mounted &&
        !_exitingInspection &&
        (widget.simulation != null || _scanHasForeground) &&
        (!widget.managedInspection || _mayOpenManagedCamera(revision));
    if (!canOpen()) return;
    final simulation = widget.simulation;
    if (simulation != null) {
      onCameraSessionStarting();
      isCameraReady = true;
      _vm.setStatus('Симуляция · ${simulation.sequence.id}');
      final at = DateTime.now();
      for (final component in [
        CoreComponent.cameraPermission,
        CoreComponent.cameraSession,
        CoreComponent.orientation,
        CoreComponent.accelerometer,
        CoreComponent.gyroscope,
      ]) {
        _vm.health.note(
          component: component,
          state: ComponentState.available,
          reasonCode: 'synthetic_input_${component.name}',
          now: at,
          announce: false,
        );
      }
      _vm.health.note(
        component: CoreComponent.emergencySms,
        state: ComponentState.unavailable,
        reasonCode: 'disabled_in_simulation',
        now: at,
        announce: false,
      );
      _startSpatialSafetyCadence();
      simulation.start(_onFrame);
      return;
    }
    final initSw = Stopwatch()..start();
    _cameraInitFailureSpoken = false;
    CameraController? openingCamera;
    CameraControllerLease? openingLease;
    try {
      final cameras = await availableCameras().timeout(
        CameraControllerLease.discoveryTimeout,
      );
      if (!canOpen()) return;
      if (cameras.isEmpty) {
        initSw.stop();
        _fieldLog.logCameraInit(
          initMs: initSw.elapsedMilliseconds,
          success: false,
          error: 'no_cameras',
        );
        _vm.tts.say(
          S.say('camera_not_found'),
          SpeechPriority.warning,
          pan: 0.0,
        );
        HapticService.playCue(AlertCue.problem, urgent: true);
        return;
      }

      final backCameras = cameras
          .where(
            (c) =>
                c.lensDirection == CameraLensDirection.back ||
                c.lensDirection == CameraLensDirection.external,
          )
          .toList();
      if (backCameras.isEmpty) {
        initSw.stop();
        _fieldLog.logCameraInit(
          initMs: initSw.elapsedMilliseconds,
          success: false,
          error: 'no_back_camera',
        );
        _vm.tts.say(
          S.say('camera_not_found'),
          SpeechPriority.warning,
          pan: 0.0,
        );
        HapticService.playCue(AlertCue.problem, urgent: true);
        return;
      }
      final back = backCameras.first;

      final preset = _wantedCameraProfile.preset;
      CameraController createController() => CameraController(
        back,
        preset,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      final CameraController ctrl;
      if (widget.managedInspection) {
        openingLease = CameraControllerLease.tryAcquire(createController);
        if (openingLease == null) {
          _fieldLog.logCameraInit(
            initMs: initSw.elapsedMilliseconds,
            success: false,
            error: 'camera_cleanup_pending',
          );
          return;
        }
        _managedCameraLease = openingLease;
        ctrl = openingLease.controller;
      } else {
        ctrl = createController();
      }
      openingCamera = ctrl;
      final initialization = ctrl.initialize();
      if (openingLease != null) {
        await initialization.timeout(CameraControllerLease.initializeTimeout);
      } else {
        await initialization;
      }
      if (canOpen()) {
        _vm.onBatterySample = _handleBatterySample;
        _vm.thermal.onSample = _handleThermalSample;
        await _vm.startDeviceMonitoring();
      }
      if (!canOpen()) {
        if (openingLease != null) {
          await openingLease.release();
        } else {
          await ctrl.dispose();
        }
        return;
      }
      _vm.cameraMirrored = back.lensDirection == CameraLensDirection.front;
      cameraController = ctrl;
      _openCameraPreset = preset;
      if (!_ownsModels) {
        _ownsModels = true;
        unawaited(_loadInspectionDepth());
        unawaited(_loadInspectionYolo());
      }
      // Establish the generation before the callback can deliver its first
      // frame. Results from a provider call owned by an older camera are then
      // rejected before they can reach fusion or alerts.
      onCameraSessionStarting();
      await ctrl
          .startImageStream(_onFrame)
          .timeout(CameraControllerLease.streamTimeout);
      if (!canOpen()) {
        if (mounted && identical(_controller, ctrl)) {
          await _releaseCameraForExternalScanner();
        }
        return;
      }

      unawaited(_vm.tts.preClaimAudioFocus());

      if (mounted) {
        isCameraReady = true;
        _vm.setStatus(S.get('camera_started'));
        if (widget.managedInspection && !_cameraProfileSwitching) {
          _speakScanState(scanningLabel);
        }
      }
      _stallWatchdog.start();
      _startNativeWatchdog();
      _startSpatialSafetyCadence();
      _startIndoorPoll();
      initSw.stop();
      final preview = ctrl.value.previewSize;
      _fieldLog.logCameraInit(
        initMs: initSw.elapsedMilliseconds,
        success: true,
        resolution: preview != null
            ? '${preview.width.toInt()}x${preview.height.toInt()}'
            : null,
      );
      // Reading may have started or ended while this camera was opening.
      if (_openCameraPreset != _wantedCameraProfile.preset) {
        _syncCameraProfile();
      }
    } catch (e) {
      if (openingCamera != null &&
          mounted &&
          identical(_controller, openingCamera)) {
        onBackgroundEntered();
        await _releaseCameraForExternalScanner();
      } else if (openingLease != null) {
        await openingLease.release();
      } else if (openingCamera != null) {
        // Free the native camera so a retry at another preset can open it.
        try {
          await openingCamera.dispose();
        } catch (_) {}
      }
      if (!canOpen()) return;
      if (widget.managedInspection) {
        final permission = await _readManagedPermission();
        if (!canOpen()) return;
        _applyManagedPermission(permission);
        if (!permission.isGranted) return;
      }
      initSw.stop();
      _fieldLog.logCameraInit(
        initMs: initSw.elapsedMilliseconds,
        success: false,
        error: e.toString(),
      );
      _vm.setStatus(S.get('status_camera_error'));
      // A failed switch to the reading preset falls back to the navigation
      // one, which reports its own failure.
      if (_cameraProfileSwitching &&
          _wantedCameraProfile == CameraCaptureProfile.reading) {
        return;
      }
      // Safety audit 2026-06 fix: camera HAL failure must NOT be silent.
      // A blind user walking with dead detection AND hearing "system ready"
      // is a physical-harm scenario. Mirror the _initAll catch pattern:
      // critical TTS (barge) + haptic + earcon, then keep reminding.
      _cameraInitFailureSpoken = true;
      try {
        _vm.tts.say(
          S.say(
            widget.managedInspection
                ? 'observation_camera_unavailable'
                : 'camera_init_failed_critical',
          ),
          SpeechPriority.warning,
          pan: 0.0,
        );
      } catch (_) {}
      try {
        HapticService.playCue(AlertCue.problem, urgent: true);
      } catch (_) {}
      try {
        _vm.earcon.playCue(AlertCue.problem);
      } catch (_) {}
      if (mounted && !widget.managedInspection) _speakCameraInitFailedLoop();
    }
  }

  /// Reopens the camera at the preset the current task wants: reading text
  /// starts and ends a short stay at the reading preset. Queued behind any
  /// pending open or pause, so a switch never races them.
  void _syncCameraProfile() {
    if (widget.simulation != null || _cameraProfileSyncQueued) return;
    _cameraProfileSyncQueued = true;
    Future<void> run(void _) async {
      _cameraProfileSyncQueued = false;
      try {
        await _applyCameraProfile();
      } catch (error) {
        _fieldLog.logError('camera_profile_switch', error.toString());
      }
    }

    if (widget.managedInspection) {
      _scanOperation = _scanOperation.then(run);
    } else {
      _cameraProfileOperation = _cameraProfileOperation.then(run);
    }
  }

  /// Whether the camera may still be closed and reopened for [revision].
  bool _mayReopenCamera(int revision) =>
      mounted &&
      !_exitingInspection &&
      _scanHasForeground &&
      revision == _scanRevision &&
      (!widget.managedInspection || !_scanPaused);

  Future<void> _applyCameraProfile() async {
    final revision = _scanRevision;
    if (!_mayReopenCamera(revision) ||
        (widget.managedInspection && _scanOpening) ||
        !_isCameraReady ||
        _controller == null) {
      return;
    }
    final wanted = _wantedCameraProfile;
    final from = _openCameraPreset;
    if (from == wanted.preset) return;
    _fieldLog.log('camera_profile_switch', {
      'profile': wanted.name,
      'from': from?.name,
      'to': wanted.preset.name,
    });
    _cameraProfileSwitching = true;
    if (widget.managedInspection) setState(() => _scanOpening = true);
    try {
      await _reopenCamera(revision);
      if (!_isCameraReady &&
          wanted == CameraCaptureProfile.reading &&
          _mayReopenCamera(revision)) {
        // Hazard detection matters more than reading: return to the
        // navigation preset rather than leave the camera closed.
        _ocrSession.cancel();
        _vm.tts.say(S.say('ocr_camera_not_ready'), SpeechPriority.info, pan: 0);
        await _reopenCamera(revision);
      }
      if (!_isCameraReady &&
          _mayReopenCamera(revision) &&
          !_cameraInitFailureSpoken) {
        // The managed lease can refuse a reopen without an exception.
        _cameraInitFailureSpoken = true;
        _vm.tts.say(
          S.say(
            widget.managedInspection
                ? 'observation_camera_unavailable'
                : 'camera_init_failed_critical',
          ),
          SpeechPriority.warning,
          pan: 0.0,
        );
        HapticService.playCue(AlertCue.problem, urgent: true);
      }
    } finally {
      _cameraProfileSwitching = false;
      if (widget.managedInspection &&
          mounted &&
          !_exitingInspection &&
          revision == _scanRevision) {
        setState(() => _scanOpening = false);
      }
    }
  }

  Future<void> _reopenCamera(int revision) async {
    _endCameraSession();
    isCameraReady = false;
    await _releaseCameraForExternalScanner();
    if (!_mayReopenCamera(revision)) return;
    await _initCamera(
      managedRevision: widget.managedInspection ? revision : null,
    );
    if (mounted && !_isCameraReady) _vm.stopDeviceMonitoring();
    if (!widget.managedInspection &&
        mounted &&
        !_exitingInspection &&
        !_scanHasForeground) {
      // Paused while the camera opened: the lifecycle pause found no
      // controller then, so stop this one the same way now.
      _lifecycle.handleStateChange(
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.paused,
      );
    }
  }

  void _syncCameraOrientation(CameraController owner, Object? degrees) {
    if (!mounted || !identical(_controller, owner)) return;
    if (degrees is! int || degrees < 0 || degrees > 270 || degrees % 90 != 0) {
      _displayRotationDegrees = null;
      _invalidateFrameGeometry();
      return;
    }
    _displayRotationDegrees = degrees;
    final rotation = cameraBufferRotation(
      owner.description.sensorOrientation,
      degrees,
    );
    if (_vm.cameraSensorRotationDeg == rotation) return;
    _vm.cameraSensorRotationDeg = rotation;
    _invalidateFrameGeometry();
  }

  void _invalidateFrameGeometry() {
    if (_frameTransform == null) return;
    _observations.invalidateTransform();
    _frameTransform = null;
    _vm.motionPreAlert.clearFrameHistory();
    _vm.tracker.clear();
    _vm.trafficLight.reset();
    _lastAnnouncedLight = null;
    _depthController.resetFusion();
    _lastDepthHazards = [];
    _vm.updateTracks(const []);
  }

  Future<void> _onFrame(CameraImage image) async {
    if (!mounted ||
        _exclusiveDepthTransition ||
        !_perceptionScheduler.acceptsFrames(_vm.cameraSession.generation)) {
      return;
    }

    final receivedUs = _observationClock.elapsedMicroseconds;
    final receivedAt = DateTime.now();
    final now = image is SimulationImage ? image.capturedAt : receivedAt;
    final timing = CallbackFrameTiming.onClock(
      callbackTimestampUs: now.microsecondsSinceEpoch,
      receivedUs: receivedUs,
      nowUs: _observations.nowUs,
      captureTimestampUs: image is SimulationImage
          ? now.microsecondsSinceEpoch
          : null,
      captureAgeAtReceiptUs: receivedAt.difference(now).inMicroseconds,
    );
    _observations.callbackReceived(receivedUs);
    _performance.increment(PerceptionCounter.cameraCallbacks);
    // The preset is a request: CameraX picks the nearest size it supports.
    final frameSize = (width: image.width, height: image.height);
    if (_cameraFrameSize != frameSize) {
      _cameraFrameSize = frameSize;
      _fieldLog.log('camera_frame_dimensions', {
        'requestedPreset': _openCameraPreset?.name,
        'width': frameSize.width,
        'height': frameSize.height,
        'generation': _vm.cameraSession.generation,
      });
    }
    _stallWatchdog.notifyFrameArrived(now: receivedAt);
    if (_stallWatchdog.isWarned) {
      _stallWatchdog.clearWarning();
      final stallFor = receivedAt.difference(_stallStartedAt);

      debugPrint('[BAGDAR_STALL] resumed after ${stallFor.inMilliseconds}ms');
      _fieldLog.logCameraStall(
        stalled: false,
        durationMs: stallFor.inMilliseconds,
      );
      _stallStartedAt = DateTime.fromMillisecondsSinceEpoch(0);
    }
    _lifecycle.cancelReinitHeartbeat();

    _frameCount++;
    PerceptionFrameIdentity frameIdentity() => PerceptionFrameIdentity(
      generation: _vm.cameraSession.generation,
      frameNumber: _frameCount,
      width: image.width,
      height: image.height,
      rotationDegrees:
          _frameTransform?.sensorRotationDeg ?? _vm.cameraSensorRotationDeg,
      mirrored: _vm.cameraMirrored,
      timing: timing,
      transformRevision: _observations.transformRevision,
      yoloBackendRevision: _models.yoloBackendRevision,
      depthBackendRevision: _depthBackendRevision,
    );
    void noteImage(ObservationValidation validation, String reason) =>
        _observations.record(
          ObservationSource.rgb,
          frameIdentity(),
          validation,
          reason,
        );

    final frameSw = Stopwatch()..start();
    if (widget.simulation == null && _displayRotationDegrees == null) {
      noteImage(ObservationValidation.invalid, 'camera_rotation_unavailable');
      _finalizeFramePerf(now: now, frameSw: frameSw);
      return;
    }
    final Yuv420Frame yuv;
    try {
      yuv = Yuv420Frame(image);
    } on FormatException catch (error) {
      noteImage(ObservationValidation.invalid, 'camera_frame_layout');
      final diagnostic = {
        if (image is SimulationImage) 'frameId': image.sourceFrameId,
        'sourceTimestampUs': now.microsecondsSinceEpoch,
        'reason': error.message,
      };
      _fieldLog.log('yolo_frame_rejected', diagnostic);
      widget.simulation?.record('yolo_frame_rejected', diagnostic);
      _finalizeFramePerf(now: now, frameSw: frameSw);
      return;
    }
    final previous = _frameTransform;
    if (previous != null &&
        (previous.sourceSize.width != image.width ||
            previous.sourceSize.height != image.height ||
            previous.sensorRotationDeg != _vm.cameraSensorRotationDeg ||
            previous.mirrored != _vm.cameraMirrored)) {
      _invalidateFrameGeometry();
    }
    final transform = _frameTransform ??= FrameTransform.forSensor(
      sensorRotationDeg: _vm.cameraSensorRotationDeg,
      mirrored: _vm.cameraMirrored,
      sourceSize: FrameSize(image.width, image.height),
    );

    final yPlane = image.planes[0];
    final qualityReport = _qualityGuard.evaluate(
      yPlane: yPlane.bytes,
      bytesPerRow: yPlane.bytesPerRow,
      width: image.width,
      height: image.height,
      now: now,
      indoorHint: _vm.isIndoor,
    );
    _handleQualityEvents(qualityReport.events);
    _vm.tracker.weatherDegraded = qualityReport.weatherDegraded;

    // A confirmed dark or covered camera is the more specific reason: a long
    // dark period also keeps tripping the exposure-transition guard.
    final qualityRejection = _qualityGuard.cameraBlockedWarned
        ? 'camera_blocked'
        : qualityReport.aePipelineFrozen
        ? 'exposure_transition'
        : _qualityGuard.cameraFrozenWarned
        ? 'camera_frozen'
        : null;
    if (qualityRejection != null) {
      noteImage(ObservationValidation.invalid, qualityRejection);
      widget.simulation?.record('quality_skip', {
        'reason': qualityRejection,
        if (image is SimulationImage) 'frameId': image.sourceFrameId,
      });
      _performance.increment(PerceptionCounter.skippedQuality);
      // The observation warning follows the usable image state. Suppressed
      // frames feed neither motion pre-alerts nor either model.
      _finalizeFramePerf(now: now, frameSw: frameSw);
      return;
    }

    final sharpness = BlurDetector.sharpnessScore(
      yPlane.bytes,
      width: image.width,
      height: image.height,
      rowStride: yPlane.bytesPerRow,
      stride: 8,
      scale: BlurDetector.scaleFor(image.width, image.height),
    );
    if (BlurDetector.isBlurry(sharpness)) {
      noteImage(ObservationValidation.invalid, 'blur');
      widget.simulation?.record('quality_skip', {
        'reason': 'blur',
        'sharpness': sharpness,
        if (image is SimulationImage) 'frameId': image.sourceFrameId,
      });
      _performance.increment(PerceptionCounter.skippedQuality);
      _performance.increment(PerceptionCounter.skippedBlur);
      _blurryStreak++;
      if (_blurryStreak >= _kShakeWarnStreak &&
          now.difference(_lastShakeWarnAt) >= _kShakeWarnCooldown) {
        _lastShakeWarnAt = now;
        _vm.tts.say(S.say('shake_warning'), SpeechPriority.info, pan: 0.0);
      }
      final predictedTracks = _vm.tracker.predict();
      if (predictedTracks.isNotEmpty) {
        final uiNow = DateTime.now();
        if (uiNow.difference(_lastUiAt) >= _vm.throttler.uiInterval()) {
          _lastUiAt = uiNow;
          _vm.updateTracks(predictedTracks, imgW: _imgW, imgH: _imgH);
        }
      }
      _finalizeFramePerf(now: now, frameSw: frameSw);
      return;
    }
    _blurryStreak = 0;
    if (timing.ageUs < 0 ||
        timing.ageUs >= _perceptionScheduler.maximumAge.inMicroseconds) {
      noteImage(ObservationValidation.stale, 'stale_camera_frame');
      _finalizeFramePerf(now: now, frameSw: frameSw);
      return;
    }
    noteImage(ObservationValidation.usable, 'rgb_observation_ok');

    if (widget.simulation != null) {
      final event = _vm.motionPreAlert.feed(
        yuv,
        now,
        transform: transform,
        weatherDegraded: _vm.weatherGate.degraded,
        indoor: _vm.isIndoor,
        rainActive: _vm.weatherGate.degraded,
        lowLight: _vm.weatherGate.degraded,
      );
      if (event != null) {
        _handleMotionIntrusion(event);
        if (_vm.isIndoor) {
          _fieldLog.log('motion_prealert_indoor', {
            'side': event.side.name,
            'critical': event.isCritical,
            'strength': (event.strength * 100).round(),
          });
        }
      }
    }

    _vm.objectMemoryFeed(image, now);

    final depthInterval = _configureObservations();
    final shouldRunDetect = _inferenceDue(
      receivedUs,
      _lastDetectStartUs,
      _detectInterval,
    );
    final ticket = _perceptionScheduler.tryStart(
      frame: frameIdentity(),
      yoloDue: shouldRunDetect && _models.canInferYolo,
      depthDue:
          depthInterval != null &&
          _inferenceDue(receivedUs, _lastDepthStartUs, depthInterval),
    );
    _performance.record(
      PerceptionStage.callbackPreDispatch,
      frameSw.elapsedMicroseconds,
    );
    if (ticket?.lane == PerceptionLane.depth) {
      _lastDepthStartUs = _observationClock.elapsedMicroseconds;
      unawaited(
        _processDepthAnalysis(image, now, ticket: ticket!, timing: timing),
      );
    }

    if (ticket?.lane != PerceptionLane.yolo) {
      _performance.increment(
        !_models.yoloLoaded
            ? PerceptionCounter.skippedUnavailable
            : _isDetecting
            ? PerceptionCounter.skippedBusy
            : shouldRunDetect && ticket?.lane == PerceptionLane.depth
            ? PerceptionCounter.skippedStaggered
            : PerceptionCounter.skippedCadence,
      );
      final predictedTracks = _vm.tracker.predict();
      if (predictedTracks.isNotEmpty) {
        final uiNow = DateTime.now();
        if (uiNow.difference(_lastUiAt) >= _vm.throttler.uiInterval()) {
          _lastUiAt = uiNow;
          _vm.updateTracks(predictedTracks, imgW: _imgW, imgH: _imgH);
        }
      }
      _finalizeFramePerf(now: now, frameSw: frameSw);
      return;
    }

    final yoloTicket = ticket!;
    Stopwatch? yoloTimer;
    var yoloCompleted = false;
    try {
      final upright = yuv.toUpright(transform);
      // OCR gets its own slot and is never awaited here, so reading text
      // cannot delay or block the hazard detector on the same frame.
      if (_ocrSession.active &&
          _vm.fallDetector.motionState != MotionState.walking &&
          (widget.simulation != null ||
              _openCameraPreset == CameraCaptureProfile.reading.preset)) {
        _ocrSession.offer(upright, generation: yoloTicket.frame.generation);
      }
      if (!_acceptPerceptionResult(yoloTicket, beforeDispatch: true)) return;
      _lastDetectStartUs = _observationClock.elapsedMicroseconds;
      _vm.throttler.noteDetectionStarted();

      yoloTimer = Stopwatch()..start();
      _performance.increment(PerceptionCounter.yoloStarted);
      _performance.record(PerceptionStage.callbackToYoloDispatch, timing.ageUs);
      final YoloDecodeResult decoded;
      try {
        decoded = await _models.inferYolo(upright);
      } on PlatformException catch (error) {
        _handleYoloFrameError(yoloTicket, now, error.code);
        return;
      } on MissingPluginException {
        _handleYoloFrameError(yoloTicket, now, 'missing_plugin');
        return;
      } on FormatException {
        _handleYoloFrameError(yoloTicket, now, 'invalid_wire_envelope');
        return;
      }
      widget.simulation?.record('yolo_result', {
        if (image is SimulationImage) 'frameId': image.sourceFrameId,
        'sourceTimestampUs': now.microsecondsSinceEpoch,
        'detections': decoded.detections
            .map((d) => d.toDiagnosticMap())
            .toList(),
        'decodeStatus': decoded.status.name,
        'decodeRejections': decoded.rejections
            .map((r) => {'row': r.row, 'issue': r.issue.name})
            .toList(),
        'transform': transform.toDiagnosticMap(),
        'captureToResultUs': timing.ageUs,
      });
      yoloTimer.stop();
      yoloCompleted = true;
      _performance.increment(PerceptionCounter.yoloCompleted);
      _performance.record(
        PerceptionStage.yoloRoundTrip,
        yoloTimer.elapsedMicroseconds,
      );
      if (!_acceptPerceptionResult(yoloTicket)) return;
      _vm.throttler.update(yoloTimer.elapsedMicroseconds / 1000, _cadenceNow());

      // Give queued feedback callbacks a turn after the native executor
      // replies. YOLO inference itself already runs off the Dart UI isolate.
      await Future<void>.delayed(Duration.zero);
      if (!_acceptPerceptionResult(yoloTicket)) return;

      final dets = buildYoloRawDetections(
        decoded.detections,
        upright,
        lowLight: _vm.weatherGate.degraded,
      );
      final inferenceMs = yoloTimer.elapsedMilliseconds;
      if (!_acceptPerceptionResult(yoloTicket)) return;
      _recordLaneObservation(
        yoloTicket,
        decoded.complete
            ? ObservationValidation.usable
            : ObservationValidation.invalid,
        decoded.complete
            ? 'yolo_observation_ok'
            : 'yolo_decode_${decoded.status.name}',
      );
      if (!decoded.complete) {
        _depthController.clearYoloTracks();
        _fieldLog.log('yolo_decode_rejected', {
          'frame': yoloTicket.frame.frameNumber,
          'status': decoded.status.name,
          'issues': decoded.rejections.map((r) => r.issue.name).toList(),
        });
        if (dets.isEmpty) {
          _performance.increment(PerceptionCounter.yoloRejected);
          return;
        }
      }
      _performance.increment(PerceptionCounter.yoloAccepted);
      if (_isCalibrating) {
        final personDet = dets.where((d) => d.label == 'person').firstOrNull;
        if (personDet != null) {
          _isCalibrating = false;
          _calibrationTimeoutTimer?.cancel();
          unawaited(
            calibrateFocalLength(
              'person',
              personDet.x1,
              personDet.y1,
              personDet.x2,
              personDet.y2,
              2.0,
              frameLongSidePx: math.max(upright.width, upright.height),
            ).then((_) async {
              if (!mounted ||
                  !_vm.cameraSession.accepts(yoloTicket.frame.generation)) {
                return;
              }
              await Settings.instance.setIsCalibrated(true);
              if (!mounted ||
                  !_vm.cameraSession.accepts(yoloTicket.frame.generation)) {
                return;
              }
              _isCalibrated = true;
              _vm.tracker.isCalibrated = true;
              await _vm.earcon.play(Earcon.done);
              if (!mounted ||
                  !_vm.cameraSession.accepts(yoloTicket.frame.generation)) {
                return;
              }
              _vm.tts.say(
                S.say('calib_saved'),
                SpeechPriority.warning,
                barge: true,
              );
              if (mounted) setState(() {});
            }),
          );
        }
      }

      _vm.tracker.userWalking =
          _vm.fallDetector.motionState != MotionState.stationary;
      // V1.4: Pass calibration and depth state to the tracker so it can
      // apply looser approach thresholds when no cross-checks are available.
      _vm.tracker.isCalibrated = _isCalibrated;
      _vm.tracker.depthProviderAvailable =
          _models.depthProvider?.isReady ?? false;
      final tracks = _vm.tracker.update(
        dets,
        upright.width,
        upright.height,
        now,
      );
      widget.simulation?.record('yolo_tracks', {
        if (image is SimulationImage) 'frameId': image.sourceFrameId,
        'sourceTimestampUs': now.microsecondsSinceEpoch,
        'rawDets': [
          for (final det in dets)
            {
              'label': det.label,
              'box': [det.x1, det.y1, det.x2, det.y2],
              'confidence': det.conf,
            },
        ],
        'tracks': [
          for (final track in tracks)
            {
              'id': track.id,
              'label': track.label,
              'box': [track.x1, track.y1, track.x2, track.y2],
              'confidence': track.avgConf,
              'distance': track.dist,
              'age': track.age,
            },
        ],
      });
      _performance.record(PerceptionStage.callbackToYoloTracks, timing.ageUs);
      _fieldLog.logDetection(
        frameCount: yoloTicket.frame.frameNumber,
        trackCount: tracks.length,
        inferenceMs: inferenceMs,
        maxConf: dets.isEmpty
            ? null
            : dets.map((d) => d.conf).reduce((a, b) => a > b ? a : b),
      );

      final uiNow = DateTime.now();
      if (uiNow.difference(_lastUiAt) >= _vm.throttler.uiInterval()) {
        _lastUiAt = uiNow;
        _vm.updateTracks(tracks, imgW: upright.width, imgH: upright.height);
      }

      // Object warnings run in the simulator while live inspection uses
      // the depth warning path. Keep both on the same perception pipeline.
      final Track? signTrack;
      if (widget.simulation != null) {
        final criticalAtBefore = _vm.alertMgr.lastCriticalAt;
        signTrack = _vm.alertMgr.processObjectFrame(
          tracks: tracks,
          imgW: upright.width,
          imgH: upright.height,
          now: now,
          frameCount: yoloTicket.frame.frameNumber,
          completeObservation: decoded.complete,
        );
        if (_vm.alertMgr.lastCriticalAt.isAfter(criticalAtBefore)) {
          _vm.throttler.noteCriticalAlert();
        }
      } else {
        signTrack = null;
      }

      _vm.tts.reverseVehicleSuspected = _detectReverseVehicle(
        tracks,
        upright.width,
        upright.height,
      );

      if (signTrack != null) {
        final color = _vm.trafficLight.analyze(
          upright,
          signTrack.x1.toInt(),
          signTrack.y1.toInt(),
          signTrack.x2.toInt(),
          signTrack.y2.toInt(),
          trackId: signTrack.id,
        );
        final kind = _vm.trafficLight.lastKind;
        final alreadyAnnounced = _lastAnnouncedLight != null;

        if (kind == TrafficLightKind.vehicle) {
          if (!alreadyAnnounced) {
            _lastAnnouncedLight = TrafficLightColor.red;
            _vm.tts.say(S.say('tl_vehicle'), SpeechPriority.warning, pan: 0.0);
          }
        } else if (kind == TrafficLightKind.unknown &&
            color != TrafficLightColor.unknown) {
          if (!alreadyAnnounced) {
            _lastAnnouncedLight = color;
            _vm.tts.say(
              S.say('tl_uncertain'),
              SpeechPriority.warning,
              pan: 0.0,
            );
          }
        } else if (kind == TrafficLightKind.pedestrian &&
            color != TrafficLightColor.unknown &&
            color != _lastAnnouncedLight) {
          _lastAnnouncedLight = color;

          if (color == TrafficLightColor.green) {
            final vehicleClose = _hasCloseOrApproachingVehicle(tracks);
            final msg = vehicleClose
                ? S.say('tl_green_cars_near')
                : S.say('tl_green_wait');
            _vm.tts.say(msg, SpeechPriority.warning, pan: 0.0);
          } else {
            final key = switch (color) {
              TrafficLightColor.red => 'tl_red',
              TrafficLightColor.yellow => 'tl_yellow',
              _ => 'tl_unknown',
            };
            _vm.tts.say(S.say(key), SpeechPriority.warning, pan: 0.0);
          }
        }
      } else {
        _lastAnnouncedLight = null;
      }

      _depthController.updateUprightYoloTracks(
        tracks,
        transform: transform,
        now: now,
      );
    } finally {
      if (yoloTimer != null && !yoloCompleted) {
        yoloTimer.stop();
        _performance.increment(PerceptionCounter.yoloFailed);
        _performance.record(
          PerceptionStage.yoloRoundTrip,
          yoloTimer.elapsedMicroseconds,
        );
      }
      _finalizeFramePerf(now: now, frameSw: frameSw);
      _perceptionScheduler.finish(yoloTicket);
    }
  }

  void _handleYoloFrameError(
    PerceptionTicket ticket,
    DateTime now,
    String code,
  ) {
    final timedOut = code == 'YOLO_INFERENCE_TIMEOUT';
    if (timedOut) {
      _recordLaneObservation(ticket, ObservationValidation.timeout, code);
    }
    if (!_acceptPerceptionResult(ticket, recordRejection: !timedOut)) return;
    if (!timedOut) {
      _recordLaneObservation(ticket, ObservationValidation.invalid, code);
    }
    _depthController.clearYoloTracks();
    final diagnostic = {
      'frame': ticket.frame.frameNumber,
      'sourceTimestampUs': now.microsecondsSinceEpoch,
      'code': code,
    };
    _fieldLog.log('yolo_inference_failed', diagnostic);
    widget.simulation?.record('yolo_inference_failed', diagnostic);
  }

  bool _acceptPerceptionResult(
    PerceptionTicket ticket, {
    bool beforeDispatch = false,
    bool recordRejection = true,
  }) {
    final ageAtCheckStartUs = ticket.frame.timing.ageUs;
    final reason = _perceptionRejection(ticket);
    widget.simulation?.record('perception_acceptance', {
      'accepted': reason == null,
      'reason': reason,
      'beforeDispatch': beforeDispatch,
      'lane': ticket.lane.name,
      'sourceTimestampUs': ticket.frame.timing.callbackTimestampUs,
      'ageAtCheckStartUs': ageAtCheckStartUs,
      'maximumAgeUs': _perceptionScheduler.maximumAge.inMicroseconds,
      'ageUs': ticket.frame.timing.ageUs,
    });
    if (reason == null) return true;
    if (recordRejection && mounted) {
      _recordLaneObservation(ticket, ObservationValidation.stale, reason);
    }
    if (ticket.lane == PerceptionLane.yolo) {
      _performance.increment(
        beforeDispatch
            ? PerceptionCounter.yoloDiscardedBeforeCall
            : PerceptionCounter.yoloRejected,
      );
    }
    _fieldLog.log('perception_result_rejected', {
      'lane': ticket.lane.name,
      'reason': reason,
      'generation': ticket.frame.generation,
      'frame': ticket.frame.frameNumber,
      'ageUs': ticket.frame.timing.ageUs,
    });
    return false;
  }

  String? _perceptionRejection(
    PerceptionTicket ticket, {
    bool checkAge = true,
  }) {
    if (!mounted) return 'screen_disposed';
    if (ticket.lane == PerceptionLane.depth &&
        (!identical(_observationDepthProvider, _models.depthProvider) ||
            _observationDepthTier != _models.depthProvider?.tier)) {
      return 'backend_mismatch';
    }
    return _perceptionScheduler.rejectionFor(
      ticket,
      generation: _vm.cameraSession.generation,
      width: _frameTransform?.sourceSize.width ?? 0,
      height: _frameTransform?.sourceSize.height ?? 0,
      rotationDegrees: _vm.cameraSensorRotationDeg,
      mirrored: _vm.cameraMirrored,
      transformRevision: _observations.transformRevision,
      yoloBackendRevision: _models.yoloBackendRevision,
      depthBackendRevision: _depthBackendRevision,
      checkAge: checkAge,
    );
  }

  void _recordLaneObservation(
    PerceptionTicket ticket,
    ObservationValidation validation,
    String reason, {
    ObservationSource? source,
  }) {
    final frame = ticket.frame;
    final yolo = ticket.lane == PerceptionLane.yolo;
    _observations.record(
      source ??
          (yolo ? ObservationSource.semantic : ObservationSource.relativeDepth),
      frame,
      validation,
      reason,
      backendRevision: yolo
          ? frame.yoloBackendRevision
          : frame.depthBackendRevision,
    );
  }

  Future<void> _processDepthAnalysis(
    CameraImage image,
    DateTime now, {
    required PerceptionTicket ticket,
    CallbackFrameTiming? timing,
  }) async {
    try {
      _performance.record(
        PerceptionStage.callbackToDepthDispatch,
        ticket.frame.timing.ageUs,
      );
      late DepthObservationEvidence evidence;
      final alerts = await _depthController.analyze(
        image,
        now,
        timing: timing,
        ownershipRejection: () => _perceptionRejection(ticket, checkAge: false),
        onObservation: (value) => evidence = value,
      );
      final timedOut = evidence.reason == 'worker_timeout';
      if (timedOut) {
        _recordLaneObservation(
          ticket,
          ObservationValidation.timeout,
          'worker_timeout',
        );
      }
      if (!_acceptPerceptionResult(ticket, recordRejection: !timedOut)) return;
      if (!timedOut) {
        final source = evidence.semantics == DepthValueSemantics.metricMeters
            ? ObservationSource.metricDepth
            : ObservationSource.relativeDepth;
        _recordLaneObservation(
          ticket,
          evidence.depthUsable
              ? ObservationValidation.usable
              : ObservationValidation.invalid,
          evidence.reason ?? 'depth_observation_ok',
          source: source,
        );
        _recordLaneObservation(
          ticket,
          evidence.geometryUsable
              ? ObservationValidation.usable
              : ObservationValidation.invalid,
          evidence.geometryUsable
              ? 'geometry_observation_ok'
              : evidence.geometryReason ??
                    evidence.reason ??
                    'invalid_geometry',
          source: ObservationSource.geometry,
        );
      }
      if (mounted) {
        _lastDepthHazards = alerts.map((a) => a.hazard).toList();
      }
      final provider = _models.depthProvider;
      final currentTiming =
          provider is! NcnnDepthProvider ||
          provider.lastCompletedSourceTimestampUs == now.microsecondsSinceEpoch;
      if (provider is NcnnDepthProvider &&
          currentTiming &&
          provider.lastAnalyzeMs > 0) {
        _performance.record(
          PerceptionStage.depthWorkerProcessing,
          (provider.lastAnalyzeMs * 1000).round(),
        );
      }
      if (provider != null && currentTiming && provider.lastInferenceMs > 0) {
        _fieldLog.logMidasInference(
          ms: provider.lastInferenceMs.round(),
          tier: provider.tier.name,
          preprocessMs: provider.lastPreprocessMs.round(),
          analyzeMs: provider.lastAnalyzeMs.round(),
          roundTripMs: provider is NcnnDepthProvider
              ? provider.lastRoundTripMs.round()
              : null,
        );
      }
      _runSpatialSafetyRuntime(DateTime.now());
      if (!mounted || alerts.isEmpty) return;
      for (final alert in alerts) {
        if (!_acceptPerceptionResult(ticket, recordRejection: false)) return;
        final hazard = alert.hazard;
        // Riding an escalator is not a hazard to react to, and CAUTION
        // means an obstacle to one side, so it gets no cue.
        if (hazard.type == DepthHazardType.escalatorRiding) continue;
        final hazardKey = DepthPipelineController.hazardKeyFor(hazard.type);
        final priority = alert.isCritical
            ? SpeechPriority.critical
            : SpeechPriority.warning;

        _vm.alertMgr.handleDepthHazard(
          text: S.alert(hazardKey),
          speechKey: hazardKey,
          priority: priority,
          pan: hazard.pan,
          category: AlertCategory.obstacleClose,
          now: now,
        );
        _fieldLog.logDepthHazard(
          type: hazard.type.name,
          score: hazard.midasScore,
          coverage: hazard.coverage,
        );
      }
    } finally {
      _perceptionScheduler.finish(ticket);
    }
  }

  void _runSpatialSafetyRuntime(DateTime now) {
    final header = _depthController.lastAcceptedObservationHeader;
    final detection = _depthController.lastGenericDetection;
    final orientationValid =
        !_vm.orientation.isRollExcessive &&
        _vm.orientation.state == DevicePitch.optimal;
    final userMoving = _vm.fallDetector.motionState != MotionState.stationary;

    final result = header != null && detection != null
        ? _vm.spatialSafety.ingestGenericGeometry(
            header: header,
            detection: detection,
            tracks: _depthController.lastGenericTracks,
            now: now,
            orientationValid: orientationValid,
            userMoving: userMoving,
            poseQuality: orientationValid ? header.confidence : 0,
          )
        : _vm.spatialSafety.noteMissingObservation(
            providerId:
                _models.depthProvider?.runtimeType.toString() ??
                'depth-provider',
            providerState: switch (_depthController.status) {
              DepthPipelineStatus.providerUnavailable =>
                SceneSensorState.unavailable,
              DepthPipelineStatus.unalignedStale => SceneSensorState.stale,
              _ => SceneSensorState.degraded,
            },
            reason:
                _depthController.lastFrameRejectionReason ??
                'no_accepted_spatial_observation',
            now: now,
            orientationValid: orientationValid,
            userMoving: userMoving,
          );

    _fieldLog.log('spatial_runtime_trace', <String, dynamic>{
      ...result.trace.toDiagnosticMap(),
      'scene': result.snapshot.toDiagnosticMap(),
      'shadowCorrection': result.decision?.shadowCorrection?.name,
    });
    widget.simulation?.record('spatial_result', {
      ...result.trace.toDiagnosticMap(),
      'sourceTimestampUs': header?.sourceTimestampUs,
      'shadowCorrection': result.decision?.shadowCorrection?.name,
    });
    _refreshInspectionScene(now);
  }

  void _startSpatialSafetyCadence() {
    _spatialSafetyTickTimer?.cancel();
    _spatialSafetyTickTimer = Timer.periodic(
      _kSpatialSafetyTickPeriod,
      (_) => _runSpatialSafetyTick(),
    );
  }

  void _stopSpatialSafetyCadence() {
    _spatialSafetyTickTimer?.cancel();
    _spatialSafetyTickTimer = null;
  }

  void _runSpatialSafetyTick() {
    if (!mounted ||
        !_isCameraReady ||
        _vm.spatialSafety.activeSessionGeneration < 0) {
      return;
    }
    final now = DateTime.now();
    _configureObservations();
    _publishObservationHealth(now);
    final orientationValid =
        !_vm.orientation.isRollExcessive &&
        _vm.orientation.state == DevicePitch.optimal;
    final result = _vm.spatialSafety.tick(
      now: now,
      userMoving: _vm.fallDetector.motionState != MotionState.stationary,
      orientationValid: orientationValid,
    );
    _fieldLog.log('spatial_runtime_trace', <String, dynamic>{
      ...result.trace.toDiagnosticMap(),
      'scene': result.snapshot.toDiagnosticMap(),
      'cadence': true,
    });
    widget.simulation?.record('spatial_tick', result.trace.toDiagnosticMap());
    _refreshInspectionScene(now);
  }

  void _onDepthStatusChanged(DepthPipelineStatus from, DepthPipelineStatus to) {
    if (!mounted) return;
    _misalignmentWatchdog.noteDepthStatus(to);
    _fieldLog.log('depth_pipeline_status', {'from': from.name, 'to': to.name});
  }

  void _handleMotionIntrusion(MotionIntrusionEvent event) {
    final pan = switch (event.side) {
      MotionIntrusionSide.left => -1.0,
      MotionIntrusionSide.right => 1.0,
      MotionIntrusionSide.center => 0.0,
    };
    if (event.isCritical) {
      final key = switch (event.side) {
        MotionIntrusionSide.left => 'synth_event_stop_left',
        MotionIntrusionSide.right => 'synth_event_stop_right',
        MotionIntrusionSide.center => 'synth_event_stop_center',
      };

      final winner = _vm.alertMgr.handleMotionIntrusion(
        event,
        text: S.alert(key),
      );
      if (winner != null) {
        if (!_vm.alertMgr.submitFilteredObjectAlert(winner, now: event.at)) {
          _vm.tts.say(
            winner.text,
            winner.priority,
            pan: winner.pan,
            barge: true,
          );
          _vm.earcon.playCue(AlertCue.stop, pan: winner.pan);
          HapticService.playCue(AlertCue.stop);
        }
        final now = DateTime.now();
        _vm.alertMgr.updateLastCriticalAt(now);
        _vm.throttler.noteCriticalAlert();
        _fieldLog.log('synth_event_critical', {
          'side': event.side.name,
          'vx': event.vxPxS,
          'vy': event.vyPxS,
          'strength': event.strength,
        });
      } else {
        _fieldLog.log('synth_event_suppressed', {
          'side': event.side.name,
          'reason': 'cross_system_dedup',
        });
      }
      return;
    }
    _vm.earcon.playCue(AlertCue.caution, pan: pan);
    HapticService.playCue(AlertCue.caution);
  }

  bool _hasCloseOrApproachingVehicle(List<Track> tracks) {
    for (final t in tracks) {
      if (!isVehicle(t.label)) continue;

      if (t.approaching) return true;

      if (t.dist == 'very close' || t.dist == 'close') return true;
    }
    return false;
  }

  static const double _kReverseEdgeMargin = 0.15;
  static const double _kReverseMaxAreaRate = 0.05;

  bool _detectReverseVehicle(List<Track> tracks, int imgW, int imgH) {
    if (imgW <= 0 || imgH <= 0) return false;
    final edgeX = imgW * _kReverseEdgeMargin;
    final edgeY = imgH * _kReverseEdgeMargin;
    for (final t in tracks) {
      if (!isVehicle(t.label)) continue;
      if (t.approaching) continue;
      if (t.distM > 0 && t.distM > 12.0) continue;

      final atEdge =
          t.x1 < edgeX ||
          t.x2 > imgW - edgeX ||
          t.y1 < edgeY ||
          t.y2 > imgH - edgeY;
      if (!atEdge) continue;

      if (t.areaHist.length >= 2) {
        final dt =
            t.areaHist.last.$1.difference(t.areaHist.first.$1).inMilliseconds /
            1000.0;
        if (dt > 0.1) {
          final areaRate = (t.areaHist.last.$2 - t.areaHist.first.$2) / dt;
          if (areaRate.abs() < _kReverseMaxAreaRate) return true;
        }
      } else {
        return true;
      }
    }
    return false;
  }

  ThrottleLevel? _lastLoggedBatteryThrottle;
  ThermalSeverity _lastAnnouncedThermalSeverity = ThermalSeverity.normal;

  void _handleBatterySample() {
    if (!mounted || _exitingInspection) return;
    final battery = _vm.battery;
    if (battery.hasReading && battery.level != _lastLoggedBatteryThrottle) {
      _lastLoggedBatteryThrottle = battery.level;
      _fieldLog.logBatteryThrottle(battery.level.name, battery.batteryLevel);
    }
    if (_isCameraReady) {
      _configureObservations();
      _announceBattery();
    }
  }

  void _announceBattery() {
    if (!_scanHasForeground ||
        !_vm.tts.isReady ||
        !Settings.instance.batteryAnnounce) {
      return;
    }
    final battery = _vm.battery;
    final notice = battery.takeNotice();
    if (notice == null) return;
    final key = switch (notice) {
      BatteryNotice.halfway => 'vc_battery_status',
      BatteryNotice.chargeSoon => 'battery_30_warning',
      BatteryNotice.scanLess => 'battery_moderate',
      BatteryNotice.chargeNow => 'battery_15_critical',
      BatteryNotice.depthPaused => 'battery_low_depth_degraded',
      BatteryNotice.critical => 'battery_low_critical',
    };
    final message = countPhrase(key, battery.batteryLevel, SpokenUnit.percent);
    if (notice == BatteryNotice.halfway || notice == BatteryNotice.chargeSoon) {
      _vm.tts.say(
        message,
        notice == BatteryNotice.halfway
            ? SpeechPriority.info
            : SpeechPriority.warning,
      );
      return;
    }
    final level = battery.level;
    final generation = _vm.cameraSession.generation;
    _vm.submitCameraSafety(
      speechKey: key,
      replaceKey: 'battery',
      localizedText: message,
      now: DateTime.now(),
      isRelevant: () =>
          mounted &&
          _scanHasForeground &&
          _isCameraReady &&
          _vm.cameraSession.accepts(generation) &&
          battery.hasReading &&
          !battery.isCharging &&
          battery.level == level &&
          Settings.instance.batteryAnnounce,
    );
  }

  void _handleThermalSample(ThermalReadings readings) {
    if (!mounted || _exitingInspection) return;
    final prevSeverity = _vm.throttler.effectiveSeverity;
    _vm.throttler.setThermal(readings, now: _cadenceNow());
    final newSeverity = _vm.throttler.effectiveSeverity;

    _vm.winterMode.noteThermalReading(readings);
    if (_ownsModels) unawaited(_models.adjustForThermal(newSeverity));
    if (newSeverity != prevSeverity) {
      _configureObservations();
    }
    _fieldLog.logThermal(
      newSeverity.name,
      detectIntervalMs: _detectInterval.inMilliseconds,
      batteryTempC: readings.batteryTempC,
      androidThermalStatus: readings.thermalStatus,
    );

    if (_isCameraReady) _announceThermal();
  }

  void _announceThermal() {
    if (!_scanHasForeground || !_vm.thermal.current.isAvailable) return;
    final severity = _vm.throttler.effectiveSeverity;
    final previous = _lastAnnouncedThermalSeverity;
    if (severity == previous) return;
    _lastAnnouncedThermalSeverity = severity;
    if (severity == ThermalSeverity.normal) {
      _vm.tts.say(S.say('thermal_recovered'), SpeechPriority.info);
      return;
    }
    if (severity.index < previous.index) return;
    final key = switch (severity) {
      ThermalSeverity.normal ||
      ThermalSeverity.warm => 'thermal_warm_move_to_shade',
      ThermalSeverity.hot => 'thermal_hot_sensing_limited',
      ThermalSeverity.critical => 'thermal_critical_sensing_limited',
    };
    final generation = _vm.cameraSession.generation;
    _vm.submitCameraSafety(
      speechKey: key,
      replaceKey: 'thermal',
      now: DateTime.now(),
      isRelevant: () =>
          mounted &&
          _scanHasForeground &&
          _isCameraReady &&
          _vm.cameraSession.accepts(generation) &&
          _vm.throttler.effectiveSeverity == severity,
    );
  }

  static bool _inferenceDue(int nowUs, int? lastStartUs, Duration interval) =>
      lastStartUs == null || nowUs - lastStartUs >= interval.inMicroseconds;

  DateTime _cadenceNow() => _cadenceEpoch.add(
    Duration(microseconds: _observationClock.elapsedMicroseconds),
  );

  Duration? _configureObservations() {
    final now = _cadenceNow();
    final maxAge = _perceptionScheduler.maximumAge;
    final throttler = _vm.throttler;
    _detectInterval = throttler.detectInterval(
      _vm.battery.detectIntervalMs,
      now: now,
    );
    final depthCadence = throttler.depthCadence(
      _vm.battery.midasIntervalMs,
      now: now,
      stationaryInspection: widget.simulation == null,
    );
    final interval = depthCadence.interval;
    final depthAvailabilityChanged =
        (_scheduledDepth?.interval == null) != (interval == null);
    _scheduledDepth = depthCadence;
    final yoloRevision = _models.yoloBackendRevision;
    if (yoloRevision != _observedYoloBackendRevision) {
      _observedYoloBackendRevision = yoloRevision;
      _lastDetectStartUs = null;
      _vm.tracker.clear();
      _vm.trafficLight.reset();
      _lastAnnouncedLight = null;
      _depthController.clearYoloTracks();
      _vm.updateTracks(const []);
    }
    final provider = _models.depthProvider;
    final tier = provider?.tier;
    final nativeQuarantined =
        provider is NcnnDepthProvider && provider.isQuarantined;
    final providerReady =
        provider != null && provider.isReady && tier != DepthTier.focalLength;
    final backendChanged =
        !identical(provider, _observationDepthProvider) ||
        tier != _observationDepthTier;
    if (backendChanged || depthAvailabilityChanged) {
      _observationDepthProvider = provider;
      _observationDepthTier = tier;
      _depthBackendRevision++;
      _lastDepthStartUs = null;
      _lastDepthHazards = [];
      _depthController.resetFusion();
    }
    if (providerReady != _depthController.providerReady || backendChanged) {
      _depthController.setProviderReady(providerReady);
    }
    final depthBlocked = nativeQuarantined
        ? 'depth_native_quarantined'
        : !providerReady && !_models.depthLoading
        ? 'no_depth_provider'
        : interval == null
        ? depthCadence.reason
        : null;
    final geometryAge = _vm.spatialSafety.observationTtl;
    final orientationValid =
        !_vm.orientation.isRollExcessive &&
        _vm.orientation.state == DevicePitch.optimal;
    // Preserve the existing observation admission and scene lifetimes.
    // A slower cadence can extend the degraded interval, never READY age.
    final depthGap = interval ?? const Duration(milliseconds: 500);
    final depthMissing = maxAge + (depthGap < maxAge ? depthGap : maxAge);
    final geometryGap = geometryAge + depthGap;
    _observations.configure(
      ObservationSource.rgb,
      freshness: kStallWatchdogThresholdNormal,
      missingAfter: kStallWatchdogThresholdNormal,
    );
    _observations.configure(
      ObservationSource.semantic,
      freshness: maxAge,
      missingAfter: maxAge + _detectInterval,
      backendRevision: yoloRevision,
      unavailableReason: _models.yoloQuarantined
          ? 'yolo_native_quarantined'
          : !_models.yoloLoaded && !_models.yoloLoading
          ? 'yolo_model_unavailable'
          : null,
    );
    _observations.configure(
      ObservationSource.relativeDepth,
      freshness: maxAge,
      missingAfter: depthMissing,
      backendRevision: _depthBackendRevision,
      unavailableReason:
          depthBlocked ??
          (tier == DepthTier.hardware ? 'no_relative_depth_provider' : null),
      limitedReason:
          depthCadence.reason ??
          (depthGap > maxAge ? 'depth_slow_cadence' : null),
    );
    _observations.configure(
      ObservationSource.metricDepth,
      freshness: geometryAge,
      missingAfter: geometryAge,
      backendRevision: _depthBackendRevision,
      unavailableReason: 'no_aligned_metric_source',
    );
    _observations.configure(
      ObservationSource.geometry,
      freshness: geometryAge,
      missingAfter: geometryGap < maxAge ? geometryGap : maxAge,
      backendRevision: _depthBackendRevision,
      unavailableReason:
          depthBlocked ?? (!orientationValid ? 'geometry_orientation' : null),
      limitedReason:
          depthCadence.reason ??
          (depthGap > geometryAge ? 'geometry_slow_cadence' : null),
    );
    return providerReady && !nativeQuarantined ? interval : null;
  }

  void _publishObservationHealth(DateTime now, {bool warn = true}) {
    const components = {
      ObservationSource.rgb: CoreComponent.imageStream,
      ObservationSource.semantic: CoreComponent.semanticObjects,
      ObservationSource.relativeDepth: CoreComponent.relativeDepth,
      ObservationSource.metricDepth: CoreComponent.metricDepth,
      ObservationSource.geometry: CoreComponent.genericGeometry,
    };
    var changed = false;
    for (final entry in components.entries) {
      final status = _observations.status(entry.key);
      final component = entry.value;
      final state = switch (status.readiness) {
        ObservationReadiness.ready => ComponentState.available,
        ObservationReadiness.degraded => ComponentState.degraded,
        ObservationReadiness.unavailable =>
          status.awaitingFirstObservation
              ? ComponentState.initializing
              : ComponentState.unavailable,
      };
      final previous = _vm.health.component(component);
      if (previous?.state == state && previous?.reasonCode == status.reason) {
        continue;
      }
      _vm.health.note(
        component: component,
        state: state,
        now: now,
        reasonCode: status.reason,
        announce: false,
      );
      changed = true;
      if (previous?.state != state) {
        final transition = {
          'source': entry.key.name,
          'from': previous?.state.name,
          'to': state.name,
          'reason': status.reason,
          'cameraGeneration': _vm.cameraSession.generation,
        };
        _fieldLog.log('observation_transition', {
          ...transition,
          'elapsedUs': _observations.nowUs(),
        });
        widget.simulation?.record('observation_transition', transition);
        if (entry.key == ObservationSource.semantic &&
            state == ComponentState.unavailable) {
          _vm.tracker.clear();
          _depthController.clearYoloTracks();
          _vm.updateTracks(const []);
        }
      }
    }
    changed = _syncOutputHealth() || changed;
    if (changed) _vm.publishHealth(now);
    if (warn && _isCameraReady) {
      _observationWarnings.publish((key, isCurrent, onSpeechStarted) {
        _vm.submitCameraSafety(
          speechKey: key,
          replaceKey: key,
          now: now,
          urgency: 0.4,
          isRelevant: isCurrent,
          onSpeechStarted: onSpeechStarted,
        );
      }, speechAvailable: _vm.tts.canStartSpeech);
    }
  }

  void _noteOutputHealth(
    CoreComponent component,
    ComponentState state,
    String reason,
  ) {
    if (!mounted || _exitingInspection) return;
    _vm.health.note(
      component: component,
      state: state,
      reasonCode: reason,
      now: DateTime.now(),
      announce: false,
    );
  }

  bool _syncOutputHealth() {
    final output = _vm.feedbackOutput;
    final previousAudio = _vm.health.component(CoreComponent.alertAudio);
    if ((output.ttsAvailable &&
            (previousAudio == null ||
                previousAudio.reasonCode == 'tts_not_ready')) ||
        (!output.ttsAvailable &&
            previousAudio?.state != ComponentState.unavailable)) {
      _noteOutputHealth(
        CoreComponent.alertAudio,
        output.ttsAvailable
            ? ComponentState.degraded
            : ComponentState.unavailable,
        output.ttsAvailable ? 'tts_ready_awaiting_playback' : 'tts_not_ready',
      );
    }
    for (final entry in {
      CoreComponent.haptics: output.hapticAvailable,
      CoreComponent.alertEarcon: output.earconAvailable,
    }.entries) {
      final deviceReason = '${entry.key.name}_capability_unavailable';
      final old = _vm.health.component(entry.key);
      if ((entry.value && (old == null || old.reasonCode == deviceReason)) ||
          (!entry.value && old?.state != ComponentState.unavailable)) {
        _noteOutputHealth(
          entry.key,
          entry.value ? ComponentState.degraded : ComponentState.unavailable,
          entry.value ? 'awaiting_output_reply' : deviceReason,
        );
      }
    }
    var changed = false;
    for (final component in [
      CoreComponent.alertAudio,
      CoreComponent.haptics,
      CoreComponent.alertEarcon,
    ]) {
      final next = _vm.health.component(component);
      final old = _publishedOutputHealth[component];
      if (old?.state != next?.state || old?.reasonCode != next?.reasonCode) {
        _publishedOutputHealth[component] = next;
        changed = true;
      }
    }
    return changed;
  }

  void _logResources() {
    if (!mounted || !_fieldLog.active) return;
    final mem = _vm.memory.current;
    _fieldLog.logResources(
      batteryPct: _vm.battery.hasReading ? _vm.battery.batteryLevel : -1,
      memAvailMb: mem.isAvailable ? mem.availMB : null,
      memTotalMb: mem.isAvailable ? mem.totalMB : null,
      memPressure: mem.level.name,
      batteryThrottle: _vm.battery.level.name,
    );
  }

  void _onUiFrameTimings(List<FrameTiming> timings) {
    if (!_isCameraReady) return;
    for (final timing in timings) {
      _performance.record(
        PerceptionStage.uiBuild,
        timing.buildDuration.inMicroseconds,
      );
      _performance.record(
        PerceptionStage.uiRaster,
        timing.rasterDuration.inMicroseconds,
      );
    }
  }

  void _finalizeFramePerf({required DateTime now, required Stopwatch frameSw}) {
    _performance.record(
      PerceptionStage.callbackWork,
      frameSw.elapsedMicroseconds,
    );
  }

  void _openGestureTutorial() {
    unawaited(
      _inspectionUtilities.openPage<void>(
        context,
        builder: (_) => GestureTutorialScreen(
          standalone: true,
          canInteract: () => _canOpenInspectionUtility,
        ),
      ),
    );
  }

  void _openSettings() {
    FeatureUsageTracker.instance.increment(FeatureUsageKeys.settingsOpened);
    unawaited(
      _inspectionUtilities.open(
        context,
        bottomSheet: true,
        builder: (_) => ListenableBuilder(
          listenable: _vm,
          builder: (_, __) => SingleChildScrollView(
            child: CameraSettingsSheet(
              currentLanguage: AppStrings.current,
              useGpu: _useGpu,
              useNativeDepthBridge:
                  _models.depthProvider?.nativeBridgeEnabled ?? false,
              useHardwareDepthMode: _useHardwareDepthMode,
              showIndependentHardwareDepth: BuildProfile.current.isResearch,
              numThreads: _numThreads,
              showDebugHud: _vm.showDebugHud,
              earconEnabled: _vm.earcon.isEnabled,
              pitchBlackUiEnabled: _vm.isPitchBlack,
              classicGestures: Settings.instance.classicGestures,
              speechRate: Settings.instance.speechRate,
              ttsVolume: Settings.instance.ttsVolume,
              earconVolume: Settings.instance.earconVolume,
              verbosity: Settings.instance.verbosity,
              alertFrequency: Settings.instance.alertFrequency,
              hapticStrength: Settings.instance.hapticStrength,
              sosTrigger: Settings.instance.sosTrigger,
              dominantHand: Settings.instance.dominantHand,
              depthTier: _models.depthProvider?.tier,
              depthStatusText:
                  '${S.get('inspection_relative_depth')}. ${InspectionSystemStatus.stateText(_vm.health.component(CoreComponent.relativeDepth))}',
              midasReady:
                  _observations
                      .status(ObservationSource.relativeDepth)
                      .readiness ==
                  ObservationReadiness.ready,
              sosContactNumber: _vm.sos.contactNumber,
              onLanguageChanged: (lang) async {
                AppStrings.setLanguage(lang);
                await Settings.instance.setLanguage(lang.index);
                await _vm.tts.setLanguage(AppStrings.ttsLang);
                _vm.voice.setLocale(AppStrings.ttsLang);
                if (mounted) setState(() {});
              },
              onUseGpuChanged: (v) {
                _useGpu = v;
                Settings.instance.setUseGpu(v);
              },
              onNativeDepthBridgeChanged: (v) {
                _models.depthProvider?.setNativeBridgeEnabled(v);
              },
              onHardwareDepthModeChanged: (v) {
                _useHardwareDepthMode = v;
                Settings.instance.setUseHardwareDepthMode(v);
              },
              onNumThreadsChanged: (v) {
                _numThreads = v;
                Settings.instance.setNumThreads(v);
              },
              onDebugHudChanged: (v) => _vm.toggleDebugHud(),
              onEarconEnabledChanged: (v) => _vm.earcon.setEnabled(v),
              onPitchBlackUiChanged: (v) {
                Settings.instance.setPitchBlackUi(v);
                if (_vm.isPitchBlack != v) {
                  _vm.togglePitchBlack();
                }
                if (mounted) setState(() {});
              },
              onClassicGesturesChanged: (v) {
                Settings.instance.setClassicGestures(v);
                if (mounted) setState(() {});
              },
              onSpeechRateChanged: (v) {
                Settings.instance.setSpeechRate(v);
                _vm.applyA11yPrefs();
              },
              onTtsVolumeChanged: (v) {
                Settings.instance.setTtsVolume(v);
                _vm.applyA11yPrefs();
              },
              onEarconVolumeChanged: (v) {
                Settings.instance.setEarconVolume(v);
                _vm.applyA11yPrefs();
              },
              onVerbosityChanged: (v) {
                Settings.instance.setVerbosity(v);
              },
              onAlertFrequencyChanged: (v) {
                Settings.instance.setAlertFrequency(v);
              },
              onHapticStrengthChanged: (v) {
                Settings.instance.setHapticStrength(v);
                _vm.applyA11yPrefs();
              },
              onSosTriggerChanged: (v) {
                Settings.instance.setSosTrigger(v);
                _applySosTriggerListener();
                if (mounted) setState(() {});
              },
              onDominantHandChanged: (v) {
                Settings.instance.setDominantHand(v);
                if (mounted) setState(() {});
              },
              onReplayTutorial: _openGestureTutorial,
              onReadText: () {
                if (!_isCameraReady && !_cameraProfileSwitching) {
                  _vm.tts.say(
                    S.say('ocr_camera_not_ready'),
                    SpeechPriority.warning,
                    pan: 0.0,
                  );
                  _vm.earcon.playCue(AlertCue.problem);
                  HapticService.playCue(AlertCue.problem);
                  return;
                }
                _ocrSession.start();
                _vm.tts.say(
                  S.say('ocr_reading'),
                  SpeechPriority.info,
                  pan: 0.0,
                );
              },
              onCalibrationTap:
                  CoreFeaturePolicy.current.mayShowInUi(
                    CoreFeature.focalCalibration,
                  )
                  ? _startCalibration
                  : null,
              onEditSosContact: () => _showSosContactDialog(),
              onScanLeft: () => _vm.tts.say(
                S.say('scan_left'),
                SpeechPriority.info,
                pan: -1.0,
              ),
              onScanCenter: () => _vm.tts.say(
                S.say('scan_forward'),
                SpeechPriority.info,
                pan: 0.0,
              ),
              onScanRight: () => _vm.tts.say(
                S.say('scan_right'),
                SpeechPriority.info,
                pan: 1.0,
              ),
              onVoiceWarningTest: () {
                _vm.earcon.playCue(AlertCue.caution, pan: -1.0);
                HapticService.playCue(AlertCue.caution);
                // Says exactly what a real side warning says, so the
                // test teaches the alert the user will hear on the street.
                final phrase = objectAlertPhrase(
                  critical: false,
                  side: 'left',
                  verbosity: Settings.instance.verbosity,
                );
                _vm.tts.say(
                  '${S.say('test_alert_prefix')} ${phrase.text}',
                  SpeechPriority.warning,
                  pan: -1.0,
                );
              },
              onVoiceCriticalTest: () {
                _vm.earcon.playCue(AlertCue.stop);
                HapticService.playCue(AlertCue.stop);
                final phrase = objectAlertPhrase(
                  critical: true,
                  side: 'ahead',
                  verbosity: Settings.instance.verbosity,
                );
                _vm.tts.say(
                  '${S.say('test_alert_prefix')} ${phrase.text}',
                  SpeechPriority.critical,
                  pan: 0.0,
                );
              },
              onPlayEarcon: (earcon) => _vm.earcon.play(earcon),
              onPlayCue: (cue) {
                _vm.earcon.playCue(cue);
                HapticService.playCue(cue);
              },
              onShowSettingsQr: _openSettingsQrExport,
              onScanSettingsQr: _openSettingsQrImport,
            ),
          ),
        ),
      ),
    );
  }

  void _startCalibration() {
    if (!CoreFeaturePolicy.current.mayInitialize(
      CoreFeature.focalCalibration,
    )) {
      return;
    }
    _vm.tts.say(S.say('calib_aim'), SpeechPriority.warning, barge: true);
    setState(() => _isCalibrating = true);
    _calibrationTimeoutTimer?.cancel();
    _calibrationTimeoutTimer = Timer(const Duration(seconds: 12), () {
      if (mounted && _isCalibrating) {
        setState(() => _isCalibrating = false);
        _vm.earcon.play(Earcon.problem);
        _vm.tts.say(
          S.say('calib_no_person'),
          SpeechPriority.warning,
          barge: true,
        );
      }
    });
  }

  void _openSettingsQrExport() {
    unawaited(
      _inspectionUtilities.openPage<void>(
        context,
        builder: (_) => SettingsQrExportScreen(
          tts: _vm.tts,
          canInteract: () => _canOpenInspectionUtility,
        ),
      ),
    );
  }

  void _openLanguagePacks() {
    unawaited(
      _inspectionUtilities.openPage<void>(
        context,
        builder: (_) => LanguagePacksScreen(
          tts: _vm.tts,
          canInteract: () => _canOpenInspectionUtility,
          showDeleteConfirmation: (context, builder) async =>
              (await _inspectionUtilities.openChildDialog<bool>(
                context,
                builder: builder,
              )).value,
        ),
      ),
    );
  }

  /// Start the connectivity-driven kk pack re-prompt flow. Called once at
  /// initState. Handles two cases:
  /// 1. User is already online when the camera screen first opens -- we run
  ///    a one-shot check via `Connectivity.checkConnectivity()`.
  /// 2. User boots offline and later regains connectivity -- the
  ///    `onConnectivityChanged` stream fires and we announce then.
  ///
  /// Both paths route through `_maybePromptKkPackOnline`, which guards
  /// against duplicate announcements via `_onlineKkPromptDone` and clears
  /// the persisted `setPromptOnFirstOnline` flag so we don't nag again.
  void _startConnectivityKkPromptListener() {
    _connSub = Connectivity().onConnectivityChanged.listen(
      (results) => unawaited(_maybePromptKkPackOnline(results)),
      onError: (_) {},
    );
    unawaited(
      Connectivity().checkConnectivity().then(_maybePromptKkPackOnline),
    );
  }

  Future<void> _maybePromptKkPackOnline(
    List<ConnectivityResult> results,
  ) async {
    if (_onlineKkPromptDone) return;
    final isOnline = results.any((r) => r != ConnectivityResult.none);
    if (!isOnline) return;
    final pm = LanguagePackManager.instance;
    if (!pm.isReady) return;
    if (pm.isInstalled(LanguagePackIds.voskKk)) return;
    final wants = await pm.shouldPromptOnFirstOnline();
    if (!wants) return;
    _onlineKkPromptDone = true;
    await pm.setPromptOnFirstOnline(false);

    unawaited(pm.fetchManifest());
    if (!mounted) return;
    _vm.tts.say(S.say('lang_pack_online_ready'), SpeechPriority.info, pan: 0.0);
    FieldLogger.instance.log('lang_pack_online_prompt', {});
  }

  Future<void> _openSettingsQrImport() async {
    if (!_canOpenInspectionUtility) return;
    final result = await _inspectionUtilities.openPage<bool>(
      context,
      beforeOpen: () async {
        if (widget.managedInspection) {
          await _pauseManagedInspection();
          return !CameraControllerLease.inUse;
        }
        onBackgroundEntered();
        await _releaseCameraForExternalScanner();
        return true;
      },
      builder: (_) => SettingsQrImportScreen(
        tts: _vm.tts,
        canInteract: () => _canOpenInspectionUtility,
      ),
    );
    if (!mounted) return;
    if (result.interrupted) {
      setState(() => _scannerNeedsRetry = true);
      return;
    }
    if (!result.opened) return;
    if (result.value == true && _canOpenInspectionUtility) {
      _vm.applyA11yPrefs();
      AppStrings.setLanguage(AppLanguage.values[Settings.instance.language]);
      await _vm.tts.setLanguage(AppStrings.ttsLang);
      if (!_canOpenInspectionUtility) {
        if (mounted) setState(() => _scannerNeedsRetry = true);
        return;
      }
      _vm.voice.setLocale(AppStrings.ttsLang);
      if (mounted) setState(() {});
    }
    if (!_canOpenInspectionUtility || _lifecycle.backgroundWarned) {
      if (mounted) setState(() => _scannerNeedsRetry = true);
      return;
    }
    if (widget.managedInspection) return;
    await _initCamera();
    if (mounted) setState(() => _scannerNeedsRetry = !_isCameraReady);
  }

  Future<void> _retryScannerCamera() async {
    if (!_canOpenInspectionUtility ||
        _lifecycle.backgroundWarned ||
        _scannerRetryBusy) {
      return;
    }
    setState(() => _scannerRetryBusy = true);
    try {
      await _initCamera();
    } finally {
      if (mounted) {
        setState(() {
          _scannerRetryBusy = false;
          _scannerNeedsRetry = !_isCameraReady;
        });
      }
    }
  }

  Future<void> _releaseCameraForExternalScanner() async {
    if (widget.managedInspection) {
      final lease = _managedCameraLease;
      cameraController = null;
      isCameraReady = false;
      if (lease != null &&
          await lease.release() &&
          identical(_managedCameraLease, lease)) {
        _managedCameraLease = null;
      }
      return;
    }
    final ctrl = _controller;
    if (ctrl == null) {
      _isCameraReady = false;
      return;
    }
    try {
      if (ctrl.value.isStreamingImages) {
        await ctrl.stopImageStream();
      }
    } catch (_) {}
    try {
      await ctrl.dispose();
    } catch (_) {}
    if (!mounted) {
      cameraController = null;
      _isCameraReady = false;
      return;
    }
    setState(() {
      cameraController = null;
      _isCameraReady = false;
    });
  }

  void _startNativeWatchdog() {
    _nativeWatchdogTimer?.cancel();
    _nativeWatchdogTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      try {
        const MethodChannel('bagdar/watchdog').invokeMethod('ping');
      } catch (_) {}
    });
    try {
      const MethodChannel('bagdar/watchdog').invokeMethod('ping');
    } catch (_) {}
  }

  void _stopNativeWatchdog() {
    _nativeWatchdogTimer?.cancel();
    _nativeWatchdogTimer = null;
    try {
      const MethodChannel('bagdar/watchdog').invokeMethod('stop');
    } catch (_) {}
  }

  Future<void> _refreshSosReadiness({bool requestSms = false}) async {
    if (widget.simulation != null || simulationBuild) return;
    final revision = ++_sosReadinessRevision;
    final readiness = await _vm.sos.checkReadiness(
      requestPermission: requestSms,
    );
    final notifications = await _fallNotification.hasPermission();
    if (!mounted || revision != _sosReadinessRevision) return;
    if (readiness == _sosReadiness &&
        notifications == _fallNotificationsAvailable) {
      return;
    }
    setState(() {
      _sosReadiness = readiness;
      _fallNotificationsAvailable = notifications;
    });
  }

  void _showSosContactDialog() {
    if (_fallCountdown.uiState.phase == SosUiPhase.result) {
      _fallCountdown.dismissStatus();
    }
    unawaited(
      _inspectionUtilities.openDialog<bool>(
        context,
        builder: (_) => SosContactDialog(
          canInteract: () => _canOpenInspectionUtility,
          initialNumber: _vm.sos.contactNumber ?? '',
          pickNumber: () async {
            final contact = await FlutterNativeContactPicker().selectContact();
            if (contact == null) return null;
            final numbers = contact.phoneNumbers;
            return numbers == null || numbers.isEmpty ? '' : numbers.first;
          },
          saveNumber: (number) async {
            final saved = await _vm.sos.setContact(number);
            if (saved && mounted) unawaited(_refreshSosReadiness());
            return saved;
          },
          allowCountdownNotifications: _fallNotificationsAvailable == false
              ? () async {
                  await _fallNotification.requestPermission();
                  if (!mounted) return false;
                  await _refreshSosReadiness();
                  return _fallNotificationsAvailable == true;
                }
              : null,
        ),
      ),
    );
  }

  void _speakCameraPermissionDeniedLoop() {
    _cameraPermissionTimer?.cancel();
    _vm.tts.say(
      S.say('camera_perm_recovery_tts'),
      SpeechPriority.warning,
      pan: 0.0,
    );
    HapticService.playCue(AlertCue.problem, urgent: true);
    _cameraPermissionTimer = Timer.periodic(const Duration(seconds: 15), (
      timer,
    ) {
      if (mounted && _cameraPermissionDenied) {
        _vm.tts.say(
          S.say('camera_perm_recovery_tts'),
          SpeechPriority.warning,
          pan: 0.0,
        );
        HapticService.playCue(AlertCue.problem, urgent: true);
      } else {
        timer.cancel();
      }
    });
  }

  Future<void> _retryCameraPermission() async {
    _cameraPermissionTimer?.cancel();
    final granted = await _requestCameraPermission();
    if (granted) {
      if (mounted) {
        setState(() {
          _cameraPermissionDenied = false;
        });
      }
      unawaited(_initAll());
    } else {
      _speakCameraPermissionDeniedLoop();
    }
  }

  /// Safety audit 2026-06 fix: when the camera HAL fails to initialize
  /// (HAL crash, camera busy, sensor unavailable), keep reminding the blind
  /// user that recognition is dead until they restart. Mirrors the
  /// permission-denied loop pattern.
  void _speakCameraInitFailedLoop() {
    _cameraInitRetryTimer?.cancel();
    _vm.tts.say(
      S.say('camera_init_failed_critical'),
      SpeechPriority.warning,
      pan: 0.0,
    );
    HapticService.playCue(AlertCue.problem, urgent: true);
    _cameraInitRetryTimer = Timer.periodic(const Duration(seconds: 15), (
      timer,
    ) {
      if (mounted && !_isCameraReady) {
        _vm.tts.say(
          S.say('camera_init_failed_critical'),
          SpeechPriority.warning,
          pan: 0.0,
        );
        try {
          HapticService.playCue(AlertCue.problem, urgent: true);
        } catch (_) {}
      } else {
        timer.cancel();
      }
    });
  }

  InspectionSceneStatus _readInspectionScene(DateTime now) =>
      InspectionSceneStatus.fromCamera(
        runtime: _vm.spatialSafety,
        header: _depthController.lastAcceptedObservationHeader,
        detection: _depthController.lastGenericDetection,
        now: now,
        cameraReady:
            !_cameraPermissionDenied &&
            _isCameraReady &&
            (widget.simulation != null ||
                (_controller?.value.isInitialized ?? false)),
        orientationValid:
            !_vm.orientation.isRollExcessive &&
            _vm.orientation.state == DevicePitch.optimal,
        freshGeometry: _observations.hasFreshObservation(
          ObservationSource.geometry,
        ),
      );

  void _refreshInspectionScene(DateTime now) {
    _inspectionScene.value = _readInspectionScene(now);
  }

  InspectionSystemStatus get _inspectionStatus {
    final now = DateTime.now();
    return InspectionSystemStatus.fromHealth(
      _vm.health.snapshot(now),
      cameraReady:
          _isCameraReady &&
          (widget.simulation != null ||
              (_controller?.value.isInitialized ?? false)),
      permissionDenied: _cameraPermissionDenied,
      scene: _readInspectionScene(now),
    );
  }

  void _openInspectionStatus() {
    unawaited(
      _inspectionUtilities.open(
        context,
        builder: (_) => ListenableBuilder(
          listenable: Listenable.merge([_vm, _inspectionScene]),
          builder: (_, __) => InspectionStatusDialog(
            status: _inspectionStatus,
            onRepeat: _announceQuickStatus,
          ),
        ),
      ),
    );
  }

  void _openInspectionHelp() {
    unawaited(
      _inspectionUtilities.open(
        context,
        builder: (_) => const InspectionHelpDialog(),
      ),
    );
  }

  Future<void> _finishInspection() async {
    if (!widget.managedInspection && !await _interruptVoiceInputs()) return;
    if (!mounted ||
        _exitingInspection ||
        _fallCountdown.uiState.phase != SosUiPhase.idle ||
        ModalRoute.of(context)?.isCurrent != true ||
        !Navigator.of(context).canPop()) {
      return;
    }
    setState(() => _exitingInspection = true);
    _cameraPermissionTimer?.cancel();
    _cameraInitRetryTimer?.cancel();
    // Retire the camera generation before the route's closing animation.
    // The existing dispose path closes native services and the controller.
    if (widget.managedInspection) {
      await _pauseManagedInspection().timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    } else {
      onBackgroundEntered();
      _isCameraReady = false;
    }
    Navigator.of(context).pop();
  }

  Widget _trackOverlay() => ValueListenableBuilder<List<Track>>(
    valueListenable: _vm.tracksNotifier,
    builder: (_, tracks, __) => CustomPaint(
      painter: TrackPainter(tracks: tracks, imgW: _imgW, imgH: _imgH),
    ),
  );

  Widget _replayPreview(Uint8List preview, SimulationSequence sequence) {
    final turns = sequence.rotation ~/ 90;
    final aspect = turns.isOdd
        ? sequence.height / sequence.width
        : sequence.width / sequence.height;
    return Center(
      child: AspectRatio(
        aspectRatio: aspect,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Transform.flip(
              flipX: sequence.mirrored,
              child: RotatedBox(
                quarterTurns: turns,
                child: Image.memory(
                  preview,
                  fit: BoxFit.fill,
                  gaplessPlayback: true,
                ),
              ),
            ),
            _trackOverlay(),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop:
        !widget.managedInspection &&
        !_fallCountdown.active &&
        _fallCountdown.uiState.phase != SosUiPhase.sending,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && widget.managedInspection) unawaited(_finishInspection());
    },
    child: _buildInspection(context),
  );

  Widget _buildInspection(BuildContext context) {
    final ctrl = _controller;
    final ready = _isCameraReady && ctrl != null && ctrl.value.isInitialized;
    final colors = BagdarTheme.colorsOf(context);
    final gesturesEnabled =
        !_cameraPermissionDenied &&
        !_exitingInspection &&
        _fallCountdown.uiState.phase == SosUiPhase.idle;
    return Scaffold(
      backgroundColor: Colors.black,
      body: ListenableBuilder(
        listenable: _inspectionScene,
        builder: (_, __) => InspectionSurface(
          screenCurtain: _vm.isPitchBlack,
          sosState: _fallCountdown.uiState,
          status: _inspectionStatus,
          onStatus: _openInspectionStatus,
          onSettings: _openSettings,
          onHelp: _openInspectionHelp,
          onFinish: Navigator.of(context).canPop() && !_exitingInspection
              ? _finishInspection
              : null,
          scanPhase: widget.managedInspection ? _managedScanPhase : null,
          criticalProximity:
              _inspectionWarning?.priority == SafetyPriority.p0Emergency,
          obstacleWarning: _inspectionWarning != null,
          onPause: () => _pauseManagedInspection(announce: true),
          onResume: _startManagedInspection,
          onRecoverPermission: _scanPermissionBusy
              ? null
              : _recoverManagedPermission,
          onSos: () => _triggerSos(source: 'accessible_button'),
          onCancelSos: _fallCountdown.notifyTouch,
          onDismissSos: _fallCountdown.dismissStatus,
          sosReadiness: _sosReadiness,
          sosActions: widget.simulation == null && !simulationBuild
              ? SosActions(
                  dial: () => unawaited(_fallCountdown.openDialer()),
                  draft: () => unawaited(_fallCountdown.openSmsDraft()),
                  configureContact: _showSosContactDialog,
                  allowSms: () =>
                      unawaited(_refreshSosReadiness(requestSms: true)),
                  repeatStatus: _fallCountdown.repeatStatus,
                )
              : null,
          voiceControls: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InspectionVoicePanel(
                phase: _inspectionVoice.phase,
                active: _inspectionVoice.active,
                canStart: _inspectionVoice.canStart,
                message: _inspectionVoice.message,
                onStart: () => unawaited(_startVoiceCommand()),
                onStop: () => unawaited(_inspectionVoice.stop()),
                onVoiceSettings: () => _openVoiceSettings(),
              ),
              if (_wakeProbe != null) WakeWordProbePanel(probe: _wakeProbe!),
            ],
          ),
          recovery: widget.managedInspection
              ? null
              : _cameraPermissionDenied
              ? InspectionPermissionRecovery(
                  onRetry: _retryCameraPermission,
                  onSystemSettings: () {
                    unawaited(openAppSettings());
                  },
                )
              : _scannerNeedsRetry
              ? InspectionCameraRecovery(
                  onRetry: _scannerRetryBusy ? null : _retryScannerCamera,
                )
              : null,
          researchControls: BuildProfile.current.isResearch
              ? Column(
                  children: [
                    ExcludeSemantics(
                      child: StatusPanel(
                        statusLine: ready
                            ? _inspectionStatus.summary
                            : _vm.statusLine,
                        tracksNotifier: _vm.tracksNotifier,
                        imgW: _imgW,
                        imgH: _imgH,
                      ),
                    ),
                    if (_shouldShowShelf())
                      QuickShelf(
                        activeTask: _shelfTask,
                        onTaskSelected: _onShelfTaskSelected,
                      ),
                  ],
                )
              : null,
          background: Listener(
            onPointerDown: gesturesEnabled ? _handlePointerDown : null,
            onPointerUp: _handlePointerUp,
            onPointerCancel: (_) => _disarmTwoFingerSos(),
            child: GestureDetector(
              excludeFromSemantics: true,
              onTap: gesturesEnabled ? _handleTap : null,
              onDoubleTap: gesturesEnabled ? _openSettings : null,
              onLongPress: gesturesEnabled ? _startVoiceCommand : null,
              onVerticalDragEnd: gesturesEnabled
                  ? (details) {
                      final v = details.primaryVelocity;
                      if (v == null) return;
                      final classic = Settings.instance.classicGestures;
                      if (v < -kSwipeStrongVelocity) {
                        FeatureUsageTracker.instance.increment(
                          FeatureUsageKeys.gesture('swipe_up'),
                        );
                        classic ? _vm.togglePitchBlack() : _vm.showHelp();
                      } else if (v > kSwipeStrongVelocity) {
                        FeatureUsageTracker.instance.increment(
                          FeatureUsageKeys.gesture('swipe_down'),
                        );
                        classic ? _vm.showHelp() : _vm.togglePitchBlack();
                      } else if (v.abs() > kSwipeWeakVelocity) {
                        _notifyWeakGesture();
                      }
                    }
                  : null,
              child: ExcludeSemantics(
                child: switch (widget.simulation) {
                  final session? when session.preview != null => _replayPreview(
                    session.preview!,
                    session.sequence,
                  ),
                  _ when ready => Center(
                    child: CameraPreview(
                      ctrl,
                      child:
                          !widget.managedInspection ||
                              BuildProfile.current.isResearch
                          ? _trackOverlay()
                          : null,
                    ),
                  ),
                  _ => const SizedBox.expand(),
                },
              ),
            ),
          ),
          overlays: [
            if (widget.simulation != null)
              Positioned(
                top: 4,
                left: 4,
                right: 4,
                child: SafeArea(
                  child: ColoredBox(
                    color: Colors.black87,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Text(
                        'СИМУЛЯЦИЯ · ${widget.simulation!.sequence.id}\n${_vm.statusLine}',
                        style: const TextStyle(
                          color: Colors.amber,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (_fieldLog.active &&
                (!widget.managedInspection ||
                    BuildProfile.current.isResearch ||
                    CameraResolutionTrial.current != null))
              Positioned(
                top: 48,
                left: 16,
                child: Row(
                  children: [
                    _FieldMarkerButton(
                      color: BagdarOverlay.statusFill(
                        BagdarStatusLevel.danger,
                        colors,
                      ),
                      icon: Icons.cancel,
                      label: 'FP',
                      onActivate: () {
                        _fieldLog.logFpMarker();
                        HapticService.playCue(AlertCue.done);
                      },
                    ),
                    const SizedBox(width: 12),
                    _FieldMarkerButton(
                      color: BagdarOverlay.statusFill(
                        BagdarStatusLevel.caution,
                        colors,
                      ),
                      icon: Icons.warning,
                      label: 'FN',
                      onActivate: () {
                        _fieldLog.logFnMarker();
                        HapticService.playCue(AlertCue.done);
                      },
                    ),
                  ],
                ),
              ),

            if (_isVoiceListening)
              VoiceLayer(
                onCancel: () {
                  unawaited(_vm.voice.stopListening());
                },
              ),
          ],
        ),
      ),
    );
  }

  final Set<int> _activePointers = {};
  DateTime? _lastWeakGestureAt;

  void _notifyWeakGesture() {
    final now = DateTime.now();
    if (_lastWeakGestureAt != null &&
        now.difference(_lastWeakGestureAt!) < kWeakGestureCooldown) {
      return;
    }
    _lastWeakGestureAt = now;
    _vm.earcon.play(Earcon.problem);
    _vm.tts.say(S.say('gesture_weak'), SpeechPriority.info, pan: 0.0);
  }

  void _handlePointerDown(PointerDownEvent event) {
    _activePointers.add(event.pointer);
    if (Settings.instance.sosTrigger != SosTrigger.twoFingerHold) return;
    if (_activePointers.length == 2 && !_twoFingerSosArmed) {
      _twoFingerSosArmed = true;
      _twoFingerSosTimer?.cancel();
      _twoFingerSosTimer = Timer(kSosTwoFingerHold, () {
        if (!_twoFingerSosArmed) return;
        _twoFingerSosArmed = false;
        FeatureUsageTracker.instance.increment(
          FeatureUsageKeys.gesture('two_finger_hold'),
        );
        _triggerSos();
      });
    } else if (_activePointers.length > 2) {
      _disarmTwoFingerSos();
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    _activePointers.remove(event.pointer);
    if (_activePointers.length < 2) {
      _disarmTwoFingerSos();
    }
  }

  void _describeScene({SceneFilter filter = SceneFilter.all}) {
    if (!Settings.instance.sceneNarrationEnabled) return;

    final now = DateTime.now();
    if (now.difference(_lastNarrationAt) < _kNarrationCooldown) {
      _vm.tts.say(S.say('scene_cooldown'), SpeechPriority.info, pan: 0.0);
      return;
    }
    _lastNarrationAt = now;

    // No "Describing…" preamble: the description itself follows at once.
    final snapshot = SceneSnapshot(
      objects: _vm.tracksNotifier.value
          .map(
            (t) => SceneObject(
              label: t.label,
              side: boxSide(
                t.x1,
                t.x2,
                _imgW.toDouble(),
                imgH: _imgH.toDouble(),
              ),
              approaching: t.approaching,
              // Distance only orders the objects; it is never spoken.
              threatScore: t.dist == 'very close'
                  ? 3.0
                  : t.dist == 'close'
                  ? 2.0
                  : 1.0,
              avgConf: t.avgConf,
              reliableFrames: t.reliableFrames,
            ),
          )
          .toList(),
      hazards: _lastDepthHazards,
      ocrText: null,
      isIndoor: _vm.indoorGate.state == IndoorState.indoor,
      filter: filter,
    );

    final text = _sceneNarrator.narrate(snapshot, Settings.instance.verbosity);
    _vm.tts.say(text, SpeechPriority.info, pan: 0.0);

    FieldLogger.instance.logSceneNarration(
      objectCount: snapshot.objects.length,
      hazardCount: snapshot.hazards.length,
      hasOcr: snapshot.ocrText != null,
      hasTrafficLight: false,
      narrateLengthChars: text.length,
    );
  }

  void _disarmTwoFingerSos() {
    _twoFingerSosArmed = false;
    _twoFingerSosTimer?.cancel();
    _twoFingerSosTimer = null;
    _activePointers.clear();
  }
}

class _FieldMarkerButton extends StatelessWidget {
  final Color color;
  final IconData icon;
  final String label;
  final VoidCallback onActivate;

  const _FieldMarkerButton({
    required this.color,
    required this.icon,
    required this.label,
    required this.onActivate,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onLongPress: onActivate,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: BagdarSpacing.m,
          vertical: BagdarSpacing.s,
        ),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.25),
          borderRadius: BorderRadius.circular(BagdarRadius.card),
          border: Border.all(color: color, width: BagdarBorders.thin),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 20),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

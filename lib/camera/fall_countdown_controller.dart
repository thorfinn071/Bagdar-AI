import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../models/speech_job.dart';
import '../models/strings.dart';
import '../safety/alerts/feedback_command.dart';
import '../safety/planning/safety_action.dart';
import '../services/fall_detector.dart' show FallClass, MotionState;
import '../services/field_logger.dart';
import '../services/haptic_service.dart';
import '../services/sos_service.dart';
import '../services/tts_service.dart';
import '../services/voice_command_service.dart';
import 'sos_ui_state.dart';

typedef FallSafetyFeedback = void Function(FeedbackCommand command);

class FallCountdownController extends ChangeNotifier {
  /// Stable TTS replacement identity for one active fall countdown.
  ///
  /// Countdown ticks are state updates, not independent hazards. Keeping all
  /// of them would both violate the bounded critical queue and allow stale
  /// "10 seconds" speech after the countdown has reached 1 second.
  static const int _fallCountdownSpeechTrackId = -10001;

  final TtsService tts;
  final SosService sos;
  final VoiceCommandService voice;

  /// Release ordinary input before the emergency listener starts. This never
  /// holds up countdown output, corroboration sensors or SOS delivery.
  final Future<bool> Function()? prepareVoiceInput;
  final VoidCallback? onCancelled;
  final VoidCallback? onSosSent;
  final FallSafetyFeedback? onSafetyFeedback;

  /// Optional probe for Winter Mode. When it returns true at the moment
  /// [start] is called, the countdown window is scaled by
  /// [WinterModeService.kCancelWindowScale] (= 0.7, 30 % shorter) per the
  /// Winter Mode spec. Two-phrase confirmation for voice cancel is already
  /// always mandatory (C1), so the only additional tightening is the timer.
  final bool Function()? winterModeProvider;

  /// Optional motion-state probe for the dazed-user SOS path (audit 4.2).
  /// When provided, the controller reads the current [MotionState] at the
  /// 5-second dazed check to decide whether to cancel (user moving) or
  /// escalate to early SOS (user stationary and unresponsive).
  final MotionState Function()? motionStateProvider;

  static const Duration kInitialDuration = Duration(seconds: 15);
  static const Duration kCollapseDuration = Duration(seconds: 30);
  static const double kWinterCancelWindowScale = 0.7;

  static const Duration kVoiceConfirmWindow = Duration(seconds: 4);
  static const Duration kCorroborationWindow = Duration(seconds: 3);

  /// Safety audit C-3: a single accidental tap (phone sliding on asphalt,
  /// user grabbing at it) must not instantly cancel a fall-detected SOS
  /// countdown. The first tap only arms a confirmation window; a second tap
  /// within [kCancelConfirmWindow] is required to actually cancel.
  static const Duration kCancelConfirmWindow = Duration(seconds: 3);

  static const double kDeliberateTapThresholdMps2 = 14.7;
  static const Duration kDeliberateTapMaxDuration = Duration(milliseconds: 100);

  final double Function()? deliberateTapThresholdProvider;

  Timer? _timer;
  int _secondsLeft = 0;
  Duration _currentDuration = kInitialDuration;
  bool _active = false;
  int _countdownGeneration = 0;
  int? _lastAnnouncedSecond;
  int _sosAttempt = 0;
  bool _cancelListenerActive = false;
  int _voiceGeneration = 0;
  bool _voicePreparing = false;
  bool _voiceAllowed = true;
  bool _disposed = false;
  SosUiState _deliveryState = const SosUiState.idle();

  bool _voiceConfirmPending = false;
  bool _dazedCheckPending = false;
  Timer? _voiceConfirmTimeout;
  DateTime? _lastTouchAt;
  DateTime? _lastDeliberateTapAt;
  DateTime? _lastCancelTapAt;
  Timer? _cancelConfirmTimer;
  DateTime? _userAccelAboveStartedAt;
  StreamSubscription<UserAccelerometerEvent>? _userAccelSub;

  FallCountdownController({
    required this.tts,
    required this.sos,
    required this.voice,
    this.prepareVoiceInput,
    this.onCancelled,
    this.onSosSent,
    this.onSafetyFeedback,
    this.winterModeProvider,
    this.motionStateProvider,
    this.deliberateTapThresholdProvider,
  });

  int get secondsLeft => _secondsLeft;
  bool get active => _active;

  bool Function() _duringCountdown([bool Function()? stillRelevant]) {
    final generation = _countdownGeneration;
    return () =>
        !_disposed &&
        _active &&
        _countdownGeneration == generation &&
        (stillRelevant?.call() ?? true);
  }

  void _announce(
    String speechKey, {
    String? replaceKey,
    int? seconds,
    bool alertCue = false,
    bool barge = false,
    double urgency = 1,
    SpeechPriority legacyPriority = SpeechPriority.critical,
    bool Function()? isRelevant,
  }) {
    final text = seconds == null
        ? null
        : '${S.get(speechKey)} $seconds ${S.get('sos_fall_seconds')}';
    final submit = onSafetyFeedback;
    if (submit == null) {
      tts.say(
        text ?? S.get(speechKey),
        legacyPriority,
        barge: barge,
        trackId: seconds == null ? null : _fallCountdownSpeechTrackId,
      );
      return;
    }

    final now = DateTime.now();
    final identity = 'emergency:${replaceKey ?? speechKey}';
    submit(
      FeedbackCommand(
        actionId: '$identity:${now.microsecondsSinceEpoch}',
        sceneRevision: -1,
        speechKey: speechKey,
        localizedText: text,
        earcon: alertCue ? FeedbackEarcon.stop : FeedbackEarcon.none,
        hapticPattern: alertCue
            ? FeedbackHapticPattern.immediateStop
            : legacyPriority == SpeechPriority.critical
            ? FeedbackHapticPattern.confirmation
            : FeedbackHapticPattern.none,
        priority: SafetyPriority.p0Emergency,
        source: FeedbackCommandSource.emergency,
        actionKind: alertCue ? SafetyActionKind.stopNow : null,
        direction: null,
        urgency: urgency,
        canInterrupt: legacyPriority == SpeechPriority.critical,
        replaceKey: identity,
        createdAt: now,
        expiresAt: now.add(Duration(seconds: seconds == null ? 5 : 1)),
        ruleId: 'EMERGENCY-P0',
        hazardIds: [identity],
        isRelevant: isRelevant,
      ),
    );
  }

  SosUiState get uiState => _active
      ? SosUiState.countdown(
          _secondsLeft,
          cancelConfirmationPending: _lastCancelTapAt != null,
        )
      : _deliveryState;

  void dismissStatus() {
    if (_active || _deliveryState.phase == SosUiPhase.sending || _disposed) return;
    _deliveryState = const SosUiState.idle();
    notifyListeners();
  }

  @visibleForTesting
  bool get dazedCheckPendingForTesting => _dazedCheckPending;

  /// Sets up the countdown state without starting the real [Timer] or any
  /// platform channels (voice listener, accel stream). Use in unit tests to
  /// drive [processTickForTesting] manually.
  @visibleForTesting
  void initForTesting({
    required int secondsLeft,
    Duration duration = kInitialDuration,
  }) {
    _active = true;
    _countdownGeneration++;
    _lastAnnouncedSecond = null;
    _deliveryState = const SosUiState.idle();
    _currentDuration = duration;
    _secondsLeft = secondsLeft;
  }

  void start({FallClass fallClass = FallClass.tumble}) {
    if (_active || _deliveryState.phase == SosUiPhase.sending || _disposed) {
      return;
    }
    _active = true;
    _countdownGeneration++;
    _lastAnnouncedSecond = null;
    _deliveryState = const SosUiState.idle();
    _lastCancelTapAt = null;
    _cancelConfirmTimer?.cancel();
    _cancelConfirmTimer = null;
    final baseDuration = fallClass == FallClass.collapse
        ? kCollapseDuration
        : kInitialDuration;
    final winterActive = winterModeProvider?.call() ?? false;
    _currentDuration = winterActive
        ? _scaleDuration(baseDuration, kWinterCancelWindowScale)
        : baseDuration;
    _secondsLeft = _currentDuration.inSeconds;

    final detectedKey = fallClass == FallClass.collapse
        ? 'sos_fall_classb_detected'
        : 'sos_fall_detected';
    _announce(
      detectedKey,
      replaceKey: 'fall_detected',
      alertCue: true,
      barge: true,
      isRelevant: _duringCountdown(),
    );
    if (onSafetyFeedback == null) {
      HapticService.vibrate([0, 300, 200, 300, 200, 300]);
    }
    _announce(
      'sos_fall_cancel_hint',
      urgency: 0.25,
      legacyPriority: SpeechPriority.warning,
      isRelevant: _duringCountdown(),
    );

    _startFallCancelListener();
    _startCorroborationSensor();

    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (t) => _tick(t));
    notifyListeners();
  }

  void cancel() {
    if (!_active || _disposed) return;
    _dazedCheckPending = false;
    _timer?.cancel();
    _active = false;
    _deliveryState = const SosUiState.cancelled();
    final generation = _countdownGeneration;
    _secondsLeft = 0;
    _stopFallCancelListener();
    _stopCorroborationSensor();
    _resetVoiceConfirm();
    _lastCancelTapAt = null;
    _cancelConfirmTimer?.cancel();
    _cancelConfirmTimer = null;
    _announce(
      'sos_fall_cancelled',
      isRelevant: () =>
          !_disposed &&
          _countdownGeneration == generation &&
          _deliveryState.phase == SosUiPhase.cancelled,
    );
    HapticService.vibrate([0, 100]);
    onCancelled?.call();
    notifyListeners();
  }

  void notifyTouch() {
    if (_disposed) return;
    final now = DateTime.now();
    _lastTouchAt = now;
    if (!_active) return;
    if (_lastCancelTapAt != null &&
        now.difference(_lastCancelTapAt!) <= kCancelConfirmWindow) {
      // Second deliberate tap within the confirmation window — cancel.
      _lastCancelTapAt = null;
      _cancelConfirmTimer?.cancel();
      _cancelConfirmTimer = null;
      cancel();
      return;
    }
    // First tap — arm the confirmation window instead of cancelling
    // immediately, so a single accidental tap cannot abort a real SOS.
    _lastCancelTapAt = now;
    _announce(
      'sos_cancel_confirm',
      barge: true,
      isRelevant: _duringCountdown(() => _lastCancelTapAt == now),
    );
    _cancelConfirmTimer?.cancel();
    _cancelConfirmTimer = Timer(kCancelConfirmWindow, () {
      _lastCancelTapAt = null;
      _cancelConfirmTimer = null;
      if (!_disposed) notifyListeners();
    });
    notifyListeners();
  }

  void requestVoiceCancel() {
    if (!_active) return;
    final now = DateTime.now();
    if (!_voiceConfirmPending) {
      _voiceConfirmPending = true;
      _announce(
        'sos_fall_voice_confirm_prompt',
        barge: true,
        isRelevant: _duringCountdown(() => _voiceConfirmPending),
      );
      _voiceConfirmTimeout?.cancel();
      _voiceConfirmTimeout = Timer(kVoiceConfirmWindow, () {
        _voiceConfirmTimeout = null;
        _voiceConfirmPending = false;
      });
      return;
    }
    final touchOk =
        _lastTouchAt != null &&
        now.difference(_lastTouchAt!) <= kCorroborationWindow;
    final tapOk =
        _lastDeliberateTapAt != null &&
        now.difference(_lastDeliberateTapAt!) <= kCorroborationWindow;
    if (!touchOk && !tapOk) {
      _announce(
        'sos_fall_voice_cancel_rejected',
        barge: true,
        isRelevant: _duringCountdown(),
      );
      _resetVoiceConfirm();
      return;
    }
    _resetVoiceConfirm();
    cancel();
  }

  void _resetVoiceConfirm() {
    _voiceConfirmPending = false;
    _voiceConfirmTimeout?.cancel();
    _voiceConfirmTimeout = null;
  }

  void _tick(Timer t) => _processTick();

  @visibleForTesting
  void processTickForTesting() => _processTick();

  void _processTick() {
    if (!_active || _disposed) return;
    _secondsLeft--;
    if (_secondsLeft <= 0) {
      sendNow();
      return;
    }

    if (_secondsLeft == 12 && _currentDuration.inSeconds >= 13) {
      _triggerDazedCheck();
    }

    if (_dazedCheckPending && _secondsLeft == 7) {
      _evaluateDazedCheck();
      return;
    }

    if (_secondsLeft == 10 || _secondsLeft == 5 || _secondsLeft <= 3) {
      final seconds = _secondsLeft;
      _lastAnnouncedSecond = seconds;
      _announce(
        'sos_fall_countdown',
        seconds: seconds,
        urgency: 0.8,
        barge: true,
        isRelevant: _duringCountdown(() => _lastAnnouncedSecond == seconds),
      );
      if (_secondsLeft == 10 || _secondsLeft == 5) {
        _restartFallCancelListener();
      }
      if (_secondsLeft == 5) {
        HapticService.vibrate([0, 400, 100, 400, 100, 400]);
      }
    }
    notifyListeners();
  }

  void _triggerDazedCheck() {
    _dazedCheckPending = true;
    HapticService.vibrate([0, 600, 200, 600, 200, 600]);
    _announce(
      'sos_fall_are_you_ok',
      barge: true,
      isRelevant: _duringCountdown(() => _dazedCheckPending),
    );
    _restartFallCancelListener();
  }

  void _evaluateDazedCheck() {
    if (!_dazedCheckPending) return;
    _dazedCheckPending = false;

    final motion = motionStateProvider?.call();
    if (motion != null && motion != MotionState.stationary) {
      FieldLogger.instance.log('fall_dazed_path', {
        'outcome': 'mobile_cancel',
        'secondsLeft': _secondsLeft,
      });
      cancel();
    } else {
      FieldLogger.instance.log('fall_dazed_path', {
        'outcome': 'stationary_early_sos',
        'secondsLeft': _secondsLeft,
      });
      sendNow();
    }
  }

  /// Escalate an existing countdown, including an explicit manual SOS request.
  /// All expiry paths enter the same single in-flight attempt.
  void sendNow() {
    if (!_active || _disposed) return;
    _timer?.cancel();
    _active = false;
    _dazedCheckPending = false;
    _stopFallCancelListener();
    _stopCorroborationSensor();
    _resetVoiceConfirm();
    unawaited(_sendFallSos());
  }

  /// Share one attempt with fall escalation. A manual request during an
  /// existing countdown sends immediately without announcing a cancellation.
  Future<SosResult?> sendManually() {
    if (_disposed || _deliveryState.phase == SosUiPhase.sending) {
      return Future.value();
    }
    final afterFall = _active;
    if (_active) {
      _timer?.cancel();
      _active = false;
      _dazedCheckPending = false;
      _stopFallCancelListener();
      _stopCorroborationSensor();
      _resetVoiceConfirm();
    }
    return _sendFallSos(afterFall: afterFall);
  }

  Future<SosResult?> _sendFallSos({bool afterFall = true}) async {
    if (_disposed || _deliveryState.phase == SosUiPhase.sending) return null;
    final attempt = ++_sosAttempt;
    _deliveryState = const SosUiState.sending();
    _lastCancelTapAt = null;
    _cancelConfirmTimer?.cancel();
    _cancelConfirmTimer = null;
    notifyListeners();
    bool isSending() =>
        !_disposed &&
        _sosAttempt == attempt &&
        _deliveryState.phase == SosUiPhase.sending;
    final hasContact = (sos.contactNumber ?? '').isNotEmpty;
    if (!hasContact) {
      _announce('sos_112_fallback', isRelevant: isSending);
    }
    final replaceKey = afterFall ? 'fall_sos_delivery' : 'manual_sos_delivery';
    _announce(
      'sos_sending',
      replaceKey: replaceKey,
      alertCue: true,
      isRelevant: isSending,
    );
    SosResult result;
    try {
      result = await sos.sendSos();
    } catch (_) {
      result = SosResult.error;
    }
    if (_disposed) return null;
    final resultState = SosUiState.result(result, afterFall: afterFall);
    _deliveryState = resultState;
    notifyListeners();

    final delivered =
        result == SosResult.sent ||
        result == SosResult.sentFallback ||
        result == SosResult.sentWithoutLocation;
    // E-2: composerOpened / dialerOpened mean the user still has to take
    // manual action — do NOT mark the SOS as sent or start the lockout.
    if (delivered && afterFall) onSosSent?.call();
    // E-2: guide the user to complete the send / call manually.
    if (result == SosResult.composerOpened ||
        result == SosResult.dialerOpened) {
      HapticService.vibrate(const [0, 200, 100, 200]);
    }
    _announce(
      resultState.messageKey,
      replaceKey: replaceKey,
      alertCue: true,
      isRelevant: () =>
          !_disposed &&
          _sosAttempt == attempt &&
          identical(_deliveryState, resultState),
    );
    return result;
  }

  void _startFallCancelListener() {
    if (_cancelListenerActive) return;
    _cancelListenerActive = true;
    _voiceAllowed = false;
    _voicePreparing = true;
    final generation = ++_voiceGeneration;
    unawaited(() async {
      var allowed = false;
      try {
        allowed = await (prepareVoiceInput?.call() ?? Future.value(true));
      } catch (_) {}
      if (generation != _voiceGeneration || !_active || _disposed) return;
      _voicePreparing = false;
      _voiceAllowed = allowed;
      if (!allowed) return;
      await voice.startContinuousListening(
        sessionDuration: _currentDuration,
        listenFor: const Duration(seconds: 30),
        pauseFor: const Duration(seconds: 5),
      );
    }());
  }

  void _restartFallCancelListener() {
    if (!_cancelListenerActive || _voicePreparing || !_voiceAllowed) return;

    voice.extendContinuousDeadline(Duration(seconds: _secondsLeft + 1));
    if (voice.isListening) return;
    unawaited(
      voice.startContinuousListening(
        sessionDuration: Duration(seconds: _secondsLeft + 1),
        listenFor: const Duration(seconds: 30),
        pauseFor: const Duration(seconds: 5),
      ),
    );
  }

  void _stopFallCancelListener() {
    ++_voiceGeneration;
    _voicePreparing = false;
    _voiceAllowed = false;
    _cancelListenerActive = false;
    unawaited(voice.stopListening());
  }

  void _startCorroborationSensor() {
    _userAccelSub?.cancel();
    _userAccelAboveStartedAt = null;
    _lastDeliberateTapAt = null;
    try {
      _userAccelSub = userAccelerometerEventStream(
        samplingPeriod: const Duration(milliseconds: 50),
      ).listen(_onUserAccel, onError: (_) {});
    } catch (_) {
      _userAccelSub = null;
    }
  }

  void _stopCorroborationSensor() {
    _userAccelSub?.cancel();
    _userAccelSub = null;
    _userAccelAboveStartedAt = null;
  }

  void _onUserAccel(UserAccelerometerEvent e) {
    final mag = math.sqrt(e.x * e.x + e.y * e.y + e.z * e.z);
    final now = DateTime.now();

    final threshold =
        deliberateTapThresholdProvider?.call() ?? kDeliberateTapThresholdMps2;
    if (mag > threshold) {
      _userAccelAboveStartedAt ??= now;
      return;
    }
    final aboveStart = _userAccelAboveStartedAt;
    if (aboveStart == null) return;
    final duration = now.difference(aboveStart);
    _userAccelAboveStartedAt = null;
    if (duration <= kDeliberateTapMaxDuration) {
      _lastDeliberateTapAt = now;
    }
  }

  /// Ceil-rounded second scaling so a 15 s window at 0.7 becomes 11 s
  /// (10.5 rounded up), not 10 s — the ceiling errs on the side of leaving
  /// the user slightly more time rather than slightly less.
  @visibleForTesting
  static Duration scaleDurationForTesting(Duration base, double scale) =>
      _scaleDuration(base, scale);

  static Duration _scaleDuration(Duration base, double scale) {
    final scaled = (base.inMilliseconds * scale).ceil();
    final seconds = (scaled / 1000).ceil();
    return Duration(seconds: seconds.clamp(1, 1 << 30));
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _voiceConfirmTimeout?.cancel();
    _cancelConfirmTimer?.cancel();
    _userAccelSub?.cancel();
    super.dispose();
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../models/speech_job.dart';
import '../models/strings.dart';
import '../safety/alerts/feedback_command.dart';
import '../safety/planning/safety_action.dart';
import '../services/fall_detector.dart' show FallClass;
import '../services/fall_countdown_notification.dart';
import '../safety/alerts/alert_cues.dart';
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

  final FallCountdownNotification? notification;
  final DateTime Function() _now;

  static const Duration kInitialDuration = Duration(seconds: 15);
  static const Duration kCollapseDuration = Duration(seconds: 30);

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
  late DateTime _deadline;
  int _secondsLeft = 0;
  bool _foreground = true;
  bool _active = false;
  int _countdownGeneration = 0;
  int? _notificationIncident;
  int _notificationAction = 0;
  bool _extendedForConfirmation = false;
  int? _lastAnnouncedSecond;
  int _sosAttempt = 0;
  bool _cancelListenerActive = false;
  int _voiceGeneration = 0;
  bool _voicePreparing = false;
  bool _voiceAllowed = true;
  Future<bool>? _voiceRelease;
  bool _disposed = false;
  SosUiState _deliveryState = const SosUiState.idle();
  bool _followUpProblem = false;

  DateTime? _voiceConfirmUntil;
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
    this.notification,
    this.deliberateTapThresholdProvider,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now {
    notification?.listen(_onNotificationAction);
  }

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
    AlertCue? cue,
    bool barge = false,
    double urgency = 1,
    SpeechPriority legacyPriority = SpeechPriority.critical,
    bool Function()? isRelevant,
  }) {
    final text = seconds == null ? null : fallCountdownPhrase(seconds);
    final submit = onSafetyFeedback;
    if (submit == null) {
      tts.say(
        text ?? S.say(speechKey),
        legacyPriority,
        barge: barge,
        trackId: seconds == null ? null : _fallCountdownSpeechTrackId,
        skipHaptic: true,
      );
      if (cue != null) {
        unawaited(HapticService.playCue(cue, urgent: cue == AlertCue.problem));
      }
      return;
    }

    final now = _now();
    final identity = 'emergency:${replaceKey ?? speechKey}';
    submit(
      FeedbackCommand(
        actionId: '$identity:${now.microsecondsSinceEpoch}',
        sceneRevision: -1,
        speechKey: speechKey,
        localizedText: text,
        earcon: FeedbackEarcon.none,
        hapticPattern: switch (cue) {
          AlertCue.sos => FeedbackHapticPattern.sos,
          AlertCue.problem => FeedbackHapticPattern.sensingDegraded,
          AlertCue.done => FeedbackHapticPattern.confirmation,
          _ => FeedbackHapticPattern.none,
        },
        priority: SafetyPriority.p0Emergency,
        source: FeedbackCommandSource.emergency,
        actionKind: null,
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
      : _deliveryState.withFollowUpProblem(_followUpProblem);

  void dismissStatus() {
    if (_active || _deliveryState.phase == SosUiPhase.sending || _disposed) {
      return;
    }
    _followUpProblem = false;
    _deliveryState = const SosUiState.idle();
    notifyListeners();
  }

  /// Sets up the countdown state without starting the real [Timer] or any
  /// platform channels (voice listener, accel stream). Use in unit tests to
  /// drive [processTickForTesting] manually.
  @visibleForTesting
  void initForTesting({required int secondsLeft}) {
    _active = true;
    _countdownGeneration++;
    _lastAnnouncedSecond = null;
    _deliveryState = const SosUiState.idle();
    _deadline = _now().add(Duration(seconds: secondsLeft));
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
    final duration = fallClass == FallClass.collapse
        ? kCollapseDuration
        : kInitialDuration;
    _deadline = _now().add(duration);
    _secondsLeft = duration.inSeconds;
    _extendedForConfirmation = false;
    _lastTouchAt = null;
    _notificationIncident = DateTime.now().microsecondsSinceEpoch;
    _notificationAction = 0;

    final detectedKey = fallClass == FallClass.collapse
        ? 'sos_fall_classb_detected'
        : 'sos_fall_detected';
    _announce(
      detectedKey,
      replaceKey: 'fall_detected',
      cue: AlertCue.sos,
      barge: true,
      isRelevant: _duringCountdown(),
    );
    _announce(
      'sos_fall_cancel_hint',
      urgency: 0.25,
      legacyPriority: SpeechPriority.warning,
      isRelevant: _duringCountdown(),
    );

    _startFallCancelListener();
    _startCorroborationSensor();
    _publishNotification();

    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _processTick());
    notifyListeners();
  }

  void cancel() {
    if (!_active || _disposed) return;
    _finishCountdown();
    _deliveryState = const SosUiState.cancelled();
    final generation = _countdownGeneration;
    _announce(
      'sos_fall_cancelled',
      cue: AlertCue.done,
      isRelevant: () =>
          !_disposed &&
          _countdownGeneration == generation &&
          _deliveryState.phase == SosUiPhase.cancelled,
    );
    onCancelled?.call();
    notifyListeners();
  }

  void notifyTouch() {
    if (_disposed || !_active) return;
    final now = _now();
    if (!now.isBefore(_deadline)) {
      sendNow();
      return;
    }
    _lastTouchAt = now;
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
    _reserveConfirmation(now.add(kCancelConfirmWindow));
    _notificationAction++;
    _publishNotification();
    _announce(
      'sos_cancel_confirm',
      barge: true,
      isRelevant: _duringCountdown(() => _lastCancelTapAt == now),
    );
    _cancelConfirmTimer?.cancel();
    _cancelConfirmTimer = Timer(kCancelConfirmWindow, () {
      _lastCancelTapAt = null;
      _cancelConfirmTimer = null;
      _notificationAction++;
      _publishNotification();
      _processTick();
      if (_active && !_disposed) notifyListeners();
    });
    notifyListeners();
  }

  void requestVoiceCancel() {
    if (!_active || !_foreground) return;
    final now = _now();
    if (!now.isBefore(_deadline)) {
      sendNow();
      return;
    }
    final until = _voiceConfirmUntil;
    if (until == null || !now.isBefore(until)) {
      final confirmUntil = now.add(kVoiceConfirmWindow);
      _voiceConfirmUntil = confirmUntil;
      _reserveConfirmation(confirmUntil);
      _publishNotification();
      _announce(
        'sos_fall_voice_confirm_prompt',
        barge: true,
        isRelevant: _duringCountdown(
          () =>
              _voiceConfirmUntil == confirmUntil &&
              _now().isBefore(confirmUntil),
        ),
      );
      notifyListeners();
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
      _voiceConfirmUntil = null;
      return;
    }
    cancel();
  }

  void _reserveConfirmation(DateTime end) {
    if (_extendedForConfirmation || !end.isAfter(_deadline)) return;
    _extendedForConfirmation = true;
    _deadline = end;
    _secondsLeft = _remainingSeconds(_now());
  }

  int _remainingSeconds(DateTime now) =>
      (_deadline.difference(now).inMicroseconds /
              Duration.microsecondsPerSecond)
          .ceil();

  @visibleForTesting
  void processTickForTesting() {
    if (!_active) return;
    _deadline = _deadline.subtract(const Duration(seconds: 1));
    _processTick();
  }

  void _processTick() {
    if (!_active || _disposed) return;
    final previous = _secondsLeft;
    _secondsLeft = _remainingSeconds(_now());
    if (_secondsLeft <= 0) {
      sendNow();
      return;
    }

    if (_secondsLeft == previous) return;

    if (_secondsLeft == 10 || _secondsLeft == 5 || _secondsLeft <= 3) {
      final seconds = _secondsLeft;
      _lastAnnouncedSecond = seconds;
      _announce(
        'sos_fall_countdown',
        seconds: seconds,
        urgency: 0.8,
        barge: true,
        cue: _secondsLeft == 5 ? AlertCue.sos : null,
        isRelevant: _duringCountdown(() => _lastAnnouncedSecond == seconds),
      );
      if (_secondsLeft == 10 || _secondsLeft == 5) {
        _restartFallCancelListener();
      }
    }
    notifyListeners();
  }

  void setForeground(bool value) {
    if (_disposed || _foreground == value) return;
    _foreground = value;
    if (!_active) return;
    if (!value) {
      _voiceConfirmUntil = null;
      _lastDeliberateTapAt = null;
      _stopCorroborationSensor();
      _stopFallCancelListener();
    }
    _processTick();
    if (value && _active) {
      _startCorroborationSensor();
      _startFallCancelListener();
    }
  }

  void _publishNotification() {
    final incident = _notificationIncident;
    if (!_active || incident == null) return;
    final pending = _lastCancelTapAt != null;
    notification?.show(
      incident: incident,
      actionVersion: _notificationAction,
      remaining: _deadline.difference(_now()),
      confirmationRemaining: _lastCancelTapAt
          ?.add(kCancelConfirmWindow)
          .difference(_now()),
      title: S.get('sos_fall_detected'),
      body: S.get(
        pending ? 'sos_cancel_pending_hint' : 'sos_cancel_action_hint',
      ),
      actionLabel: S.get(
        pending ? 'sos_confirm_cancel_action' : 'sos_cancel_action',
      ),
    );
  }

  void _onNotificationAction(int incident, int actionVersion) {
    if (!_active ||
        incident != _notificationIncident ||
        actionVersion != _notificationAction) {
      return;
    }
    notifyTouch();
  }

  void _finishCountdown() {
    _timer?.cancel();
    _active = false;
    _secondsLeft = 0;
    _stopFallCancelListener();
    _stopCorroborationSensor();
    _voiceConfirmUntil = null;
    _lastCancelTapAt = null;
    _cancelConfirmTimer?.cancel();
    _cancelConfirmTimer = null;
    final incident = _notificationIncident;
    if (incident != null) notification?.clear(incident);
    _notificationIncident = null;
  }

  /// Escalate an existing countdown, including an explicit manual SOS request.
  /// All expiry paths enter the same single in-flight attempt.
  void sendNow() {
    if (!_active || _disposed) return;
    _finishCountdown();
    unawaited(_sendFallSos());
  }

  /// Share one attempt with fall escalation. A manual request during an
  /// existing countdown sends immediately without announcing a cancellation.
  Future<SosResult?> sendManually() {
    if (_disposed || _deliveryState.phase == SosUiPhase.sending) {
      return Future.value();
    }
    final afterFall = _active;
    if (_active) _finishCountdown();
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
    final replaceKey = afterFall ? 'fall_sos_delivery' : 'manual_sos_delivery';
    _announce(
      'sos_sending',
      replaceKey: replaceKey,
      cue: AlertCue.sos,
      isRelevant: isSending,
    );
    SosResult result;
    try {
      result = await sos.sendSos();
    } catch (_) {
      result = SosResult.error;
    }
    if (_disposed) return null;
    if (result.smsAccepted && afterFall) {
      sos.rememberFallSosRecipient();
      onSosSent?.call();
    }
    _showResult(result, replaceKey: replaceKey, afterFall: afterFall);
    return result;
  }

  Future<void> openDialer() => _openExternal(sos.openEmergencyDialer);
  Future<void> openSmsDraft() => _openExternal(sos.openSmsDraft);

  Future<void> _openExternal(Future<SosResult> Function() open) async {
    if (_disposed || _active || _deliveryState.phase == SosUiPhase.sending) {
      return;
    }
    ++_sosAttempt;
    _deliveryState = const SosUiState.sending();
    notifyListeners();
    SosResult result;
    try {
      result = await open();
    } catch (_) {
      result = SosResult.error;
    }
    if (!_disposed) _showResult(result, replaceKey: 'manual_sos_delivery');
  }

  void repeatStatus() {
    final state = uiState;
    if (_disposed || state.phase != SosUiPhase.result) return;
    final attempt = _sosAttempt;
    _announce(
      state.messageKey,
      replaceKey: 'sos_repeat',
      isRelevant: () =>
          !_disposed &&
          !_active &&
          _sosAttempt == attempt &&
          uiState.messageKey == state.messageKey,
    );
    if (state.followUpProblem && state.result != null) {
      _announce(
        'sos_follow_up_unconfirmed',
        urgency: 0.5,
        isRelevant: () => !_disposed && _followUpProblem,
      );
    }
  }

  void reportFollowUp(SosResult result) {
    if (_disposed || result.smsAccepted) return;
    _followUpProblem = true;
    _announce(
      'sos_follow_up_unconfirmed',
      cue: AlertCue.problem,
      urgency: 0.5,
      legacyPriority: SpeechPriority.warning,
      isRelevant: () => !_disposed && _followUpProblem,
    );
    notifyListeners();
  }

  void _showResult(
    SosResult result, {
    required String replaceKey,
    bool afterFall = false,
  }) {
    final attempt = _sosAttempt;
    final resultState = SosUiState.result(result, afterFall: afterFall);
    _deliveryState = resultState;
    notifyListeners();

    _announce(
      resultState.messageKey,
      replaceKey: replaceKey,
      cue: result.smsAccepted
          ? AlertCue.sos
          : switch (result) {
              // The user still has to finish the send or the call.
              SosResult.composerOpened ||
              SosResult.dialerOpened => AlertCue.sos,
              _ => AlertCue.problem,
            },
      isRelevant: () =>
          !_disposed &&
          _sosAttempt == attempt &&
          identical(_deliveryState, resultState),
    );
  }

  void _startFallCancelListener() {
    if (_cancelListenerActive || !_foreground) return;
    _cancelListenerActive = true;
    _voiceAllowed = false;
    _voicePreparing = true;
    final generation = ++_voiceGeneration;
    unawaited(() async {
      var allowed = false;
      try {
        allowed =
            await (_voiceRelease ?? Future.value(true)) &&
            await (prepareVoiceInput?.call() ?? Future.value(true));
      } catch (_) {}
      if (generation != _voiceGeneration || !_active || _disposed) return;
      _voicePreparing = false;
      _voiceAllowed = allowed;
      if (!allowed) return;
      await voice.startContinuousListening(
        sessionDuration: _deadline.difference(_now()),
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
    final wasActive = _cancelListenerActive;
    ++_voiceGeneration;
    _voicePreparing = false;
    _voiceAllowed = false;
    _cancelListenerActive = false;
    if (wasActive) {
      final release = voice.releaseMicrophone();
      _voiceRelease = release;
      unawaited(
        release.whenComplete(() {
          if (identical(_voiceRelease, release)) _voiceRelease = null;
        }),
      );
    }
  }

  void _startCorroborationSensor() {
    if (!_foreground) return;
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
    final now = _now();
    final sampleAt = e.timestamp;
    final age = now.difference(sampleAt);
    if (!_active ||
        !_foreground ||
        !mag.isFinite ||
        age.isNegative ||
        age > const Duration(milliseconds: 250)) {
      return;
    }

    final threshold =
        deliberateTapThresholdProvider?.call() ?? kDeliberateTapThresholdMps2;
    if (mag > threshold) {
      _userAccelAboveStartedAt ??= sampleAt;
      return;
    }
    final aboveStart = _userAccelAboveStartedAt;
    if (aboveStart == null) return;
    final duration = sampleAt.difference(aboveStart);
    _userAccelAboveStartedAt = null;
    if (!duration.isNegative && duration <= kDeliberateTapMaxDuration) {
      _lastDeliberateTapAt = sampleAt;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_active) _finishCountdown();
    notification?.dispose();
    super.dispose();
  }
}

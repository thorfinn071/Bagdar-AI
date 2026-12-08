import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:audio_session/audio_session.dart';
import '../core/performance/feedback_delivery_performance.dart';
import '../../models/constants.dart'
    show kTtsStallTimeout;
import '../../models/speech_job.dart';
import '../../models/strings.dart';
import '../../models/tts_engine.dart';
import '../safety/alerts/feedback_command.dart';
import '../safety/planning/safety_action.dart';
import '../safety/alerts/alert_cues.dart';
import 'haptic_service.dart';
import 'field_logger.dart';
import 'native_tts_bridge.dart';
import 'settings_service.dart';

class TtsService {
  final Map<String, Completer<bool>> _interactionReceipts = {};
  static int _interactionSequence = 0;

  /// Correlated playback for a normal voice prompt. It cannot barge into an
  /// alert, and a dropped/cancelled utterance cannot open command input.
  Future<bool> speakInteraction(String text) async {
    if (!isReady) return false;
    final id = 'voice-interaction-${++_interactionSequence}';
    final receipt = Completer<bool>();
    _interactionReceipts[id] = receipt;
    _enqueue(
      text,
      SpeechPriority.info,
      actionId: id,
      skipHaptic: true,
      deduplicate: false,
    );
    try {
      final played = await receipt.future.timeout(
        const Duration(seconds: 35),
        onTimeout: () => false,
      );
      if (!played) return false;
      // A native completion can precede the platform acknowledgement/focus
      // release. Both must settle before microphone input is allowed.
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (_speaking ||
          _queue.isNotEmpty ||
          _pumpRunning ||
          _pendingPlatformCalls != 0) {
        if (DateTime.now().isAfter(deadline) || !isReady) return false;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return isReady;
    } finally {
      _interactionReceipts.remove(id);
      _queue.removeWhere((job) => job.actionId == id);
    }
  }

  void cancelInteractionSpeech() {
    final ids = _interactionReceipts.keys.toSet();
    _queue.removeWhere((job) => ids.contains(job.actionId));
    for (final receipt in _interactionReceipts.values) {
      if (!receipt.isCompleted) receipt.complete(false);
    }
  }

  final Set<VoidCallback> _speechRequestListeners = {};
  void addSpeechRequestListener(VoidCallback listener) =>
      _speechRequestListeners.add(listener);
  void removeSpeechRequestListener(VoidCallback listener) =>
      _speechRequestListeners.remove(listener);

  void _notifySpeechRequested() {
    // Synchronous invalidation only: microphone teardown never delays alerts.
    for (final listener in List<VoidCallback>.of(_speechRequestListeners)) {
      try {
        listener();
      } catch (_) {}
    }
  }

  static const Duration _kCriticalStaleAfter = Duration(seconds: 4);
  static const Duration _audioRouteStabilization = Duration(milliseconds: 50);
  static const int _kMaxCriticalQueueLength = 4;

  FlutterTts? _ttsImpl;
  FlutterTts get _tts => _ttsImpl ??= FlutterTts();
  AudioSession? _session;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;

  bool _ready = false;
  bool _speaking = false;
  bool get speaking => _speaking;
  bool get isReady => _ready && !_backendQuarantined;
  bool get canStartSpeech =>
      isReady && _focusInterruption == null && _routeRecovery == null;
  int _playbackErrors = 0;
  int _playbackStalls = 0;
  int get playbackErrors => _playbackErrors;
  int get playbackStalls => _playbackStalls;
  bool _languageAvailable = true;
  bool _usingEnglishFallback = false;
  bool _testMode = false;
  DateTime Function() _now = DateTime.now;
  String _requestedLang = 'ru-RU';
  final List<SpeechJob> _queue = [];

  KkTtsEngine? _activeKkEngine;
  bool _bridgeListenersAttached = false;

  bool? _kkSystemTtsAvailableOverride;

  bool _initStarted = false;
  Completer<void>? _initCompleter;

  bool _currentIsCritical = false;
  int _playbackGeneration = 0;
  bool _pumpRunning = false;
  bool _releaseFocusAfterPump = false;
  bool _speechSubmitted = false;
  bool _useRequestIds =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static int _requestSequence = 0;
  String? _currentRequestId;
  SpeechJob? _deliveryJob;
  SpeechJob? _activeJob;
  SpeechJob? _interruptedAlert;
  Timer? _interruptedAlertExpiry;
  AudioInterruptionType? _focusInterruption;
  Timer? _routeRecovery;
  int? _requestAtUs;
  bool _startObserved = false;
  String _deliveryBackend = 'unavailable';
  FeedbackDeliveryPerformance _delivery = FeedbackDeliveryPerformance.instance;
  Duration _platformOperationTimeout = const Duration(seconds: 2);
  int _pendingPlatformCalls = 0;
  bool _backendQuarantined = false;
  bool _restoringPlayback = false;
  bool get playbackQuarantined => _backendQuarantined;
  int get pendingPlatformCalls => _pendingPlatformCalls;
  Future<void>? _backendStop;
  Timer? _pumpTimer;
  DateTime _currentSpeakStartedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSpeechEndedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Completer<void>? _currentSpeechCompleter;

  String? _currentText;
  SpeechPriority? _currentPriority;

  static final TtsService _instance = TtsService._();
  static TtsService get instance => _instance;

  TtsService._();

  @Deprecated('Use TtsService.instance')
  factory TtsService() => _instance;

  @visibleForTesting
  TtsService.forTesting() {
    _ready = true;
    _testMode = true;
  }

  /// Runs the production queue against a platform-channel test double.
  @visibleForTesting
  TtsService.forPlaybackTesting({
    required FlutterTts tts,
    DateTime Function()? now,
    AudioSession? audioSession,
    bool useRequestIds = false,
    bool listenToAudioSession = false,
    Duration platformOperationTimeout = const Duration(seconds: 2),
    FeedbackDeliveryPerformance? deliveryPerformance,
  }) {
    _ttsImpl = tts;
    _now = now ?? DateTime.now;
    _session = audioSession;
    _useRequestIds = useRequestIds;
    _platformOperationTimeout = platformOperationTimeout;
    _delivery = deliveryPerformance ?? FeedbackDeliveryPerformance();
    _ready = true;
    _attachPlaybackHandlers();
    _attachBridgeListeners();
    if (listenToAudioSession) _listenToAudioSession();
  }

  @visibleForTesting
  List<SpeechJob> get queueSnapshot => List.unmodifiable(_queue);

  @visibleForTesting
  void pruneStaleCriticalsForTesting(DateTime now, {Duration? maxAge}) =>
      _pruneStaleCriticals(now, maxAge: maxAge);

  /// Safety audit 2026-06 test hook: puts the *singleton* [instance] into the
  /// same ready/test-mode state as [TtsService.forTesting]. Production code
  /// (e.g. CameraViewModel) always wires to [instance], which is never ready
  /// in a unit-test process (no real platform channel), so [say] would
  /// otherwise no-op before ever reaching [queueSnapshot]. Does not touch any
  /// platform channel.
  @visibleForTesting
  void debugForceTestReady() {
    _ready = true;
    _testMode = true;
  }

  void _pruneStaleCriticals(DateTime now, {Duration? maxAge}) {
    if (maxAge == null) return;
    _removeQueuedWhere(
      (j) =>
          j.priority == SpeechPriority.critical &&
          now.difference(j.enqueuedAt) > maxAge,
    );
  }

  void _purgeExpiredJobs(DateTime now) {
    _removeQueuedWhere((job) {
      if (!job.isExpiredAt(now)) return false;
      FieldLogger.instance.log('tts_queue_drop', {
        'reason': 'job_ttl_expired',
        'action_id': job.actionId,
        'hazard_id': job.hazardId,
        'priority': job.priority.name,
      });
      return true;
    });
  }

  void _removeQueuedWhere(bool Function(SpeechJob) shouldRemove) {
    _queue.removeWhere((job) {
      if (!shouldRemove(job)) return false;
      job.playback?.finish();
      return true;
    });
  }

  void _finishActiveJob({bool playedToEnd = false}) {
    _activeJob?.playback?.finish(playedToEnd: playedToEnd);
    _activeJob = null;
  }

  void Function()? onAudioRouteInterrupted;
  void Function()? onAudioRouteResumed;
  void Function()? onTtsStall;

  void Function()? onTtsUnavailable;
  void Function()? onPlaybackStarted;
  void Function()? onPlaybackFailed;

  Timer? _stallTimer;

  bool get languageAvailable => _languageAvailable;
  bool get usingEnglishFallback => _usingEnglishFallback;

  /// Currently active Kazakh TTS engine, or `null` when the requested
  /// language is not Kazakh (or [_resolveKkEngine] has not run yet).
  KkTtsEngine? get activeKkEngine => _activeKkEngine;

  /// True when the active Kazakh engine routes through the native bridge
  /// instead of `flutter_tts`. Used by [_pump], [stop], and
  /// [_interruptAndSpeak] to dispatch correctly.
  bool get _useNativeBackend =>
      _activeKkEngine != null && _activeKkEngine!.usesNativeBridge;

  String _lastText = '';
  int? _lastTrackId;
  DateTime _lastTime = DateTime.fromMillisecondsSinceEpoch(0);

  DateTime get lastSpokenAt => _lastTime;

  double _currentRate = 0.50;
  double _userRateMultiplier = 1.0;
  double _userVolume = 1.0;

  bool _reverseVehicleSuspected = false;
  set reverseVehicleSuspected(bool v) => _reverseVehicleSuspected = v;

  Future<void> setUserRate(double multiplier) async {
    final clamped = multiplier.clamp(0.5, 2.0);
    if ((clamped - _userRateMultiplier).abs() < 0.01) return;
    _userRateMultiplier = clamped;

    _currentRate = -1;
  }

  Future<void> setUserVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    if ((clamped - _userVolume).abs() < 0.01) return;
    _userVolume = clamped;
    if (isReady && !_testMode) {
      try {
        await _waitPlatform(() => _tts.setVolume(clamped), 'user_volume');
      } catch (_) {}
    }
  }

  static const double _rateCritical = 0.65;
  static const double _rateWarning = 0.50;
  static const double _rateInfo = 0.45;

  static double _rateFor(SpeechPriority p) {
    switch (p) {
      case SpeechPriority.critical:
        return _rateCritical;
      case SpeechPriority.warning:
        return _rateWarning;
      case SpeechPriority.info:
        return _rateInfo;
    }
  }

  Future<void> init() async {
    if (_backendQuarantined) {
      if (_ready) {
        await retryPlayback();
        return;
      }
      if (_pendingPlatformCalls != 0 || _backendStop != null) return;
      _backendQuarantined = false;
    }
    if (_ready) return;
    if (_initStarted && _initCompleter != null) {
      return _initCompleter!.future;
    }
    _initStarted = true;
    _initCompleter = Completer<void>();
    try {
      _session = await AudioSession.instance;
      await _session?.configure(
        const AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playback,
          avAudioSessionCategoryOptions:
              AVAudioSessionCategoryOptions.duckOthers,
          avAudioSessionMode: AVAudioSessionMode.spokenAudio,
          avAudioSessionRouteSharingPolicy:
              AVAudioSessionRouteSharingPolicy.defaultPolicy,
          avAudioSessionSetActiveOptions: AVAudioSessionSetActiveOptions.none,
          androidAudioAttributes: AndroidAudioAttributes(
            usage: AndroidAudioUsage.assistanceAccessibility,
            contentType: AndroidAudioContentType.speech,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gainTransient,
          androidWillPauseWhenDucked: true,
        ),
      );

      await _interruptionSub?.cancel();
      await _noisySub?.cancel();
      _listenToAudioSession();

      _requestedLang = 'ru-RU';
      await _applyLanguage(_requestedLang);
      await _tts.setSpeechRate(_currentRate);
      await _tts.setVolume(_userVolume);
      await _tts.setPitch(1.0);

      _attachPlaybackHandlers();

      _ready = true;

      try {
        await _tts.setVolume(0.0);
        unawaited(_tts.speak('.'));
        await Future<void>.delayed(const Duration(milliseconds: 250));
        await _tts.stop();
        _speaking = false;
        await _tts.setVolume(_userVolume);
      } catch (_) {}
      if (!(_initCompleter?.isCompleted ?? true)) {
        _initCompleter!.complete();
      }
    } catch (_) {
      _ready = false;
      _initStarted = false; // Explicit retry after failed initialization.
      if (!(_initCompleter?.isCompleted ?? true)) {
        _initCompleter!.complete();
      }
    }
  }

  void _attachPlaybackHandlers() {
    _tts.requestEventHandler = (type, id, reason) =>
        _handleSpeechEvent(type, id, reason, native: false);
    _tts.setStartHandler(() {
      if (!_useRequestIds) _handleNativeSpeechStart();
    });
    _tts.setCompletionHandler(() {
      if (!_useRequestIds) _handleNativeSpeechComplete();
    });
    _tts.setErrorHandler((message) {
      if (!_useRequestIds) {
        _handleNativeSpeechError(message.toString(), native: false);
      }
    });
  }

  void _completeCurrentSpeech() {
    final c = _currentSpeechCompleter;
    _currentSpeechCompleter = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  Future<void> awaitCurrentSpeech() async {
    if (_testMode) return;
    if (!_speaking && _queue.isEmpty) return;
    _currentSpeechCompleter ??= Completer<void>();
    await _currentSpeechCompleter!.future;
  }

  /// Wait until the TTS queue is completely drained and no speech is
  /// active. Unlike [awaitCurrentSpeech] which resolves after a single
  /// utterance, this loops until the entire queue is empty.
  Future<void> awaitIdle() async {
    if (_testMode) return;
    while (_speaking || _queue.isNotEmpty) {
      _currentSpeechCompleter ??= Completer<void>();
      await _currentSpeechCompleter!.future;
    }
  }

  Future<void> setLanguage(String bcp47Tag) async {
    await stop();
    _requestedLang = bcp47Tag;
    _usingEnglishFallback = false;
    if (_backendQuarantined) return;
    try {
      await _waitPlatform(() => _applyLanguage(bcp47Tag), 'user_language');
    } catch (_) {}
  }

  void Function()? onKazakhVoiceMissing;

  /// Fired whenever [_resolveKkEngine] commits a new Kazakh engine.
  /// Used by the UI / FieldLogger to surface engine changes (e.g. announce
  /// "using RHVoice for Kazakh") without TtsService itself having to
  /// barge-speak from inside `_applyLanguage`.
  void Function(KkTtsEngine engine)? onKazakhEngineResolved;

  Future<void> preClaimAudioFocus() async {
    if (_backendQuarantined) await retryPlayback();
    if (!isReady || _pendingPlatformCalls != 0) return;
    try {
      await _waitPlatform(
        () async => _session?.setActive(true),
        'preclaim_audio_focus',
      );
    } catch (_) {}
  }

  /// Enumerate available TTS voices. Each voice is a map with at least
  /// 'name' and 'locale' keys. Returns an empty list on failure.
  Future<List<Map<String, String>>> getAvailableVoices() async {
    if (_testMode) return [];
    try {
      final raw = await _tts.getVoices;
      if (raw is List) {
        return raw
            .whereType<Map>()
            .map((m) => m.map((k, v) => MapEntry(k.toString(), v.toString())))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  /// Select a specific TTS voice by name and locale.
  Future<void> setVoice(Map<String, String> voice) async {
    if (_testMode || _backendQuarantined) return;
    try {
      await _waitPlatform(() => _tts.setVoice(voice), 'user_voice');
    } catch (_) {}
  }

  /// Auto-select the highest-quality voice for [bcp47Tag]. Prefers voices
  /// whose name contains quality indicators ('enhanced', 'hq', 'network')
  /// and avoids low-quality markers ('legacy', 'compact').
  Future<void> _selectBestVoice(String bcp47Tag) async {
    if (_testMode) return;
    try {
      final voices = await getAvailableVoices();
      if (voices.isEmpty) return;

      final primary = bcp47Tag.split('-').first.toLowerCase();
      final matching = voices.where((v) {
        final locale = (v['locale'] ?? '').toLowerCase();
        return locale.startsWith(primary);
      }).toList();

      if (matching.isEmpty) return;

      // Score each voice: prefer quality indicators, penalize low-quality ones.
      Map<String, String>? best;
      int bestScore = -999;
      for (final v in matching) {
        final name = (v['name'] ?? '').toLowerCase();
        final voiceLocale = (v['locale'] ?? '').toLowerCase();
        int score = 0;
        if (name.contains('enhanced')) score += 3;
        if (name.contains('hq') || name.contains('high')) score += 2;
        if (name.contains('network')) score += 2;
        if (name.contains('premium')) score += 3;
        if (name.contains('local')) score += 1;
        if (name.contains('legacy')) score -= 3;
        if (name.contains('compact')) score -= 2;

        // For English: strongly penalize Indian accent, prefer US/GB/AU
        if (primary == 'en') {
          if (voiceLocale.contains('en-in') ||
              voiceLocale.contains('en_in') ||
              name.contains('india') ||
              name.contains('hindi')) {
            score -= 5;
          }
          if (voiceLocale.contains('en-us') || voiceLocale.contains('en_us')) {
            score += 2;
          } else if (voiceLocale.contains('en-gb') ||
              voiceLocale.contains('en_gb') ||
              voiceLocale.contains('en-au') ||
              voiceLocale.contains('en_au')) {
            score += 1;
          }
        }

        if (score > bestScore) {
          bestScore = score;
          best = v;
        }
      }

      if (best != null) {
        await _tts.setVoice({
          'name': best['name'] ?? '',
          'locale': best['locale'] ?? '',
        });
        debugPrint(
          'TtsService: selected voice "${best['name']}" '
          'for $bcp47Tag (score=$bestScore)',
        );
        FieldLogger.instance.log('tts_voice_selected', {
          'voice': best['name'] ?? '',
          'locale': bcp47Tag,
          'score': bestScore,
        });
      }
    } catch (_) {}
  }

  Future<void> _applyLanguage(String bcp47Tag) async {
    if (bcp47Tag == 'kk-KZ') {
      await _resolveKkEngine();
      await _checkLanguageAvailability(bcp47Tag);
      return;
    }

    _activeKkEngine = null;

    try {
      await _tts.setLanguage(bcp47Tag);
    } catch (_) {}
    await _checkLanguageAvailability(bcp47Tag);
    await _selectBestVoice(bcp47Tag);

    if (!_languageAvailable && !_usingEnglishFallback) {
      try {
        await _tts.setLanguage('en-US');
        _usingEnglishFallback = true;
        AppStrings.setAlertLanguage(AppLanguage.en);
        debugPrint(
          'TtsService: fallback to en-US (requested $bcp47Tag unavailable)',
        );
      } catch (_) {}
    } else if (_languageAvailable) {
      AppStrings.setAlertLanguage(null);
    }
  }

  /// Phase 2 — resolve which Kazakh TTS engine should render `kk-KZ`
  /// speech, following the priority chain:
  ///
  ///   1. System TTS engine that natively supports kk-KZ.
  ///   2. Bagdar-bundled RHVoice (downloaded language pack).
  ///   3. Bagdar-bundled espeak-ng (always available once the .so ships).
  ///   4. Russian fallback (legacy behavior — read kk text with the
  ///      ru-RU voice).
  ///
  /// Steps 2/3 are only attempted when [Settings.enableKazakhStackV2] is
  /// true. The resolver is safe to call from any state and is the only
  /// path that mutates [_activeKkEngine].
  Future<KkTtsEngine> _resolveKkEngine() async {
    if (await _systemHasKkVoice()) {
      try {
        if (!_testMode) {
          await _tts.setLanguage('kk-KZ');
        }
      } catch (_) {
        try {
          if (!_testMode) await _tts.setLanguage('kk');
        } catch (_) {}
      }
      _languageAvailable = true;
      _activeKkEngine = KkTtsEngine.system;
      AppStrings.setAlertLanguage(null);
      FieldLogger.instance.log('tts_kk_engine_used', {'engine': 'system'});
      onKazakhEngineResolved?.call(KkTtsEngine.system);
      return KkTtsEngine.system;
    }

    if (_isKazakhStackV2Enabled()) {
      final engine = await _resolveNativeKkEngine();
      if (engine != null) {
        _activeKkEngine = engine;
        AppStrings.setAlertLanguage(null);
        _attachBridgeListeners();
        FieldLogger.instance.log('tts_kk_engine_used', {'engine': engine.id});
        onKazakhEngineResolved?.call(engine);
        return engine;
      }
    }

    debugPrint(
      'TtsService: no kk voice — falling back to ru-RU for Kazakh text',
    );
    if (!_testMode) {
      await _trySetLanguage('ru-RU');
    }
    // Speak Russian text with the Russian voice. Kazakh read by a Russian
    // voice is hard to follow, and alerts must be understood at once.
    // Anything still built in the UI language is transliterated below.
    AppStrings.setAlertLanguage(AppLanguage.ru);
    onKazakhVoiceMissing?.call();
    _activeKkEngine = KkTtsEngine.russianFallback;
    FieldLogger.instance.log('tts_kk_engine_used', {
      'engine': 'russianFallback',
    });
    onKazakhEngineResolved?.call(KkTtsEngine.russianFallback);
    return KkTtsEngine.russianFallback;
  }

  Future<bool> _systemHasKkVoice() async {
    if (_kkSystemTtsAvailableOverride != null) {
      return _kkSystemTtsAvailableOverride!;
    }
    if (_testMode) return false;
    try {
      final langs = await _tts.getLanguages;
      if (langs is List) {
        final set = langs.map((l) => l.toString().toLowerCase()).toSet();
        return set.contains('kk-kz') || set.any((l) => l.startsWith('kk'));
      }
    } catch (_) {}
    // Also check individual voices for kk support.
    try {
      final voices = await _tts.getVoices;
      if (voices is List) {
        for (final v in voices) {
          if (v is Map) {
            final locale = v['locale']?.toString().toLowerCase() ?? '';
            if (locale.startsWith('kk')) return true;
          }
        }
      }
    } catch (_) {}
    return false;
  }

  Future<KkTtsEngine?> _resolveNativeKkEngine() async {
    final bridge = NativeTtsBridge.instance;
    if (!bridge.isInitialized) {
      try {
        await bridge.init();
      } catch (_) {}
    }

    Future<bool> activate(KkTtsEngine engine) async {
      if (_testMode) return true;
      return bridge.setEngine(engine);
    }

    if (bridge.hasRhvoiceKk() && await activate(KkTtsEngine.rhvoice)) {
      return KkTtsEngine.rhvoice;
    }
    if (bridge.hasEspeakKk() && await activate(KkTtsEngine.espeak)) {
      return KkTtsEngine.espeak;
    }
    return null;
  }

  bool _isKazakhStackV2Enabled() {
    try {
      return Settings.instance.enableKazakhStackV2;
    } catch (_) {
      return false;
    }
  }

  void _attachBridgeListeners() {
    if (_bridgeListenersAttached) return;
    final bridge = NativeTtsBridge.instance;
    bridge.onSpeechEvent = (type, id, reason) =>
        _handleSpeechEvent(type, id, reason, native: true);
    bridge.onSpeechStart = () {
      if (!_useRequestIds) _handleNativeSpeechStart();
    };
    bridge.onSpeechComplete = () {
      if (!_useRequestIds) _handleNativeSpeechComplete();
    };
    bridge.onSpeechError = (reason) {
      if (!_useRequestIds) _handleNativeSpeechError(reason);
    };
    _bridgeListenersAttached = true;
  }

  void _handleNativeSpeechStart() {
    if (!isReady || !_speechSubmitted || _backendStop != null) return;
    if (_startObserved) return;
    final job = _deliveryJob;
    if (job != null && job.playback != null && job.isExpiredAt(_now())) {
      _finishDelivery('expired');
      _invalidatePlayback();
      unawaited(_stopAndReleaseIfIdle());
      return;
    }
    _startObserved = true;
    job?.playback?.markStarted();
    onPlaybackStarted?.call();
    _delivery.count('speechStarted');
    final at = _delivery.nowUs;
    if (_requestAtUs != null) {
      _delivery.record('requestToStart', at - _requestAtUs!);
    }
    final submittedAt = _deliveryJob?.deliverySubmittedAtUs;
    if (submittedAt != null) {
      _delivery.record('enqueueToStart', at - submittedAt);
    }
    _logDelivery('start');
    _speaking = true;
    _currentSpeakStartedAt = _now();
    _armStallTimer(_currentText, _currentPriority);
  }

  void _handleNativeSpeechComplete() {
    if (!isReady || !_speechSubmitted || _backendStop != null) return;
    if (_pumpRunning) _releaseFocusAfterPump = true;
    _finishDelivery('complete');
    _finishActiveJob(playedToEnd: true);
    _speechSubmitted = false;
    _speaking = false;
    _currentIsCritical = false;
    _lastSpeechEndedAt = _now();
    _disarmStallTimer();
    _completeCurrentSpeech();
    _pump();
    if (_queue.isEmpty && !_speaking && !_pumpRunning) {
      unawaited(_changeAudioFocus(false, 'audio_release'));
    }
  }

  void _handleNativeSpeechError(String reason, {bool native = true}) {
    if (!isReady || !_speechSubmitted || _backendStop != null) return;
    if (_pumpRunning) _releaseFocusAfterPump = true;
    _finishDelivery('error');
    _finishActiveJob();
    onPlaybackFailed?.call();
    _speechSubmitted = false;
    _playbackErrors++;
    debugPrint(
      'TtsService: ${native ? 'native bridge' : 'engine'} error: $reason',
    );
    if (native) {
      FieldLogger.instance.log('tts_kk_native_error', {'reason': reason});
    }
    _speaking = false;
    _currentIsCritical = false;
    _lastSpeechEndedAt = _now();
    _disarmStallTimer();
    _completeCurrentSpeech();
    _pump();
    if (_queue.isEmpty && !_speaking && !_pumpRunning) {
      unawaited(_changeAudioFocus(false, 'audio_release'));
    }
  }

  Future<bool> _trySetLanguage(String tag) async {
    try {
      final langs = await _tts.getLanguages;
      if (langs is List) {
        final lower = tag.toLowerCase();
        final primary = lower.split('-').first;
        final set = langs.map((l) => l.toString().toLowerCase()).toSet();
        if (set.contains(lower) || set.any((l) => l.startsWith(primary))) {
          await _tts.setLanguage(tag);
          _languageAvailable = true;
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  void _listenToAudioSession() {
    _interruptionSub = _session?.interruptionEventStream.listen(
      _onInterruption,
    );
    _noisySub = _session?.becomingNoisyEventStream.listen(
      (_) => _onRouteLost(),
    );
  }

  void _onInterruption(AudioInterruptionEvent event) {
    if (event.type == AudioInterruptionType.duck) return;
    if (event.begin) {
      final alreadyInterrupted =
          _focusInterruption != null || _routeRecovery != null;
      _focusInterruption = event.type;
      if (event.type == AudioInterruptionType.pause) {
        _routeRecovery?.cancel();
        _routeRecovery = null;
      }
      _suspendSpeech();
      if (!alreadyInterrupted) onAudioRouteInterrupted?.call();
      return;
    }
    if (_focusInterruption == null) return;
    _focusInterruption = null;
    if (event.type == AudioInterruptionType.unknown) {
      _routeRecovery?.cancel();
      _routeRecovery = null;
      _discardInterruptedAlert();
      return;
    }
    if (_routeRecovery == null) _resumeAudioRoute();
  }

  void _onRouteLost() {
    if (_focusInterruption == AudioInterruptionType.pause ||
        _routeRecovery != null) {
      return;
    }
    final alreadyInterrupted = _focusInterruption != null;
    _routeRecovery = Timer(_audioRouteStabilization, () {
      _routeRecovery = null;
      _focusInterruption = null;
      _resumeAudioRoute();
    });
    _suspendSpeech();
    if (!alreadyInterrupted) onAudioRouteInterrupted?.call();
  }

  void _suspendSpeech() {
    final job = _activeJob;
    if (job == null) return;
    final now = _now();
    if (_startObserved &&
        job.priority == SpeechPriority.critical &&
        job.playback != null &&
        !job.isExpiredAt(now)) {
      _interruptedAlert = job;
      _interruptedAlertExpiry = Timer(
        job.expiresAt.difference(now),
        _discardInterruptedAlert,
      );
      // Keep the receipt open while releasing this native request.
      _activeJob = null;
    }
    _finishDelivery('interrupted');
    _invalidatePlayback();
    unawaited(_stopBackends());
  }

  SpeechJob? _takeInterruptedAlert() {
    final job = _interruptedAlert;
    _interruptedAlert = null;
    _interruptedAlertExpiry?.cancel();
    _interruptedAlertExpiry = null;
    return job;
  }

  void _discardInterruptedAlert() =>
      _takeInterruptedAlert()?.playback?.finish();

  void _resumeAudioRoute() {
    final job = _takeInterruptedAlert();
    if (job != null) {
      if (!isReady || job.isExpiredAt(_now())) {
        job.playback?.finish();
      } else {
        final index = job.emergency
            ? 0
            : _queue.indexWhere((queued) => !queued.emergency);
        _queue.insert(index < 0 ? _queue.length : index, job);
        _notifySpeechRequested();
      }
    }
    unawaited(_pump());
    onAudioRouteResumed?.call();
  }

  void _armStallTimer([String? text, SpeechPriority? priority]) {
    _stallTimer?.cancel();
    final timeout = _computeStallTimeout(text: text, priority: priority);
    _stallTimer = Timer(timeout, () {
      if (!_speaking) return;
      _playbackStalls++;
      debugPrint(
        'TtsService: stall detected (${timeout.inMilliseconds}ms) '
        '— resetting speaking flag',
      );
      _finishDelivery('stall');
      _invalidatePlayback();
      unawaited(_stopBackends());
      onTtsStall?.call();
    });
  }

  Duration _computeStallTimeout({String? text, SpeechPriority? priority}) {
    if (text == null) return kTtsStallTimeout;

    if (priority == SpeechPriority.critical) return kTtsStallTimeout;

    final scaledMs = 4000 + text.length * 70;
    final cappedMs = scaledMs.clamp(kTtsStallTimeout.inMilliseconds, 30000);
    return Duration(milliseconds: cappedMs);
  }

  void _disarmStallTimer() {
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  Future<void> _checkLanguageAvailability(String bcp47Tag) async {
    try {
      final langs = await _tts.getLanguages;
      if (langs is List) {
        final primary = bcp47Tag.split('-').first.toLowerCase();
        final set = langs.map((l) => l.toString().toLowerCase()).toSet();
        _languageAvailable =
            set.contains(bcp47Tag.toLowerCase()) ||
            set.any((l) => l.startsWith(primary));
      }
    } catch (_) {
      _languageAvailable = true;
    }
  }

  // Safety audit 2026-06 fix A-5: align with kCriticalRepeatCooldownSafety
  static const Duration _kCriticalDedupWindow = Duration(seconds: 2);
  static const Duration _kWarningDedupWindow = Duration(seconds: 5);
  static const Duration _kInfoDedupWindow = Duration(seconds: 2);

  final Map<String, DateTime> _lastSpokenByText = {};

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
  }) => _enqueue(
    text,
    priority,
    pan: pan,
    trackId: trackId,
    actionId: actionId,
    hazardId: hazardId,
    expiresAt: expiresAt,
    barge: barge,
    skipHaptic: skipHaptic,
  );

  /// Explicit user-requested instruction replay bypasses the short duplicate
  /// cooldown. Runtime alerts retain the normal queue policy.
  void sayInstruction(String text) => _enqueue(
    text,
    SpeechPriority.info,
    barge: true,
    skipHaptic: true,
    deduplicate: false,
  );

  bool _enqueue(
    String text,
    SpeechPriority priority, {
    double pan = 0.0,
    int? trackId,
    String? actionId,
    String? hazardId,
    DateTime? expiresAt,
    bool barge = false,
    bool skipHaptic = false,
    bool deduplicate = true,
    bool Function()? isRelevant,
    SpeechPlayback? playback,
    bool emergency = false,
  }) {
    _notifySpeechRequested();
    final now = _now();
    if (expiresAt != null && now.isAfter(expiresAt)) {
      FieldLogger.instance.log('tts_queue_drop', {
        'reason': 'incoming_job_ttl_expired',
        'action_id': actionId,
        'hazard_id': hazardId,
        'priority': priority.name,
      });
      return false;
    }
    if (!isReady) {
      _delivery.count('speechUnavailable');
      if (priority == SpeechPriority.critical && text.isNotEmpty) {
        debugPrint(
          'TtsService: critical alert dropped because engine is not ready '
          '— firing fallback haptic + listener',
        );
        try {
          HapticService.playCue(AlertCue.problem, urgent: true);
        } catch (_) {}
        try {
          onTtsUnavailable?.call();
        } catch (_) {}
        FieldLogger.instance.log('tts_unavailable_critical', {
          'text': text,
          'priority': priority.name,
        });
      }
      return false;
    }
    if (text.isEmpty) return false;
    _currentSpeechCompleter ??= Completer<void>();
    _purgeExpiredJobs(now);
    final rate = _rateFor(priority);

    final dedupWindow = switch (priority) {
      SpeechPriority.critical => _kCriticalDedupWindow,
      SpeechPriority.warning => _kWarningDedupWindow,
      SpeechPriority.info => _kInfoDedupWindow,
    };
    final lastSameTextAt = _lastSpokenByText[text];
    if (deduplicate &&
        priority != SpeechPriority.critical &&
        lastSameTextAt != null &&
        now.difference(lastSameTextAt) < dedupWindow) {
      return false;
    }

    if (deduplicate &&
        priority != SpeechPriority.critical &&
        text == _lastText &&
        trackId == _lastTrackId &&
        now.difference(_lastTime) < const Duration(seconds: 2)) {
      return false;
    }

    if (priority == SpeechPriority.critical) {
      _pruneStaleCriticals(now, maxAge: _kCriticalStaleAfter);
      _removeQueuedWhere((j) => j.priority != SpeechPriority.critical);
      if (trackId != null || actionId != null || hazardId != null) {
        final replaced = _queue
            .where(
              (j) =>
                  j.priority == SpeechPriority.critical &&
                  ((trackId != null && j.trackId == trackId) ||
                      (actionId != null && j.actionId == actionId) ||
                      (hazardId != null && j.hazardId == hazardId)),
            )
            .toList(growable: false);
        _removeQueuedWhere(
          (j) =>
              j.priority == SpeechPriority.critical &&
              ((trackId != null && j.trackId == trackId) ||
                  (actionId != null && j.actionId == actionId) ||
                  (hazardId != null && j.hazardId == hazardId)),
        );
        for (final job in replaced) {
          FieldLogger.instance.log('tts_queue_replace', {
            'reason': 'replace_critical_identity',
            'evicted_text': job.text,
            'track_id': trackId,
            'action_id': actionId,
            'hazard_id': hazardId,
            'incoming_text': text,
          });
        }
      }
      if (_queue.any(
        (j) =>
            j.text == text &&
            j.emergency == emergency &&
            (trackId == null || j.trackId == null || j.trackId == trackId) &&
            (playback == null || j.hazardId == hazardId) &&
            (hazardId == null || j.hazardId == null || j.hazardId == hazardId),
      )) {
        _lastText = text;
        _lastTrackId = trackId;
        _lastTime = now;
        return false;
      }
      while (_queue.length >= _kMaxCriticalQueueLength) {
        var index = _queue.indexWhere((job) => !job.emergency);
        if (index < 0 && !emergency) return false;
        if (index < 0) index = 0;
        final evicted = _queue.removeAt(index);
        evicted.playback?.finish();
        FieldLogger.instance.log('tts_queue_drop', {
          'reason': 'critical_queue_bounded_evict_oldest',
          'evicted_text': evicted.text,
          'evicted_track_id': evicted.trackId,
          'incoming_text': text,
          'incoming_track_id': trackId,
        });
      }
      final job = SpeechJob(
        text,
        priority,
        pan: pan,
        rate: rate,
        trackId: trackId,
        actionId: actionId,
        hazardId: hazardId,
        enqueuedAt: now,
        expiresAt: expiresAt,
        skipHaptic: skipHaptic,
        deliverySubmittedAtUs: _delivery.nowUs,
        isRelevant: isRelevant,
        playback: playback,
        emergency: emergency,
      );
      final firstNonEmergency = emergency
          ? _queue.indexWhere((queued) => !queued.emergency)
          : -1;
      _queue.insert(
        firstNonEmergency < 0 ? _queue.length : firstNonEmergency,
        job,
      );
      _delivery.count('speechEnqueued');
      _lastText = text;
      _lastTrackId = trackId;
      _lastTime = now;
      _lastSpokenByText[text] = now;
      _gcSpokenTextMap(now);
      FieldLogger.instance.logTtsSay(
        text: text,
        priority: priority.name,
        pan: pan,
        trackId: trackId,
      );
      _interruptAndSpeak(barge: barge, emergency: emergency);
      return true;
    }

    if (priority == SpeechPriority.warning) {
      _removeQueuedWhere((j) => j.priority == SpeechPriority.info);
    }

    if (playback == null && _queue.any((j) => j.text == text)) return false;

    if (_queue.length >= 4) {
      int oldestInfoIdx = -1;
      DateTime oldestInfoTime = _now();
      int oldestWarnIdx = -1;
      DateTime oldestWarnTime = _now();
      for (int i = 0; i < _queue.length; i++) {
        final job = _queue[i];
        if (job.priority == SpeechPriority.info &&
            job.enqueuedAt.isBefore(oldestInfoTime)) {
          oldestInfoTime = job.enqueuedAt;
          oldestInfoIdx = i;
        } else if (job.priority == SpeechPriority.warning &&
            job.enqueuedAt.isBefore(oldestWarnTime)) {
          oldestWarnTime = job.enqueuedAt;
          oldestWarnIdx = i;
        }
      }

      int? evictIdx;
      String? evictReason;
      if (oldestInfoIdx >= 0) {
        evictIdx = oldestInfoIdx;
        evictReason = 'queue_full_evict_oldest_info';
      } else if (priority == SpeechPriority.warning && oldestWarnIdx >= 0) {
        evictIdx = oldestWarnIdx;
        evictReason = 'queue_full_evict_oldest_warning';
      }

      if (evictIdx != null) {
        final evicted = _queue.removeAt(evictIdx);
        evicted.playback?.finish();
        FieldLogger.instance.log('tts_queue_drop', {
          'reason': evictReason,
          'evicted_text': evicted.text,
          'evicted_priority': evicted.priority.name,
          'queued_at': evicted.enqueuedAt.toIso8601String(),
          'incoming_text': text,
          'incoming_priority': priority.name,
        });
      } else {
        FieldLogger.instance.log('tts_queue_drop', {
          'reason': 'queue_full_drop_incoming',
          'evicted_text': text,
          'evicted_priority': priority.name,
        });
        return false;
      }
    }

    _queue.add(
      SpeechJob(
        text,
        priority,
        pan: pan,
        rate: rate,
        trackId: trackId,
        actionId: actionId,
        hazardId: hazardId,
        enqueuedAt: now,
        expiresAt: expiresAt,
        skipHaptic: skipHaptic,
        deliverySubmittedAtUs: _delivery.nowUs,
        isRelevant: isRelevant,
        playback: playback,
      ),
    );
    _delivery.count('speechEnqueued');
    _queue.sort((a, b) {
      if (a.emergency != b.emergency) return a.emergency ? -1 : 1;
      return b.priority.index.compareTo(a.priority.index);
    });
    _lastText = text;
    _lastTrackId = trackId;
    _lastTime = now;
    _lastSpokenByText[text] = now;
    _gcSpokenTextMap(now);
    FieldLogger.instance.logTtsSay(
      text: text,
      priority: priority.name,
      pan: pan,
      trackId: trackId,
    );
    if (priority == SpeechPriority.warning) _interruptInformation();
    _pump();
    return true;
  }

  /// A warning must not wait behind a status report, a prompt or a page
  /// being read aloud. The information is dropped, not resumed: it may be
  /// out of date when the warning ends, and the user can ask for it again.
  void _interruptInformation() {
    if (_testMode) return;
    final active = _activeJob;
    // A voice-command prompt is short and the user is waiting to answer
    // it. Cutting it off would end the voice session, so the warning plays
    // right after it instead.
    if (active == null ||
        active.emergency ||
        active.priority != SpeechPriority.info ||
        _interactionReceipts.containsKey(active.actionId)) {
      return;
    }
    FieldLogger.instance.log('tts_queue_drop', {
      'reason': 'info_interrupted_by_warning',
      'evicted_text': active.text,
    });
    _invalidatePlayback();
    unawaited(_stopBackends());
  }

  bool submitFeedbackCommand(
    FeedbackCommand command, {
    required String localizedText,
    DateTime? now,
    SpeechPlayback? playback,
  }) {
    final dispatchAt = now ?? _now();
    if (!isReady || command.isExpiredAt(dispatchAt) || localizedText.isEmpty) {
      return false;
    }
    final priority = switch (command.priority) {
      SafetyPriority.p0Emergency => SpeechPriority.critical,
      SafetyPriority.p1Correction ||
      SafetyPriority.p2Degraded => SpeechPriority.warning,
      SafetyPriority.p3Information => SpeechPriority.info,
    };
    return _enqueue(
      localizedText,
      priority,
      actionId: command.actionId,
      hazardId: command.hazardIds.firstOrNull,
      expiresAt: command.expiresAt,
      isRelevant: command.isRelevant,
      barge: command.canInterrupt,
      skipHaptic: true,
      pan: command.pan,
      playback: playback,
      deduplicate: playback == null,
      emergency: command.source == FeedbackCommandSource.emergency,
    );
  }

  SpeechPlayback playFeedbackCommand(
    FeedbackCommand command, {
    required String localizedText,
  }) {
    final playback = SpeechPlayback(onCancel: _cancelFeedbackPlayback);
    if (!submitFeedbackCommand(
      command,
      localizedText: localizedText,
      playback: playback,
    )) {
      playback.finish();
    }
    return playback;
  }

  void _cancelFeedbackPlayback(SpeechPlayback playback) {
    if (identical(_interruptedAlert?.playback, playback)) {
      _discardInterruptedAlert();
    }
    _removeQueuedWhere((job) => identical(job.playback, playback));
    if (!identical(_activeJob?.playback, playback)) return;
    _invalidatePlayback();
    unawaited(_stopAndReleaseIfIdle());
  }

  void _gcSpokenTextMap(DateTime now) {
    if (_lastSpokenByText.length < 32) return;
    final cutoff = now.subtract(_kCriticalDedupWindow);
    _lastSpokenByText.removeWhere((_, ts) => ts.isBefore(cutoff));
  }

  /// Approximate Kazakh→Russian phonetic transliteration for the
  /// `russianFallback` engine path. Replaces Kazakh-specific Cyrillic
  /// letters with their closest Russian phonetic equivalents so the
  /// ru-RU TTS engine produces intelligible (if imperfect) Kazakh.
  static String transliterateKkToRu(String text) {
    return text
        .replaceAll('ә', 'э')
        .replaceAll('Ә', 'Э')
        .replaceAll('ғ', 'г')
        .replaceAll('Ғ', 'Г')
        .replaceAll('қ', 'к')
        .replaceAll('Қ', 'К')
        .replaceAll('ң', 'нг')
        .replaceAll('Ң', 'Нг')
        .replaceAll('ө', 'о')
        .replaceAll('Ө', 'О')
        .replaceAll('ұ', 'у')
        .replaceAll('Ұ', 'У')
        .replaceAll('ү', 'у')
        .replaceAll('Ү', 'У')
        .replaceAll('һ', 'х')
        .replaceAll('Һ', 'Х')
        .replaceAll('і', 'и')
        .replaceAll('І', 'И');
  }

  void evictTrack(int trackId) {
    final before = _queue.length;
    _removeQueuedWhere(
      (j) => j.trackId == trackId && j.priority != SpeechPriority.critical,
    );
    final removed = before - _queue.length;
    if (removed > 0) {
      debugPrint('TtsService: evicted $removed job(s) for track $trackId');
    }
  }

  void evictStale({Duration maxAge = const Duration(seconds: 5)}) {
    final cutoff = _now().subtract(maxAge);
    final before = _queue.length;
    _removeQueuedWhere(
      (j) => j.priority == SpeechPriority.info && j.enqueuedAt.isBefore(cutoff),
    );
    final removed = before - _queue.length;
    if (removed > 0) {
      debugPrint('TtsService: evicted $removed stale info job(s)');
    }
  }

  Future<void> stop() async {
    // Cancel synchronously, before a suspended preparation can reach speak().
    _discardInterruptedAlert();
    _invalidatePlayback();
    _removeQueuedWhere((_) => true);
    _lastSpokenByText.clear();
    await _stopAndReleaseIfIdle();
  }

  Future<void> _stopAndReleaseIfIdle() async {
    await _stopBackends();
    if (_pumpRunning) {
      _releaseFocusAfterPump = true;
    } else if (!_speaking &&
        _queue.isEmpty &&
        _pendingPlatformCalls == 0 &&
        isReady) {
      await _changeAudioFocus(false, 'stop_audio_release');
    }
  }

  void _invalidatePlayback() {
    _releaseFocusAfterPump = false;
    _finishDelivery('cancel');
    _finishActiveJob();
    _playbackGeneration++;
    _pumpTimer?.cancel();
    _pumpTimer = null;
    _disarmStallTimer();
    _speechSubmitted = false;
    _speaking = false;
    _currentIsCritical = false;
    _currentRate = -1;
    _lastSpeechEndedAt = DateTime.fromMillisecondsSinceEpoch(0);
    _completeCurrentSpeech();
  }

  Future<void> _stopBackends() {
    final pending = _backendStop;
    if (pending != null) return pending;
    final completion = Completer<void>();
    _backendStop = completion.future;
    final stopNative = _useNativeBackend;
    final raw = Future.wait<Object?>([
      _trackPlatform(() => _tts.stop()),
      if (stopNative) _trackPlatform(() => NativeTtsBridge.instance.stop()),
    ]);
    unawaited(
      raw.then(
        (_) {
          _backendStop = null;
          unawaited(_pump());
        },
        onError: (Object _, StackTrace __) {
          _backendStop = null;
          unawaited(_pump());
        },
      ),
    );
    unawaited(() async {
      try {
        await raw.timeout(
          _platformOperationTimeout,
          onTimeout: () {
            _quarantineBackend('stop');
            throw TimeoutException('TTS stop');
          },
        );
      } catch (_) {
        // A timeout keeps the raw stop owned until it actually settles.
      } finally {
        completion.complete();
      }
    }());
    return completion.future;
  }

  void _interruptAndSpeak({required bool barge, required bool emergency}) {
    if (_testMode) return;
    if (_activeJob?.emergency == true && !emergency) return;
    if (!barge && _speaking && _currentIsCritical) {
      final age = _now().difference(_currentSpeakStartedAt);
      if (age < _kCriticalStaleAfter) {
        return;
      }
    }
    _invalidatePlayback();
    unawaited(_stopBackends());
  }

  bool _canPrepare(SpeechJob job, int generation) {
    if (!isReady || generation != _playbackGeneration) return false;
    final now = _now();
    final maxAge = job.priority == SpeechPriority.critical
        ? _kCriticalStaleAfter
        : const Duration(seconds: 5);
    if (!job.isExpiredAt(now) && now.difference(job.enqueuedAt) <= maxAge) {
      return true;
    }
    FieldLogger.instance.log('tts_queue_drop', {
      'reason': 'job_expired_during_preparation',
      'action_id': job.actionId,
      'hazard_id': job.hazardId,
      'priority': job.priority.name,
    });
    _finishDelivery('expired');
    _finishActiveJob();
    _speechSubmitted = false;
    _speaking = false;
    _currentIsCritical = false;
    _currentRate = -1;
    _disarmStallTimer();
    _completeCurrentSpeech();
    return false;
  }

  void _markSpeechSubmitted(SpeechJob job) {
    _releaseFocusAfterPump = false;
    _deliveryBackend = _useNativeBackend
        ? 'native_${_activeKkEngine!.id}'
        : 'system_tts';
    _currentRequestId = 'bagdar-${++_requestSequence}';
    _deliveryJob = job;
    _requestAtUs = _delivery.nowUs;
    _startObserved = false;
    _delivery.count('speechRequested');
    final submittedAt = job.deliverySubmittedAtUs;
    if (submittedAt != null) {
      _delivery.record('enqueueToRequest', _requestAtUs! - submittedAt);
    }
    _logDelivery('request');
    _speaking = true;
    _currentIsCritical = job.priority == SpeechPriority.critical;
    _speechSubmitted = true;
    // Also covers an accepted request whose onStart callback never arrives.
    _armStallTimer(job.text, job.priority);
  }

  void _handleSpeechEvent(
    String type,
    String id,
    String? reason, {
    required bool native,
  }) {
    if (!_useRequestIds) return;
    if (!isReady ||
        !_speechSubmitted ||
        _backendStop != null ||
        id != _currentRequestId) {
      _delivery.count('ignoredSpeechEvents');
      return;
    }
    switch (type) {
      case 'start':
        _handleNativeSpeechStart();
      case 'complete':
        _handleNativeSpeechComplete();
      case 'error':
        _handleNativeSpeechError(reason ?? 'unknown', native: native);
      case 'cancel':
        _handleNativeSpeechError('backend_cancelled', native: native);
    }
  }

  void _logDelivery(String milestone) {
    FieldLogger.instance.log('tts_delivery', {
      'milestone': milestone,
      'request_id': _currentRequestId,
      'action_id': _deliveryJob?.actionId,
      'hazard_id': _deliveryJob?.hazardId,
      'at_us': _delivery.nowUs,
      'clock': 'dart_feedback_elapsed',
      'request_correlated': _useRequestIds,
      'backend': _deliveryBackend,
      'start_milestone': _deliveryBackend == 'system_tts'
          ? 'tts_onStart'
          : 'pcm_submitted',
      'actual_first_sound_measured': false,
    });
  }

  void _finishDelivery(String outcome) {
    if (_currentRequestId == null) return;
    final receipt = _interactionReceipts[_deliveryJob?.actionId];
    if (receipt != null && !receipt.isCompleted) {
      receipt.complete(outcome == 'complete' && _startObserved);
    }
    _delivery.count('speech_$outcome');
    if (!_startObserved) _delivery.count('speechEndedWithoutStart');
    _logDelivery(outcome);
    _currentRequestId = null;
    _deliveryJob = null;
    _requestAtUs = null;
    _startObserved = false;
  }

  Future<T> _trackPlatform<T>(Future<T> Function() operation) {
    _pendingPlatformCalls++;
    return Future<T>.sync(operation).whenComplete(() {
      _pendingPlatformCalls--;
      if (_pendingPlatformCalls == 0 && !_pumpRunning && !_speaking) {
        unawaited(_pump());
      }
    });
  }

  Future<T> _waitPlatform<T>(Future<T> Function() operation, String name) =>
      _trackPlatform(operation).timeout(
        _platformOperationTimeout,
        onTimeout: () {
          _quarantineBackend(name);
          throw TimeoutException('TTS $name', _platformOperationTimeout);
        },
      );

  Future<void> _changeAudioFocus(bool active, String operation) async {
    if (_backendQuarantined && active) return;
    try {
      await _waitPlatform(() async => _session?.setActive(active), operation);
    } catch (_) {}
  }

  void _quarantineBackend(String operation) {
    if (_backendQuarantined) return;
    _backendQuarantined = true;
    _playbackStalls++;
    _delivery.count('platformTimeout');
    _delivery.count('timeout_$operation');
    _finishDelivery('timeout');
    _discardInterruptedAlert();
    _invalidatePlayback();
    _removeQueuedWhere((_) => true);
    FieldLogger.instance.log('tts_backend_quarantined', {
      'operation': operation,
    });
    try {
      if (onTtsStall != null) {
        onTtsStall!.call();
      } else {
        onTtsUnavailable?.call();
      }
    } catch (_) {}
    // Stop remains owned even if its platform reply never arrives. No new
    // preparation starts while an earlier call can still mutate this engine.
    if (_backendStop == null) unawaited(_stopBackends());
  }

  /// Explicit recovery only after every timed-out operation has settled.
  /// Future.timeout is not native cancellation, so resetting state earlier
  /// would permit late configuration/speak side effects on a new request.
  Future<bool> retryPlayback() async {
    if (!_backendQuarantined) return isReady;
    if (!_ready ||
        _pendingPlatformCalls != 0 ||
        _backendStop != null ||
        _restoringPlayback) {
      return false;
    }
    _restoringPlayback = true;
    try {
      await _waitPlatform(
        () => _applyLanguage(_requestedLang),
        'restore_language',
      );
      await _waitPlatform(() => _tts.setSpeechRate(.5), 'restore_rate');
      await _waitPlatform(() => _tts.setVolume(_userVolume), 'restore_volume');
      await _waitPlatform(() => _tts.setPitch(1), 'restore_pitch');
      if (!_ready) return false;
      _currentRate = .5;
      _backendQuarantined = false;
      _delivery.count('backendRecovered');
      return true;
    } catch (_) {
      return false;
    } finally {
      _restoringPlayback = false;
    }
  }

  Future<void> _speakSystem(String text) async {
    final result = await _waitPlatform(
      () => _useRequestIds
          ? _tts.speakWithRequestId(text, _currentRequestId!)
          : _tts.speak(text),
      'system_speak_ack',
    );
    if (result == 0 || result == false) {
      throw StateError('System TTS rejected request');
    }
  }

  Future<void> _pump() async {
    if (_testMode ||
        !isReady ||
        _focusInterruption == AudioInterruptionType.pause ||
        _routeRecovery != null ||
        _pumpRunning ||
        _pendingPlatformCalls != 0 ||
        _backendStop != null ||
        _speaking) {
      return;
    }

    final now = _now();
    _purgeExpiredJobs(now);
    _pruneStaleCriticals(now, maxAge: _kCriticalStaleAfter);
    _removeQueuedWhere(
      (j) =>
          j.priority != SpeechPriority.critical &&
          now.difference(j.enqueuedAt) > const Duration(seconds: 5),
    );
    if (_queue.isEmpty) {
      _completeCurrentSpeech();
      return;
    }

    final nextJob = _queue[0];
    // The pause between sentences is for information only: a warning or a
    // STOP is said as soon as the voice is free.
    if (nextJob.priority == SpeechPriority.info) {
      final elapsed = now.difference(_lastSpeechEndedAt);
      const sentenceDelay = Duration(milliseconds: 1000);
      if (elapsed < sentenceDelay) {
        final remaining = sentenceDelay - elapsed;
        _pumpTimer ??= Timer(remaining, () {
          _pumpTimer = null;
          unawaited(_pump());
        });
        return;
      }
    }

    final job = _queue.removeAt(0);
    _discardInterruptedAlert();
    _activeJob = job;
    _pumpTimer?.cancel();
    _pumpTimer = null;
    _pumpRunning = true;
    final generation = _playbackGeneration;
    try {
      _speaking = true;
      _currentIsCritical = job.priority == SpeechPriority.critical;
      _currentSpeakStartedAt = _now();

      _currentText = job.text;
      _currentPriority = job.priority;
      if (_reverseVehicleSuspected && job.priority != SpeechPriority.critical) {
        await _changeAudioFocus(false, 'preparation_audio_release');
      } else {
        final focusGranted = await _waitPlatform(
          () async => _session?.setActive(true),
          'audio_focus',
        );
        if (focusGranted == false) throw StateError('Audio focus denied');
      }
      if (!_canPrepare(job, generation)) return;

      final targetRate = (job.rate * _userRateMultiplier).clamp(0.2, 1.5);
      if ((targetRate - _currentRate).abs() > 0.005) {
        await _waitPlatform(
          () => _tts.setSpeechRate(targetRate),
          'speech_rate',
        );
        if (!_canPrepare(job, generation)) return;
        _currentRate = targetRate;
      }

      if (job.pan != 0.0) {
        try {
          await _waitPlatform<Object?>(
            () => (_tts as dynamic).setPan(job.pan),
            'pan',
          );
        } catch (_) {}
        if (!_canPrepare(job, generation)) return;
      }

      if (!_canPrepare(job, generation)) return;

      if (_useNativeBackend) {
        _markSpeechSubmitted(job);
        final ok = await _waitPlatform(
          () => NativeTtsBridge.instance.speak(
            text: job.text,
            priority: job.priority.name,
            requestId: _currentRequestId,
            rate: targetRate,
            volume: _userVolume,
            pan: job.pan,
          ),
          'native_speak_ack',
        );
        if (generation != _playbackGeneration || !_ready) return;
        if (!ok) {
          if (!_canPrepare(job, generation)) return;
          _finishDelivery('rejected');
          onPlaybackFailed?.call();
          _speechSubmitted = false;
          _disarmStallTimer();
          debugPrint(
            'TtsService: native bridge speak() returned false — '
            'demoting kk to russianFallback for this session',
          );
          FieldLogger.instance.log('tts_kk_native_speak_rejected', {
            'engine': _activeKkEngine?.id ?? 'unknown',
            'priority': job.priority.name,
          });
          _activeKkEngine = KkTtsEngine.russianFallback;
          AppStrings.setAlertLanguage(AppLanguage.ru);
          try {
            await _waitPlatform(
              () => _tts.setLanguage('ru-RU'),
              'fallback_language',
            );
          } catch (_) {}
          if (!_canPrepare(job, generation)) return;
          _markSpeechSubmitted(job);
          await _speakSystem(transliterateKkToRu(job.text));
        }
      } else {
        final spokenText = (_activeKkEngine == KkTtsEngine.russianFallback)
            ? transliterateKkToRu(job.text)
            : job.text;
        _markSpeechSubmitted(job);
        await _speakSystem(spokenText);
      }
    } catch (_) {
      if (generation != _playbackGeneration || !_ready) return;
      _playbackErrors++;
      _finishDelivery('error');
      _finishActiveJob();
      onPlaybackFailed?.call();
      _speechSubmitted = false;
      _speaking = false;
      _currentIsCritical = false;
      _currentRate = -1;
      _disarmStallTimer();
      _completeCurrentSpeech();
      if (_queue.isEmpty) {
        await _changeAudioFocus(false, 'failed_audio_release');
      }
    } finally {
      _pumpRunning = false;
      final releaseDeferred = _releaseFocusAfterPump;
      _releaseFocusAfterPump = false;
      if (!_speaking) {
        unawaited(_pump());
        if (releaseDeferred && _queue.isEmpty && !_pumpRunning && isReady) {
          unawaited(_changeAudioFocus(false, 'deferred_audio_release'));
        }
      }
    }
  }

  void dispose() {
    cancelInteractionSpeech();
    _routeRecovery?.cancel();
    _routeRecovery = null;
    _focusInterruption = null;
    onAudioRouteInterrupted = null;
    onAudioRouteResumed = null;
    onTtsStall = null;
    onTtsUnavailable = null;
    onPlaybackStarted = null;
    onPlaybackFailed = null;
    onKazakhEngineResolved = null;
    _disarmStallTimer();
    _ready = false;
    _initStarted = false;
    _initCompleter = null;
    unawaited(stop());
    unawaited(_interruptionSub?.cancel());
    _interruptionSub = null;
    unawaited(_noisySub?.cancel());
    _noisySub = null;
    unawaited(_changeAudioFocus(false, 'dispose_audio_release'));
    _session = null;
    if (_bridgeListenersAttached) {
      final bridge = NativeTtsBridge.instance;
      bridge.onSpeechStart = null;
      bridge.onSpeechComplete = null;
      bridge.onSpeechError = null;
      bridge.onSpeechEvent = null;
      _bridgeListenersAttached = false;
    }
  }

  /// Drive [_resolveKkEngine] directly from tests so engine-selection logic
  /// can be exercised without standing up a real `flutter_tts` instance.
  @visibleForTesting
  Future<KkTtsEngine> debugResolveKkEngine() => _resolveKkEngine();

  /// Override the FlutterTts kk-availability probe inside
  /// [_resolveKkEngine]. Set to `true` to simulate a device that ships
  /// with a Kazakh system voice, `false` to force the resolver into the
  /// native / russianFallback branches, or `null` to delegate back to the
  /// real probe.
  @visibleForTesting
  set debugKkSystemTtsAvailableOverride(bool? v) =>
      _kkSystemTtsAvailableOverride = v;

  @visibleForTesting
  void debugSetActiveKkEngine(KkTtsEngine? engine) => _activeKkEngine = engine;
}

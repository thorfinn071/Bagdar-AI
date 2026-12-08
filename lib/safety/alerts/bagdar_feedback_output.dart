import 'dart:async';

import '../../models/speech_job.dart';
import '../../models/strings.dart';
import '../../services/earcon_service.dart';
import '../../services/haptic_service.dart';
import '../../services/tts_service.dart';
import 'feedback_command.dart';
import 'feedback_dispatcher.dart';
import 'haptic_policy.dart';

/// Production output adapter for the unified safety-feedback runtime.
class BagdarFeedbackOutput implements FeedbackOutputPort {
  final TtsService tts;
  final EarconService earcon;
  HapticDeviceCapabilities _hapticCapabilities;
  final _earconChannel = _FeedbackChannel();
  final _hapticChannel = _FeedbackChannel();
  SpeechPlayback? _speech;

  BagdarFeedbackOutput({
    required this.tts,
    required this.earcon,
    HapticDeviceCapabilities hapticCapabilities =
        const HapticDeviceCapabilities(
          hasVibrator: false,
          hasAmplitudeControl: false,
        ),
  }) : _hapticCapabilities = hapticCapabilities;

  static Future<BagdarFeedbackOutput> create({
    required TtsService tts,
    required EarconService earcon,
  }) async => BagdarFeedbackOutput(
    tts: tts,
    earcon: earcon,
    hapticCapabilities: await HapticService.safetyCapabilities(),
  );

  Future<void> refreshCapabilities() async {
    _hapticCapabilities = await HapticService.safetyCapabilities();
  }

  @override
  HapticDeviceCapabilities get hapticCapabilities => _hapticCapabilities;

  @override
  bool get ttsAvailable => tts.isReady;

  @override
  bool get hapticAvailable => hapticCapabilities.hasVibrator;

  @override
  bool get earconAvailable => earcon.isReady && earcon.isEnabled;

  @override
  SpeechPlayback speak(FeedbackCommand command) =>
      _speech = tts.playFeedbackCommand(
        command,
        localizedText:
            // Safety speech follows the alert language, which can differ
            // from the UI when the UI language has no voice installed.
            command.localizedText ?? AppStrings.alert(command.speechKey),
      );

  @override
  Future<bool> playEarcon(
    FeedbackEarcon feedback, {
    required bool Function() isCurrent,
  }) => _earconChannel.play(() => earcon.playFeedback(feedback), isCurrent);

  @override
  Future<bool> vibrate(
    HapticCue cue, {
    required bool Function() isCurrent,
  }) async {
    final delay = HapticService.safetyCueDelay(cue);
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return _hapticChannel.play(
      () => HapticService.emitSafetyCue(cue, isCurrent: isCurrent),
      isCurrent,
    );
  }

  @override
  Future<void> interruptCurrent() async {
    _speech?.cancel();
    _speech = null;
    _earconChannel.interrupt(earcon.stopAll);
    _hapticChannel.interrupt(() => HapticService.cancel(keepCritical: true));
  }
}

/// Owns the actual platform reply, even if the caller stops waiting for it.
/// A late stop must settle before a newer cue uses the same channel.
class _FeedbackChannel {
  static const _replyTimeout = Duration(milliseconds: 250);

  Future<bool>? _request;
  Future<void>? _stop;
  int _generation = 0;
  bool _needsStop = false;

  Future<bool> play(
    Future<bool> Function() send,
    bool Function() isCurrent,
  ) async {
    final generation = _generation;
    final stop = _stop;
    if (stop != null) {
      final stopped = await stop
          .then((_) => true)
          .timeout(_replyTimeout, onTimeout: () => false);
      if (!stopped) return false;
    }
    if (_generation != generation || _request != null || !isCurrent()) {
      return false;
    }
    _needsStop = true;
    final request = Future<bool>.sync(send).onError((_, _) => false);
    _request = request;
    unawaited(request.whenComplete(() => _request = null));
    return request.timeout(_replyTimeout, onTimeout: () => false);
  }

  void interrupt(Future<void> Function() stop) {
    _generation++;
    if (_stop != null || !_needsStop) return;
    _needsStop = false;
    final priorRequest = _request;
    _stop = () async {
      await priorRequest;
      try {
        await stop();
      } catch (_) {
        // The platform has settled; a later cue can try this channel again.
      } finally {
        _stop = null;
      }
    }();
  }
}

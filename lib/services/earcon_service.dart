import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

import '../safety/alerts/alert_cues.dart';
import '../safety/alerts/feedback_command.dart';

/// Earcons follow the [AlertCue] vocabulary: the number of beeps matches the
/// number of vibration pulses, so a user learns one rule for both.
enum Earcon {
  /// Three fast high beeps. Something is right in front: stop.
  stop,

  /// Two medium beeps. Obstacle or vehicle nearby: take care.
  caution,

  /// One long falling tone. Bagdar cannot see, speak, or do what you asked.
  problem,

  /// Short rising tone. Your command worked or the system recovered.
  done,

  /// Soft click of the distance beacon; faster means closer.
  tick,

  /// Very quiet click that says Bagdar is still running.
  heartbeat,

  /// Two-note chime of the payment SMS feature.
  paymentReceived,
}

extension AlertCueEarcon on AlertCue {
  /// The sound for this cue, or null for a vibration-only cue.
  Earcon? get earcon => switch (this) {
    AlertCue.stop => Earcon.stop,
    AlertCue.caution => Earcon.caution,
    AlertCue.problem => Earcon.problem,
    AlertCue.done => Earcon.done,
    AlertCue.tick => Earcon.tick,
    AlertCue.sos => null,
  };
}

class EarconService {
  static const int _sampleRate = 44100;

  static const Duration _kPerEarconCooldown = Duration(milliseconds: 800);
  static const Duration _kGlobalEarconCooldown = Duration(milliseconds: 350);

  /// Earcons that skip the shared 350 ms gap. A STOP must never be held
  /// back because a CAUTION sounded a moment earlier, and a PROBLEM report
  /// must always be heard. Each still has its own 800 ms repeat limit.
  static const Set<Earcon> _kThrottleExempt = {Earcon.stop, Earcon.problem};

  /// Earcons whose rate carries the message. The proximity beacon ticks up
  /// to 8 times a second to encode distance; the 800 ms repeat limit would
  /// cap it near 1.25 Hz and make 2.7 m sound the same as 0.4 m. A beacon
  /// tick also must not hold off other earcons through the global limit.
  static const Set<Earcon> _kSelfPaced = {Earcon.tick};

  static const Set<Earcon> _kHighPriorityEarcons = {
    Earcon.stop,
    Earcon.caution,
    Earcon.problem,
  };

  final Map<Earcon, AudioPlayer> _players = {};
  final Map<Earcon, DateTime> _lastPlayedAt = {};
  DateTime _lastAnyPlayedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastHighPriorityPlayedAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _enabled = true;
  bool _ready = false;
  double _volume = 0.85;

  void Function()? onInitFailed;

  Future<void> init() async {
    try {
      await AudioPlayer.global.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            audioFocus: AndroidAudioFocus.none,
            usageType: AndroidUsageType.assistanceSonification,
            contentType: AndroidContentType.sonification,
            isSpeakerphoneOn: false,
          ),
          iOS: AudioContextIOS(category: AVAudioSessionCategory.ambient),
        ),
      );

      for (final earcon in Earcon.values) {
        final player = AudioPlayer();
        final bytes = _generate(earcon);
        await player.setSourceBytes(bytes, mimeType: 'audio/wav');
        await player.setVolume(_volume);
        _players[earcon] = player;
      }

      _ready = true;
    } catch (e) {
      debugPrint('EarconService init error: $e');
      _ready = false;

      try {
        onInitFailed?.call();
      } catch (_) {}
    }
  }

  bool get isReady => _ready;

  bool get isEnabled => _enabled;
  double get volume => _volume;

  Future<void> setVolume(double v) async {
    final clamped = v.clamp(0.0, 1.0);
    if ((clamped - _volume).abs() < 0.01) return;
    _volume = clamped;
    if (!_ready) return;
    for (final p in _players.values) {
      try {
        await p.setVolume(clamped);
      } catch (_) {}
    }
  }

  int _playbackGeneration = 0;

  Future<void> play(Earcon earcon, {double pan = 0.0, double? volume}) async {
    await _play(earcon, pan: pan, volume: volume);
  }

  /// Plays the sound of [cue], if it has one.
  Future<void> playCue(AlertCue cue, {double pan = 0.0}) async {
    final earcon = cue.earcon;
    if (earcon != null) await play(earcon, pan: pan);
  }

  Future<bool> _play(Earcon earcon, {double pan = 0.0, double? volume}) async {
    if (!_ready || !_enabled) return false;
    final generation = _playbackGeneration;
    if (!_admitAt(earcon, DateTime.now())) return false;
    final player = _players[earcon];
    if (player == null) return false;
    try {
      if (player.state == PlayerState.disposed ||
          player.state == PlayerState.completed) {
        final bytes = _generate(earcon);
        await player.setSourceBytes(bytes, mimeType: 'audio/wav');
      }

      final effectiveVolume = (volume ?? _volume).clamp(0.0, 1.0);
      await player.setVolume(effectiveVolume);
      await player.setBalance(pan.clamp(-1.0, 1.0));
      await player.seek(Duration.zero);
      if (generation != _playbackGeneration) return false;
      await player.resume();
      return generation == _playbackGeneration;
    } catch (e) {
      debugPrint('EarconService.play error: $e');
      return false;
    }
  }

  /// Rate limits that keep earcons from piling up. Records the play when it
  /// is admitted.
  bool _admitAt(Earcon earcon, DateTime now) {
    if (_kSelfPaced.contains(earcon)) return true;
    final lastAt = _lastPlayedAt[earcon];
    if (lastAt != null && now.difference(lastAt) < _kPerEarconCooldown) {
      return false;
    }
    final isHighPriority = _kHighPriorityEarcons.contains(earcon);
    if (!_kThrottleExempt.contains(earcon)) {
      final last = isHighPriority ? _lastHighPriorityPlayedAt : _lastAnyPlayedAt;
      if (now.difference(last) < _kGlobalEarconCooldown) return false;
    }
    _lastPlayedAt[earcon] = now;
    _lastAnyPlayedAt = now;
    if (isHighPriority) _lastHighPriorityPlayedAt = now;
    return true;
  }

  @visibleForTesting
  bool debugAdmitAt(Earcon earcon, DateTime now) => _admitAt(earcon, now);

  Future<bool> playFeedback(FeedbackEarcon feedback) async {
    if (!_ready || !_enabled || feedback == FeedbackEarcon.none) return false;
    final earcon = switch (feedback) {
      FeedbackEarcon.stop => Earcon.stop,
      FeedbackEarcon.caution => Earcon.caution,
      FeedbackEarcon.degraded => Earcon.problem,
      FeedbackEarcon.confirmation => Earcon.done,
      FeedbackEarcon.none => throw StateError('handled above'),
    };
    return _play(earcon);
  }

  void setEnabled(bool v) => _enabled = v;

  Future<void> stopAll() async {
    _playbackGeneration++;
    for (final player in _players.values) {
      try {
        await player.stop();
      } catch (_) {}
    }
  }

  void dispose() {
    _playbackGeneration++;
    for (final p in _players.values) {
      try {
        p.dispose();
      } catch (_) {}
    }
    _players.clear();
  }

  Uint8List _generate(Earcon earcon) => _buildWav(switch (earcon) {
    // 988 Hz (B5) sits where phone speakers are loudest; harmonics keep
    // every tone audible on a small speaker and in street noise.
    Earcon.stop => _beeps(988, count: 3, beepMs: 70, gapMs: 40, amp: 0.85),
    Earcon.caution => _beeps(740, count: 2, beepMs: 80, gapMs: 70, amp: 0.65),
    Earcon.problem => _glide(660, 392, 400, 0.65),
    Earcon.done => _glide(660, 990, 130, 0.5),
    Earcon.tick => _noiseClick(15, 0.55, lpAlpha: 0.30),
    Earcon.heartbeat => _noiseClick(10, 0.18, lpAlpha: 0.22),
    Earcon.paymentReceived => _paymentChime(),
  });

  /// [count] identical harmonic beeps; the count carries the meaning.
  Int16List _beeps(
    double freq, {
    required int count,
    required int beepMs,
    required int gapMs,
    required double amp,
  }) {
    final beep = _glide(freq, freq, beepMs, amp);
    final gap = (_sampleRate * gapMs / 1000).round();
    final result = Int16List(beep.length * count + gap * (count - 1));
    for (var i = 0; i < count; i++) {
      result.setAll(i * (beep.length + gap), beep);
    }
    return result;
  }

  /// Harmonic tone whose pitch moves linearly from [freqStart] to [freqEnd].
  /// The 2nd and 3rd harmonics make the pitch audible even where a phone
  /// speaker cannot reproduce the fundamental.
  Int16List _glide(double freqStart, double freqEnd, int durationMs, double amp) {
    final n = (_sampleRate * durationMs / 1000).round();
    final attack = math.min((_sampleRate * 0.005).round(), n ~/ 4);
    final release = math.min((_sampleRate * 0.012).round(), n ~/ 3);
    final buf = Int16List(n);
    var phase = 0.0;
    for (var i = 0; i < n; i++) {
      final freq = freqStart + (freqEnd - freqStart) * (i / n);
      final env = i < attack
          ? i / attack
          : i > n - release
          ? (n - i) / release
          : 1.0;
      final wave =
          (math.sin(phase) +
              0.5 * math.sin(2 * phase) +
              0.25 * math.sin(3 * phase)) /
          1.75;
      buf[i] = (amp * env * wave * 32767).round().clamp(-32768, 32767);
      phase += 2 * math.pi * freq / _sampleRate;
    }
    return buf;
  }

  Int16List _singleTone(double freq, int durationMs, double amp) {
    final n = (_sampleRate * durationMs / 1000).round();
    return _applyFade(_sine(freq, n, amp), n);
  }

  Int16List _noiseClick(int durationMs, double amp, {double lpAlpha = 0.20}) {
    final n = (_sampleRate * durationMs / 1000).round();
    final buf = Int16List(n);
    final rand = math.Random(0xC11C2);
    double prev = 0.0;
    for (int i = 0; i < n; i++) {
      final white = rand.nextDouble() * 2.0 - 1.0;
      prev = prev + lpAlpha * (white - prev);
      final env = math.exp(-i * 4.0 / n);
      buf[i] = (amp * env * prev * 32767).round().clamp(-32768, 32767);
    }
    return buf;
  }

  Int16List _paymentChime() {
    final tone1 = _singleTone(988, 110, 0.50);
    final gap = Int16List((_sampleRate * 30 / 1000).round());
    final tone2 = _singleTone(1319, 160, 0.55);
    final result = Int16List(tone1.length + gap.length + tone2.length);
    result.setAll(0, tone1);
    result.setAll(tone1.length, gap);
    result.setAll(tone1.length + gap.length, tone2);
    return result;
  }

  Int16List _sine(double freq, int samples, double amp) {
    final buf = Int16List(samples);
    for (int i = 0; i < samples; i++) {
      buf[i] = (amp * math.sin(2 * math.pi * freq * i / _sampleRate) * 32767)
          .round()
          .clamp(-32768, 32767);
    }
    return buf;
  }

  Int16List _applyFade(Int16List buf, int n) {
    final fadeLen = (n * 0.12).round();
    for (int i = 0; i < fadeLen; i++) {
      final env = i / fadeLen;
      buf[i] = (buf[i] * env).round();
    }
    for (int i = n - fadeLen; i < n; i++) {
      final env = (n - i) / fadeLen;
      buf[i] = (buf[i] * env).round();
    }
    return buf;
  }

  Uint8List _buildWav(Int16List samples) {
    final dataSize = samples.length * 2;
    final fileSize = 44 + dataSize;
    final buf = ByteData(fileSize);

    buf.setUint8(0, 0x52);
    buf.setUint8(1, 0x49);
    buf.setUint8(2, 0x46);
    buf.setUint8(3, 0x46);
    buf.setUint32(4, fileSize - 8, Endian.little);
    buf.setUint8(8, 0x57);
    buf.setUint8(9, 0x41);
    buf.setUint8(10, 0x56);
    buf.setUint8(11, 0x45);

    buf.setUint8(12, 0x66);
    buf.setUint8(13, 0x6D);
    buf.setUint8(14, 0x74);
    buf.setUint8(15, 0x20);
    buf.setUint32(16, 16, Endian.little);
    buf.setUint16(20, 1, Endian.little);
    buf.setUint16(22, 1, Endian.little);
    buf.setUint32(24, _sampleRate, Endian.little);
    buf.setUint32(28, _sampleRate * 2, Endian.little);
    buf.setUint16(32, 2, Endian.little);
    buf.setUint16(34, 16, Endian.little);

    buf.setUint8(36, 0x64);
    buf.setUint8(37, 0x61);
    buf.setUint8(38, 0x74);
    buf.setUint8(39, 0x61);
    buf.setUint32(40, dataSize, Endian.little);

    for (int i = 0; i < samples.length; i++) {
      buf.setInt16(44 + i * 2, samples[i], Endian.little);
    }

    return buf.buffer.asUint8List();
  }
}

import 'dart:typed_data';

import 'package:camera/camera.dart';

import '../models/constants.dart';
import '../models/speech_job.dart';
import '../models/strings.dart';
import '../services/earcon_service.dart';
import '../safety/alerts/alert_cues.dart';
import '../services/haptic_service.dart';
import '../services/object_memory_service.dart';
import '../services/tts_service.dart';
import '../tracker/track.dart';

enum _Side { left, center, right }

class _MatchCandidate {
  final double score;
  final _Side side;
  final double pan;
  final double? distM;
  final bool isCenterCrop;

  const _MatchCandidate({
    required this.score,
    required this.side,
    required this.pan,
    required this.distM,
    required this.isCenterCrop,
  });
}

class ObjectFinderSession {
  final TtsService tts;
  final EarconService earcon;
  final ObjectMemoryService memory;

  ObjectFinderSession({
    required this.tts,
    required this.earcon,
    required this.memory,
  });

  String? _targetName;
  Float32List? _targetEmbedding;
  DateTime _startedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastTtsAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastHapticAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSeenAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastFeedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastHeartbeatAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _steadyCloseFrames = 0;
  bool _everSeen = false;
  bool _lostAnnounced = false;

  List<Track> _lastTracks = const [];
  int _lastImgW = 0;
  int _lastImgH = 0;

  bool get active => _targetEmbedding != null;
  String? get targetName => _targetName;

  bool start(String rawName) {
    if (memory.rememberActive) {
      tts.say(S.say('obj_busy_remembering'), SpeechPriority.info, pan: 0.0);
      return false;
    }
    final target = memory.get(rawName);
    if (target == null) {
      final normalized = ObjectMemoryService.normalizeName(rawName);
      tts.say(
        S.say('obj_unknown_target').replaceAll('{name}', normalized),
        SpeechPriority.info,
        pan: 0.0,
      );
      return false;
    }
    final wasActive = active;
    _targetName = target.name;
    _targetEmbedding = Float32List.fromList(target.embedding);
    final now = DateTime.now();
    _startedAt = now;
    _lastTtsAt = DateTime.fromMillisecondsSinceEpoch(0);
    _lastHapticAt = DateTime.fromMillisecondsSinceEpoch(0);
    _lastSeenAt = now;
    _lastHeartbeatAt = now;
    _steadyCloseFrames = 0;
    _everSeen = false;
    _lostAnnounced = false;
    if (!wasActive) {
      tts.say(
        S.say('obj_find_started').replaceAll('{name}', target.name),
        SpeechPriority.info,
        pan: 0.0,
      );
    }
    return true;
  }

  void stop({bool announce = true}) {
    if (!active) return;
    _targetEmbedding = null;
    _targetName = null;
    _lastTracks = const [];
    if (announce) {
      tts.say(S.say('obj_find_stopped'), SpeechPriority.info, pan: 0.0);
    }
  }

  void onTracks(List<Track> tracks, int imgW, int imgH) {
    if (!active) return;
    _lastTracks = tracks;
    _lastImgW = imgW;
    _lastImgH = imgH;
  }

  void feed(CameraImage image, DateTime now) {
    final target = _targetEmbedding;
    if (target == null) return;
    if (now.difference(_startedAt).inMilliseconds > kObjectFinderMaxSessionMs) {
      stop();
      return;
    }
    if (now.difference(_lastFeedAt) < kObjectFinderFeedThrottle) return;
    _lastFeedAt = now;

    final imgW = image.width;
    final imgH = image.height;
    if (_lastImgW == 0) _lastImgW = imgW;
    if (_lastImgH == 0) _lastImgH = imgH;

    final best = _scoreFrame(image, target, imgW, imgH);
    final tau = memory.backend.matchThreshold;

    if (best != null && best.score >= tau) {
      _onMatch(best, now);
    } else {
      _onNoMatch(now);
    }
  }

  _MatchCandidate? _scoreFrame(
    CameraImage image,
    Float32List target,
    int imgW,
    int imgH,
  ) {
    _MatchCandidate? best;

    for (final t in _lastTracks) {
      final emb = t.appearance;
      if (emb == null) continue;
      final s = memory.backend.similarity(target, emb);
      if (best != null && s <= best.score) continue;
      final pan = imgW > 0
          ? (((t.cx / imgW) * 2.0 - 1.0).clamp(-1.0, 1.0)).toDouble()
          : 0.0;
      final side = _sideForCx(t.cx, imgW);
      best = _MatchCandidate(
        score: s,
        side: side,
        pan: pan,
        // Used only to decide "found"; a distance is never spoken.
        distM: t.distM > 0 ? t.distM : null,
        isCenterCrop: false,
      );
    }

    if (image.planes.isNotEmpty) {
      final yPlane = image.planes[0];
      final w = imgW.toDouble();
      final h = imgH.toDouble();
      final cropW = w * kObjectFinderCenterCropRatio;
      final cropH = h * kObjectFinderCenterCropRatio;
      final x1 = (w - cropW) / 2;
      final y1 = (h - cropH) / 2;
      final emb = memory.backend.embedFromYPlane(
        yPlane: yPlane.bytes,
        rowStride: yPlane.bytesPerRow,
        imgW: imgW,
        imgH: imgH,
        x1: x1,
        y1: y1,
        x2: x1 + cropW,
        y2: y1 + cropH,
      );
      if (emb != null) {
        final s = memory.backend.similarity(target, emb);
        if (best == null || s > best.score) {
          best = _MatchCandidate(
            score: s,
            side: _Side.center,
            pan: 0.0,
            distM: null,
            isCenterCrop: true,
          );
        }
      }
    }

    return best;
  }

  void _onMatch(_MatchCandidate best, DateTime now) {
    _lastSeenAt = now;
    _everSeen = true;
    _lostAnnounced = false;

    final tau = memory.backend.matchThreshold;
    final foundScoreT = (tau + (1.0 - tau) * 0.55).clamp(tau, 0.99);
    final isClose =
        (best.distM != null && best.distM! <= kObjectFinderFoundDistM) ||
        (best.isCenterCrop && best.score >= foundScoreT);
    if (best.score >= foundScoreT && isClose) {
      _steadyCloseFrames++;
      if (_steadyCloseFrames >= kObjectFinderFoundSteadyFrames) {
        _emitFound();
        return;
      }
    } else {
      _steadyCloseFrames = 0;
    }

    // TICK beacon: one meaning everywhere, faster = closer to the goal.
    // Here the goal is the middle of the view.
    final tickEvery = best.side == _Side.center
        ? kObjectFinderHapticCooldown
        : kObjectFinderHapticCooldown * 2;
    if (now.difference(_lastHapticAt) >= tickEvery) {
      _lastHapticAt = now;
      HapticService.playCue(AlertCue.tick);
    }

    if (now.difference(_lastTtsAt) >= kObjectFinderTtsCooldown) {
      _lastTtsAt = now;
      final side = switch (best.side) {
        _Side.left => 'left',
        _Side.center => 'ahead',
        _Side.right => 'right',
      };
      tts.say(
        _withName(S.say('object_side_$side'), '{what}'),
        SpeechPriority.info,
        pan: best.pan,
      );
    }
  }

  /// Puts the user's name for the object into [template] at [slot],
  /// capitalised when it starts the sentence.
  String _withName(String template, String slot) {
    var name = _targetName ?? '';
    if (template.startsWith(slot) && name.isNotEmpty) {
      name = name[0].toUpperCase() + name.substring(1);
    }
    return template.replaceAll(slot, name);
  }

  /// "Lost" once, when an object that was seen disappears; after that
  /// only "still searching" every [kObjectFinderHeartbeatInterval].
  void _onNoMatch(DateTime now) {
    _steadyCloseFrames = 0;
    final sinceSeen = now.difference(_lastSeenAt).inMilliseconds;
    if (sinceSeen < kObjectFinderLostAnnounceMs) return;
    if (_everSeen && !_lostAnnounced) {
      _lostAnnounced = true;
      _lastHeartbeatAt = now;
      tts.say(
        _withName(S.say('obj_find_lost'), '{name}'),
        SpeechPriority.info,
        pan: 0.0,
      );
      return;
    }
    if (now.difference(_lastHeartbeatAt) < kObjectFinderHeartbeatInterval) {
      return;
    }
    _lastHeartbeatAt = now;
    tts.say(
      _withName(S.say('obj_find_searching'), '{name}'),
      SpeechPriority.info,
      pan: 0.0,
    );
  }

  void _emitFound() {
    final name = _targetName ?? '';
    earcon.play(Earcon.done);
    HapticService.playCue(AlertCue.done);
    // Success is information, not a hazard: it must not cut off a STOP.
    tts.say(
      S.say('obj_find_found').replaceAll('{name}', name),
      SpeechPriority.info,
      pan: 0.0,
    );
    _targetEmbedding = null;
    _targetName = null;
    _lastTracks = const [];
    _steadyCloseFrames = 0;
  }

  _Side _sideForCx(double cx, int imgW) {
    if (imgW <= 0) return _Side.center;
    final n = cx / imgW;
    if (n < 0.38) return _Side.left;
    if (n > 0.62) return _Side.right;
    return _Side.center;
  }

  void dispose() {
    _targetEmbedding = null;
    _targetName = null;
    _lastTracks = const [];
  }
}

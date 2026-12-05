import '../models/a11y_prefs.dart';
import '../models/app_mode.dart';
import '../models/constants.dart';
import '../models/external_hazard.dart';
import '../models/speech_job.dart';
import '../models/strings.dart';
import '../core/build_profile.dart';
import '../safety/alerts/alert_arbiter.dart';
import '../safety/alerts/feedback_command.dart';
import '../safety/planning/safety_action.dart';
import '../safety/runtime/safety_feedback_runtime.dart';
import '../services/settings_service.dart';
import '../services/earcon_service.dart';
import '../services/field_logger.dart';
import '../services/haptic_service.dart';
import '../services/tts_service.dart';
import '../services/acoustic_world_model.dart';
import '../services/bazaar_livestock_service.dart';
import '../services/motion_prealert.dart'
    show MotionEventClass, MotionIntrusionEvent, MotionIntrusionSide;
import '../services/stereo_bearing_estimator.dart' show BearingSide;
import '../tracker/track.dart';
import '../tracker/tracker.dart' show isVehicle;
import '../utils/alert_filter.dart';
import '../utils/decision_engine.dart';
import '../utils/distance_utils.dart';

class AlertManager {
  final TtsService _tts;
  final EarconService _earcon;
  final void Function(double? distMeters, double pan)? onProximityChanged;
  final AlertFilter _filter = AlertFilter();

  final DecisionEngine _engine = DecisionEngine();
  final BuildProfile _buildProfile;
  final AlertArbiter spatialArbiter;
  SafetyFeedbackRuntime? _safetyFeedback;
  void Function(AlertCandidate candidate, DateTime sourceTime)?
  onObjectAlertCandidate;
  final bool Function() _isGuideDogMode;

  final bool Function() _isIndoorMode;
  final Map<int, bool> _trackIsClose = {};
  final Map<String, DateTime> _legacyDepthCriticalAt = {};

  AlertManager({
    required TtsService tts,
    required EarconService earcon,
    this.onProximityChanged,
    bool Function()? isGuideDogMode,
    bool Function()? isIndoorMode,
    BuildProfile buildProfile = BuildProfile.current,
    AlertArbiter? spatialArbiter,
  }) : _tts = tts,
       _earcon = earcon,
       _buildProfile = buildProfile,
       spatialArbiter = spatialArbiter ?? AlertArbiter(),
       _isGuideDogMode = isGuideDogMode ?? _noGuideDog,
       _isIndoorMode = isIndoorMode ?? _noIndoor;

  static bool _noGuideDog() => false;
  static bool _noIndoor() => false;

  void attachSafetyFeedback(SafetyFeedbackRuntime runtime) {
    if (!identical(runtime.arbiter, spatialArbiter)) {
      throw ArgumentError('Safety feedback must share the spatial arbiter.');
    }
    _safetyFeedback = runtime;
  }

  /// The pre-spatial YOLO-gap corridor voice path is research-only.
  ///
  /// It estimates passage width from pixels and cannot provide the positive
  /// geometry/traversability evidence required by Core.
  static bool legacyCorridorHintsEnabledFor(BuildProfile profile) =>
      profile.isResearch;

  /// Stage 5 adapter boundary. The spatial planner supplies a typed action;
  /// legacy alert heuristics are not allowed to recompute its scene risk.
  AlertArbiterEvent admitSpatialAction(
    SafetyAction action, {
    required DateTime now,
  }) => spatialArbiter.submitAction(action, now: now);

  Duration _scaledCooldown(Duration base) => Duration(
    milliseconds:
        (base.inMilliseconds * Settings.instance.alertFrequency.multiplier)
            .round(),
  );

  static bool _isGuideDogTrack(Track t, int imgH) {
    if (t.label != 'dog' && t.label != 'cat') return false;
    if (imgH <= 0) return false;
    final h = t.y2 - t.y1;
    if (h < imgH * 0.3) return false;
    if (t.cy < imgH * 0.55) return false;
    return true;
  }

  static const int _kGuideDogLockFrames = 3;
  static const int _kGuideDogUnlockFrames = 10;
  final Map<int, int> _guideDogCandidateFrames = {};
  final Map<int, int> _guideDogLockedMissing = {};

  bool _isLockedGuideDog(int trackId) =>
      _guideDogLockedMissing.containsKey(trackId);

  void _updateGuideDogLocks(List<Track> tracks, int imgH) {
    final presentIds = <int>{};
    for (final t in tracks) {
      presentIds.add(t.id);
      final passes = _isGuideDogTrack(t, imgH);
      if (_guideDogLockedMissing.containsKey(t.id)) {
        _guideDogLockedMissing[t.id] = 0;
        continue;
      }
      if (passes) {
        final c = (_guideDogCandidateFrames[t.id] ?? 0) + 1;
        if (c >= _kGuideDogLockFrames) {
          _guideDogLockedMissing[t.id] = 0;
          _guideDogCandidateFrames.remove(t.id);
        } else {
          _guideDogCandidateFrames[t.id] = c;
        }
      } else {
        final c = _guideDogCandidateFrames[t.id];
        if (c != null) {
          if (c <= 1) {
            _guideDogCandidateFrames.remove(t.id);
          } else {
            _guideDogCandidateFrames[t.id] = c - 1;
          }
        }
      }
    }

    final staleLockIds = <int>[];
    _guideDogLockedMissing.forEach((id, missing) {
      if (presentIds.contains(id)) return;
      final next = missing + 1;
      if (next >= _kGuideDogUnlockFrames) {
        staleLockIds.add(id);
      } else {
        _guideDogLockedMissing[id] = next;
      }
    });
    for (final id in staleLockIds) {
      _guideDogLockedMissing.remove(id);
    }

    _guideDogCandidateFrames.removeWhere((id, _) => !presentIds.contains(id));
  }

  DateTime _lastApproachSay = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastGuideSay = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastGuideText = '';
  DateTime _lastCriticalAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _guidanceGiven = false;

  String _pendingHint = '';
  int _pendingHintFrames = 0;

  final Set<int> _prevCloseTrackIds = {};

  DateTime _lastCrowdAlertAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _crowdActive = false;

  final Map<int, double> _lastAnnouncedDistM = {};

  DateTime _lastVibrateAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastCriticalVibrateAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastCaneVibrateAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _proximityUpdated = false;
  double _proximityDistance = double.infinity;

  DateTime get lastCriticalAt => _lastCriticalAt;

  void updateLastCriticalAt(DateTime t) {
    if (t.isAfter(_lastCriticalAt)) _lastCriticalAt = t;
  }

  void reset() {
    _filter.reset();
    _engine.reset();
    if (_safetyFeedback == null) spatialArbiter.reset();
    _lastCriticalAt = DateTime.fromMillisecondsSinceEpoch(0);
    _legacyDepthCriticalAt.clear();
    _guidanceGiven = false;
    _lastGuideText = '';
    _pendingHint = '';
    _pendingHintFrames = 0;
    _lastCaneVibrateAt = DateTime.fromMillisecondsSinceEpoch(0);
    _prevCloseTrackIds.clear();
    _proximityUpdated = false;
    _proximityDistance = double.infinity;
    _lastCrowdAlertAt = DateTime.fromMillisecondsSinceEpoch(0);
    _lastAnnouncedDistM.clear();
    _crowdActive = false;
    _trackIsClose.clear();
  }

  /// Adapter that funnels non-camera hazards (indoor trail, mesh-net,
  /// OSCP cane, FMCW sonar, bazaar/livestock context, VLM companion)
  /// through the same `AlertFilter` + `TtsService` lane the camera
  /// pipeline uses. Producers build a localized [ExternalHazardEvent]
  /// and call this method; they never call `_tts.say` directly so the
  /// user-preference cooldowns, verbosity gating, and alertFrequency
  /// multiplier apply uniformly.
  ///
  /// This method MUST NOT raise priorities beyond what the producer
  /// chose: a mesh "earlier hazard reported nearby" stays at info even
  /// if the candidate distance is tiny, because the local sensors
  /// haven't confirmed the threat. Only the producer can choose
  /// `SpeechPriority.critical`.
  void handleExternalHazard(ExternalHazardEvent event) {
    if (event.text.isEmpty) {
      FieldLogger.instance.log('external_hazard_drop', {
        'source': event.source.name,
        'reason': 'empty_text',
      });
      return;
    }

    final pan = event.pan.clamp(-1.0, 1.0);

    _filter.add(
      AlertCandidate(
        text: event.text,
        priority: event.priority,
        pan: pan.toDouble(),
        category: event.category,
        urgency: event.urgency.clamp(0.0, 1.0),
        distanceM: event.distanceM,
      ),
    );

    FieldLogger.instance.log('external_hazard', {
      'source': event.source.name,
      'priority': event.priority.name,
      'category': event.category.name,
      if (event.distanceM != null) 'distM': event.distanceM,
      if (event.correlationId != null) 'id': event.correlationId,
    });

    final winner = _filter.flush(
      0,
      event.at,
      verbosity: Settings.instance.verbosity,
      alertFrequency: Settings.instance.alertFrequency,
    );
    if (winner != null) {
      _tts.say(winner.text, winner.priority, pan: winner.pan);
    }
  }

  void handleDepthHazard({
    required String text,
    String speechKey = 'generic_obstacle_ahead',
    required SpeechPriority priority,
    required double pan,
    required AlertCategory category,
    required DateTime now,
    double? distanceM,
  }) {
    final candidate = AlertCandidate(
      text: text,
      priority: priority,
      pan: pan,
      category: category,
      urgency: 0.9,
      distanceM: distanceM,
    );
    final critical = priority == SpeechPriority.critical;
    // A previous obstacleClose warning may describe a different surface.
    // Let the arbiter apply repeat limits to each critical hazard.
    if (!critical) {
      _filter.add(candidate);
      final winner = _filter.flush(
        0,
        now,
        verbosity: Settings.instance.verbosity,
        alertFrequency: Settings.instance.alertFrequency,
      );
      if (winner == null) return;
    }

    final hazardId = 'depth:$speechKey:${_sideForPan(pan)}';
    final runtime = _safetyFeedback;
    if (runtime != null) {
      final event = runtime.submitCommand(
        FeedbackCommand(
          actionId: '$hazardId:${now.microsecondsSinceEpoch}',
          sceneRevision: -1,
          speechKey: speechKey,
          earcon: critical ? FeedbackEarcon.stop : FeedbackEarcon.none,
          hapticPattern: critical
              ? FeedbackHapticPattern.immediateStop
              : FeedbackHapticPattern.none,
          priority: critical
              ? SafetyPriority.p0Emergency
              : SafetyPriority.p1Correction,
          source: FeedbackCommandSource.depthHazard,
          actionKind: critical ? SafetyActionKind.stopNow : null,
          direction: null,
          urgency: candidate.urgency,
          canInterrupt: critical,
          replaceKey: hazardId,
          createdAt: now,
          expiresAt: now.add(const Duration(seconds: 2)),
          ruleId: critical ? 'DEPTH-P0-CRITICAL' : 'DEPTH-P1-WARNING',
          hazardIds: [hazardId],
          pan: pan,
        ),
        now: now,
      );
      if (critical && event.accepted) _noteCritical(category, now);
      return;
    }

    if (critical) {
      final last = _legacyDepthCriticalAt[hazardId];
      if (last != null &&
          now.difference(last) < kCriticalRepeatCooldownSafety) {
        return;
      }
      _legacyDepthCriticalAt[hazardId] = now;
      _noteCritical(category, now);
      _earcon.play(Earcon.criticalAlert, pan: pan);
      _vibrate(
        kHapticCriticalAlertPattern,
        isCritical: true,
        intensities: kHapticCriticalAlertIntensities,
      );
    }
    _tts.say(text, priority, pan: pan, barge: critical, skipHaptic: critical);
  }

  void _noteCritical(AlertCategory category, DateTime now) {
    updateLastCriticalAt(now);
    _filter.noteCritical(category, now);
  }

  /// Side a track's whole visible box occupies. A box touching the middle
  /// third of the view is [HazardSide.ahead], so "left"/"right" are never
  /// said about something that also blocks the way forward.
  static HazardSide _sideOfBox(
    Track t,
    int imgW,
    int imgH,
    double? viewportAspect,
  ) {
    double frac(double x) => visibleXFraction(
      x,
      imgW.toDouble(),
      imgH: imgH.toDouble(),
      viewportAspect: viewportAspect,
    );
    if (frac(t.x2) < 1 / 3) return HazardSide.left;
    if (frac(t.x1) > 2 / 3) return HazardSide.right;
    return HazardSide.ahead;
  }

  static String _sideForPan(double pan) => switch (pan) {
    < -0.25 => 'left',
    > 0.25 => 'right',
    _ => 'ahead',
  };

  void handleAcousticEvent(AcousticEvent event) {
    final bearing = event.bearing;
    final pan = bearing == BearingSide.left
        ? -0.8
        : bearing == BearingSide.right
        ? 0.8
        : 0.0;
    final dirKey = bearing == BearingSide.left
        ? 'left'
        : bearing == BearingSide.right
        ? 'right'
        : null;

    String text;
    Earcon earcon;
    AlertCategory category;
    double urgency;

    switch (event.type) {
      case AcousticEventType.vehicleApproaching:
        earcon = Earcon.vehicleAcoustic;
        category = AlertCategory.approachingVehicle;
        urgency = 0.75;
        if (dirKey != null) {
          text = S.alert('acoustic_vehicle_$dirKey');
        } else {
          text = S.alert('acoustic_vehicle_behind');
        }
        break;
      case AcousticEventType.hornBlast:
        earcon = Earcon.hornDetected;
        category = AlertCategory.approachingVehicle;
        urgency = 0.95;
        text = S.alert('acoustic_horn');
        break;
      case AcousticEventType.sirenNearby:
        earcon = Earcon.sirenDetected;
        category = AlertCategory.acousticEvent;
        urgency = 0.80;
        text = S.alert('acoustic_siren');
        break;
      case AcousticEventType.dogNearby:
        earcon = Earcon.dogDetected;
        category = AlertCategory.acousticEvent;
        urgency = 0.50;
        if (dirKey != null) {
          text = S.alert('acoustic_dog_$dirKey');
        } else {
          text = S.alert('acoustic_dog');
        }
        break;
      case AcousticEventType.crowdDense:
        earcon = Earcon.objectAppeared;
        category = AlertCategory.acousticEvent;
        urgency = 0.35;
        text = S.alert('acoustic_crowd_dense');
        break;
      case AcousticEventType.constructionNearby:
        earcon = Earcon.objectAppeared;
        category = AlertCategory.acousticEvent;
        urgency = 0.40;
        text = S.alert('acoustic_construction');
        break;
      case AcousticEventType.tramNearby:
        earcon = Earcon.vehicleAcoustic;
        category = AlertCategory.approachingVehicle;
        urgency = 0.70;
        text = S.alert('acoustic_vehicle_behind');
        break;
      case AcousticEventType.bicycleNearby:
        earcon = Earcon.objectAppeared;
        category = AlertCategory.acousticEvent;
        urgency = 0.45;
        if (dirKey != null) {
          text = S.alert('acoustic_vehicle_$dirKey');
        } else {
          text = S.alert('acoustic_vehicle_behind');
        }
        break;
    }

    _earcon.play(earcon, pan: pan);

    _filter.add(
      AlertCandidate(
        text: text,
        priority: event.suggestedPriority,
        pan: pan,
        category: category,
        urgency: urgency,
      ),
    );

    final winner = _filter.flush(
      0,
      event.at,
      verbosity: Settings.instance.verbosity,
      alertFrequency: Settings.instance.alertFrequency,
    );
    if (winner != null) {
      _tts.say(winner.text, winner.priority, pan: winner.pan);
    }
  }

  AlertCandidate? handleMotionIntrusion(
    MotionIntrusionEvent event, {
    required String text,
  }) {
    final pan = switch (event.side) {
      MotionIntrusionSide.left => -1.0,
      MotionIntrusionSide.right => 1.0,
      MotionIntrusionSide.center => 0.0,
    };

    final isVehicleLike = event.classGuess == MotionEventClass.vehicleLike;
    final category = isVehicleLike
        ? AlertCategory.approachingVehicle
        : AlertCategory.obstacleClose;

    final priority = event.isCritical
        ? SpeechPriority.critical
        : SpeechPriority.warning;

    final urgency = event.isCritical
        ? 0.95
        : (0.55 + 0.35 * event.strength).clamp(0.0, 0.90);

    _filter.add(
      AlertCandidate(
        text: text,
        priority: priority,
        pan: pan,
        category: category,
        urgency: urgency,
        side: switch (event.side) {
          MotionIntrusionSide.left => HazardSide.left,
          MotionIntrusionSide.right => HazardSide.right,
          MotionIntrusionSide.center => HazardSide.ahead,
        },
      ),
    );

    return _filter.flush(
      0,
      event.at,
      verbosity: Settings.instance.verbosity,
      alertFrequency: Settings.instance.alertFrequency,
    );
  }

  Track? processFrame({
    required List<Track> tracks,
    required int imgW,
    required int imgH,
    double? viewportAspect,
    required DateTime now,
    required AppMode mode,
    required bool isCalibrated,
    required int frameCount,
    bool completeObservation = true,
  }) {
    if (_isGuideDogMode()) {
      _updateGuideDogLocks(tracks, imgH);
      final filtered = tracks
          .where((t) => !_isLockedGuideDog(t.id) && !_isGuideDogTrack(t, imgH))
          .toList(growable: false);
      if (filtered.length != tracks.length) tracks = filtered;
    } else if (_guideDogLockedMissing.isNotEmpty ||
        _guideDogCandidateFrames.isNotEmpty) {
      _guideDogLockedMissing.clear();
      _guideDogCandidateFrames.clear();
    }
    final hasTracks = tracks.isNotEmpty;
    _proximityUpdated = false;
    _proximityDistance = double.infinity;

    // A partially decoded observation can still carry a positive detection.
    // It cannot establish that all objects have disappeared.
    if (completeObservation) {
      final presentIds = tracks.map((t) => t.id).toSet();
      _trackIsClose.removeWhere((id, _) => !presentIds.contains(id));
    }

    if (mode == AppMode.street) {
      final currentCloseIds = <int>{};
      for (final t in tracks) {
        final distClose = t.dist == 'close' || t.dist == 'very close';
        final isInitiallyClose =
            distClose && (t.nearFrameCount >= 2 || t.fastTrack);

        bool isClose = isInitiallyClose;
        final prevIsClose = _trackIsClose[t.id];
        if (prevIsClose != null) {
          if (prevIsClose) {
            if (t.distM > 0) {
              if (t.distM < 3.9) {
                isClose = true;
              }
            } else {
              final frameArea = (imgW * imgH).toDouble();
              final ar = frameArea > 0
                  ? ((t.x2 - t.x1) * (t.y2 - t.y1)) / frameArea
                  : 0.0;
              final bboxFrac = imgH > 0 ? (t.y2 - t.y1) / imgH : 0.0;
              final bottomRatio = imgH > 0 ? t.y2 / imgH : 0.0;
              final score = ar * 0.70 + bboxFrac * 0.25 + bottomRatio * 0.05;
              if (score > 0.11) {
                isClose = true;
              }
            }
          }
        }
        _trackIsClose[t.id] = isClose;

        if (isClose) {
          currentCloseIds.add(t.id);
        }
      }
      if (completeObservation) {
        final departed = _prevCloseTrackIds.difference(currentCloseIds);
        if (departed.isNotEmpty) _earcon.play(Earcon.objectLeft);
        _prevCloseTrackIds.clear();
      }
      _prevCloseTrackIds.addAll(currentCloseIds);
    }

    if (!hasTracks) {
      _pauseProximity();
      return null;
    }

    if (mode == AppMode.cane) {
      _handleCaneMode(tracks, now, imgW, imgH, viewportAspect);
      if (!_proximityUpdated) _pauseProximity();
      return null;
    }

    if (mode == AppMode.scan) {
      _pauseProximity();
      return null;
    }

    final frameArea = (imgW * imgH).toDouble();
    final frameScores = <int, double>{};
    for (final t in tracks) {
      final ar = frameArea > 0
          ? ((t.x2 - t.x1) * (t.y2 - t.y1)) / frameArea
          : 0.0;
      frameScores[t.id] = threatScore(
        t.label,
        posFromCx(
          t.cx,
          imgW.toDouble(),
          imgH: imgH.toDouble(),
          viewportAspect: viewportAspect,
        ),
        t.dist,
        ar,
      );
    }

    _handleApproaching(tracks, frameScores, imgW, imgH, viewportAspect, now);
    _handleVeryClose(
      tracks,
      frameScores,
      imgW,
      imgH,
      viewportAspect,
      now,
      isCalibrated,
    );
    _handleCloseFar(
      tracks,
      frameScores,
      imgW,
      imgH,
      viewportAspect,
      now,
      isCalibrated,
    );
    if (legacyCorridorHintsEnabledFor(_buildProfile)) {
      _handleNavHint(tracks, imgW, imgH, viewportAspect, now);
    }

    final labels = _crowdActive
        ? [
            for (final t in tracks)
              if (t.label != 'person') t.label,
          ]
        : tracks.map((t) => t.label).toList();

    final trackDistances = <String, double>{};
    for (final t in tracks) {
      if (t.distM > 0) trackDistances[t.label] = t.distM;
    }
    BazaarLivestockService.instance.feedLabels(
      labels,
      trackDistances: trackDistances,
    );

    final reliableTrackIds = <int>{
      for (final t in tracks)
        if (t.reliableFrames >= 3) t.id,
    };
    final winners = _filter.flushMulti(
      tracks.length,
      now,
      labels: labels,
      reliableTrackIds: reliableTrackIds,
      verbosity: Settings.instance.verbosity,
      alertFrequency: Settings.instance.alertFrequency,
    );
    for (final winner in winners) {
      final admission = _submitObjectWinner(winner, now: now);
      if (admission == null) {
        _tts.say(
          winner.text,
          winner.priority,
          pan: winner.pan,
          trackId: winner.trackId,
          barge: winner.priority == SpeechPriority.critical,
          skipHaptic: winner.priority == SpeechPriority.critical,
        );
      }
      if (admission != null && !admission.accepted) continue;
      if (winner.trackId != null) {
        final spoken = tracks.firstWhere(
          (t) => t.id == winner.trackId,
          orElse: () => tracks.first,
        );
        if (spoken.id == winner.trackId) spoken.lastSpoken = now;

        if (winner.category == AlertCategory.obstacleClose &&
            winner.distanceM != null &&
            winner.distanceM! > 0) {
          _lastAnnouncedDistM[winner.trackId!] = winner.distanceM!;
        }
      }

      if (winner.isGroupAlert) {
        _lastCrowdAlertAt = now;
      }
    }

    if (frameCount % 30 == 0) _tts.evictStale();

    if (!_proximityUpdated) _pauseProximity();

    return _signTrack(tracks);
  }

  void _handleApproaching(
    List<Track> tracks,
    Map<int, double> frameScores,
    int imgW,
    int imgH,
    double? viewportAspect,
    DateTime now,
  ) {
    Track? top;
    for (final t in tracks) {
      final bool labelThreat =
          t.approaching &&
          t.avgConf >= kMinAlertConf &&
          (t.distM <= 0 || t.distM <= kApproachingLabelThreatMaxDistM);
      final bool kinematicThreat =
          !t.approaching &&
          t.dynamicThreat &&
          t.avgConf >= 0.45 &&
          t.distM > 0 &&
          t.distM <= 8.0;
      if (!labelThreat && !kinematicThreat) continue;
      if (top == null ||
          (frameScores[t.id] ?? 0) > (frameScores[top.id] ?? 0)) {
        top = t;
      }
    }

    if (top != null && top.dist != 'very close') {
      final pan = _pan(top.cx, imgW, imgH, viewportAspect);
      _emitProximity(
        top.distM > 0 ? top.distM : _distanceEstimate(top.dist),
        pan,
      );
      if (now.difference(_lastApproachSay) >=
          _scaledCooldown(kApproachCooldown)) {
        _lastApproachSay = now;
        _earcon.play(Earcon.approaching, pan: pan);
        final phraseKey = isVehicle(top.label)
            ? 'transport_approaching'
            : 'object_approaching';
        final dir = clockDir(
          top.x1,
          top.x2,
          imgW.toDouble(),
          imgH: imgH.toDouble(),
          viewportAspect: viewportAspect,
          forAlert: true,
        );
        final v = Settings.instance.verbosity;
        final approachDist = top.distM > 0
            ? ', ~${top.distM.toStringAsFixed(1)} ${S.alert('approx_meters')}'
            : '';
        final text = switch (v) {
          Verbosity.minimal => '$dir.',
          Verbosity.normal => '${S.alert(phraseKey)}, $dir$approachDist.',
          Verbosity.detailed => '${S.alert(phraseKey)}, $dir$approachDist.',
        };
        _filter.add(
          AlertCandidate(
            text: text,
            priority: SpeechPriority.warning,
            pan: pan,
            category: AlertCategory.approachingVehicle,
            urgency: 0.85,
            distanceM: top.distM > 0 ? top.distM : null,
            side: _sideOfBox(top, imgW, imgH, viewportAspect),
          ),
        );
      }
    }
  }

  void _handleVeryClose(
    List<Track> tracks,
    Map<int, double> frameScores,
    int imgW,
    int imgH,
    double? viewportAspect,
    DateTime now,
    bool isCalibrated,
  ) {
    final legacyOutput = _safetyFeedback == null;
    final candidates = <Track>[];
    for (final t in tracks) {
      if (!t.fastTrack && t.nearFrameCount < 2) continue;
      if (t.dist != 'very close') continue;
      if (legacyOutput && now.difference(t.lastSpoken) < kCriticalCooldown) {
        continue;
      }
      if (!t.fastTrack && t.avgConf < 0.40 && t.reliableFrames < 2) continue;
      candidates.add(t);
    }

    if (candidates.isEmpty) return;
    double score(Track track) => (frameScores[track.id] ?? 0) * track.avgConf;
    candidates.sort((a, b) => score(b).compareTo(score(a)));

    final top = candidates.first;
    _emitProximity(
      top.distM > 0 ? top.distM : _distanceEstimate(top.dist),
      _pan(top.cx, imgW, imgH, viewportAspect),
    );

    for (final track in legacyOutput ? candidates.take(1) : candidates) {
      final pan = _pan(track.cx, imgW, imgH, viewportAspect);
      final dir = clockDir(
        track.x1,
        track.x2,
        imgW.toDouble(),
        imgH: imgH.toDouble(),
        viewportAspect: viewportAspect,
        forAlert: true,
      );
      final label = S.alertLabel(track.label);
      final distPart = (isCalibrated && track.distM > 0)
          ? ' (~${track.distM.toStringAsFixed(1)} ${S.alert('approx_meters')})'
          : '';
      final v = Settings.instance.verbosity;
      final text = switch (v) {
        Verbosity.minimal => '${S.alert('stop')}. $dir.',
        Verbosity.normal => '${S.alert('stop')}. $label $dir$distPart.',
        Verbosity.detailed => '${S.alert('stop')}. $label $dir$distPart.',
      };
      final admission = _submitObjectWinner(
        AlertCandidate(
          text: text,
          priority: SpeechPriority.critical,
          pan: pan,
          category: AlertCategory.obstacleClose,
          urgency: 1,
          trackId: track.id,
          distanceM: track.distM > 0 ? track.distM : null,
          side: _sideOfBox(track, imgW, imgH, viewportAspect),
        ),
        now: now,
      );
      if (admission == null) {
        _tts.say(
          text,
          SpeechPriority.critical,
          pan: pan,
          barge: true,
          skipHaptic: true,
        );
        _earcon.play(Earcon.criticalAlert, pan: pan);
        _noteCritical(AlertCategory.obstacleClose, now);
        _vibrate(
          kHapticCriticalAlertPattern,
          isCritical: true,
          intensities: kHapticCriticalAlertIntensities,
        );
      }
      if (admission == null || admission.accepted) {
        track.lastSpoken = now;
        if (isVehicle(track.label)) {
          _filter.noteCritical(AlertCategory.approachingVehicle, now);
        }
      }
    }
  }

  void _handleCloseFar(
    List<Track> tracks,
    Map<int, double> frameScores,
    int imgW,
    int imgH,
    double? viewportAspect,
    DateTime now,
    bool isCalibrated,
  ) {
    final indoor = _isIndoorMode();

    var personCount = 0;
    double personSumCx = 0;
    double personMinDistM = double.infinity;
    for (final t in tracks) {
      if (t.label != 'person') continue;
      personCount++;
      personSumCx += t.cx;
      if (t.distM > 0 && t.distM < personMinDistM) {
        personMinDistM = t.distM;
      }
    }
    _crowdActive = personCount >= kIndoorCrowdPersonThreshold;

    Track? topProximity;
    double topProximityScore = -1;
    double topProximityPan = 0.0;
    for (final t in tracks) {
      if (_crowdActive && t.label == 'person') {
        // Breakaway exemption: an approaching crowd member is an individual
        // threat and must not be silenced by the group-alert suppression.
        if (!t.approaching) continue;
      }
      if (t.dist == 'very close') continue;
      if (t.nearFrameCount < 2 && t.dist != 'far') continue;
      if (t.avgConf < kMinAlertConf) continue;
      if (t.reliableFrames < 3 && t.dist == 'far') continue;

      if (t.dist == 'far' && !t.approaching) {
        const suppressedFar = {
          'bench',
          'fire hydrant',
          'parking meter',
          'backpack',
          'handbag',
          'suitcase',
          'umbrella',
        };
        if (suppressedFar.contains(t.label)) continue;
        if (t.label == 'person') continue;
        if (isVehicle(t.label)) {
          if (!t.approaching && !t.dynamicThreat) {
            final pos = posFromCx(
              t.cx,
              imgW.toDouble(),
              imgH: imgH.toDouble(),
              viewportAspect: viewportAspect,
            );
            if (pos != 'center') continue;
          }
        }
      }

      final confFactor = t.avgConf >= kHighConfLevel ? 1.0 : 1.5;

      final isClose =
          _trackIsClose[t.id] ?? (t.dist == 'close' || t.dist == 'very close');
      final Duration baseCooldown;
      if (t.label == 'person') {
        if (indoor) {
          baseCooldown = kIndoorPersonCooldown;
        } else if (isClose) {
          baseCooldown = const Duration(seconds: 6);
        } else {
          baseCooldown = kPersonCooldown;
        }
      } else {
        baseCooldown = isClose ? kWarningCooldown : kInfoCooldown;
      }
      final freqMult = Settings.instance.alertFrequency.multiplier;
      final cooldown = Duration(
        milliseconds: (baseCooldown.inMilliseconds * confFactor * freqMult)
            .round(),
      );

      if (now.difference(t.lastSpoken) < cooldown) continue;

      final dir = clockDir(
        t.x1,
        t.x2,
        imgW.toDouble(),
        imgH: imgH.toDouble(),
        viewportAspect: viewportAspect,
        forAlert: true,
      );
      final label = S.alertLabel(t.label);
      final distPart = (isCalibrated && t.distM > 0)
          ? ' (~${t.distM.toStringAsFixed(1)} ${S.alert('approx_meters')})'
          : '';
      final pan = _pan(t.cx, imgW, imgH, viewportAspect);
      final score = frameScores[t.id] ?? 0.0;

      if (isClose) {
        final proximityScore = score * t.avgConf;
        if (topProximity == null || proximityScore > topProximityScore) {
          topProximity = t;
          topProximityScore = proximityScore;
          topProximityPan = pan;
        }
      }

      final verb = Settings.instance.verbosity;
      if (isClose) {
        final lastAnnouncedDistM = _lastAnnouncedDistM[t.id];
        final shouldEscalate =
            lastAnnouncedDistM != null &&
            t.distM > 0 &&
            t.distM <=
                lastAnnouncedDistM * kSustainedHazardEscalationDistanceFraction;

        final bboxFrac = imgH > 0 ? (t.y2 - t.y1) / imgH : 0.0;
        final widthFrac = imgW > 0 ? (t.x2 - t.x1) / imgW : 0.0;
        final sizeSanityEscalation =
            (isVehicle(t.label) && (bboxFrac >= 0.35 || widthFrac >= 0.35)) ||
            (t.label == 'person' && bboxFrac >= 0.75);

        final closePriority = (shouldEscalate || sizeSanityEscalation)
            ? SpeechPriority.critical
            : SpeechPriority.warning;

        if (_safetyFeedback == null &&
            closePriority == SpeechPriority.critical) {
          _earcon.play(Earcon.criticalAlert, pan: pan);
          _vibrate(
            kHapticCriticalAlertPattern,
            isCritical: true,
            intensities: kHapticCriticalAlertIntensities,
          );
        } else if (_safetyFeedback == null) {
          _vibrate([0, 150]);
        }
        final text = switch (verb) {
          Verbosity.minimal => '${S.alert('close')}, $dir.',
          Verbosity.normal => '$label ${S.alert('close')}, $dir$distPart.',
          Verbosity.detailed => '$label ${S.alert('close')}, $dir$distPart.',
        };
        _filter.add(
          AlertCandidate(
            text: text,
            priority: closePriority,
            pan: pan,
            category: AlertCategory.obstacleClose,
            urgency: score * t.avgConf,
            trackId: t.id,
            distanceM: t.distM > 0 ? t.distM : null,
            side: _sideOfBox(t, imgW, imgH, viewportAspect),
          ),
        );
      } else {
        _earcon.play(Earcon.objectAppeared, pan: pan);
        final text = switch (verb) {
          Verbosity.minimal => '$dir.',
          Verbosity.normal => '$label $dir$distPart.',
          Verbosity.detailed => '$label $dir$distPart.',
        };
        _filter.add(
          AlertCandidate(
            text: text,
            priority: SpeechPriority.info,
            pan: pan,
            category: AlertCategory.obstacleFar,
            urgency: score * t.avgConf,
            trackId: t.id,
            distanceM: t.distM > 0 ? t.distM : null,
            side: _sideOfBox(t, imgW, imgH, viewportAspect),
          ),
        );
      }
    }

    if (topProximity != null) {
      _emitProximity(
        topProximity.distM > 0
            ? topProximity.distM
            : _distanceEstimate(topProximity.dist),
        topProximityPan,
      );
    }

    if (_crowdActive) {
      final avgCx = personSumCx / personCount;
      final crowdPan = _pan(avgCx, imgW, imgH, viewportAspect);

      if (now.difference(_lastCrowdAlertAt) >= kCrowdAlertCooldown) {
        final text =
            '${S.alert('group_ahead')}$personCount ${S.alertLabel('person')}';
        _filter.add(
          AlertCandidate(
            text: text,
            priority: SpeechPriority.info,
            pan: crowdPan,
            category: AlertCategory.obstacleFar,
            urgency: 0.65,
            isGroupAlert: true,
            distanceM: personMinDistM.isFinite ? personMinDistM : null,
          ),
        );
      }

      if (personMinDistM.isFinite) {
        _emitProximity(personMinDistM, crowdPan);
      }
    }
  }

  void _handleNavHint(
    List<Track> tracks,
    int imgW,
    int imgH,
    double? viewportAspect,
    DateTime now,
  ) {
    final (hint5, centTh, bestTh) = bestDirectionHint(
      tracks,
      imgW.toDouble(),
      imgH.toDouble(),
      viewportAspect: viewportAspect,
    );
    final corridor = findFreeCorridor(
      tracks,
      imgW.toDouble(),
      imgH.toDouble(),
      viewportAspect: viewportAspect,
    );
    final corridorDecision = _engine.evaluate(corridor);

    final needGuide =
        centTh >= kGuideMinCenterThreat &&
        (centTh - bestTh >= kGuideImprovementAbs) &&
        centTh >= bestTh * kGuideImprovementRatio &&
        hint5 != 'forward';

    String? corridorDir;
    if (corridor != null) {
      corridorDir = corridor.$2 == 'left'
          ? S.alert('nav_left')
          : corridor.$2 == 'right'
          ? S.alert('nav_right')
          : null;
    }

    if (corridorDecision != null &&
        corridorDecision.priority == SpeechPriority.critical) {
      _filter.add(
        AlertCandidate(
          text: corridorDecision.text,
          priority: SpeechPriority.critical,
          pan: 0.0,
          category: AlertCategory.corridorBlocked,
          urgency: 0.90,
        ),
      );
    }

    String? unifiedHint;
    if (needGuide || corridorDir != null) {
      final dir = corridorDir ?? (needGuide ? hint5 : null);
      if (dir != null) {
        final corridorWidthM = corridor?.$1;
        if (corridorWidthM != null && corridorWidthM >= 0.6) {
          unifiedHint =
              '${S.alert('deviate')} $dir. '
              '${S.alert('passage')} ${corridorWidthM.toStringAsFixed(1)} '
              '${S.alert('approx_meters')}.';
        } else {
          unifiedHint = '${S.alert('deviate')} $dir.';
        }
      }
    }

    if (_guidanceGiven && !needGuide && corridorDir == null) {
      _guidanceGiven = false;
      _pendingHint = '';
      _pendingHintFrames = 0;
      _filter.add(
        AlertCandidate(
          text: S.alert('maneuver_ok'),
          priority: SpeechPriority.info,
          pan: 0.0,
          category: AlertCategory.navigationHint,
          urgency: 0.3,
        ),
      );
    }

    if (unifiedHint != null) {
      if (unifiedHint == _pendingHint) {
        _pendingHintFrames++;
      } else {
        _pendingHint = unifiedHint;
        _pendingHintFrames = 1;
      }

      final isStable = _pendingHintFrames >= kHintStableFrames;
      final cooldownOk = now.difference(_lastGuideSay) >= kGuideCooldown;
      final isNew = unifiedHint != _lastGuideText;

      if (isStable && cooldownOk && isNew) {
        _lastGuideText = unifiedHint;
        _lastGuideSay = now;
        _guidanceGiven = true;
        _filter.add(
          AlertCandidate(
            text: unifiedHint,
            priority: SpeechPriority.info,
            pan: 0.0,
            category: AlertCategory.navigationHint,
            urgency: 0.50,
          ),
        );
      }
    } else {
      if (_pendingHintFrames > 0) {
        _pendingHint = '';
        _pendingHintFrames = 0;
      }
      if (corridorDecision != null &&
          corridorDecision.priority != SpeechPriority.critical) {
        _filter.add(
          AlertCandidate(
            text: corridorDecision.text,
            priority: corridorDecision.priority,
            pan: corridorDecision.pan,
            category: AlertCategory.corridorNarrow,
            urgency: 0.50,
          ),
        );
      }
    }
  }

  void _handleCaneMode(
    List<Track> tracks,
    DateTime now,
    int imgW,
    int imgH,
    double? viewportAspect,
  ) {
    if (tracks.isEmpty) return;

    final frameArea = (imgW * imgH).toDouble();
    double score(Track t) => threatScore(
      t.label,
      posFromCx(
        t.cx,
        imgW.toDouble(),
        imgH: imgH.toDouble(),
        viewportAspect: viewportAspect,
      ),
      t.dist,
      frameArea > 0 ? ((t.x2 - t.x1) * (t.y2 - t.y1)) / frameArea : 0,
    );

    // An approaching far object is treated as close.
    String effectiveDist(Track t) =>
        (t.dist == 'far' && t.approaching) ? 'close' : t.dist;
    int urgencyRank(Track t) => switch (effectiveDist(t)) {
      'very close' => 0,
      'close' => 1,
      _ => 2,
    };
    Duration cooldownFor(Track t) => switch (effectiveDist(t)) {
      'very close' => kCaneVeryCloseCooldown,
      'close' => kCaneCloseCooldown,
      _ => kCaneFarCooldown,
    };
    final sides = {
      for (final t in tracks) t.id: _sideOfBox(t, imgW, imgH, viewportAspect),
    };

    // Urgency first, then whether the object blocks the way ahead; class
    // weight and size only order objects of comparable risk.
    final sorted = List<Track>.from(tracks)
      ..sort((a, b) {
        final byUrgency = urgencyRank(a).compareTo(urgencyRank(b));
        if (byUrgency != 0) return byUrgency;
        final aAhead = sides[a.id] == HazardSide.ahead;
        final bAhead = sides[b.id] == HazardSide.ahead;
        if (aAhead != bAhead) return aAhead ? -1 : 1;
        return score(b).compareTo(score(a));
      });

    final top = sorted.first;
    final topPos = posFromCx(
      top.cx,
      imgW.toDouble(),
      imgH: imgH.toDouble(),
      viewportAspect: viewportAspect,
    );

    // Announce the most urgent object that is not in its repeat pause. Only
    // objects as urgent as the top one compete, so a second STOP-level object
    // is not silenced by the first one's pause, while a less urgent object
    // never speaks right after a STOP.
    Track? announced;
    for (final t in sorted) {
      if (urgencyRank(t) != urgencyRank(top)) break;
      if (now.difference(t.lastSpoken) >= cooldownFor(t)) {
        announced = t;
        break;
      }
    }

    if (announced != null) {
      final target = announced;
      final dist = effectiveDist(target);
      final pattern = _patternFor(
        dist,
        posFromCx(
          target.cx,
          imgW.toDouble(),
          imgH: imgH.toDouble(),
          viewportAspect: viewportAspect,
        ),
      );
      final intensities = _intensitiesFor(dist, pattern.length);
      _vibrateCane(pattern, intensities: intensities);

      final dir = clockDir(
        target.x1,
        target.x2,
        imgW.toDouble(),
        imgH: imgH.toDouble(),
        viewportAspect: viewportAspect,
        forAlert: true,
      );
      final pan = _pan(target.cx, imgW, imgH, viewportAspect);

      if (dist != 'far') {
        final String ttsText;
        if (dist == 'very close') {
          ttsText = target.approaching
              ? '${S.alert('stop')}! $dir.'
              : '${S.alert('stop')}. $dir.';
        } else {
          ttsText = target.approaching
              ? '${S.alertLabel(target.label)} ${S.alert('approaching')}, $dir.'
              : '$dir.';
        }
        target.lastSpoken = now;
        final canePriority = dist == 'very close'
            ? SpeechPriority.critical
            : (target.approaching
                  ? SpeechPriority.warning
                  : SpeechPriority.info);
        final candidate = AlertCandidate(
          text: ttsText,
          priority: canePriority,
          pan: pan,
          category: AlertCategory.obstacleClose,
          urgency: dist == 'very close' ? 1 : 0.7,
          trackId: target.id,
          distanceM: target.distM > 0 ? target.distM : null,
          side: sides[target.id],
        );
        if (_submitObjectWinner(candidate, now: now) == null) {
          _tts.say(
            ttsText,
            canePriority,
            pan: pan,
            barge: dist == 'very close',
            trackId: target.id,
          );
        }
      } else {
        target.lastSpoken = now;
      }
    }

    if (sorted.length >= 2) {
      final second = sorted[1];
      if (second.dist != 'far') {
        final secondPos = posFromCx(
          second.cx,
          imgW.toDouble(),
          imgH: imgH.toDouble(),
          viewportAspect: viewportAspect,
        );
        final isOtherSide =
            (topPos == 'left' && secondPos == 'right') ||
            (topPos == 'right' && secondPos == 'left') ||
            (topPos == 'center' && secondPos != 'center');
        if (isOtherSide &&
            now.difference(second.lastSpoken) >= kCaneCloseCooldown) {
          Future.delayed(const Duration(milliseconds: 300), () {
            _vibrateCane([0, 80]);
          });
        }
      }
    }
  }

  Track? _signTrack(List<Track> tracks) {
    for (final t in tracks) {
      if ((t.label == 'stop sign' || t.label == 'traffic light') &&
          (t.dist == 'close' || t.dist == 'very close') &&
          t.avgConf >= kMinAlertConf &&
          t.reliableFrames >= 2) {
        return t;
      }
    }
    return null;
  }

  Future<void> _vibrate(
    List<int> pattern, {
    bool isCritical = false,
    List<int>? intensities,
  }) async {
    final now = DateTime.now();
    if (isCritical) {
      if (now.difference(_lastCriticalVibrateAt) <
          const Duration(milliseconds: 150)) {
        return;
      }
      _lastCriticalVibrateAt = now;
      _lastVibrateAt = now;
    } else {
      if (now.difference(_lastVibrateAt) < kVibrateCooldown) return;
      _lastVibrateAt = now;
    }

    await HapticService.vibrate(
      pattern,
      intensities:
          intensities ?? (pattern.length >= 4 ? const [0, 255, 0, 200] : null),
    );
  }

  AlertArbiterEvent? _submitObjectWinner(
    AlertCandidate winner, {
    required DateTime now,
  }) {
    onObjectAlertCandidate?.call(winner, now);
    final runtime = _safetyFeedback;
    if (runtime == null) return null;
    final critical = winner.priority == SpeechPriority.critical;
    final known = winner.side;
    // A STOP names a side only when the box supports it; an unplaced hazard
    // gets a STOP without direction and no stereo position either.
    final speechKey = critical
        ? switch (known) {
            HazardSide.left => 'generic_obstacle_stop_left',
            HazardSide.right => 'generic_obstacle_stop_right',
            HazardSide.ahead => 'generic_obstacle_stop',
            null => 'generic_obstacle_stop_unplaced',
          }
        : 'generic_obstacle_${known?.name ?? _sideForPan(winner.pan)}';
    final pan = critical && known == null ? 0.0 : winner.pan;
    final side = known?.name ?? _sideForPan(winner.pan);
    final sourceId =
        winner.trackId?.toString() ?? '${winner.category.name}:$side';
    final event = runtime.submitCommand(
      FeedbackCommand(
        actionId: 'object-${now.microsecondsSinceEpoch}-$sourceId',
        sceneRevision: -1,
        speechKey: speechKey,
        earcon: critical ? FeedbackEarcon.stop : FeedbackEarcon.none,
        hapticPattern: critical
            ? FeedbackHapticPattern.immediateStop
            : FeedbackHapticPattern.none,
        priority: switch (winner.priority) {
          SpeechPriority.critical => SafetyPriority.p0Emergency,
          SpeechPriority.warning => SafetyPriority.p1Correction,
          SpeechPriority.info => SafetyPriority.p3Information,
        },
        source: FeedbackCommandSource.objectHazard,
        actionKind: critical ? SafetyActionKind.stopNow : null,
        direction: null,
        urgency: winner.urgency.clamp(0.0, 1.0),
        canInterrupt: critical,
        replaceKey: 'object:$sourceId',
        createdAt: now,
        expiresAt: now.add(
          critical ? const Duration(seconds: 2) : const Duration(seconds: 4),
        ),
        ruleId: critical ? 'OBJECT-P0-CLOSE' : 'OBJECT-P1-PROXIMITY',
        hazardIds: <String>['object:$sourceId'],
        pan: pan,
      ),
      now: now,
    );
    if (critical && event.accepted) _noteCritical(winner.category, now);
    return event;
  }

  /// Routes a winner already admitted by the legacy evidence filter through
  /// the single safety-output owner. Returns false until that owner is ready.
  bool submitFilteredObjectAlert(
    AlertCandidate winner, {
    required DateTime now,
  }) => _submitObjectWinner(winner, now: now) != null;

  Future<void> _vibrateCane(List<int> pattern, {List<int>? intensities}) async {
    final now = DateTime.now();
    if (now.difference(_lastCaneVibrateAt) < kCaneVibrateCooldown) return;
    _lastCaneVibrateAt = now;
    await HapticService.vibrate(pattern, intensities: intensities);
  }

  List<int> _patternFor(String dist, String pos) {
    switch (dist) {
      case 'very close':
        if (pos == 'left') return kHapticVcLeft;
        if (pos == 'right') return kHapticVcRight;
        return kHapticVcCenter;
      case 'close':
        if (pos == 'left') return kHapticCloseLeft;
        if (pos == 'right') return kHapticCloseRight;
        return kHapticCloseCenter;
      default:
        if (pos == 'left') return kHapticFarLeft;
        if (pos == 'right') return kHapticFarRight;
        return kHapticFarCenter;
    }
  }

  List<int> _intensitiesFor(String dist, int patternLength) {
    final amp = dist == 'very close'
        ? 255
        : dist == 'close'
        ? 180
        : 100;
    return List.generate(patternLength, (i) => i.isOdd ? amp : 0);
  }

  double _pan(double cx, int imgW, int imgH, double? viewportAspect) {
    if (imgW == 0) return 0.0;
    final n = visibleXFraction(
      cx,
      imgW.toDouble(),
      imgH: imgH.toDouble(),
      viewportAspect: viewportAspect,
    );
    return (n * 2.0 - 1.0).clamp(-1.0, 1.0);
  }

  void _emitProximity(double distMeters, double pan) {
    if (_proximityUpdated && distMeters >= _proximityDistance) return;
    _proximityUpdated = true;
    _proximityDistance = distMeters;
    onProximityChanged?.call(distMeters, pan);
  }

  void _pauseProximity() {
    onProximityChanged?.call(null, 0.0);
  }

  double _distanceEstimate(String dist) {
    switch (dist) {
      case 'very close':
        return 0.45;
      case 'close':
        return 1.1;
      default:
        return 2.4;
    }
  }

  List<int> patternFor(String dist, String pos) => _patternFor(dist, pos);
  List<int> intensitiesFor(String dist, int patternLength) =>
      _intensitiesFor(dist, patternLength);
  Future<void> vibrateCane(List<int> pattern, {List<int>? intensities}) =>
      _vibrateCane(pattern, intensities: intensities);
}

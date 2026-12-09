import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import '../models/constants.dart';
import '../services/tts_service.dart';
import '../utils/distance_utils.dart' show smoothDistM;
import 'appearance.dart';
import 'ego_motion.dart';
import 'hungarian.dart';
import 'raw_det.dart';
import 'track.dart';

bool isVehicle(String label) =>
    const {'car', 'bus', 'truck', 'motorcycle', 'bicycle'}.contains(label);

bool isPedestrian(String label) =>
    const {'person', 'dog', 'cat'}.contains(label);

/// Size history of a lost approaching vehicle, kept briefly so that an ID
/// switch of the same object does not restart the approach ramp-up.
class _GraveyardEntry {
  final String label;
  final double x1, y1, x2, y2;
  final ListQueue<(DateTime, double)> areaHist;
  final ListQueue<(DateTime, double)> heightHist;
  final DateTime? lastSideCutAt;

  /// Time of the last real detection, not of the track's removal: a track
  /// lingers for several predict-only updates after the object disappears.
  final DateTime lastSeenAt;

  _GraveyardEntry({
    required this.label,
    required this.x1,
    required this.y1,
    required this.x2,
    required this.y2,
    required ListQueue<(DateTime, double)> areaHist,
    required ListQueue<(DateTime, double)> heightHist,
    required this.lastSideCutAt,
    required this.lastSeenAt,
  }) : areaHist = ListQueue.of(areaHist),
       heightHist = ListQueue.of(heightHist);

  bool isExpiredAt(DateTime now) =>
      now.difference(lastSeenAt) > Tracker._kGraveyardTtl;

  static double _iou(
    double ax1,
    double ay1,
    double ax2,
    double ay2,
    double bx1,
    double by1,
    double bx2,
    double by2,
  ) {
    final ix1 = ax1 > bx1 ? ax1 : bx1;
    final iy1 = ay1 > by1 ? ay1 : by1;
    final ix2 = ax2 < bx2 ? ax2 : bx2;
    final iy2 = ay2 < by2 ? ay2 : by2;
    if (ix2 <= ix1 || iy2 <= iy1) return 0.0;
    final inter = (ix2 - ix1) * (iy2 - iy1);
    final aArea = (ax2 - ax1) * (ay2 - ay1);
    final bArea = (bx2 - bx1) * (by2 - by1);
    return inter / (aArea + bArea - inter);
  }

  /// A different class at the same place is a different object (or a
  /// reclassification), so it never inherits this history.
  bool matchesDet(RawDet det) =>
      det.label == label &&
      _iou(x1, y1, x2, y2, det.x1, det.y1, det.x2, det.y2) >= 0.15;
}

class Tracker {
  static const double _kIouWeight = 0.6;

  static const double _kAppearanceBlend = 0.3;

  int _nextId = 1;
  final Map<int, Track> _tracks = {};
  int _predictTick = 0;
  final List<_GraveyardEntry> _graveyard = [];
  static const Duration _kGraveyardTtl = Duration(seconds: 3);

  final Map<int, int> _predictOnlyFrames = {};

  /// Track id -> time of the newest size sample inherited from the graveyard.
  /// Until a fresh detection shows growth past that sample, the inherited
  /// history alone cannot mark the track as approaching.
  final Map<int, DateTime> _inheritedHistoryUntil = {};

  DateTime? lastVehicleApproachingAcousticAt;

  TtsService? ttsService;

  bool weatherDegraded = false;
  static const double _kPedWeatherBoost = 1.3;

  /// V1.4: When false, looser approach-rate thresholds are used for vehicles
  /// to compensate for the missing focal-length calibration.
  bool isCalibrated = true;

  /// V1.4: When false (depth provider unavailable), approach thresholds are
  /// lowered further since no depth cross-check is possible.
  bool depthProviderAvailable = true;

  bool userWalking = false;
  static const double _kEgoMotionApproachBoost = 1.8;

  /// H-07 prototype, off by default. When set, every approach threshold
  /// rises by the growth a static object could show at the phone's speed and
  /// the box's floor depth ([StaticGrowth.relativeRateHigh]), instead of the
  /// fixed [_kEgoMotionApproachBoost] while [userWalking]. Where that depth is
  /// unknown (box cut off at the frame bottom, floor point above the horizon)
  /// the fixed boost still applies. Null keeps today's rule everywhere.
  EgoMotion? egoMotion;

  /// H-07 prototype, off by default. When true, a track whose box touched a
  /// side edge of the frame ([touchesSide]) at any size sample of the growth
  /// window ([sideCutInWindow]) gets no `approaching` or `dynamicThreat` from
  /// box growth. Such a box does not show the object's full size, and the
  /// detector re-fits it as more of the object comes into view. The absolute
  /// vehicle size rule ([kVehBboxDangerAreaRatio]) still applies.
  bool ignoreSideCutGrowth = false;

  /// A box within this fraction of the frame width of a side edge is cut.
  static const double kSideCutFraction = 0.01;

  /// Whether a box from [x1] to [x2] (pixels) touches a side edge of a frame
  /// [imgW] pixels wide.
  static bool touchesSide(double x1, double x2, int imgW) =>
      imgW > 0 &&
      (x1 <= kSideCutFraction * imgW || x2 >= (1 - kSideCutFraction) * imgW);

  /// Whether [t]'s box touched a side edge at any sample of its current size
  /// window, the samples its growth rate is measured over.
  static bool sideCutInWindow(Track t) {
    final cutAt = t.lastSideCutAt;
    return cutAt != null &&
        t.areaHist.isNotEmpty &&
        !cutAt.isBefore(t.areaHist.first.$1);
  }

  List<Track> update(List<RawDet> dets, int imgW, int imgH, DateTime now) {
    _predictTick = 0;
    // Expire before any lookup so a stale entry can never be inherited.
    _graveyard.removeWhere((e) => e.isExpiredAt(now));
    for (final t in _tracks.values) {
      t.age++;
      t.kalman.predict();
    }

    final unmatched = <RawDet>[];
    final trackList = _tracks.values.toList(growable: false);

    if (trackList.isEmpty || dets.isEmpty) {
      unmatched.addAll(dets);
    } else {
      final cost = List<List<double>>.generate(
        dets.length,
        (_) => List<double>.filled(trackList.length, Hungarian.kForbidden),
        growable: false,
      );
      for (int i = 0; i < dets.length; i++) {
        final det = dets[i];
        for (int j = 0; j < trackList.length; j++) {
          final t = trackList[j];
          if (t.label != det.label) continue;
          final score = _combinedScore(t, det);
          if (score <= 0.0) continue;
          cost[i][j] = 1.0 - score;
        }
      }

      final assignment = Hungarian.solveMinCost(
        cost,
        maxAssignableCost: 1.0 - kIoUMatchThreshold,
      );

      for (int i = 0; i < dets.length; i++) {
        final j = assignment[i];
        if (j < 0) {
          unmatched.add(dets[i]);
          continue;
        }
        _applyMatch(trackList[j], dets[i], imgW, imgH, now);
      }
    }

    for (final det in unmatched) {
      final t = Track(
        id: _nextId++,
        label: det.label,
        cx: det.cx,
        cy: det.cy,
        x1: det.x1,
        y1: det.y1,
        x2: det.x2,
        y2: det.y2,
        dist: det.dist,
        distM: det.distM,
        initialConf: det.conf,
      );
      t.distHist.addLast(det.dist);

      t.centerHist.addLast((now, det.cx, det.cy));
      if (det.appearance != null) {
        t.appearance = Float32List.fromList(det.appearance!);
      }
      if (_shouldFastTrack(det, now) ||
          _shouldFastTrackVeryCloseCenter(det, imgW, now)) {
        t.fastTrack = true;
        t.nearFrameCount = 1;
        if (det.conf >= kMinAlertConf) t.reliableFrames = 1;
      }
      // Inherit size history from a recently-lost track of the same class at
      // the same position (ID swap), so the approach ramp-up need not restart
      // from zero. The history is only a baseline: the track is not marked
      // approaching until a fresh detection shows growth beyond it. Two
      // candidate entries are ambiguous, and neither is inherited.
      if (isVehicle(det.label)) {
        final candidates = [
          for (final e in _graveyard)
            if (e.matchesDet(det)) e,
        ];
        if (candidates.length == 1) {
          final g = candidates.single;
          _graveyard.remove(g);
          for (final entry in g.areaHist) {
            t.areaHist.addLast(entry);
          }
          for (final entry in g.heightHist) {
            t.heightHist.addLast(entry);
          }
          t.lastSideCutAt = g.lastSideCutAt;
          if (t.areaHist.isNotEmpty) {
            _inheritedHistoryUntil[t.id] = t.areaHist.last.$1;
          }
        }
      }
      _tracks[t.id] = t;
    }

    _tracks.forEach((id, t) {
      if (t.age > kTrackMaxAge) {
        if (t.approaching && isVehicle(t.label) && t.areaHist.isNotEmpty) {
          final entry = _GraveyardEntry(
            label: t.label,
            x1: t.x1,
            y1: t.y1,
            x2: t.x2,
            y2: t.y2,
            areaHist: t.areaHist,
            heightHist: t.heightHist,
            lastSideCutAt: t.lastSideCutAt,
            lastSeenAt: t.centerHist.last.$1,
          );
          if (!entry.isExpiredAt(now)) _graveyard.add(entry);
        }
        _forget(id);
      }
    });
    _tracks.removeWhere((_, t) => t.age > kTrackMaxAge);

    return _tracks.values
        .where(
          (t) =>
              t.age == 0 &&
              (t.seenCount >= kTrackConfirmFrames ||
                  (t.fastTrack && _fastTrackAllowed(t, now))),
        )
        .toList();
  }

  bool _fastTrackAllowed(Track t, DateTime now) {
    if (t.reliableFrames >= 2) return true;
    if (t.avgConf < 0.75) return false;
    return _acousticCorroborates(now);
  }

  /// Whether a vehicle-approaching sound was heard within a second of the
  /// frame. Uses the frame time so replays and live runs judge it alike.
  bool _acousticCorroborates(DateTime now) {
    final ac = lastVehicleApproachingAcousticAt;
    if (ac == null) return false;
    return now.difference(ac) <= const Duration(seconds: 1);
  }

  /// Rejects approach evidence that rests only on inherited history: the
  /// newest fresh sample must itself grow past the last inherited one.
  bool _freshGrowthConfirms(Track t, double areaT, double heightT) {
    final until = _inheritedHistoryUntil[t.id];
    if (until == null) return true;
    (DateTime, double)? lastInherited(ListQueue<(DateTime, double)> hist) {
      (DateTime, double)? found;
      for (final e in hist) {
        if (!e.$1.isAfter(until)) found = e;
      }
      return found;
    }

    final area0 = lastInherited(t.areaHist);
    final height0 = lastInherited(t.heightHist);
    if (area0 == null || height0 == null) {
      // Every inherited sample has aged out of the window.
      _inheritedHistoryUntil.remove(t.id);
      return true;
    }
    final area1 = t.areaHist.last;
    final height1 = t.heightHist.last;
    final dt = area1.$1.difference(area0.$1).inMicroseconds / 1e6;
    if (dt <= 0) return false;
    return (area1.$2 - area0.$2) / dt >= areaT ||
        (height1.$2 - height0.$2) / dt >= heightT;
  }

  void _forget(int id) {
    ttsService?.evictTrack(id);
    _predictOnlyFrames.remove(id);
    _inheritedHistoryUntil.remove(id);
  }

  double _combinedScore(Track t, RawDet det) {
    final iou = t.kalman.matchScore(det);
    final tHist = t.appearance;
    final dHist = det.appearance;
    if (tHist == null || dHist == null) return iou;
    final sim = Appearance.similarity(tHist, dHist);
    return iou * _kIouWeight + sim * (1.0 - _kIouWeight);
  }

  void _applyMatch(Track t, RawDet det, int imgW, int imgH, DateTime now) {
    t.kalman.update(det);
    t.age = 0;
    t.seenCount = math.min(9999, t.seenCount + 1);
    if (t.seenCount >= kTrackConfirmFrames) t.fastTrack = false;

    final gap = _predictOnlyFrames.remove(t.id) ?? 0;
    final preserveApproaching = t.approaching && gap >= 1 && gap <= 3;
    t.cx = det.cx;
    t.cy = det.cy;
    t.x1 = det.x1;
    t.y1 = det.y1;
    t.x2 = det.x2;
    t.y2 = det.y2;
    t.avgConf = t.avgConf == 0.0
        ? det.conf
        : t.avgConf * (1.0 - kConfEmaAlpha) + det.conf * kConfEmaAlpha;

    t.centerHist.addLast((now, det.cx, det.cy));
    while (t.centerHist.length > kVehTurnMinCenterHist) {
      t.centerHist.removeFirst();
    }
    final turnState = _computeTurnState(t.centerHist);
    t.lastAngularVelocity = turnState.angularVelocity;
    t.turning = turnState.turning;

    if (det.appearance != null) {
      final existing = t.appearance;
      if (existing == null) {
        t.appearance = Float32List.fromList(det.appearance!);
      } else {
        t.appearance = Appearance.blend(
          existing,
          det.appearance!,
          alpha: _kAppearanceBlend,
        );
      }
    }

    if (det.conf >= kMinAlertConf) {
      t.reliableFrames = math.min(999, t.reliableFrames + 1);
    } else {
      t.reliableFrames = 0;
    }

    t.distM = smoothDistM(t.distM, det.distM);
    t.distHist.addLast(det.dist);
    if (t.distHist.length > 5) t.distHist.removeFirst();
    t.dist = _majorityDist(t.distHist);
    final rawDist = det.dist;

    if (rawDist == 'very close' || rawDist == 'close') {
      if (t.nearFrameCount == 0) {
        t.lastSpoken = DateTime.fromMillisecondsSinceEpoch(0);
      }
      t.nearFrameCount = math.min(999, t.nearFrameCount + 1);
    } else {
      if (t.nearFrameCount > 0) {
        ttsService?.evictTrack(t.id);
      }
      t.nearFrameCount = 0;
    }

    final frameArea = imgW * imgH;
    if (frameArea > 0) {
      final bw = det.x2 - det.x1;
      final bh = det.y2 - det.y1;
      final ar = (bw * bh) / frameArea;

      t.areaHist.addLast((now, ar));
      t.heightHist.addLast((now, bh / imgH));
      if (t.areaHist.length > kApproachHistLen) t.areaHist.removeFirst();
      if (t.heightHist.length > kApproachHistLen) t.heightHist.removeFirst();
      if (touchesSide(det.x1, det.x2, imgW)) t.lastSideCutAt = now;

      t.approaching = preserveApproaching;
      t.dynamicThreat = false;
      if (t.areaHist.length >= 2) {
        final dt =
            t.areaHist.last.$1.difference(t.areaHist.first.$1).inMilliseconds /
            1000.0;
        if (dt >= kApproachMinDtSec) {
          final ar0 = t.areaHist.first.$2;
          final ar1 = t.areaHist.last.$2;
          final h0 = t.heightHist.first.$2;
          final h1 = t.heightHist.last.$2;
          final areaRate = (ar1 - ar0) / dt;
          final heightRate = (h1 - h0) / dt;

          // H-07: the growth a static object could show from the phone's own
          // motion, as d(ln h)/dt. Null without [egoMotion] or a floor depth.
          final staticRate = _staticRelativeRate(det.y2, imgH);
          (double, double) egoAdjusted(double areaT, double heightT) {
            if (staticRate != null) {
              // Measured against the newest (largest) size: a static box grows
              // at most h1 * staticRate, area 2 * ar1 * staticRate.
              return (areaT + 2 * staticRate * ar1, heightT + staticRate * h1);
            }
            if (userWalking) {
              return (
                areaT * _kEgoMotionApproachBoost,
                heightT * _kEgoMotionApproachBoost,
              );
            }
            return (areaT, heightT);
          }

          // H-07: a side-cut box's size change is not evidence of approach.
          final growthUsable = !(ignoreSideCutGrowth && sideCutInWindow(t));

          if (isVehicle(t.label)) {
            final closeRange = t.distM > 0 && t.distM <= 4.0;

            final turningNear =
                t.turning && t.distM > 0 && t.distM <= kVehTurnDistThreshold;
            // V1.4: Use looser threshold when calibration is absent and no
            // depth cross-check is available — earlier warnings at the cost
            // of somewhat higher false-positive rate.
            final useUncalibratedThreshold =
                !isCalibrated && !depthProviderAvailable;
            double areaT = useUncalibratedThreshold
                ? kVehApproachAreaRateTUncalibrated
                : kVehApproachAreaRateT;
            double heightT = kVehApproachHeightRateT;
            if (turningNear) {
              areaT = math.min(areaT, kPedApproachAreaRateT);
              heightT = math.min(heightT, kPedApproachHeightRateT);
            }
            if (closeRange) {
              areaT *= 0.6;
              heightT *= 0.6;
            }
            (areaT, heightT) = egoAdjusted(areaT, heightT);
            if (growthUsable &&
                (areaRate >= areaT || heightRate >= heightT) &&
                _freshGrowthConfirms(t, areaT, heightT)) {
              t.approaching = true;
            }

            // V1.4: Absolute bbox-size danger — any vehicle occupying > 35 %
            // of frame triggers approaching regardless of rate, since at that
            // size the vehicle is already dangerously close.
            if (!t.approaching && t.areaHist.isNotEmpty) {
              final lastAr = t.areaHist.last.$2;
              if (lastAr >= kVehBboxDangerAreaRatio) {
                t.approaching = true;
              }
            }
          } else if (isPedestrian(t.label)) {
            double areaT = weatherDegraded
                ? kPedApproachAreaRateT * _kPedWeatherBoost
                : kPedApproachAreaRateT;
            double heightT = weatherDegraded
                ? kPedApproachHeightRateT * _kPedWeatherBoost
                : kPedApproachHeightRateT;
            (areaT, heightT) = egoAdjusted(areaT, heightT);
            if (growthUsable && (areaRate >= areaT || heightRate >= heightT)) {
              t.approaching = true;
            }
          }

          final (dynAreaT, dynHeightT) = egoAdjusted(
            kPedApproachAreaRateT,
            kPedApproachHeightRateT,
          );
          if (growthUsable &&
              (areaRate >= dynAreaT || heightRate >= dynHeightT) &&
              _freshGrowthConfirms(t, dynAreaT, dynHeightT)) {
            t.dynamicThreat = true;
          }
        }
      }
    }
  }

  /// [StaticGrowth.relativeRateHigh] for a box whose bottom is at pixel row
  /// [boxBottom] of an upright frame [imgH] high, or null without
  /// [egoMotion].
  double? _staticRelativeRate(double boxBottom, int imgH) {
    final ego = egoMotion;
    if (ego == null || imgH <= 0) return null;
    return StaticGrowth.relativeRateHigh(bottomV: boxBottom / imgH, ego: ego);
  }

  bool _shouldFastTrackVeryCloseCenter(RawDet det, int imgW, DateTime now) {
    if (!isVehicle(det.label)) return false;
    if (det.dist != 'very close') return false;
    if (det.conf < kMinAlertConf) return false;
    if (det.distM <= 0 || det.distM > 1.5) return false;
    if (imgW <= 0) return false;
    final centerFrac = det.cx / imgW;
    if (centerFrac < 0.40 || centerFrac > 0.60) return false;
    if (userWalking && !_acousticCorroborates(now)) return false;
    return true;
  }

  bool _shouldFastTrack(RawDet det, DateTime now) {
    if (det.conf < 0.60) return false;
    if (det.dist != 'very close' && det.dist != 'close') return false;
    if (det.distM <= 0) return false;
    final isLightVehicle = det.label == 'bicycle' || det.label == 'motorcycle';
    if (det.dist == 'close' && !isLightVehicle) return false;
    final maxDist = isLightVehicle ? 5.0 : 1.5;
    if (det.distM > maxDist) return false;

    if (userWalking && !_acousticCorroborates(now)) return false;
    return true;
  }

  List<Track> predict() {
    _predictTick++;
    final shouldAge = _predictTick >= 4;
    if (shouldAge) _predictTick = 0;

    for (final t in _tracks.values) {
      if (shouldAge) t.age++;
      t.kalman.predict();
      final pBox = t.kalman.getPredictedBox();
      t.cx = (pBox[0] + pBox[2]) / 2;
      t.cy = (pBox[1] + pBox[3]) / 2;
      t.x1 = pBox[0];
      t.y1 = pBox[1];
      t.x2 = pBox[2];
      t.y2 = pBox[3];

      final next = (_predictOnlyFrames[t.id] ?? 0) + 1;
      _predictOnlyFrames[t.id] = next;

      final isCloseVehicle =
          isVehicle(t.label) && t.distM > 0 && t.distM <= 12.0;
      final predictLimit = isCloseVehicle ? 6 : 3;
      final exemptFastTrack = t.fastTrack && next <= predictLimit;
      if (next > predictLimit && !exemptFastTrack) {
        t.approaching = false;
        t.dynamicThreat = false;
      }

      // V1.5: Ghost-track confidence decay.  After [kTrackGhostDecayFrames]
      // consecutive predict-only frames, halve avgConf each frame so that
      // stale Kalman predictions cannot sustain high-confidence alerts.
      // This prevents "ghost car" critical alerts when an object leaves frame.
      if (next > kTrackGhostDecayFrames) {
        t.avgConf = (t.avgConf * kTrackGhostDecayFactor).clamp(0.0, t.avgConf);
      }
    }

    _tracks.forEach((id, t) {
      if (t.age > kTrackMaxAge) _forget(id);
    });
    _tracks.removeWhere((_, t) => t.age > kTrackMaxAge);

    return _tracks.values.toList();
  }

  void clear() {
    _tracks.clear();
    _graveyard.clear();
    _predictTick = 0;
    _predictOnlyFrames.clear();
    _inheritedHistoryUntil.clear();
    lastVehicleApproachingAcousticAt = null;
  }

  static ({bool turning, double angularVelocity}) _computeTurnState(
    ListQueue<(DateTime, double, double)> hist,
  ) {
    if (hist.length < kVehTurnMinCenterHist) {
      return (turning: false, angularVelocity: 0.0);
    }
    final p0 = hist.elementAt(0);
    final p1 = hist.elementAt(1);
    final p2 = hist.elementAt(2);

    final v1x = p1.$2 - p0.$2;
    final v1y = p1.$3 - p0.$3;
    final v2x = p2.$2 - p1.$2;
    final v2y = p2.$3 - p1.$3;

    final d1 = math.sqrt(v1x * v1x + v1y * v1y);
    final d2 = math.sqrt(v2x * v2x + v2y * v2y);
    if (d1 < kVehTurnMinDisplacementPx || d2 < kVehTurnMinDisplacementPx) {
      return (turning: false, angularVelocity: 0.0);
    }

    final dtSec = p2.$1.difference(p1.$1).inMicroseconds / 1e6;
    if (dtSec <= 0.05 || dtSec >= 1.0) {
      return (turning: false, angularVelocity: 0.0);
    }

    final a1 = math.atan2(v1y, v1x);
    final a2 = math.atan2(v2y, v2x);
    var dA = a2 - a1;
    while (dA > math.pi) {
      dA -= 2 * math.pi;
    }
    while (dA <= -math.pi) {
      dA += 2 * math.pi;
    }
    final angVel = dA / dtSec;

    final cross = v1x * v2y - v1y * v2x;
    final d1cubed = d1 * d1 * d1;
    final curvature = cross.abs() / d1cubed;

    final turning =
        angVel.abs() > kVehTurnAngVelThreshold &&
        curvature > kVehTurnCurvatureThreshold;
    return (turning: turning, angularVelocity: angVel);
  }

  static String _majorityDist(ListQueue<String> q) {
    if (q.isEmpty) return 'far';
    final counts = <String, int>{};
    for (final s in q) {
      counts[s] = (counts[s] ?? 0) + 1;
    }
    return counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  }
}

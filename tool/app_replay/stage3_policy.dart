// Development replay only. A missing or ambiguous point never authorizes movement.
import 'lidar_gate.dart';

typedef Point = ({double x, double z, double range});
typedef Response = ({String key, bool critical, double pan});

bool sameSurface(Point a, Point b) {
  final dx = a.x - b.x, dz = a.z - b.z;
  return dx * dx + dz * dz <= .20 * .20;
}

Point? measuredPoint(List? xz, dynamic range) {
  if (xz == null ||
      xz.length < 2 ||
      !xz.take(2).every((v) => v is num && v.isFinite) ||
      range is! num ||
      !range.isFinite ||
      range < .75 ||
      range > 2) {
    return null;
  }
  return (
    x: (xz[0] as num).toDouble(),
    z: (xz[1] as num).toDouble(),
    range: range.toDouble(),
  );
}

/// Verify two adjacent, independently localized chair observations. The
/// underlying LiDAR pair has already passed LidarGate in the Stage 2 replay.
class ChairPair {
  final bool requireOptical;
  ChairPair({required this.requireOptical});
  ({Point p, int time, int frame})? _previous;

  Point? observe(LidarRow feature, LidarRow depth) {
    final previous = _previous;
    _previous = null;
    final chair = feature['chair'] as LidarRow?;
    final time = feature['t_us'] as int;
    final frame = feature['frame'] as int;
    if ((previous != null &&
            (time <= previous.time || frame <= previous.frame)) ||
        depth['frame'] != frame ||
        depth['t_us'] != time ||
        depth['unavailable'] != false ||
        chair == null ||
        chair['label'] != 'chair' ||
        !const {'travel', 'stationary'}.contains(feature['heading']) ||
        !_supported(feature['floor_cells']) ||
        !_supported(chair['cells']) ||
        !_inside(chair['lateral']) ||
        (requireOptical && !_inside(chair['optical_side']))) {
      return null;
    }
    final p = measuredPoint(chair['xz'] as List?, chair['range']);
    if (p == null) return null;
    _previous = (p: p, time: time, frame: frame);
    if (previous == null ||
        depth['reason'] != 'ordinaryPair' ||
        depth['metric'] != 'generic_obstacle_ahead' ||
        depth['support_frame'] != previous.frame ||
        time - previous.time > 250000 ||
        !sameSurface(p, previous.p)) {
      return null;
    }
    return p;
  }

  bool _inside(dynamic offset) => offset is num && offset.abs() <= .4;
  bool _supported(dynamic count) => count is int && count >= 8;
}

/// Match only continuously observed static points to an actual speech start.
/// Never extend a suppression window from another suppressed request.
class RepeatGuard {
  ({Point anchor, Response cue, int started})? _spoken;
  int? _last;
  Point? _current;

  void observe(int time, Point? point) {
    final prior = _last;
    final spoken = _spoken;
    if (point == null ||
        prior == null ||
        time <= prior ||
        time - prior > 250000 ||
        spoken == null ||
        time - spoken.started >= (spoken.cue.critical ? 4000000 : 6000000) ||
        !sameSurface(point, spoken.anchor)) {
      _spoken = null;
    }
    _last = time;
    _current = point;
  }

  void speechStarted(int time, Response cue) {
    final p = _current;
    if (p != null && _last == time) {
      _spoken = (anchor: p, cue: cue, started: time);
    }
  }

  bool redundant(int time, Response cue) {
    final spoken = _spoken;
    final p = _current;
    if (spoken == null ||
        p == null ||
        time != _last ||
        time <= spoken.started ||
        cue != spoken.cue) {
      return false;
    }
    // Keep a reminder when the same obstacle has entered the near zone.
    return !(p.range <= 1 && spoken.anchor.range > 1);
  }
}

enum ReminderPolicy { original, continuousLane, chairOnly }

/// Each comparison stream owns its own delivery history. A continuous
/// surface can cease to be relevant when travel stops or turns away.
class ReminderFilter {
  final ReminderPolicy policy;
  final low = RepeatGuard(), chair = RepeatGuard();
  ReminderFilter(this.policy);

  void lowTick(int time, Point? patch, {required bool inLane}) {
    low.observe(
      time,
      policy == ReminderPolicy.original || inLane ? patch : null,
    );
  }

  RepeatGuard? guard(
    Response cue, {
    required bool chairAdded,
    required bool singleLowInLane,
  }) {
    if (chairAdded && !cue.critical && cue.key == 'generic_obstacle_ahead') {
      return chair;
    }
    if (policy != ReminderPolicy.chairOnly &&
        singleLowInLane &&
        cue.key == 'hazard_low_obstacle') {
      return low;
    }
    return null;
  }
}

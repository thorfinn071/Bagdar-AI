import 'dart:math' as math;

import 'package:bagdar/research/rgbd_replay_admission.dart';

typedef LidarRow = Map<String, dynamic>;
typedef LidarDecision = ({
  String reason,
  String? key,
  int? supportFrame,
  bool unavailable,
});

/// A development-only adapter. Stray Scanner uses indexed depth PNGs with
/// odometry timestamps. It cannot certify AR tracking or depth freshness.
class LidarGate {
  final _pairs = RgbdReplayAdmission(
    maximumAgeUs: 250000,
    maximumPairSkewUs: 0,
  );
  ({int frame, int tUs, List? patch})? _previous;

  void begin(int generation) {
    _pairs.beginSession(generation);
    _previous = null;
  }

  LidarDecision observe({
    required RgbdFrameIdentity rgb,
    required int nowUs,
    required LidarRow? sample,
    required int depthGeneration,
    required int rotation,
    required String tracking,
    bool reprojected = false,
  }) {
    final before = _previous;
    _previous = null;
    final status = _pairs.check(
      rgb: rgb,
      depth: sample == null
          ? null
          : (
              generation: depthGeneration,
              frameId: (sample['frame'] as int) + 1,
              timestampUs: sample['t_us'] as int,
              transformId: 'native-rgb/$rotation',
            ),
      nowUs: nowUs,
      depthReprojected: reprojected,
    );
    LidarDecision reject(String reason) =>
        (reason: reason, key: null, supportFrame: null, unavailable: true);
    if (status != RgbdPairStatus.accepted || sample == null) {
      return reject(status.name);
    }
    if (tracking != 'normal' && tracking != 'unreported') {
      return reject('trackingLost');
    }
    if (sample['state'] == 'UNAVAILABLE') {
      return reject(sample['reason'] as String);
    }
    final low = sample['low_xzr'] as List?;
    final ordinary = sample['state'] == 'OBSTACLE';
    if ((sample['valid_high'] as int) <= 0 ||
        !_inRange(sample['floor_m'], 0.4, 1.8) ||
        !_inRange(sample['coverage'], 0, 1) ||
        (ordinary &&
            (sample['cells'] < 8 || !_inRange(sample['range_m'], 0.75, 2))) ||
        (!ordinary && sample['state'] != 'NO_OBSERVATION') ||
        (low != null &&
            (ordinary ||
                low.length != 3 ||
                !low.every((v) => v is num && v.isFinite) ||
                !_inRange(low[2], 0.75, 2) ||
                sample['coverage'] < 0.5))) {
      return reject('invalidGeometry');
    }
    if (!ordinary && low == null) {
      return (
        reason: 'noSupportedReturn',
        key: null,
        supportFrame: null,
        unavailable: false,
      );
    }
    _previous = (
      frame: sample['frame'] as int,
      tUs: sample['t_us'] as int,
      patch: low?.toList(growable: false),
    );
    // Require fresh support on consecutive scheduled frames. For a low
    // patch use the Kotlin detector's 20 cm world-space tolerance.
    if (before != null &&
        nowUs - before.tUs <= 250000 &&
        (ordinary ? before.patch == null : _samePatch(before.patch, low!))) {
      return (
        reason: ordinary ? 'ordinaryPair' : 'lowPair',
        key: ordinary ? 'generic_obstacle_ahead' : 'hazard_low_obstacle',
        supportFrame: before.frame,
        unavailable: false,
      );
    }
    return (
      reason: 'awaitingConfirmation',
      key: null,
      supportFrame: sample['frame'] as int,
      unavailable: false,
    );
  }

  static bool _inRange(dynamic v, double lo, double hi) =>
      v is num && v >= lo && v <= hi;

  static bool _samePatch(List? a, List b) =>
      a != null &&
      math.pow(a[0] - b[0], 2) + math.pow(a[1] - b[1], 2) <= 0.20 * 0.20;
}

import 'dart:collection';
import 'dart:math' as math;

import '../tracker/ego_motion.dart';

/// The phone's own motion from the accelerometer and gyroscope, for the
/// tracker's approach rule (audit finding H-07). Prototype: the app does not
/// feed it yet; the app replay runs it in shadow.
///
/// Feed raw Android sensor readings: accelerometer in m/s^2 with gravity,
/// gyroscope in rad/s, device axes (x right, y up, z out of the screen), at
/// any rate the app reads them (FallDetector reads both every 50 ms).
///
/// While walking the speed is an upper bound, not an estimate: a static
/// object's box may grow at most this fast, so an approach is flagged only
/// above it.
/// - Phone still (vertical acceleration RMS below [kStillRmsMps2]):
///   [kStillSpeedHighMps], zero, so the tracker keeps today's standing rule.
/// - Walking with a clear step rhythm: step rate times [kStepLengthHighM].
/// - Moving without a clear rhythm: [kMaxSpeedHighMps].
class EgoMotionEstimator {
  /// History the step rhythm is read from.
  static const Duration kWindow = Duration(seconds: 3);

  /// Less history than this gives no estimate.
  static const Duration kMinHistory = Duration(milliseconds: 1500);

  /// An accelerometer older than this gives no estimate.
  static const Duration kMaxSampleAge = Duration(milliseconds: 500);

  /// Low-pass time constant of the gravity direction.
  static const double kGravityTauS = 1.0;

  /// Vertical acceleration RMS below this means the phone is not walking.
  /// Still phones on the dev walks: 0.01-0.1; walking: 0.4-1.0.
  static const double kStillRmsMps2 = 0.15;

  /// Speed allowance of a phone that is not walking: none, so a standing
  /// user keeps today's approach rule. Not a true bound: on the dev walks
  /// still-classified frames reached 0.26 m/s (walk starts and stops). An
  /// allowance of 0.3 m/s would flag a person walking at 0.5 m/s towards a
  /// standing user at 1.4 m instead of 2.9 m (synthetic sweep,
  /// tool/app_replay/approach_sensitivity_test.dart), and Core is used
  /// standing.
  static const double kStillSpeedHighMps = 0.0;

  /// Step length bound. An adult's ordinary step is about 0.7 m; the dev
  /// walks, filmed slowly, measured 0.2-0.55 m.
  static const double kStepLengthHighM = 0.75;

  /// Speed bound when the step rhythm is unclear: a brisk walk.
  static const double kMaxSpeedHighMps = 1.6;

  /// Step periods searched: 0.8-2.5 steps per second.
  static const double kMinStepPeriodS = 0.4;
  static const double kMaxStepPeriodS = 1.25;

  /// Normalised autocorrelation a step period needs.
  static const double kMinPeriodicity = 0.3;

  /// Error of the app's accelerometer pitch while walking, degrees. The
  /// dev walks gave 3.9 (95th percentile) and 5.9 (99th).
  static const double kPitchUncertaintyDeg = 5.0;

  /// Lag of OrientationService's pitch smoothing (0.8 / 0.2 every 60 ms):
  /// (1 - 0.2) / 0.2 samples. While the phone tilts at w rad/s the pitch
  /// trails by about w times this.
  static const double kPitchLagS = 0.24;

  /// Gyroscope history the tilt rate is read from.
  static const Duration kTiltWindow = Duration(milliseconds: 500);

  static const double kMaxPitchUncertaintyDeg = 15.0;

  /// Gyroscope history [headingChangeDeg] integrates.
  static const Duration kTurnWindow = Duration(seconds: 1);

  final ListQueue<(DateTime, double)> _vertical = ListQueue();
  final ListQueue<(DateTime, double)> _tiltRate = ListQueue();
  final ListQueue<(DateTime, double)> _turnRate = ListQueue();
  double _gx = 0, _gy = 0, _gz = 0;
  DateTime? _lastAccelAt;
  DateTime? _lastGyroAt;

  void addAccelerometer(DateTime at, double x, double y, double z) {
    if (!x.isFinite || !y.isFinite || !z.isFinite) return;
    final last = _lastAccelAt;
    if (last != null && !at.isAfter(last)) return;
    if (last == null) {
      _gx = x;
      _gy = y;
      _gz = z;
    } else {
      final dt = at.difference(last).inMicroseconds / 1e6;
      final a = dt / (kGravityTauS + dt);
      _gx += a * (x - _gx);
      _gy += a * (y - _gy);
      _gz += a * (z - _gz);
    }
    _lastAccelAt = at;
    final g = math.sqrt(_gx * _gx + _gy * _gy + _gz * _gz);
    if (g < 1.0) return;
    _vertical.addLast((at, (x * _gx + y * _gy + z * _gz) / g - g));
    _trim(_vertical, at.subtract(kWindow));
  }

  void addGyroscope(DateTime at, double x, double y, double z) {
    if (!x.isFinite) return;
    final last = _lastGyroAt;
    if (last != null && !at.isAfter(last)) return;
    _lastGyroAt = at;
    // Pitch (atan2(|y|, z)) turns about the device x axis.
    _tiltRate.addLast((at, x.abs()));
    _trim(_tiltRate, at.subtract(kTiltWindow));
    // The heading turns about gravity: the rate is the gyroscope's component
    // along the low-passed gravity direction. Needs an accelerometer first.
    final g = math.sqrt(_gx * _gx + _gy * _gy + _gz * _gz);
    if (_lastAccelAt != null && g >= 1.0 && y.isFinite && z.isFinite) {
      _turnRate.addLast((at, (x * _gx + y * _gy + z * _gz) / g));
      _trim(_turnRate, at.subtract(kTurnWindow));
    }
  }

  /// How far the phone's heading turned (degrees, unsigned) over the last
  /// [kTurnWindow], from the gyroscope about gravity. Null when the gyroscope
  /// is stale or has fewer than two samples in the window.
  double? headingChangeDeg(DateTime now) {
    final last = _lastGyroAt;
    if (last == null || now.difference(last) > kMaxSampleAge) return null;
    final from = now.subtract(kTurnWindow);
    final samples = [
      for (final s in _turnRate)
        if (!s.$1.isBefore(from) && !s.$1.isAfter(now)) s,
    ];
    if (samples.length < 2) return null;
    var radians = 0.0;
    for (var i = 1; i < samples.length; i++) {
      final dt =
          samples[i].$1.difference(samples[i - 1].$1).inMicroseconds / 1e6;
      radians += (samples[i].$2 + samples[i - 1].$2) / 2 * dt;
    }
    return radians.abs() * 180 / math.pi;
  }

  static void _trim(ListQueue<(DateTime, double)> q, DateTime from) {
    while (q.isNotEmpty && q.first.$1.isBefore(from)) {
      q.removeFirst();
    }
  }

  /// The motion for the tracker at [now] with the app's [pitchDeg], or null
  /// when the accelerometer is stale or too new to judge.
  EgoMotion? estimate(DateTime now, double pitchDeg) {
    final speed = speedHighMps(now);
    if (speed == null || !pitchDeg.isFinite) return null;
    return EgoMotion(
      speedHighMps: speed,
      pitchDeg: pitchDeg,
      pitchUncertaintyDeg: pitchUncertaintyDeg(now),
    );
  }

  /// [kPitchUncertaintyDeg] plus the smoothing lag at the fastest tilt rate
  /// of the last [kTiltWindow]. Without a fresh gyroscope, the cap.
  double pitchUncertaintyDeg(DateTime now) {
    final last = _lastGyroAt;
    if (last == null || now.difference(last) > kMaxSampleAge) {
      return kMaxPitchUncertaintyDeg;
    }
    final from = now.subtract(kTiltWindow);
    var rate = 0.0;
    for (final (at, w) in _tiltRate) {
      if (!at.isBefore(from) && w > rate) rate = w;
    }
    return math.min(
      kMaxPitchUncertaintyDeg,
      kPitchUncertaintyDeg + rate * kPitchLagS * 180 / math.pi,
    );
  }

  /// Upper bound of the phone's speed over the floor (m/s), or null when the
  /// accelerometer is stale or has less than [kMinHistory].
  double? speedHighMps(DateTime now) {
    final last = _lastAccelAt;
    if (last == null || now.difference(last) > kMaxSampleAge) return null;
    final from = now.subtract(kWindow);
    final samples = [
      for (final s in _vertical)
        if (!s.$1.isBefore(from) && !s.$1.isAfter(now)) s,
    ];
    if (samples.length < 8) return null;
    final spanS =
        samples.last.$1.difference(samples.first.$1).inMicroseconds / 1e6;
    if (spanS * 1e6 < kMinHistory.inMicroseconds) return null;

    final n = samples.length;
    var mean = 0.0;
    for (final s in samples) {
      mean += s.$2;
    }
    mean /= n;
    final x = [for (final s in samples) s.$2 - mean];
    var power = 0.0;
    for (final v in x) {
      power += v * v;
    }
    if (math.sqrt(power / n) < kStillRmsMps2) return kStillSpeedHighMps;

    final period = stepPeriodS(x, spanS / (n - 1));
    if (period == null) return kMaxSpeedHighMps;
    return (kStepLengthHighM / period).clamp(
      kStillSpeedHighMps,
      kMaxSpeedHighMps,
    );
  }

  /// The step period (s) of evenly spaced, zero-mean samples [x] taken every
  /// [dtS] seconds: the autocorrelation peak between [kMinStepPeriodS] and
  /// [kMaxStepPeriodS], or half of it when that half is a peak too (a stride
  /// is two steps). Null without a peak of at least [kMinPeriodicity].
  static double? stepPeriodS(List<double> x, double dtS) {
    if (dtS <= 0 || !dtS.isFinite) return null;
    final minLag = (kMinStepPeriodS / dtS).ceil();
    final maxLag = math.min((kMaxStepPeriodS / dtS).floor(), x.length ~/ 2);
    if (minLag < 1 || maxLag < minLag) return null;
    final r = List<double>.filled(maxLag + 2, 0);
    for (var k = math.max(1, minLag - 1); k <= maxLag + 1; k++) {
      r[k] = _autocorrelation(x, k);
    }
    bool peak(int k) =>
        k >= minLag && k <= maxLag && r[k] >= r[k - 1] && r[k] >= r[k + 1];
    var best = -1;
    for (var k = minLag; k <= maxLag; k++) {
      if (peak(k) && (best < 0 || r[k] > r[best])) best = k;
    }
    if (best < 0 || r[best] < kMinPeriodicity) return null;
    for (var k = (best / 2).floor(); k <= (best / 2).ceil(); k++) {
      if (k >= minLag && peak(k) && r[k] >= kMinPeriodicity) return k * dtS;
    }
    return best * dtS;
  }

  static double _autocorrelation(List<double> x, int lag) {
    if (lag >= x.length) return 0;
    var xy = 0.0, xx = 0.0, yy = 0.0;
    for (var i = 0; i + lag < x.length; i++) {
      xy += x[i] * x[i + lag];
      xx += x[i] * x[i];
      yy += x[i + lag] * x[i + lag];
    }
    if (xx <= 0 || yy <= 0) return 0;
    return xy / math.sqrt(xx * yy);
  }

  void reset() {
    _vertical.clear();
    _tiltRate.clear();
    _turnRate.clear();
    _lastAccelAt = null;
    _lastGyroAt = null;
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../models/constants.dart';

/// Running is sustained acceleration with low rotational jitter. High
/// acceleration and high rotation are treated as unstable motion.
enum MotionState { stationary, walking, running, unstable }

enum FallClass { tumble, collapse }

class FallDetector {
  FallDetector({DateTime Function()? clock}) : _now = clock ?? DateTime.now;

  final DateTime Function() _now;
  StreamSubscription<AccelerometerEvent>? _sub;
  StreamSubscription<GyroscopeEvent>? _gyroSub;
  Timer? _watchdog;
  DateTime? _startedAt;
  DateTime? _lastAccelAt;
  DateTime? _lastGyroAt;
  bool? _accelAvailable;
  // Allow time for the first gyro sample before using the degraded profile.
  bool _expectGyro = false;

  void Function(FallClass fallClass)? onFallDetected;
  void Function()? onSecondFallDuringLockout;
  void Function(MotionState state)? onMotionStateChanged;
  void Function(bool available)? onAccelerometerAvailabilityChanged;
  VoidCallback? onGyroAvailable;
  VoidCallback? onGyroUnavailable;
  void Function(String stage, {double? accel, double? gyro, int? stillFrames})?
  onStageChange;

  static const _samplePeriod = Duration(milliseconds: 50);
  static const _maximumSampleGap = Duration(milliseconds: 250);
  static const _maximumSampleDelay = Duration(milliseconds: 500);
  static const _sensorTimeout = Duration(seconds: 2);
  static const _gravity = 9.81;
  static const _freeFallThreshold = 3.5;
  static const _impactThreshold = 30.0;
  static const _stillThreshold = 3.5;
  static const _stillGyroMaxRadPerSec = 0.50;
  static const _fallGyroImpactRadPerSec = 2.50;
  static const _phoneDropGyroMaxRadPerSec = 1.00;
  static const _freeFallWindow = Duration(milliseconds: 500);
  static const _impactWindow = Duration(seconds: 5);
  static const _tumbleStill = Duration(seconds: 2);
  static const _degradedTumbleStill = Duration(seconds: 3);
  static const _collapseImpactThreshold = 19.62;
  static const _collapseSustain = Duration(milliseconds: 200);
  static const _collapseStill = Duration(seconds: 5);
  static const _collapseWindow = Duration(seconds: 10);
  static const _cooldownAfterDetection = Duration(seconds: 20);
  static const _cooldownAfterCancel = Duration(seconds: 5);
  static const _postCancelGraceWindow = Duration(seconds: 60);
  static const _sosLockoutWindow = Duration(seconds: 20);

  MotionState _motionState = MotionState.stationary;
  double _accelMotionScore = 0;
  double _gyroMotionScore = 0;
  double _lastAccelDeviation = 0;
  double _lastGyroMagnitude = 0;

  DateTime? _freeFallAt;
  DateTime? _lastFreeFallLogAt;
  DateTime? _impactAt;
  DateTime? _tumbleStillSince;
  DateTime? _tumbleAccelStillSince;
  double _rotationPeak = 0;
  bool _stationaryBeforeImpact = false;
  bool _freeFallBeforeImpact = false;

  DateTime? _collapseAboveSince;
  DateTime? _collapseImpactAt;
  DateTime? _collapseStillSince;
  bool _collapseWasMoving = false;
  bool _collapseSustained = false;

  DateTime? _lastDetectionAt;
  DateTime? _lastCancelAt;
  DateTime? _sosLockoutEndAt;

  Future<void> init({
    Stream<AccelerometerEvent>? accelerometer,
    Stream<GyroscopeEvent>? gyroscope,
  }) async {
    dispose();
    _startedAt = _now();
    _expectGyro = true;
    _accelAvailable = null;
    try {
      _sub =
          (accelerometer ??
                  accelerometerEventStream(samplingPeriod: _samplePeriod))
              .listen(
                _onAccel,
                onError: (Object error) {
                  debugPrint('FallDetector: accelerometer error $error');
                  _markAccelUnavailable();
                },
              );
    } catch (error) {
      debugPrint('FallDetector: accelerometer init failed: $error');
      _markAccelUnavailable();
    }

    try {
      _gyroSub =
          (gyroscope ?? gyroscopeEventStream(samplingPeriod: _samplePeriod))
              .listen(
                _onGyro,
                onError: (Object error) {
                  debugPrint('FallDetector: gyroscope error $error');
                  _markGyroUnavailable();
                },
              );
    } catch (error) {
      debugPrint('FallDetector: gyroscope init failed: $error');
      _markGyroUnavailable();
    }

    _watchdog = Timer.periodic(_maximumSampleGap, (_) => _checkSensorHealth());
  }

  bool get isReady =>
      _accelAvailable == true &&
      _now().difference(_lastAccelAt!) <= _sensorTimeout;

  bool get isGyroAvailable => _expectGyro && _lastGyroAt != null;
  MotionState get motionState => _motionState;

  void _checkSensorHealth() {
    final now = _now();
    final lastAccel = _lastAccelAt ?? _startedAt;
    if (lastAccel != null && now.difference(lastAccel) > _sensorTimeout) {
      _markAccelUnavailable();
    }
    final lastGyro = _lastGyroAt ?? _startedAt;
    if (_expectGyro &&
        lastGyro != null &&
        now.difference(lastGyro) > _sensorTimeout) {
      _markGyroUnavailable();
    }
  }

  void _markAccelUnavailable() {
    if (_accelAvailable == false) return;
    _accelAvailable = false;
    reset();
    _resetMotion();
    onAccelerometerAvailabilityChanged?.call(false);
  }

  void _markGyroUnavailable() {
    if (!_expectGyro) return;
    _expectGyro = false;
    _lastGyroMagnitude = 0;
    _gyroMotionScore = 0;
    _tumbleStillSince = null;
    _collapseStillSince = null;
    _rotationPeak = 0;
    onGyroUnavailable?.call();
  }

  bool _validSample(DateTime sample, DateTime? previous) {
    final age = _now().difference(sample);
    return age >= -_maximumSampleGap &&
        age <= _maximumSampleDelay &&
        (previous == null || sample.isAfter(previous));
  }

  bool _hasPairedGyro(DateTime at) {
    final sample = _lastGyroAt;
    return sample != null && at.difference(sample).abs() <= _maximumSampleGap;
  }

  @visibleForTesting
  bool isInPostCancelGraceAt(DateTime t) {
    final lastCancel = _lastCancelAt;
    return lastCancel != null &&
        t.isBefore(lastCancel.add(_postCancelGraceWindow));
  }

  @visibleForTesting
  bool isInSosLockoutAt(DateTime t) =>
      _sosLockoutEndAt != null && t.isBefore(_sosLockoutEndAt!);

  @visibleForTesting
  Duration get postCancelGraceWindow => _postCancelGraceWindow;

  @visibleForTesting
  Duration get sosLockoutWindow => _sosLockoutWindow;

  @visibleForTesting
  void onAccelForTesting(AccelerometerEvent event) => _onAccel(event);

  @visibleForTesting
  void onGyroForTesting(GyroscopeEvent event) => _onGyro(event);

  @visibleForTesting
  void setGyroAvailableForTesting(bool available, {DateTime? lastEventAt}) {
    _expectGyro = available;
    _lastGyroAt = available ? (lastEventAt ?? _now()) : null;
  }

  void _onAccel(AccelerometerEvent event) {
    final at = event.timestamp;
    if (!_validSample(at, _lastAccelAt)) return;
    final magnitude = math.sqrt(
      event.x * event.x + event.y * event.y + event.z * event.z,
    );
    if (!magnitude.isFinite) return;

    _checkSensorHealth();
    final previous = _lastAccelAt;
    if (previous != null && at.difference(previous) > _maximumSampleGap) {
      reset();
      _resetMotion();
    }
    _lastAccelAt = at;
    if (_accelAvailable != true) {
      _accelAvailable = true;
      onAccelerometerAvailabilityChanged?.call(true);
    }
    final beforeImpact = _motionState;
    final deviation = (magnitude - _gravity).abs();
    _lastAccelDeviation = deviation;
    _updateMotionState();

    final lastDetection = _lastDetectionAt;
    if (lastDetection != null &&
        !isInPostCancelGraceAt(at) &&
        !isInSosLockoutAt(at) &&
        at.difference(lastDetection) < _cooldownAfterDetection) {
      return;
    }

    if (magnitude < _freeFallThreshold) {
      _freeFallAt = at;
      final logged = _lastFreeFallLogAt;
      if (logged == null ||
          at.difference(logged) > const Duration(seconds: 1)) {
        _lastFreeFallLogAt = at;
        onStageChange?.call(
          'freefall',
          accel: magnitude,
          gyro: _lastGyroMagnitude,
        );
      }
    }

    _processCollapse(at, deviation, beforeImpact);
    _processTumble(at, deviation, beforeImpact);
  }

  bool _quiet(DateTime at, double deviation) =>
      deviation < _stillThreshold &&
      (!_expectGyro ||
          (_hasPairedGyro(at) && _lastGyroMagnitude < _stillGyroMaxRadPerSec));

  bool _withinCancelCooldown(DateTime at) {
    final cancelledAt = _lastCancelAt;
    return cancelledAt != null &&
        at.isBefore(cancelledAt.add(_cooldownAfterCancel));
  }

  void _processTumble(DateTime at, double deviation, MotionState beforeImpact) {
    final impact = _impactAt;
    if (impact != null && at.difference(impact) > _impactWindow) {
      onStageChange?.call(
        'aborted_timeout',
        accel: deviation,
        gyro: _rotationPeak,
      );
      _resetTumble();
    }
    if (_impactAt == null) {
      if (deviation <= _impactThreshold) return;
      final freeFall = _freeFallAt;
      final freshFreeFall =
          freeFall != null &&
          freeFall.isBefore(at) &&
          at.difference(freeFall) < _freeFallWindow;
      if (_withinCancelCooldown(at) && !freshFreeFall) return;
      _freeFallBeforeImpact = freshFreeFall;
      _stationaryBeforeImpact = beforeImpact == MotionState.stationary;
      _impactAt = at;
      _tumbleStillSince = null;
      _tumbleAccelStillSince = null;
      _rotationPeak = _expectGyro && _hasPairedGyro(at)
          ? _lastGyroMagnitude
          : 0;
      onStageChange?.call('impact', accel: deviation, gyro: _rotationPeak);
      return;
    }

    _tumbleAccelStillSince = deviation < _stillThreshold
        ? _tumbleAccelStillSince ?? at
        : null;
    _tumbleStillSince = _quiet(at, deviation) ? _tumbleStillSince ?? at : null;
    final since = _expectGyro ? _tumbleStillSince : _tumbleAccelStillSince;
    if (since == null) return;
    final stillFor = at.difference(since);
    if (stillFor < (_expectGyro ? _tumbleStill : _degradedTumbleStill)) return;

    final peak = _rotationPeak;
    final hadFreeFall = _freeFallBeforeImpact;
    final wasStationary = _stationaryBeforeImpact;
    _resetTumble();
    onStageChange?.call(
      'stillness_reached',
      accel: deviation,
      gyro: peak,
      stillFrames: stillFor.inMilliseconds ~/ _samplePeriod.inMilliseconds,
    );
    if (_expectGyro && peak < _fallGyroImpactRadPerSec) {
      onStageChange?.call(
        peak < _phoneDropGyroMaxRadPerSec && !hadFreeFall
            ? 'aborted_phone_drop'
            : 'aborted_no_rotation',
        accel: deviation,
        gyro: peak,
      );
      return;
    }
    if (wasStationary && !hadFreeFall) {
      onStageChange?.call(
        'aborted_stationary_no_freefall',
        accel: deviation,
        gyro: peak,
      );
      return;
    }
    _confirm(FallClass.tumble, at, deviation, peak);
  }

  void _processCollapse(
    DateTime at,
    double deviation,
    MotionState beforeImpact,
  ) {
    final impact = _collapseImpactAt;
    if (impact != null && at.difference(impact) > _collapseWindow) {
      onStageChange?.call(
        'class_b_aborted_timeout',
        accel: deviation,
        gyro: _lastGyroMagnitude,
      );
      _resetCollapse();
    }
    if (deviation > _collapseImpactThreshold && _collapseImpactAt == null) {
      if (_collapseAboveSince == null) {
        _collapseAboveSince = at;
        _collapseWasMoving =
            !_withinCancelCooldown(at) &&
            (beforeImpact == MotionState.walking ||
                beforeImpact == MotionState.running);
      }
      if (!_collapseSustained &&
          at.difference(_collapseAboveSince!) >= _collapseSustain) {
        _collapseSustained = true;
        onStageChange?.call(
          'class_b_sustain',
          accel: deviation,
          gyro: _lastGyroMagnitude,
        );
      }
      return;
    }

    _collapseAboveSince = null;
    if (!_collapseSustained) return;
    _collapseImpactAt ??= at;
    if (!_quiet(at, deviation)) {
      _collapseStillSince = null;
      return;
    }
    final since = _collapseStillSince ??= at;
    if (at.difference(since) < _collapseStill) return;
    if (!_collapseWasMoving) {
      onStageChange?.call(
        'class_b_aborted_not_walking',
        accel: deviation,
        gyro: _lastGyroMagnitude,
      );
      _resetCollapse();
      return;
    }
    _confirm(FallClass.collapse, at, deviation, _lastGyroMagnitude);
  }

  void _confirm(FallClass fall, DateTime at, double accel, double gyro) {
    final secondFall = isInSosLockoutAt(at);
    final prefix = fall == FallClass.collapse ? 'class_b_' : '';
    final stage = secondFall ? 'confirmed_during_lockout' : 'confirmed';
    reset();
    onStageChange?.call('$prefix$stage', accel: accel, gyro: gyro);
    if (secondFall) {
      onSecondFallDuringLockout?.call();
    } else {
      _lastDetectionAt = at;
      onFallDetected?.call(fall);
    }
  }

  void _onGyro(GyroscopeEvent event) {
    final at = event.timestamp;
    if (!_validSample(at, _lastGyroAt)) return;
    final magnitude = math.sqrt(
      event.x * event.x + event.y * event.y + event.z * event.z,
    );
    if (!magnitude.isFinite) return;
    final wasAvailable = isGyroAvailable;
    _lastGyroAt = at;
    _expectGyro = true;
    _lastGyroMagnitude = magnitude;
    if (!wasAvailable) {
      _tumbleStillSince = null;
      _collapseStillSince = null;
      onGyroAvailable?.call();
    }

    final impact = _impactAt;
    if (impact != null && !at.isBefore(impact) && magnitude > _rotationPeak) {
      _rotationPeak = magnitude;
    }
    if (isReady && (magnitude - _gyroMotionScore).abs() > 0.1) {
      _updateMotionState();
    }
  }

  void _updateMotionState() {
    final accelScore = (_lastAccelDeviation / _gravity).clamp(0.0, 2.0);
    final gyroScore = (_lastGyroMagnitude / 1.2).clamp(0.0, 2.0);
    _accelMotionScore = (_accelMotionScore * 0.88) + (accelScore * 0.12);
    _gyroMotionScore = (_gyroMotionScore * 0.88) + (gyroScore * 0.12);
    final combined = (_accelMotionScore * 0.65) + (_gyroMotionScore * 0.35);

    final MotionState next;
    if (combined < 0.12) {
      next = MotionState.stationary;
    } else if (combined < 0.45) {
      next = MotionState.walking;
    } else if (_accelMotionScore > kRunningAccelScoreThreshold &&
        _gyroMotionScore < kRunningGyroScoreMax) {
      next = MotionState.running;
    } else {
      next = MotionState.unstable;
    }
    _setMotion(next);
  }

  void _setMotion(MotionState state) {
    if (state == _motionState) return;
    _motionState = state;
    onMotionStateChanged?.call(state);
    debugPrint('FallDetector: motion → $state');
  }

  void _resetMotion() {
    _lastAccelDeviation = 0;
    _accelMotionScore = 0;
    _gyroMotionScore = 0;
    _setMotion(MotionState.stationary);
  }

  void _resetTumble() {
    _impactAt = null;
    _tumbleStillSince = null;
    _tumbleAccelStillSince = null;
    _rotationPeak = 0;
    _stationaryBeforeImpact = false;
    _freeFallBeforeImpact = false;
  }

  void _resetCollapse() {
    _collapseAboveSince = null;
    _collapseImpactAt = null;
    _collapseStillSince = null;
    _collapseWasMoving = false;
    _collapseSustained = false;
  }

  void reset() {
    _freeFallAt = null;
    _resetTumble();
    _resetCollapse();
  }

  void notifyCancelled() {
    _lastCancelAt = _now();
    _sosLockoutEndAt = null;
    reset();
  }

  void notifyFallSosSent() {
    final now = _now();
    _sosLockoutEndAt = now.add(_sosLockoutWindow);
    _lastDetectionAt = now;
    reset();
  }

  void dispose() {
    _watchdog?.cancel();
    _watchdog = null;
    unawaited(_sub?.cancel());
    _sub = null;
    unawaited(_gyroSub?.cancel());
    _gyroSub = null;
    _expectGyro = false;
    _accelAvailable = null;
    _lastAccelAt = null;
    _lastGyroAt = null;
    _lastGyroMagnitude = 0;
    _startedAt = null;
    reset();
    _resetMotion();
  }
}

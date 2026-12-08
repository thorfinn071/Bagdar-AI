import 'dart:async';
import 'dart:math' as math;
import 'package:sensors_plus/sensors_plus.dart';

enum DevicePitch { tooHigh, optimal, tooLow, flat }

class OrientationService {
  StreamSubscription? _subscription;
  double _pitch = 0;
  double _roll = 0;
  bool _firstSample = true;
  DevicePitch _state = DevicePitch.flat;
  bool _rollExcessive = false;

  void Function(DevicePitch state)? onPitchChanged;
  void Function(bool excessive)? onRollChanged;

  /// The pitch band the app advises, in degrees (90 = phone upright). Every
  /// recorded dev walk that the depth warnings were tuned on was held at
  /// 61-89 degrees, and above [kAdvisedPitchMax] the app asks for a downward
  /// tilt. Below [kAdvisedPitchMin] the depth view ends about 2 m ahead and
  /// real MiDaS output has not been measured.
  /// See docs/app-pitch-range-2026-12-08.md.
  static const double kAdvisedPitchMin = 60.0;
  static const double kAdvisedPitchMax = 75.0;
  static const double kTooLowPitch = 15.0;

  /// Whether [pitchDeg] is inside the advised band, (60, 75].
  static bool isAdvisedPitch(double pitchDeg) =>
      pitchDeg > kAdvisedPitchMin && pitchDeg <= kAdvisedPitchMax;

  static const double _kCropMin = 0.20;
  static const double _kCropMid = 0.40;
  static const double _kCropMax = 0.55;
  // The crop ramp is separate from the advised band. Inside the band the crop
  // is always _kCropMax, the value every recorded walk used. Changing the ramp
  // changes the exported app replay inputs (tool/app_replay).
  static const double _kCropRampLowPitch = 30.0;
  static const double _kCropRampHighPitch = 60.0;

  static const double kRollEnterThreshold = 35.0;
  static const double kRollExitThreshold = 25.0;
  static const double kRollExcessiveThreshold = kRollEnterThreshold;

  static double cropTopFracForPitch(double pitchDeg) {
    if (!pitchDeg.isFinite) return _kCropMid;
    if (pitchDeg <= _kCropRampLowPitch) return _kCropMin;
    if (pitchDeg >= _kCropRampHighPitch) return _kCropMax;
    const span = _kCropRampHighPitch - _kCropRampLowPitch;
    final t = (pitchDeg - _kCropRampLowPitch) / span;
    return _kCropMin + (_kCropMax - _kCropMin) * t;
  }

  static double computeRoll(double ax, double az) {
    final rad = math.atan2(ax, az);
    return rad * 180.0 / math.pi;
  }

  Future<void> init({Stream<AccelerometerEvent>? accelerometer}) async {
    _subscription =
        (accelerometer ??
                accelerometerEventStream(
                  samplingPeriod: const Duration(milliseconds: 60),
                ))
            .listen((event) {
              final pitchRad = math.atan2(event.y.abs(), event.z);
              final rawPitch = pitchRad * 180 / math.pi;
              final rawRoll = computeRoll(event.x, event.z);

              if (_firstSample) {
                _pitch = rawPitch;
                _roll = rawRoll;
                _firstSample = false;
              } else {
                _pitch = _pitch * 0.8 + rawPitch * 0.2;
                _roll = _roll * 0.85 + rawRoll * 0.15;
              }

              final DevicePitch newState;
              if (_pitch > kAdvisedPitchMax) {
                newState = DevicePitch.tooHigh;
              } else if (_pitch < kTooLowPitch) {
                newState = DevicePitch.tooLow;
              } else if (isAdvisedPitch(_pitch)) {
                newState = DevicePitch.optimal;
              } else {
                // Flatter than advised, but not yet tooLow.
                newState = DevicePitch.flat;
              }

              if (newState != _state) {
                _state = newState;
                onPitchChanged?.call(_state);
              }

              final absRoll = _roll.abs();
              final bool nowExcessive;
              if (_rollExcessive) {
                nowExcessive = absRoll >= kRollExitThreshold;
              } else {
                nowExcessive = absRoll >= kRollEnterThreshold;
              }
              if (nowExcessive != _rollExcessive) {
                _rollExcessive = nowExcessive;
                onRollChanged?.call(_rollExcessive);
              }
            });
  }

  double get pitch => _pitch;
  double get roll => _roll;
  DevicePitch get state => _state;

  bool get isRollExcessive => _rollExcessive;

  void dispose() {
    _subscription?.cancel();
  }
}

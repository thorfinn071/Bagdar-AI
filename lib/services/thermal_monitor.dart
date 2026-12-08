import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/constants.dart';

enum ThermalSeverity { normal, warm, hot, critical }

class ThermalReadings {
  final double? batteryTempC;
  final int? thermalStatus;
  final ThermalSeverity severity;

  const ThermalReadings({
    required this.batteryTempC,
    required this.thermalStatus,
    required this.severity,
  });

  const ThermalReadings.unavailable()
    : batteryTempC = null,
      thermalStatus = null,
      severity = ThermalSeverity.normal;

  bool get isAvailable => batteryTempC != null || thermalStatus != null;

  static ThermalReadings fromMap(
    Map<dynamic, dynamic>? map, {
    bool winterMode = false,
  }) {
    final tempRaw = map?['batteryTempC'];
    final statusRaw = map?['thermalStatus'];
    final temp = tempRaw is num && tempRaw.isFinite ? tempRaw.toDouble() : null;
    final status = statusRaw is num && statusRaw.isFinite && statusRaw >= 0
        ? statusRaw.toInt()
        : null;
    return ThermalReadings(
      batteryTempC: temp,
      thermalStatus: status,
      severity: severityFor(
        batteryTempC: temp,
        thermalStatus: status,
        winterMode: winterMode,
      ),
    );
  }

  /// Winter Mode lowers the critical battery-temp ceiling from
  /// [kThermalCriticalTempC] (43 °C) to this value: a cold-acclimated device
  /// hitting 38 °C is already running hot relative to ambient.
  static const double kWinterCriticalTempC = 38.0;

  static ThermalSeverity severityFor({
    double? batteryTempC,
    int? thermalStatus,
    bool winterMode = false,
  }) {
    var severity = ThermalSeverity.normal;

    if (batteryTempC != null) {
      final criticalCeiling = winterMode
          ? kWinterCriticalTempC
          : kThermalCriticalTempC;
      if (batteryTempC >= criticalCeiling) {
        severity = ThermalSeverity.critical;
      } else if (batteryTempC >= kThermalHotTempC) {
        severity = ThermalSeverity.hot;
      } else if (batteryTempC >= kThermalWarmTempC) {
        severity = ThermalSeverity.warm;
      }
    }

    if (thermalStatus != null) {
      final mapped = thermalStatus >= kThermalStatusCritical
          ? ThermalSeverity.critical
          : thermalStatus >= kThermalStatusHot
          ? ThermalSeverity.hot
          : thermalStatus >= kThermalStatusWarm
          ? ThermalSeverity.warm
          : ThermalSeverity.normal;
      if (mapped.index > severity.index) {
        severity = mapped;
      }
    }

    return severity;
  }

  @override
  bool operator ==(Object other) {
    return other is ThermalReadings &&
        other.batteryTempC == batteryTempC &&
        other.thermalStatus == thermalStatus &&
        other.severity == severity;
  }

  @override
  int get hashCode => Object.hash(batteryTempC, thermalStatus, severity);
}

class ThermalMonitor {
  static const MethodChannel _channel = MethodChannel('bagdar/device_info');

  final Future<Map<dynamic, dynamic>?> Function() _read;
  Timer? _pollTimer;
  int _generation = 0;
  ThermalReadings _current = const ThermalReadings.unavailable();
  bool _winterMode = false;

  ThermalMonitor({Future<Map<dynamic, dynamic>?> Function()? read})
    : _read = read ?? _readAndroid;

  static Future<Map<dynamic, dynamic>?> _readAndroid() async {
    if (!Platform.isAndroid) return null;
    return _channel.invokeMethod<Map<dynamic, dynamic>>('getThermalReadings');
  }

  /// Winter Mode flag, normally driven by [WinterModeService]. When true,
  /// [ThermalReadings.severityFor] uses the 38 °C critical ceiling instead
  /// of 43 °C. Updates immediately reclassify the current reading.
  void setWinterMode(bool winter) {
    if (winter == _winterMode) return;
    _winterMode = winter;
    if (_current.isAvailable) {
      final reclassified = ThermalReadings(
        batteryTempC: _current.batteryTempC,
        thermalStatus: _current.thermalStatus,
        severity: ThermalReadings.severityFor(
          batteryTempC: _current.batteryTempC,
          thermalStatus: _current.thermalStatus,
          winterMode: winter,
        ),
      );
      _setCurrent(reclassified);
    }
  }

  bool get winterMode => _winterMode;

  ThermalReadings get current => _current;
  bool get isReady => _pollTimer != null;
  ThermalSeverity get severity => _current.severity;
  double? get batteryTempC => _current.batteryTempC;
  int? get thermalStatus => _current.thermalStatus;

  /// Cooling takes multiple samples even when successive readings are equal.
  void Function(ThermalReadings readings)? onSample;

  Future<void> init({
    Duration pollInterval = const Duration(seconds: 20),
  }) async {
    if (isReady) return;
    _generation++;
    _pollTimer = Timer.periodic(pollInterval, (_) {
      unawaited(refresh());
    });
    await refresh();
  }

  Future<void> refresh() async {
    final generation = _generation;
    try {
      final result = await _read().timeout(const Duration(seconds: 3));
      if (generation != _generation) return;
      _setCurrent(ThermalReadings.fromMap(result, winterMode: _winterMode));
    } catch (e) {
      if (generation != _generation) return;
      debugPrint('ThermalMonitor: refresh failed: $e');
      _setCurrent(const ThermalReadings.unavailable());
    }
  }

  void stop() {
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    _current = const ThermalReadings.unavailable();
  }

  void dispose() {
    stop();
    onSample = null;
  }

  void _setCurrent(ThermalReadings readings) {
    _current = readings;
    onSample?.call(readings);
  }
}

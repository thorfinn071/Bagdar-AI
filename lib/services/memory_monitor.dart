import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/constants.dart';
import '../utils/performance_throttler.dart';

class MemoryReadings {
  final int availMB;
  final int totalMB;
  final bool lowMemory;
  final MemoryPressureLevel level;

  const MemoryReadings({
    required this.availMB,
    required this.totalMB,
    required this.lowMemory,
    required this.level,
  });

  const MemoryReadings.unavailable()
    : availMB = -1,
      totalMB = -1,
      lowMemory = false,
      level = MemoryPressureLevel.normal;

  bool get isAvailable => availMB >= 0;

  static MemoryPressureLevel levelFor({
    required int availMB,
    required bool lowMemory,
  }) {
    if (availMB < 0) return MemoryPressureLevel.normal;
    if (availMB < kMemoryPressureCriticalMB || lowMemory) {
      return MemoryPressureLevel.critical;
    }
    if (availMB < kMemoryPressureLowMB) {
      return MemoryPressureLevel.low;
    }
    return MemoryPressureLevel.normal;
  }

  static MemoryReadings fromMap(Map<dynamic, dynamic>? map) {
    if (map == null) return const MemoryReadings.unavailable();
    final availRaw = map['availMB'];
    final totalRaw = map['totalMB'];
    final lowRaw = map['lowMemory'];
    final avail = availRaw is num ? availRaw.toInt() : -1;
    final total = totalRaw is num ? totalRaw.toInt() : -1;
    final low = lowRaw is bool ? lowRaw : false;
    return MemoryReadings(
      availMB: avail,
      totalMB: total,
      lowMemory: low,
      level: levelFor(availMB: avail, lowMemory: low),
    );
  }
}

class MemoryMonitor {
  static const MethodChannel _channel = MethodChannel('bagdar/device_info');

  final Future<Map<dynamic, dynamic>?> Function() _read;
  Timer? _pollTimer;
  int _generation = 0;
  MemoryReadings _current = const MemoryReadings.unavailable();

  MemoryMonitor({Future<Map<dynamic, dynamic>?> Function()? read})
    : _read = read ?? _readAndroid;

  static Future<Map<dynamic, dynamic>?> _readAndroid() async {
    if (!Platform.isAndroid) return null;
    return _channel.invokeMethod<Map<dynamic, dynamic>>('getMemoryInfo');
  }

  MemoryReadings get current => _current;
  bool get isReady => _pollTimer != null;
  MemoryPressureLevel get level => _current.level;

  void Function(MemoryReadings readings)? onChanged;

  Future<void> init({
    Duration pollInterval = kMemoryPressurePollInterval,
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
      _setCurrent(MemoryReadings.fromMap(result));
    } catch (e) {
      if (generation != _generation) return;
      debugPrint('MemoryMonitor: refresh failed: $e');
      _setCurrent(const MemoryReadings.unavailable());
    }
  }

  void stop() {
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void dispose() {
    stop();
    onChanged = null;
  }

  void _setCurrent(MemoryReadings readings) {
    final previousLevel = _current.level;
    _current = readings;
    if (readings.level != previousLevel) {
      onChanged?.call(_current);
    }
  }

  @visibleForTesting
  void debugSet(MemoryReadings readings) {
    _setCurrent(readings);
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/build_profile.dart';
import '../core/simulation_build.dart';
import '../models/strings.dart';
import 'settings_service.dart';

class FieldLogger {
  FieldLogger._();
  static final FieldLogger instance = FieldLogger._();
  static const _deviceInfo = MethodChannel('bagdar/device_info');

  IOSink? _sink;
  String? _sessionPath;
  int _eventCount = 0;
  int _sessionSequence = 0;
  final Stopwatch _sessionSw = Stopwatch();
  Future<void> _sessionOperation = Future<void>.value();

  bool get active => _sink != null;
  String? get sessionPath => _sessionPath;
  int get eventCount => _eventCount;

  Future<void> startSession({
    String? deviceModel,
    int? androidSdk,
    String? depthTier,
    int? batteryPct,
  }) => _sessionOperation = _sessionOperation.then((_) async {
    if (active) return;
    try {
      final dir = await getApplicationDocumentsDirectory();
      final logDir = Directory('${dir.path}/bagdar_field_logs');
      await logDir.create(recursive: true);
      final buildVersion = await _installedBuildVersion();
      final guideDog = Settings.instance.guideDogMode;
      final timestamp = DateTime.now().toUtc().microsecondsSinceEpoch;
      final sessionId = '$timestamp-$pid-${++_sessionSequence}';
      final file = File('${logDir.path}/session_$sessionId.jsonl');
      await file.create(exclusive: true);
      _sink = file.openWrite();
      _sessionPath = file.path;
      _eventCount = 0;
      _sessionSw
        ..reset()
        ..start();

      log('session_start', {
        'sessionId': sessionId,
        'device': deviceModel ?? 'unknown',
        'android': androidSdk ?? 0,
        'depthTier': depthTier ?? 'unknown',
        'language': AppStrings.current.name,
        'guideDog': guideDog,
        'batteryPct': batteryPct ?? -1,
        'buildVersion': buildVersion,
        'buildProfile': simulationBuild
            ? 'simulation'
            : BuildProfile.current.name,
      });
    } catch (e) {
      debugPrint('FieldLogger: failed to start session: $e');
    }
  });

  Future<String> _installedBuildVersion() async {
    if (!Platform.isAndroid) return 'unknown';
    try {
      return await _deviceInfo
              .invokeMethod<String>('getAppVersion')
              .timeout(const Duration(seconds: 2)) ??
          'unknown';
    } catch (_) {
      return 'unknown';
    }
  }

  void log(String event, [Map<String, dynamic>? data]) {
    final sink = _sink;
    if (sink == null) return;
    final entry = <String, dynamic>{
      'ts': DateTime.now().millisecondsSinceEpoch,
      'elapsed': _sessionSw.elapsedMilliseconds,
      'event': event,
    };
    if (data != null) entry['data'] = data;
    try {
      sink.writeln(jsonEncode(entry));
      _eventCount++;
    } catch (_) {}
  }

  void logDetection({
    required int frameCount,
    required int trackCount,
    required int inferenceMs,
    double? maxConf,
  }) {
    log('detection', {
      'frame': frameCount,
      'tracks': trackCount,
      'inferMs': inferenceMs,
      'timingScope': 'yolo_call_round_trip',
      if (maxConf != null) 'maxConf': (maxConf * 100).round(),
    });
  }

  void logTtsSay({
    required String text,
    required String priority,
    double? pan,
    int? trackId,
  }) {
    log('tts_say', {
      'text': text,
      'priority': priority,
      if (pan != null) 'pan': (pan * 100).round() / 100,
      if (trackId != null) 'trackId': trackId,
    });
  }

  void logDepthHazard({
    required String type,
    required double score,
    double? coverage,
  }) {
    log('depth_hazard', {
      'type': type,
      'score': (score * 100).round(),
      if (coverage != null) 'coverage': (coverage * 100).round(),
    });
  }

  void logAeTransition({required bool started, int? frames}) {
    log('ae_transition', {
      'started': started,
      if (frames != null) 'frames': frames,
    });
  }

  void logWeatherGate(String transition, {double? variance, double? avgLuma}) {
    log('weather_gate', {
      'transition': transition,
      if (variance != null) 'variance': variance.round(),
      if (avgLuma != null) 'avgLuma': avgLuma.round(),
    });
  }

  void logIndoorGate(String transition, {double? gpsAccuracy}) {
    log('indoor_gate', {
      'transition': transition,
      if (gpsAccuracy != null) 'gpsAcc': gpsAccuracy.round(),
    });
  }

  void logThermal(
    String severity, {
    int? detectIntervalMs,
    double? batteryTempC,
    int? androidThermalStatus,
  }) {
    log('thermal', {
      'severity': severity,
      if (detectIntervalMs != null) 'intervalMs': detectIntervalMs,
      if (batteryTempC != null) 'batteryTempC': batteryTempC,
      if (androidThermalStatus != null)
        'androidThermalStatus': androidThermalStatus,
    });
  }

  void logLifecycle(String event, {String? resumeType, int? blindMs}) {
    log('lifecycle', {
      'action': event,
      if (resumeType != null) 'resumeType': resumeType,
      if (blindMs != null) 'blindMs': blindMs,
    });
  }

  void logFrozenFrame() => log('frozen_frame');

  void logDroplet({required int dirtyRegions, required bool warned}) {
    log('droplet', {'dirty': dirtyRegions, 'warned': warned});
  }

  void logFpMarker([String? note]) {
    log('fp_marker', {if (note != null && note.isNotEmpty) 'note': note});
  }

  void logFnMarker([String? note]) {
    log('fn_marker', {if (note != null && note.isNotEmpty) 'note': note});
  }

  void logMidasInference({
    required int ms,
    String? tier,
    int? preprocessMs,
    int? analyzeMs,
    int? roundTripMs,
  }) {
    log('midas_inference', {
      'ms': ms,
      if (tier != null) 'tier': tier,
      if (preprocessMs != null) 'preMs': preprocessMs,
      if (analyzeMs != null) 'totalMs': analyzeMs,
      if (roundTripMs != null) 'providerRoundTripMs': roundTripMs,
      'inferenceScope': 'native_inference',
    });
  }

  void logFallStage(
    String stage, {
    double? accel,
    double? gyro,
    int? stillFrames,
  }) {
    log('fall_stage', {
      'stage': stage,
      if (accel != null) 'accel': (accel * 100).round() / 100,
      if (gyro != null) 'gyro': (gyro * 100).round() / 100,
      if (stillFrames != null) 'stillFrames': stillFrames,
    });
  }

  void logThrottler({
    required int detectMs,
    required int midasMs,
    String? reason,
    double? avgInfMs,
    String? motion,
    String? memory,
  }) {
    log('throttler', {
      'detectMs': detectMs,
      'midasMs': midasMs,
      if (reason != null) 'reason': reason,
      if (avgInfMs != null) 'avgInfMs': avgInfMs.round(),
      if (motion != null) 'motion': motion,
      if (memory != null) 'memory': memory,
    });
  }

  void logResources({
    required int batteryPct,
    int? memAvailMb,
    int? memTotalMb,
    String? memPressure,
    String? batteryThrottle,
  }) {
    log('resources', {
      'batteryPct': batteryPct,
      if (memAvailMb != null) 'memAvailMb': memAvailMb,
      if (memTotalMb != null) 'memTotalMb': memTotalMb,
      if (memPressure != null) 'memPressure': memPressure,
      if (batteryThrottle != null) 'batThrottle': batteryThrottle,
    });
  }

  void logModelLoad({
    required String model,
    required int loadMs,
    required bool success,
    String? tier,
    bool? gpu,
    bool? gpuRequested,
    String? gpuFallbackReason,
    int? threads,
    String? error,
  }) {
    log('model_load', {
      'model': model,
      'loadMs': loadMs,
      'success': success,
      if (tier != null) 'tier': tier,
      if (gpu != null) 'gpu': gpu,
      if (gpuRequested != null) 'gpuRequested': gpuRequested,
      if (gpuFallbackReason != null) 'gpuFallbackReason': gpuFallbackReason,
      if (threads != null) 'threads': threads,
      if (error != null) 'error': error,
    });
  }

  void logCameraInit({
    required int initMs,
    required bool success,
    String? error,
    String? resolution,
  }) {
    log('camera_init', {
      'initMs': initMs,
      'success': success,
      if (resolution != null) 'resolution': resolution,
      if (error != null) 'error': error,
    });
  }

  void logBatteryThrottle(String level, int batteryPct) {
    log('battery_throttle', {'level': level, 'batteryPct': batteryPct});
  }

  void logMemoryPressure(String level, {int? availMb, int? totalMb}) {
    log('memory_pressure', {
      'level': level,
      if (availMb != null) 'availMb': availMb,
      if (totalMb != null) 'totalMb': totalMb,
    });
  }

  void logCameraStall({
    required bool stalled,
    int? durationMs,
    int? thresholdMs,
  }) {
    log('camera_stall', {
      'stalled': stalled,
      if (durationMs != null) 'durationMs': durationMs,
      if (thresholdMs != null) 'thresholdMs': thresholdMs,
    });
  }

  void logModeSwitch(String mode, {String? from}) {
    log('mode_switch', {'mode': mode, if (from != null) 'from': from});
  }

  void logTtsEvent(String event, {String? detail}) {
    log('tts_event', {'event': event, if (detail != null) 'detail': detail});
  }

  void logCameraQuality(String type, {int? streak}) {
    log('camera_quality', {'type': type, if (streak != null) 'streak': streak});
  }

  void logError(String location, String error) {
    log('error', {
      'location': location,
      'error': error.length > 200 ? error.substring(0, 200) : error,
    });
  }

  void logSosTrigger(String source, {String? result}) {
    log('sos_trigger', {
      'source': source,
      if (result != null) 'result': result,
    });
  }

  void logSceneNarration({
    required int objectCount,
    required int hazardCount,
    bool hasOcr = false,
    bool hasTrafficLight = false,
    required int narrateLengthChars,
  }) {
    log('scene_narration', {
      'objectCount': objectCount,
      'hazardCount': hazardCount,
      'hasOcr': hasOcr,
      'hasTrafficLight': hasTrafficLight,
      'lengthChars': narrateLengthChars,
    });
  }

  void logIndoorTrail(String event, {Map<String, dynamic>? data}) {
    log('indoor_trail', {'event': event, if (data != null) ...data});
  }

  void logMeshBuddy(String event, {Map<String, dynamic>? data}) {
    log('mesh_buddy', {'event': event, if (data != null) ...data});
  }

  void logOscpPod(String event, {Map<String, dynamic>? data}) {
    log('oscp_pod', {'event': event, if (data != null) ...data});
  }

  void logSonarChirp(String event, {Map<String, dynamic>? data}) {
    log('sonar_chirp', {'event': event, if (data != null) ...data});
  }

  void logAsrAdaptation(String event, {Map<String, dynamic>? data}) {
    log('asr_adapt', {'event': event, if (data != null) ...data});
  }

  void logVlmCompanion(String event, {Map<String, dynamic>? data}) {
    log('vlm_companion', {'event': event, if (data != null) ...data});
  }

  void logContextMode(String mode, {String? from}) {
    log('context_mode', {'mode': mode, if (from != null) 'from': from});
  }

  Future<void> stopSession() =>
      _sessionOperation = _sessionOperation.then((_) async {
        final sink = _sink;
        if (sink == null) return;
        _sessionSw.stop();
        log('session_end', {
          'totalEvents': _eventCount,
          'durationSec': _sessionSw.elapsedMilliseconds ~/ 1000,
        });
        _sink = null;
        try {
          try {
            await sink.flush();
          } finally {
            await sink.close();
          }
          debugPrint(
            'FieldLogger: session saved to $_sessionPath '
            '($_eventCount events, ${_sessionSw.elapsedMilliseconds ~/ 1000}s)',
          );
        } catch (e) {
          debugPrint('FieldLogger: failed to finish session: $e');
        }
      });
}

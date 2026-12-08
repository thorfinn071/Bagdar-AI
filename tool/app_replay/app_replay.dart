// The replay is a test harness run by `flutter test`, so it may use the
// app's test hooks.
// ignore_for_file: invalid_use_of_visible_for_testing_member

/// Replays recorded walks through the app's own perception and feedback code
/// and records every warning a user would hear or feel.
///
/// The chain is the live app's (`lib/camera_screen.dart`):
/// camera frame -> YOLO decode -> tracker -> [DepthPipelineController] (the
/// real NCNN depth worker, fed recorded MiDaS output) -> depth alerts ->
/// [AlertManager.handleDepthHazard] -> [SafetyFeedbackRuntime] (arbiter and
/// dispatcher) -> a recording output port instead of TTS, earcons and the
/// vibrator. Object warnings from YOLO tracks
/// ([AlertManager.processObjectFrame]) only run in simulation builds, so they
/// go through a second, separate alert manager and are reported apart.
///
/// Inputs come from `tool/app_replay/export_inputs.py`; see the README there.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:sensors_plus/sensors_plus.dart';

import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/camera/depth_pipeline_controller.dart';
import 'package:bagdar/camera/yolo_detection.dart';
import 'package:bagdar/camera/yuv420_frame.dart';
import 'package:bagdar/core/core_health_coordinator.dart';
import 'package:bagdar/models/depth_frame.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/safety/alerts/feedback_command.dart';
import 'package:bagdar/safety/alerts/feedback_dispatcher.dart';
import 'package:bagdar/safety/alerts/haptic_policy.dart';
import 'package:bagdar/safety/runtime/safety_feedback_runtime.dart';
import 'package:bagdar/services/fall_detector.dart';
import 'package:bagdar/services/model_service.dart';
import 'package:bagdar/services/ncnn_depth_provider.dart';
import 'package:bagdar/services/ncnn_depth_worker.dart';
import 'package:bagdar/services/orientation_service.dart';
import 'package:bagdar/tracker/tracker.dart';
import 'package:bagdar/utils/alert_filter.dart';
import 'package:bagdar/utils/depth_hazard.dart';
import 'package:bagdar/viewmodels/camera_view_model.dart';

const String kInputFormat = 'bagdar-app-replay-inputs-v1';

/// How long a spoken warning keeps the speech channel busy. The replay has no
/// TTS engine, so this is an estimate of a short phrase such as "Low
/// obstacle ahead. Stop."
const Duration kSpeechDuration = Duration(milliseconds: 1500);

/// Where replay time starts. Each walk's own clock is added to it.
final DateTime kReplayEpoch = DateTime.utc(2026, 12, 8);

/// One camera frame the app would process: every 6th recording frame.
class ReplayCameraFrame {
  final int frame;
  final int tUs;
  final bool walking;
  final double? targetM;
  final List<List<Object?>> detections;
  final int? depthIndex;
  final double? crop;
  final double? pitch;

  ReplayCameraFrame.fromJson(Map<String, Object?> json)
    : frame = json['frame']! as int,
      tUs = json['t_us']! as int,
      walking = json['walking']! as bool,
      targetM = (json['target_m'] as num?)?.toDouble(),
      detections = [
        for (final row in json['detections']! as List<Object?>)
          (row! as List<Object?>),
      ],
      depthIndex = json['depth'] as int?,
      crop = (json['crop'] as num?)?.toDouble(),
      pitch = (json['pitch'] as num?)?.toDouble();
}

/// The exporter's files for one walk.
class RecordedWalk {
  final String id;
  final String sha256;
  final String kind;
  final Map<String, Object?> models;

  /// SHA-256 of the exported files this replay read, by extension. A
  /// baseline is only comparable with a run on the same inputs.
  final Map<String, String> inputs;
  final int lumaWidth;
  final int lumaHeight;
  final int sensorRotationDeg;
  final int mapSize;
  final List<List<num>> sensor;
  final List<ReplayCameraFrame> frames;
  final Uint8List _luma;
  final String depthPath;

  RecordedWalk._(
    this.id,
    this.sha256,
    this.kind,
    this.models,
    this.inputs,
    this.lumaWidth,
    this.lumaHeight,
    this.sensorRotationDeg,
    this.mapSize,
    this.sensor,
    this.frames,
    this._luma,
    this.depthPath,
  );

  static List<File> list(Directory inputs) {
    final files =
        inputs
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  factory RecordedWalk.load(File metaFile) {
    final metaBytes = metaFile.readAsBytesSync();
    final meta = jsonDecode(utf8.decode(metaBytes)) as Map<String, Object?>;
    if (meta['format'] != kInputFormat) {
      throw FormatException('${metaFile.path}: not $kInputFormat');
    }
    final stem = metaFile.path.substring(0, metaFile.path.length - 5);
    final size = (meta['luma_size']! as List<Object?>).cast<int>();
    final frames = [
      for (final row in meta['frames']! as List<Object?>)
        ReplayCameraFrame.fromJson(row! as Map<String, Object?>),
    ];
    final luma = File('$stem.y8').readAsBytesSync();
    if (luma.length != frames.length * size[0] * size[1]) {
      throw FormatException('$stem.y8: expected ${frames.length} luma planes');
    }
    final mapSize = meta['map_size']! as int;
    final depthFrames = meta['depth_frames']! as int;
    final depthPath = '$stem.f32';
    if (File(depthPath).lengthSync() != depthFrames * mapSize * mapSize * 4) {
      throw FormatException('$depthPath: expected $depthFrames depth maps');
    }
    return RecordedWalk._(
      meta['walk']! as String,
      meta['sha256']! as String,
      meta['kind']! as String,
      meta['models']! as Map<String, Object?>,
      {
        'json': crypto.sha256.convert(metaBytes).toString(),
        'y8': crypto.sha256.convert(luma).toString(),
        'f32': crypto.sha256
            .convert(File(depthPath).readAsBytesSync())
            .toString(),
      },
      size[0],
      size[1],
      meta['sensor_rotation_deg']! as int,
      mapSize,
      [
        for (final row in meta['sensor']! as List<Object?>)
          (row! as List<Object?>).cast<num>(),
      ],
      frames,
      luma,
      depthPath,
    );
  }

  Uint8List luma(int cameraFrameIndex) {
    final area = lumaWidth * lumaHeight;
    return Uint8List.sublistView(
      _luma,
      cameraFrameIndex * area,
      (cameraFrameIndex + 1) * area,
    );
  }
}

/// A recorded YUV420 frame in the camera's native orientation. Chroma is
/// neutral grey: the app's depth and YOLO paths only read luma.
class ReplayCameraImage implements CameraImage {
  @override
  final int width;
  @override
  final int height;
  @override
  final List<Plane> planes;

  ReplayCameraImage(Uint8List luma, this.width, this.height)
    : planes = List.unmodifiable([
        _ReplayPlane(luma, width, 1),
        _ReplayPlane(_neutralChroma(width, height), width ~/ 2, 1),
        _ReplayPlane(_neutralChroma(width, height), width ~/ 2, 1),
      ]);

  static Uint8List _neutralChroma(int width, int height) =>
      Uint8List((width ~/ 2) * (height ~/ 2))
        ..fillRange(0, (width ~/ 2) * (height ~/ 2), 128);

  @override
  ImageFormat get format => const _Yuv420Format();
  @override
  double? get lensAperture => null;
  @override
  int? get sensorExposureTime => null;
  @override
  double? get sensorSensitivity => null;
}

class _Yuv420Format implements ImageFormat {
  const _Yuv420Format();
  @override
  ImageFormatGroup get group => ImageFormatGroup.yuv420;
  @override
  dynamic get raw => 35; // android.graphics.ImageFormat.YUV_420_888
}

class _ReplayPlane implements Plane {
  @override
  final Uint8List bytes;
  @override
  final int bytesPerRow;
  @override
  final int? bytesPerPixel;

  const _ReplayPlane(this.bytes, this.bytesPerRow, this.bytesPerPixel);

  @override
  int? get width => null;
  @override
  int? get height => null;
}

/// The NCNN backend inside the app's depth worker isolate, returning the
/// recorded MiDaS output for the frame's timestamp instead of running MiDaS.
class RecordedDepthBackend implements NcnnDepthBackend {
  final String path;
  final Map<int, int> indexByTimestampUs;
  final int mapSize;
  RandomAccessFile? _file;

  RecordedDepthBackend(this.path, this.indexByTimestampUs, this.mapSize);

  @override
  bool init(NcnnDepthWorkerConfig config) {
    _file = File(path).openSync();
    return true;
  }

  @override
  bool get isVulkan => false;
  @override
  int get outputWidth => mapSize;
  @override
  int get outputHeight => mapSize;

  @override
  Float32List? infer(NcnnDepthInput input) {
    final index = indexByTimestampUs[input.sourceTimestampUs];
    final file = _file;
    if (index == null || file == null) return null;
    final bytes = mapSize * mapSize * 4;
    file.setPositionSync(index * bytes);
    final data = file.readSync(bytes);
    if (data.length != bytes) return null;
    return Float32List.fromList(
      ByteData.sublistView(data).buffer.asFloat32List(0, mapSize * mapSize),
    );
  }

  @override
  void dispose() {
    _file?.closeSync();
    _file = null;
  }
}

/// A factory the worker isolate can receive: it captures only its arguments.
NcnnDepthBackend Function() recordedBackendFactory(
  String path,
  Map<int, int> indexByTimestampUs,
  int mapSize,
) =>
    () => RecordedDepthBackend(path, indexByTimestampUs, mapSize);

/// The app's NCNN provider, remembering its last result for the replay log.
class RecordingNcnnDepthProvider extends NcnnDepthProvider {
  DepthAnalysisResult? last;

  RecordingNcnnDepthProvider(super.worker) : super.withWorker();

  @override
  Future<DepthAnalysisResult> analyzeDetailed(
    CameraImage image, {
    double cropTopFrac = 0.40,
    bool userStationary = false,
    bool weatherDegraded = false,
    bool winterMode = false,
    int sourceTimestampUs = 0,
    int rotationDegrees = 0,
    bool mirrored = false,
  }) async {
    final result = await super.analyzeDetailed(
      image,
      cropTopFrac: cropTopFrac,
      userStationary: userStationary,
      weatherDegraded: weatherDegraded,
      winterMode: winterMode,
      sourceTimestampUs: sourceTimestampUs,
      rotationDegrees: rotationDegrees,
      mirrored: mirrored,
    );
    last = result;
    return result;
  }
}

/// Motion comes from the recorded walking speed: the recordings have no raw
/// IMU stream for the app's own classifier.
class ReplayFallDetector extends FallDetector {
  MotionState state = MotionState.stationary;

  @override
  MotionState get motionState => state;
}

class ReplayViewModel extends CameraViewModel {
  // The base detector is never started; every read goes through this one.
  @override
  // ignore: overridden_fields
  final ReplayFallDetector fallDetector = ReplayFallDetector();
}

/// Simulated time shared by everything in one walk.
class ReplayClock {
  DateTime now = kReplayEpoch;
}

/// Stands in for TTS, earcons and the vibrator. Every request succeeds and is
/// logged; speech keeps the channel busy for [kSpeechDuration] of replay time.
class RecordingFeedbackOutput implements FeedbackOutputPort {
  final String stream;
  final ReplayClock clock;
  final void Function(Map<String, Object?> event) log;
  final List<(DateTime, SpeechPlayback)> _speaking = [];
  String? Function() currentActionId = () => null;

  RecordingFeedbackOutput(this.stream, this.clock, this.log);

  @override
  bool get ttsAvailable => true;
  @override
  bool get hapticAvailable => true;
  @override
  bool get earconAvailable => true;
  @override
  HapticDeviceCapabilities get hapticCapabilities =>
      const HapticDeviceCapabilities(
        hasVibrator: true,
        hasAmplitudeControl: true,
      );

  @override
  SpeechPlayback speak(FeedbackCommand command) {
    final playback = SpeechPlayback()..markStarted();
    _speaking.add((clock.now.add(kSpeechDuration), playback));
    _record('speech', command.actionId, speechKey: command.speechKey);
    return playback;
  }

  @override
  Future<bool> playEarcon(
    FeedbackEarcon earcon, {
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return false;
    _record('earcon', currentActionId(), detail: earcon.name);
    return true;
  }

  @override
  Future<bool> vibrate(
    HapticCue cue, {
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return false;
    _record('haptic', currentActionId(), detail: cue.semantic.name);
    return true;
  }

  @override
  Future<void> interruptCurrent() async {
    for (final (_, playback) in _speaking) {
      playback.finish();
    }
    _speaking.clear();
  }

  /// Ends speech whose estimated duration has passed.
  void advance() {
    _speaking.removeWhere((entry) {
      if (entry.$1.isAfter(clock.now)) return false;
      entry.$2.finish(playedToEnd: true);
      return true;
    });
  }

  void _record(
    String channel,
    String? actionId, {
    String? speechKey,
    String? detail,
  }) => log({
    'type': 'output',
    'stream': stream,
    't_us': clock.now.difference(kReplayEpoch).inMicroseconds,
    'channel': channel,
    'action_id': ?actionId,
    'speech_key': ?speechKey,
    'detail': ?detail,
  });
}

/// One alert manager with its own arbiter, dispatcher and recording output.
class ReplayFeedbackStack {
  final String stream;
  final AlertManager alerts;
  final SafetyFeedbackRuntime runtime;
  final RecordingFeedbackOutput output;

  ReplayFeedbackStack._(this.stream, this.alerts, this.runtime, this.output);

  factory ReplayFeedbackStack(
    String stream,
    CameraViewModel vm,
    ReplayClock clock,
    void Function(Map<String, Object?>) log,
  ) {
    final alerts = AlertManager(tts: vm.tts, earcon: vm.earcon);
    final output = RecordingFeedbackOutput(stream, clock, log);
    final runtime = SafetyFeedbackRuntime(
      arbiter: alerts.spatialArbiter,
      dispatcher: FeedbackDispatcher(
        healthCoordinator: CoreHealthCoordinator(),
      ),
      output: output,
      clock: () => clock.now,
    );
    output.currentActionId = () => runtime.dispatchingActionId;
    runtime.onDispatch = (command) => log({
      'type': 'dispatch',
      'stream': stream,
      't_us': clock.now.difference(kReplayEpoch).inMicroseconds,
      'action_id': command.actionId,
      'speech_key': command.speechKey,
      'source': command.source.name,
      'priority': command.priority.name,
      'rule': command.ruleId,
    });
    alerts.attachSafetyFeedback(runtime);
    return ReplayFeedbackStack._(stream, alerts, runtime, output);
  }

  /// Admission decisions, including suppressed repeats, for the log.
  List<Map<String, Object?>> traces() => [
    for (final trace in runtime.traces)
      {
        'type': 'trace',
        'stream': stream,
        't_us': trace.at.difference(kReplayEpoch).inMicroseconds,
        'event': trace.type.name,
        'action_id': trace.actionId,
        'source': trace.source.name,
        'reason': trace.reason,
      },
  ];
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Map<String, Object?> _hazardJson(DepthHazard h) => {
  'type': h.type.name,
  'zone': h.zone.name,
  'score': double.parse(h.midasScore.toStringAsFixed(3)),
};

/// Replays one walk and writes its events through [log].
Future<void> replayWalk(
  RecordedWalk walk,
  void Function(Map<String, Object?> event) log, {
  List<String>? labels,
}) async {
  final clock = ReplayClock();
  final vm = ReplayViewModel()
    ..cameraSensorRotationDeg = walk.sensorRotationDeg
    ..cameraMirrored = false;
  final accelerometer = StreamController<AccelerometerEvent>();
  await vm.orientation.init(accelerometer: accelerometer.stream);

  final indexByTimestamp = <int, int>{
    for (final frame in walk.frames)
      if (frame.depthIndex != null)
        kReplayEpoch
                .add(Duration(microseconds: frame.tUs))
                .microsecondsSinceEpoch:
            frame.depthIndex!,
  };
  final worker = await NcnnDepthWorker.start(
    const NcnnDepthWorkerConfig(
      paramPath: 'recorded',
      binPath: 'recorded',
      threads: 1,
      useVulkan: false,
    ),
    backendFactory: recordedBackendFactory(
      walk.depthPath,
      indexByTimestamp,
      walk.mapSize,
    ),
  );
  final provider = RecordingNcnnDepthProvider(worker);
  ModelService.instance.debugInjectDepthProvider(provider);

  final live = ReplayFeedbackStack('live', vm, clock, log);
  final objects = ReplayFeedbackStack('object_sim', vm, clock, log);
  final tracker = Tracker();
  final decoder = YoloDetectionDecoder(
    labels ?? File('assets/labels.txt').readAsLinesSync(),
  );
  final controller = DepthPipelineController(
    vm: vm,
    models: ModelService.instance,
  )..setProviderReady(true);
  controller.beginSession(vm.cameraSession.beginNewSession());
  controller.onStatusChanged = (from, to) => log({
    'type': 'depth_status',
    'walk': walk.id,
    't_us': clock.now.difference(kReplayEpoch).inMicroseconds,
    'from': from.name,
    'to': to.name,
  });

  log({
    'type': 'walk',
    'walk': walk.id,
    'kind': walk.kind,
    'sha256': walk.sha256,
    'models': walk.models,
    'inputs': walk.inputs,
    'camera_frames': walk.frames.length,
    'first_t_us': walk.frames.first.tUs,
    'last_t_us': walk.frames.last.tUs,
  });

  var nextSensor = 0;
  try {
    for (var i = 0; i < walk.frames.length; i++) {
      final f = walk.frames[i];
      clock.now = kReplayEpoch.add(Duration(microseconds: f.tUs));
      while (nextSensor < walk.sensor.length &&
          walk.sensor[nextSensor][0] <= f.tUs) {
        final s = walk.sensor[nextSensor++];
        accelerometer.add(
          AccelerometerEvent(
            s[1].toDouble(),
            s[2].toDouble(),
            s[3].toDouble(),
            clock.now,
          ),
        );
      }
      await _settle();
      live.output.advance();
      objects.output.advance();
      vm.fallDetector.state = f.walking
          ? MotionState.walking
          : MotionState.stationary;

      final image = ReplayCameraImage(
        walk.luma(i),
        walk.lumaWidth,
        walk.lumaHeight,
      );
      final transform = FrameTransform.forSensor(
        sensorRotationDeg: walk.sensorRotationDeg,
        mirrored: false,
        sourceSize: FrameSize(image.width, image.height),
      );
      final upright = Yuv420Frame(image).toUpright(transform);

      // YOLO lane: decode the recorded detections exactly as the plugin's
      // reply, then raw detections, tracker and the depth controller.
      final w = upright.width.toDouble(), h = upright.height.toDouble();
      final decoded = decoder.decode([
        for (final d in f.detections)
          {
            'tag': d[0],
            'box': [
              (d[2]! as num) * w,
              (d[3]! as num) * h,
              (d[4]! as num) * w,
              (d[5]! as num) * h,
              d[1],
            ],
          },
      ], upright.size);
      final dets = buildYoloRawDetections(
        decoded.detections,
        upright,
        lowLight: vm.weatherGate.degraded,
      );
      tracker.userWalking = f.walking;
      tracker.isCalibrated = false;
      tracker.depthProviderAvailable = provider.isReady;
      final tracks = tracker.update(
        dets,
        upright.width,
        upright.height,
        clock.now,
      );
      objects.alerts.processObjectFrame(
        tracks: tracks,
        imgW: upright.width,
        imgH: upright.height,
        now: clock.now,
        isCalibrated: false,
        frameCount: i,
        completeObservation: decoded.complete,
      );
      controller.updateUprightYoloTracks(
        tracks,
        transform: transform,
        now: clock.now,
      );
      log({
        'type': 'camera_frame',
        'walk': walk.id,
        'frame': f.frame,
        't_us': f.tUs,
        'walking': f.walking,
        'target_m': f.targetM,
        'tracks': [
          for (final t in tracks)
            {'label': t.label, 'dist': t.dist, 'conf': t.avgConf},
        ],
      });

      // Depth lane on every other camera frame, as camera_screen does it.
      if (f.depthIndex != null) {
        final crop = OrientationService.cropTopFracForPitch(
          vm.orientation.pitch,
        );
        if ((crop - f.crop!).abs() > 1e-4) {
          throw StateError(
            '${walk.id} frame ${f.frame}: the app asks for crop $crop but '
            'MiDaS was exported with ${f.crop} (pitch '
            '${vm.orientation.pitch} vs ${f.pitch})',
          );
        }
        provider.last = null;
        final alerts = await controller.analyze(image, clock.now);
        final result = provider.last;
        for (final alert in alerts) {
          final hazard = alert.hazard;
          if (hazard.type == DepthHazardType.escalatorRiding) continue;
          final key = DepthPipelineController.hazardKeyFor(hazard.type);
          live.alerts.handleDepthHazard(
            text: S.alert(key),
            speechKey: key,
            priority: alert.isCritical
                ? SpeechPriority.critical
                : SpeechPriority.warning,
            pan: hazard.pan,
            category: AlertCategory.obstacleClose,
            now: clock.now,
          );
        }
        final low = controller.lastLowObstacle;
        log({
          'type': 'depth_frame',
          'walk': walk.id,
          'frame': f.frame,
          't_us': f.tUs,
          'walking': f.walking,
          'target_m': f.targetM,
          'pitch': double.parse(vm.orientation.pitch.toStringAsFixed(2)),
          'crop': crop,
          'rejection': controller.lastFrameRejectionReason,
          'health': result?.health.rejectionReason,
          'plane': switch (result?.planeFitQuality) {
            null => null,
            final q => {
              'accepted': q.accepted,
              'reason': q.rejectionReason.name,
            },
          },
          'analyser': [
            for (final h in result?.legacyHazards ?? const <DepthHazard>[])
              _hazardJson(h),
          ],
          'alerts': [
            for (final a in alerts)
              {..._hazardJson(a.hazard), 'critical': a.isCritical},
          ],
          'low': low == null
              ? null
              : {
                  'lane_fraction': low.laneHitFraction,
                  'hit': low.frameHit,
                  'confirmed': low.confirmed,
                  'nearest_m': low.nearestM,
                },
        });
      }
      await _settle();
    }
    // Let the last speech finish so its outcome is traced.
    clock.now = clock.now.add(kSpeechDuration);
    live.output.advance();
    objects.output.advance();
    await _settle();
    live.traces().forEach(log);
    objects.traces().forEach(log);
  } finally {
    ModelService.instance.debugInjectDepthProvider(null);
    await provider.shutdown();
    await accelerometer.close();
    vm.orientation.dispose();
  }
}

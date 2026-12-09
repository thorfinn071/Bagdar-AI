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
import 'package:bagdar/services/ego_motion_estimator.dart';
import 'package:bagdar/services/fall_detector.dart';
import 'package:bagdar/services/model_service.dart';
import 'package:bagdar/services/ncnn_depth_provider.dart';
import 'package:bagdar/services/ncnn_depth_worker.dart';
import 'package:bagdar/services/orientation_service.dart';
import 'package:bagdar/tracker/ego_motion.dart';
import 'package:bagdar/tracker/raw_det.dart';
import 'package:bagdar/tracker/track.dart';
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

const String kImuFormat = 'bagdar-app-replay-imu-v1';

/// The recorded IMU of one walk (`tool/app_replay/export_imu.py`), for the
/// H-07 shadow trackers only. Nothing from it reaches the app's own chain.
class ReplayImu {
  final String sha256;
  final int droppedDuplicateRows;

  /// [t_us, ax, ay, az (m/s^2, Android sign), gx, gy, gz (rad/s)].
  final List<List<num>> rows;

  /// Odometry speed per camera frame. Scoring only: the app cannot know it;
  /// it drives the labelled true-speed oracle.
  final Map<int, double> trueSpeedByTimeUs;

  /// SHA-256 of the sidecar file.
  final String fileSha256;

  ReplayImu._(
    this.sha256,
    this.droppedDuplicateRows,
    this.rows,
    this.trueSpeedByTimeUs,
    this.fileSha256,
  );

  factory ReplayImu.load(File file) {
    final bytes = file.readAsBytesSync();
    final meta = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    if (meta['format'] != kImuFormat) {
      throw FormatException('${file.path}: not $kImuFormat');
    }
    final scoring = meta['scoring_only']! as Map<String, Object?>;
    return ReplayImu._(
      meta['sha256']! as String,
      meta['dropped_duplicate_rows']! as int,
      [
        for (final row in meta['imu']! as List<Object?>)
          (row! as List<Object?>).cast<num>(),
      ],
      {
        for (final row in scoring['speed_mps']! as List<Object?>)
          ((row! as List<Object?>)[0]! as int):
              ((row as List<Object?>)[1]! as num).toDouble(),
      },
      crypto.sha256.convert(bytes).toString(),
    );
  }
}

/// Feeds a [ReplayImu] the way the app's sensor listeners would read it: the
/// newest row at or before each tick of a fixed period.
class ImuTicker {
  final List<List<num>> rows;
  final int periodUs;
  int _next = 0;
  int _tick = 0;

  ImuTicker(this.rows, Duration period) : periodUs = period.inMicroseconds;

  /// Every reading due up to [tUs], oldest first, as (tick time, row).
  Iterable<(int, List<num>)> until(int tUs) sync* {
    while (_tick <= tUs) {
      while (_next + 1 < rows.length && rows[_next + 1][0] <= _tick) {
        _next++;
      }
      if (rows.isNotEmpty && rows[_next][0] <= _tick) {
        yield (_tick, rows[_next]);
      }
      _tick += periodUs;
    }
  }
}

/// The H-07 shadow: two extra trackers on the same detections, with
/// [Tracker.egoMotion] set. `imu` gets only what a phone knows (the
/// recorded accelerometer and gyroscope through [EgoMotionEstimator], and the
/// pitch of a second [OrientationService] fed the recorded accelerometer).
/// `true` swaps in the odometry speed: an oracle for scoring, not a design.
class EgoShadow {
  final ReplayImu imu;
  final EgoMotionEstimator estimator = EgoMotionEstimator();
  final OrientationService orientation = OrientationService();
  final StreamController<AccelerometerEvent> _accel = StreamController();
  final Tracker imuTracker = Tracker();
  final Tracker trueTracker = Tracker();

  /// The same three rules with [Tracker.ignoreSideCutGrowth]: today's rule,
  /// the IMU prototype, the odometry oracle.
  final Tracker edgeTracker = Tracker()..ignoreSideCutGrowth = true;
  final Tracker imuEdgeTracker = Tracker()..ignoreSideCutGrowth = true;
  final Tracker trueEdgeTracker = Tracker()..ignoreSideCutGrowth = true;
  final ImuTicker _motionTicks;
  final ImuTicker _pitchTicks;
  EgoMotion? lastImu;
  double? lastTrueSpeed;
  double? lastTurnDeg;
  Map<String, Map<int, Track>> _tracks = const {};

  /// Shadow tracker names, as logged per track.
  static const List<String> kShadowTrackers = [
    'imu',
    'true',
    'edge',
    'imu_edge',
    'true_edge',
  ];

  EgoShadow(this.imu)
    // FallDetector reads both sensors every 50 ms, OrientationService the
    // accelerometer every 60 ms.
    : _motionTicks = ImuTicker(imu.rows, const Duration(milliseconds: 50)),
      _pitchTicks = ImuTicker(imu.rows, const Duration(milliseconds: 60));

  Future<void> init() => orientation.init(accelerometer: _accel.stream);

  /// Queues the sensor readings due by [tUs]; settle before [update].
  void feed(int tUs) {
    for (final (tick, r) in _motionTicks.until(tUs)) {
      final at = kReplayEpoch.add(Duration(microseconds: tick));
      estimator
        ..addAccelerometer(
          at,
          r[1].toDouble(),
          r[2].toDouble(),
          r[3].toDouble(),
        )
        ..addGyroscope(at, r[4].toDouble(), r[5].toDouble(), r[6].toDouble());
    }
    for (final (tick, r) in _pitchTicks.until(tUs)) {
      _accel.add(
        AccelerometerEvent(
          r[1].toDouble(),
          r[2].toDouble(),
          r[3].toDouble(),
          kReplayEpoch.add(Duration(microseconds: tick)),
        ),
      );
    }
  }

  void update(
    List<RawDet> dets,
    int imgW,
    int imgH,
    DateTime now,
    int tUs, {
    required bool walking,
    required bool depthReady,
  }) {
    final ego = estimator.estimate(now, orientation.pitch);
    final trueSpeed = imu.trueSpeedByTimeUs[tUs];
    if (trueSpeed == null) {
      throw StateError('IMU sidecar has no odometry speed at $tUs us');
    }
    lastImu = ego;
    lastTrueSpeed = trueSpeed;
    lastTurnDeg = estimator.headingChangeDeg(now);
    final oracle = ego == null
        ? null
        : EgoMotion(
            speedHighMps: trueSpeed,
            pitchDeg: ego.pitchDeg,
            pitchUncertaintyDeg: ego.pitchUncertaintyDeg,
          );
    final next = <String, Map<int, Track>>{};
    for (final (name, tracker, motion) in [
      ('imu', imuTracker, ego),
      ('true', trueTracker, oracle),
      ('edge', edgeTracker, null),
      ('imu_edge', imuEdgeTracker, ego),
      ('true_edge', trueEdgeTracker, oracle),
    ]) {
      tracker
        ..userWalking = walking
        ..isCalibrated = false
        ..depthProviderAvailable = depthReady
        ..egoMotion = motion;
      next[name] = {
        for (final t in tracker.update(dets, imgW, imgH, now)) t.id: t,
      };
    }
    _tracks = next;
  }

  Map<String, Object?> frameJson() => {
    'speed_high': switch (lastImu) {
      null => null,
      final e => _round(e.speedHighMps, 3),
    },
    'pitch': _round(orientation.pitch, 2),
    'pitch_unc': switch (lastImu) {
      null => null,
      final e => _round(e.pitchUncertaintyDeg, 2),
    },
    'true_speed': lastTrueSpeed,
    'turn_1s': switch (lastTurnDeg) {
      null => null,
      final d => _round(d, 2),
    },
  };

  /// The shadow trackers' flags for the app tracker's [t] (same detections,
  /// so the same track ids), the static growth bound used, and whether the
  /// box touched a side edge within its size window.
  Map<String, Object?> trackJson(Track t, double uprightH) {
    List<bool>? flags(Track? s) =>
        s == null ? null : [s.approaching, s.dynamicThreat];
    final ego = lastImu;
    final rate = ego == null
        ? null
        : StaticGrowth.relativeRateHigh(bottomV: t.y2 / uprightH, ego: ego);
    return {
      for (final name in kShadowTrackers) name: flags(_tracks[name]?[t.id]),
      'static_rate': rate == null ? null : _round(rate, 4),
      'side_cut': Tracker.sideCutInWindow(t),
    };
  }

  Future<void> dispose() async {
    await _accel.close();
    orientation.dispose();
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

double _round(double v, int digits) => double.parse(v.toStringAsFixed(digits));

/// One tracker output for the `camera_frame` event. `approaching` and
/// `dynamic` are the two flags `AlertManager._handleApproaching` reads; `box`
/// is the matched detection in the upright frame, normalised to 0..1
/// (x1, y1, x2, y2). Logging only: nothing here feeds back into the app.
Map<String, Object?> trackJson(Track t, double uprightW, double uprightH) => {
  'label': t.label,
  'dist': t.dist,
  'conf': t.avgConf,
  'id': t.id,
  'approaching': t.approaching,
  'dynamic': t.dynamicThreat,
  'dist_m': _round(t.distM, 3),
  'box': [
    _round(t.x1 / uprightW, 4),
    _round(t.y1 / uprightH, 4),
    _round(t.x2 / uprightW, 4),
    _round(t.y2 / uprightH, 4),
  ],
};

Map<String, Object?> _hazardJson(DepthHazard h) => {
  'type': h.type.name,
  'zone': h.zone.name,
  'score': double.parse(h.midasScore.toStringAsFixed(3)),
};

/// Replays one walk and writes its events through [log].
///
/// With [imu], the H-07 shadow ([EgoShadow]) also runs and its flags are
/// logged beside the app tracker's; it never feeds the alerts.
Future<void> replayWalk(
  RecordedWalk walk,
  void Function(Map<String, Object?> event) log, {
  List<String>? labels,
  ReplayImu? imu,
}) async {
  if (imu != null && imu.sha256 != walk.sha256) {
    throw StateError('${walk.id}: the IMU sidecar is for another archive');
  }
  final clock = ReplayClock();
  final vm = ReplayViewModel()
    ..cameraSensorRotationDeg = walk.sensorRotationDeg
    ..cameraMirrored = false;
  final accelerometer = StreamController<AccelerometerEvent>();
  await vm.orientation.init(accelerometer: accelerometer.stream);
  final shadow = imu == null ? null : EgoShadow(imu);
  await shadow?.init();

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
    'imu': imu == null
        ? null
        : {
            'sha256': imu.fileSha256,
            'dropped_duplicate_rows': imu.droppedDuplicateRows,
          },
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
      shadow?.feed(f.tUs);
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
      shadow?.update(
        dets,
        upright.width,
        upright.height,
        clock.now,
        f.tUs,
        walking: f.walking,
        depthReady: provider.isReady,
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
            {
              ...trackJson(t, w, h),
              if (shadow != null) 'shadow': shadow.trackJson(t, h),
            },
        ],
        if (shadow != null) 'ego': shadow.frameJson(),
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
    await shadow?.dispose();
  }
}

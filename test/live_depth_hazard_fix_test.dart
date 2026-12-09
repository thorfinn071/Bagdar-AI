// Live camera depth hazards, 2026-12-08 fix:
//  * NcnnDepthProcessor feeds GroundPlaneAnalyzer 0-1 scaled MiDaS values
//    (raw / frame 95th percentile) instead of raw values around 40-1000;
//  * DepthPipelineController does not speak nearFieldIntrusion, pothole or
//    stepUp until a LiDAR-tuned detector replaces them.
// 2026-12-09: overhead is passed on only when the rows it reads can see the
// horizon, which at the app's crop needs a pitch above about 101 degrees.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sensors_plus/sensors_plus.dart';

import 'package:bagdar/camera/depth_pipeline_controller.dart';
import 'package:bagdar/services/depth_provider.dart';
import 'package:bagdar/services/device_capability.dart';
import 'package:bagdar/services/model_service.dart';
import 'package:bagdar/services/ncnn_depth_processor.dart';
import 'package:bagdar/services/ncnn_depth_worker_types.dart';
import 'package:bagdar/services/orientation_service.dart';
import 'package:bagdar/utils/depth_hazard.dart';
import 'package:bagdar/utils/depth_map_ops.dart';
import 'package:bagdar/utils/ground_plane_analyzer.dart';
import 'package:bagdar/viewmodels/camera_view_model.dart';

const _size = GroundPlaneAnalyzer.kMapSize;

/// Replays a fixed sequence of raw MiDaS-like maps.
class _QueueBackend implements NcnnDepthBackend {
  final List<Float32List> maps;
  int _next = 0;
  _QueueBackend(this.maps);

  @override
  bool init(NcnnDepthWorkerConfig config) => true;
  @override
  bool get isVulkan => false;
  @override
  int get outputWidth => _size;
  @override
  int get outputHeight => _size;
  @override
  Float32List? infer(NcnnDepthInput input) =>
      Float32List.fromList(maps[_next++ % maps.length]);
  @override
  void dispose() {}
}

NcnnDepthInput _input(int id) => NcnnDepthInput(
  planes: [
    Uint8List(64)..fillRange(0, 64, 64),
    Uint8List(16)..fillRange(0, 16, 128),
    Uint8List(16)..fillRange(0, 16, 128),
  ],
  rowStrides: [8, 4, 4],
  pixelStrides: [1, 1, 1],
  width: 8,
  height: 8,
  sourceTimestampUs: id,
  rotationDegrees: 0,
  mirrored: false,
);

/// A tilted-down floor in raw MiDaS units: inverse depth grows towards the
/// bottom rows (nearer floor), about 60 at the top and 900 at the bottom.
Float32List _floor(double gain) => Float32List.fromList([
  for (var y = 0; y < _size; y++)
    for (var x = 0; x < _size; x++)
      gain * (60 + 840 * (y / (_size - 1)) * (y / (_size - 1)) + x * 0.05),
]);

class _FakeCameraImage implements CameraImage {
  @override
  int get width => 320;
  @override
  int get height => 240;
  @override
  List<Plane> get planes => <Plane>[_FakePlane()];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePlane implements Plane {
  @override
  Uint8List get bytes => Uint8List(320 * 240);
  @override
  int get bytesPerRow => 320;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Returns the given legacy hazards once the controller asks.
class _HazardProvider implements DepthProvider {
  final Completer<void> called = Completer<void>();
  final Completer<DepthAnalysisResult> pending = Completer();

  @override
  DepthTier get tier => DepthTier.ncnnCpu;
  @override
  bool get isReady => true;
  @override
  Future<bool> init({int threads = 2}) async => true;
  @override
  Future<List<DepthHazard>> analyze(
    CameraImage image, {
    double cropTopFrac = 0.40,
    bool userStationary = false,
    bool weatherDegraded = false,
    bool winterMode = false,
  }) async => const <DepthHazard>[];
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
  }) {
    if (!called.isCompleted) called.complete();
    return pending.future;
  }

  @override
  bool get nativeBridgeEnabled => false;
  @override
  bool get nativeBridgeAvailable => false;
  @override
  bool get lowConfidenceFallbackActive => false;
  @override
  double get lastConfidenceScore => 1;
  @override
  double get lastPreprocessMs => 0;
  @override
  double get lastInferenceMs => 0;
  @override
  double get lastAnalyzeMs => 0;
  @override
  bool get lastUsedNativeBridge => false;
  @override
  bool get lastPlaneFitOk => true;
  @override
  void setNativeBridgeEnabled(bool enabled) {}
  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DepthMapOps.scaleToPercentile', () {
    test('divides by the 95th percentile and keeps ratios', () {
      final raw = Float32List.fromList([
        for (var i = 1; i <= 101; i++) i * 10.0,
      ]);
      final out = DepthMapOps.scaleToPercentile(raw);
      // 95th percentile of 10..1010 (101 samples) is the 96th value: 960.
      expect(out[95], closeTo(1.0, 1e-6));
      expect(out[0], closeTo(10 / 960, 1e-6));
      expect(out[100], closeTo(1010 / 960, 1e-6));
      expect(out[49] / out[9], closeTo(5.0, 1e-5));
    });

    test('is independent of the overall MiDaS scale', () {
      final small = DepthMapOps.scaleToPercentile(_floor(1));
      final large = DepthMapOps.scaleToPercentile(_floor(37.5));
      for (var i = 0; i < small.length; i += 97) {
        expect(large[i], closeTo(small[i], 1e-5));
      }
    });

    test('keeps invalid samples NaN', () {
      final raw = Float32List.fromList([for (var i = 0; i < 40; i++) 100.0 + i])
        ..[3] = double.nan;
      final out = DepthMapOps.scaleToPercentile(raw);
      expect(out[3].isNaN, isTrue);
      expect(out[4].isFinite, isTrue);
    });

    test('too few valid samples or a non-positive scale give all NaN', () {
      final sparse = Float32List(64)..fillRange(0, 64, double.nan);
      for (var i = 0; i < 10; i++) {
        sparse[i] = 100;
      }
      expect(DepthMapOps.scaleToPercentile(sparse).every((v) => v.isNaN), true);
      final zeros = Float32List(64);
      expect(DepthMapOps.scaleToPercentile(zeros).every((v) => v.isNaN), true);
    });
  });

  test(
    'processor gives the floor analyser 0-1 scaled depth, not raw MiDaS',
    () {
      // The phone's MiDaS scale drifts a few percent between frames. In raw
      // units that drift is tens of units, far above the analyser's 0.08
      // near-field jump; after scaling it disappears.
      final maps = [for (var i = 0; i < 12; i++) _floor(i.isEven ? 1.0 : 1.06)];
      final processor = NcnnDepthProcessor(_QueueBackend(maps));
      final scaledReference = GroundPlaneAnalyzer();
      final rawReference = GroundPlaneAnalyzer();
      var rawDiffers = false;
      for (var i = 0; i < maps.length; i++) {
        final result = processor.process(_input(i + 1)).result;
        final luma = result.alignedLuma!;
        final raw = Float32List.fromList(maps[i]);
        final expected = scaledReference.analyze(
          DepthMapOps.scaleToPercentile(raw),
          lumaMap: luma,
        );
        final rawHazards = rawReference.analyze(raw, lumaMap: luma);
        expect(
          result.scaledProximity,
          DepthMapOps.scaleToPercentile(raw),
          reason: 'the result carries the same scaled map',
        );
        expect(
          result.legacyHazards.map((h) => h.toString()),
          expected.map((h) => h.toString()),
          reason: 'frame $i',
        );
        if (rawHazards.map((h) => h.toString()).join() !=
            expected.map((h) => h.toString()).join()) {
          rawDiffers = true;
        }
      }
      expect(
        rawDiffers,
        isTrue,
        reason: 'the scene must tell raw and scaled input apart',
      );
    },
  );

  group('live depth alerts', () {
    tearDown(() => ModelService.instance.debugInjectDepthProvider(null));

    test('the muted set is exactly near-field, pothole and step up', () {
      expect(DepthPipelineController.mutedLiveHazardTypes, {
        DepthHazardType.nearFieldIntrusion,
        DepthHazardType.pothole,
        DepthHazardType.stepUp,
      });
    });

    /// Feeds six hazards through the controller with the phone held at
    /// [pitchDeg] and returns the types it passes on.
    Future<Set<DepthHazardType>> passedOn(double pitchDeg) async {
      final vm = CameraViewModel();
      final sensor = StreamController<AccelerometerEvent>();
      await vm.orientation.init(accelerometer: sensor.stream);
      final radians = pitchDeg * math.pi / 180;
      sensor.add(
        AccelerometerEvent(
          0,
          9.81 * math.sin(radians),
          9.81 * math.cos(radians),
          DateTime.utc(2026, 12, 9),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(vm.orientation.pitch, closeTo(pitchDeg, 1e-6));
      final controller = DepthPipelineController(
        vm: vm,
        models: ModelService.instance,
      )..setProviderReady(true);
      controller.beginSession(vm.cameraSession.beginNewSession());
      final provider = _HazardProvider();
      ModelService.instance.debugInjectDepthProvider(provider);
      final pending = controller.analyze(
        _FakeCameraImage(),
        DateTime.utc(2026, 12, 8),
      );
      await provider.called.future;
      DepthHazard hazard(DepthHazardType type) => DepthHazard(
        midasScore: 0.9,
        type: type,
        zone: HazardZone.center,
        coverage: 1,
      );
      provider.pending.complete(
        DepthAnalysisResult(
          legacyHazards: [
            hazard(DepthHazardType.nearFieldIntrusion),
            hazard(DepthHazardType.pothole),
            hazard(DepthHazardType.stepUp),
            hazard(DepthHazardType.stairsDown),
            hazard(DepthHazardType.overhead),
            hazard(DepthHazardType.curb),
          ],
          health: DepthHealth.legacyOnly(
            provider: DepthProviderKind.ncnnRelative,
            reason: 'genericObstacleUnavailable',
          ),
        ),
      );
      final alerts = await pending;
      vm.orientation.dispose();
      await sensor.close();
      return alerts.map((a) => a.hazard.type).toSet();
    }

    test('at the advised pitch muted types and overhead are not spoken; '
        'stairs and curb are', () async {
      expect(await passedOn(70), {
        DepthHazardType.stairsDown,
        DepthHazardType.curb,
      });
    });

    test('overhead is spoken once its rows can see the horizon', () async {
      expect(await passedOn(105), {
        DepthHazardType.stairsDown,
        DepthHazardType.overhead,
        DepthHazardType.curb,
      });
    });
  });

  group('overhead rows and the horizon', () {
    bool reach(double pitch, double crop) =>
        GroundPlaneAnalyzer.overheadRowsReachHorizon(
          pitchDeg: pitch,
          cropTopFraction: crop,
        );

    test(
      'at the app crop the rows look at the floor up to about 101 degrees',
      () {
        for (final pitch in [0.0, 30.0, 60.0, 68.0, 75.0, 89.0, 100.0]) {
          final crop = OrientationService.cropTopFracForPitch(pitch);
          expect(reach(pitch, crop), isFalse, reason: 'pitch $pitch');
        }
        expect(reach(102, 0.55), isTrue);
      },
    );

    test('an uncropped map held upright reaches the horizon', () {
      // Without the crop, row 50 of 256 is above the image centre, which is
      // what the check was written for.
      expect(reach(90, 0), isTrue);
      expect(reach(80, 0), isTrue);
    });

    test('an unknown pitch or crop keeps the check', () {
      expect(reach(double.nan, 0.55), isTrue);
      expect(reach(70, double.nan), isTrue);
    });
  });
}

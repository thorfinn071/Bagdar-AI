// LowObstacleDetector: floor-relative check for objects standing in the
// walking lane, and its wiring into DepthPipelineController.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sensors_plus/sensors_plus.dart';

import 'package:bagdar/camera/depth_pipeline_controller.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/services/depth_provider.dart';
import 'package:bagdar/services/device_capability.dart';
import 'package:bagdar/services/model_service.dart';
import 'package:bagdar/services/orientation_service.dart';
import 'package:bagdar/utils/depth_hazard.dart';
import 'package:bagdar/utils/depth_map_ops.dart';
import 'package:bagdar/utils/low_obstacle_detector.dart';
import 'package:bagdar/viewmodels/camera_view_model.dart';

const _size = 256;
const _pitch = 68.0; // as in the Stray Scanner walks the detector was tuned on
const _crop = 0.55; // OrientationService.cropTopFracForPitch(68)

/// Exact inverse depth (1/Z) of a flat floor seen by the detector's camera
/// model, with an optional box standing on it: front face at [boxForward]
/// metres ahead, [boxHeight] tall, [boxWidth] wide, centred [boxLateral]
/// metres to the right, [boxDepth] deep.
Float32List _scene({
  double pitchDeg = _pitch,
  double crop = _crop,
  double? boxHeight,
  double boxWidth = 0.6,
  double boxForward = 1.1,
  double boxLateral = 0,
  double boxDepth = 0.3,
}) {
  const h = LowObstacleDetector.kCameraHeightM;
  const focal = kDefaultFocalPerLongSide;
  final theta = (90 - pitchDeg) * math.pi / 180;
  final c = math.cos(theta), s = math.sin(theta);
  final out = Float32List(_size * _size);
  for (var y = 0; y < _size; y++) {
    final ty = (crop + (y + 0.5) / _size * (1 - crop) - 0.5) / focal;
    final down = ty * c + s; // camera-to-floor drop per metre of Z
    final along = c - ty * s; // horizontal forward per metre of Z
    for (var x = 0; x < _size; x++) {
      final tx =
          ((x + 0.5) / _size - 0.5) *
          LowObstacleDetector.kPortraitAspect /
          focal;
      var inv = down > 1e-3 ? down / h : double.nan;
      if (boxHeight != null) {
        if (along > 0) {
          final z = boxForward / along; // front face
          final below = z * down;
          if (below >= h - boxHeight &&
              below <= h &&
              (tx * z - boxLateral).abs() <= boxWidth / 2) {
            inv = math.max(inv.isNaN ? 0 : inv, 1 / z);
          }
        }
        if (down > 1e-3) {
          final z = (h - boxHeight) / down; // top surface
          final forward = z * along;
          if (forward >= boxForward &&
              forward <= boxForward + boxDepth &&
              (tx * z - boxLateral).abs() <= boxWidth / 2) {
            inv = math.max(inv.isNaN ? 0 : inv, 1 / z);
          }
        }
      }
      out[y * _size + x] = inv;
    }
  }
  return out;
}

LowObstacleResult _frame(Float32List raw, {double pitch = _pitch}) =>
    LowObstacleDetector.analyzeFrame(
      DepthMapOps.scaleToPercentile(raw),
      width: _size,
      height: _size,
      pitchDeg: pitch,
      cropTopFraction: _crop,
    );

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

/// Answers every frame with the same scene, as the NCNN worker would.
class _SceneProvider implements DepthProvider {
  final double? boxHeight;
  final bool withScaled;
  _SceneProvider({this.boxHeight, this.withScaled = true});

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
  }) async {
    final raw = _scene(crop: cropTopFrac, boxHeight: boxHeight);
    final relative = DepthMapOps.normalizeRelativeProximity(raw);
    return DepthAnalysisResult(
      frame: DepthFrame(
        values: relative,
        confidence01: Float32List(_size * _size)
          ..fillRange(0, _size * _size, 1),
        width: _size,
        height: _size,
        timestampUs: sourceTimestampUs,
        provider: DepthProviderKind.ncnnRelative,
        semantics: DepthValueSemantics.relativeProximity,
        modelId: 'test-depth',
        modelHash: 'test-hash',
        preprocessId: 'test-preprocess',
        cropTopFraction: cropTopFrac,
        frameQuality: 1,
        alignedToImage: true,
        rotationDegrees: rotationDegrees,
        mirrored: mirrored,
      ),
      legacyHazards: const <DepthHazard>[],
      health: DepthHealth.legacyOnly(
        provider: DepthProviderKind.ncnnRelative,
        reason: 'genericObstacleUnavailable',
      ),
      scaledProximity: withScaled ? DepthMapOps.scaleToPercentile(raw) : null,
    );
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

  group('one frame', () {
    test('empty floor gives no hit', () {
      final r = _frame(_scene());
      expect(r.laneHitFraction, isNotNull);
      expect(r.laneHitFraction!, lessThan(0.01));
      expect(r.frameHit, isFalse);
    });

    test('a 30 cm box 1.1 m ahead is a hit in the centre', () {
      final r = _frame(_scene(boxHeight: 0.30));
      expect(
        r.laneHitFraction!,
        greaterThan(LowObstacleDetector.kMinLaneHitFraction),
      );
      expect(r.frameHit, isTrue);
      expect(r.zone, HazardZone.center);
      // Floor distance of the nearest pixel that sticks up enough: a little
      // beyond the box's front edge, since its lowest part barely rises.
      expect(r.nearestM!, inInclusiveRange(1.1, 1.4));
    });

    test('the same box 0.8 m to the side of the lane is not', () {
      final r = _frame(_scene(boxHeight: 0.30, boxLateral: 0.8));
      expect(r.laneHitFraction!, lessThan(0.01));
      expect(r.frameHit, isFalse);
    });

    test('the result does not depend on the MiDaS scale', () {
      final raw = _scene(boxHeight: 0.30);
      final big = Float32List.fromList([for (final v in raw) v * 750]);
      expect(
        _frame(big).laneHitFraction!,
        closeTo(_frame(raw).laneHitFraction!, 1e-4),
      );
    });

    test('no decision when the lane is out of view or input is bad', () {
      // Phone upright: the floor 0.8-1.8 m ahead is below the picture.
      expect(
        _frame(_scene(pitchDeg: 89.5), pitch: 89.5).laneHitFraction,
        isNull,
      );
      expect(_frame(_scene(), pitch: double.nan).laneHitFraction, isNull);
      expect(
        LowObstacleDetector.analyzeFrame(
          Float32List(10),
          width: _size,
          height: _size,
          pitchDeg: _pitch,
          cropTopFraction: _crop,
        ).laneHitFraction,
        isNull,
      );
      final allNaN = Float32List(_size * _size)
        ..fillRange(0, _size * _size, double.nan);
      expect(
        LowObstacleDetector.analyzeFrame(
          allNaN,
          width: _size,
          height: _size,
          pitchDeg: _pitch,
          cropTopFraction: _crop,
        ).frameHit,
        isFalse,
      );
    });
  });

  // The detector was tuned on walks held at 61-89 degrees; the app advises
  // 60-75 (until 2026-12-08 it advised 30-60). Exact synthetic geometry at
  // the app's own crop for each pitch: the lane stays in view and the geometry
  // holds. It is an upper bound: how MiDaS renders the floor at 30-60 is not
  // measured.
  group('across the phone pitch, exact geometry', () {
    const pitches = <double>[30, 35, 40, 45, 50, 55, 60, 65, 70, 75, 80, 85];
    LowObstacleResult at(double pitch, {double? boxHeight}) {
      final crop = OrientationService.cropTopFracForPitch(pitch);
      return LowObstacleDetector.analyzeFrame(
        DepthMapOps.scaleToPercentile(
          _scene(
            pitchDeg: pitch,
            crop: crop,
            boxHeight: boxHeight,
            boxForward: 1.0,
          ),
        ),
        width: _size,
        height: _size,
        pitchDeg: pitch,
        cropTopFraction: crop,
      );
    }

    test('an empty floor is in view and gives no hit at every pitch', () {
      for (final pitch in pitches) {
        final r = at(pitch);
        expect(r.laneHitFraction, isNotNull, reason: '$pitch degrees');
        expect(r.laneHitFraction!, lessThan(0.01), reason: '$pitch degrees');
      }
    });

    test('a 30 cm box 1.0 m ahead is a hit at every pitch', () {
      for (final pitch in pitches) {
        expect(at(pitch, boxHeight: 0.30).frameHit, isTrue, reason: '$pitch');
      }
    });

    test(
      'a 12 cm box stays under the residual threshold in exact geometry',
      () {
        // Its top rises about h / camera height = 0.09 above the floor, under
        // kResidual. The 11-12 cm boxes the dev walks did warn about were
        // found through MiDaS exaggerating small objects, measured only at
        // 61-89 degrees.
        expect(
          0.12 / LowObstacleDetector.kCameraHeightM,
          lessThan(LowObstacleDetector.kResidual),
        );
        for (final pitch in pitches) {
          expect(
            at(pitch, boxHeight: 0.12).frameHit,
            isFalse,
            reason: '$pitch',
          );
        }
      },
    );
  });

  // The slice check (2026-12-09): 0.2 m slices of the lane from 1.2 to 1.8 m
  // against a row-corrected floor, confirmed on its own 3 of 4 frames.
  group('slice check', () {
    test('an empty floor fills no slice', () {
      final r = _frame(_scene());
      expect(r.bandHitFraction, isNotNull);
      expect(r.bandHitFraction!, lessThan(0.01));
      expect(r.bandFrameHit, isFalse);
    });

    test(
      'a box in the far part of the lane fills a slice before it fills '
      '20% of the lane',
      () {
        final r = _frame(_scene(boxHeight: 0.30, boxForward: 1.4));
        expect(
          r.laneHitFraction!,
          lessThan(LowObstacleDetector.kMinLaneHitFraction),
        );
        expect(
          r.bandHitFraction!,
          greaterThan(LowObstacleDetector.kBandMinHitFraction),
        );
        expect(r.frameHit, isFalse);
        expect(r.bandFrameHit, isTrue);
        expect(r.zone, HazardZone.center);
      },
    );

    test('the same box beside the lane fills no slice', () {
      final r = _frame(
        _scene(boxHeight: 0.30, boxForward: 1.4, boxLateral: 0.8),
      );
      expect(r.bandHitFraction!, lessThan(0.01));
      expect(r.bandFrameHit, isFalse);
    });

    test('a floor that MiDaS bends upward far away fills no slice', () {
      // Inverse depth inflated by up to 18% towards 1.8 m, the same across
      // each row, as MiDaS does on real far floors. The row correction takes
      // it out.
      const h = LowObstacleDetector.kCameraHeightM;
      final raw = _scene();
      for (var y = 0; y < _size; y++) {
        const theta = (90 - _pitch) * math.pi / 180;
        final ty =
            (_crop + (y + 0.5) / _size * (1 - _crop) - 0.5) /
            kDefaultFocalPerLongSide;
        final down = ty * math.cos(theta) + math.sin(theta);
        if (down <= 1e-3) continue;
        final forward = h / down * (math.cos(theta) - ty * math.sin(theta));
        final bend = 1 + 0.5 * math.pow(math.max(0, forward - 1.2), 2);
        for (var x = 0; x < _size; x++) {
          raw[y * _size + x] *= bend;
        }
      }
      final r = _frame(raw);
      expect(r.bandHitFraction!, lessThan(0.05));
      expect(r.bandFrameHit, isFalse);
    });

    test('confirms on its own 3 of 4 frames, and reset clears it', () {
      final far = DepthMapOps.scaleToPercentile(
        _scene(boxHeight: 0.30, boxForward: 1.4),
      );
      final floor = DepthMapOps.scaleToPercentile(_scene());
      LowObstacleResult step(LowObstacleDetector d, Float32List map) =>
          d.update(
            map,
            width: _size,
            height: _size,
            pitchDeg: _pitch,
            cropTopFraction: _crop,
          );
      final d = LowObstacleDetector();
      expect(step(d, far).confirmed, isFalse);
      expect(step(d, floor).confirmed, isFalse);
      expect(step(d, far).confirmed, isFalse);
      expect(step(d, far).confirmed, isTrue); // hit, miss, hit, hit
      d.reset();
      step(d, far);
      expect(d.skipFrame().confirmed, isFalse);
      expect(step(d, far).confirmed, isFalse); // hit, skip, hit
      expect(step(d, far).confirmed, isTrue); // hit, skip, hit, hit
    });
  });

  group('confirmation', () {
    final box = DepthMapOps.scaleToPercentile(_scene(boxHeight: 0.30));
    final floor = DepthMapOps.scaleToPercentile(_scene());
    LowObstacleResult step(LowObstacleDetector d, Float32List map) => d.update(
      map,
      width: _size,
      height: _size,
      pitchDeg: _pitch,
      cropTopFraction: _crop,
    );

    test('needs 3 hits in the last 4 frames', () {
      final d = LowObstacleDetector();
      expect(step(d, box).confirmed, isFalse);
      expect(step(d, box).confirmed, isFalse);
      expect(step(d, floor).confirmed, isFalse);
      expect(step(d, box).confirmed, isTrue); // hit, hit, miss, hit
      expect(step(d, floor).confirmed, isFalse); // hit, miss, hit, miss
    });

    test('a skipped frame counts as a miss and reset clears history', () {
      final d = LowObstacleDetector();
      step(d, box);
      d.skipFrame();
      d.skipFrame();
      expect(step(d, box).confirmed, isFalse); // hit, skip, skip, hit
      d.reset();
      step(d, box);
      step(d, box);
      expect(d.skipFrame().confirmed, isFalse);
      expect(step(d, box).confirmed, isTrue); // hit, hit, skip, hit
    });
  });

  group('depth pipeline', () {
    late CameraViewModel vm;
    late DepthPipelineController controller;

    Future<void> setUpPipeline(_SceneProvider provider) async {
      vm = CameraViewModel();
      // Phone held at 68 degrees pitch, no roll.
      const g = 9.81, t = _pitch * math.pi / 180;
      await vm.orientation.init(
        accelerometer: Stream.value(
          AccelerometerEvent(
            0,
            g * math.sin(t),
            g * math.cos(t),
            DateTime.now(),
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(vm.orientation.pitch, closeTo(_pitch, 1e-6));
      controller = DepthPipelineController(
        vm: vm,
        models: ModelService.instance,
      )..setProviderReady(true);
      controller.beginSession(vm.cameraSession.beginNewSession());
      ModelService.instance.debugInjectDepthProvider(provider);
    }

    Future<List<DepthHazardAlert>> frame(int i) => controller.analyze(
      _FakeCameraImage(),
      DateTime.utc(2026, 12, 8).add(Duration(milliseconds: 200 * i)),
    );

    tearDown(() {
      ModelService.instance.debugInjectDepthProvider(null);
      vm.orientation.dispose();
    });

    test('a box in the lane is spoken as a critical low obstacle', () async {
      await setUpPipeline(_SceneProvider(boxHeight: 0.30));
      List<DepthHazardAlert> alerts = const [];
      final confirmedAt = <int>[];
      for (var i = 0; i < 4; i++) {
        alerts = await frame(i);
        expect(
          controller.lastLowObstacle?.frameHit,
          isTrue,
          reason: 'frame $i',
        );
        if (alerts.any((a) => a.hazard.type == DepthHazardType.lowObstacle)) {
          confirmedAt.add(i);
        }
      }
      expect(confirmedAt.first, 2, reason: 'third hit confirms');
      final low = alerts.singleWhere(
        (a) => a.hazard.type == DepthHazardType.lowObstacle,
      );
      expect(low.isCritical, isTrue);
      expect(low.hazard.zone, HazardZone.center);
      expect(
        DepthPipelineController.hazardKeyFor(DepthHazardType.lowObstacle),
        'hazard_low_obstacle',
      );
    });

    test('an empty floor stays silent', () async {
      await setUpPipeline(_SceneProvider());
      for (var i = 0; i < 5; i++) {
        final alerts = await frame(i);
        expect(
          alerts.where((a) => a.hazard.type == DepthHazardType.lowObstacle),
          isEmpty,
        );
      }
    });

    test('results without a scaled map never warn', () async {
      await setUpPipeline(_SceneProvider(boxHeight: 0.30, withScaled: false));
      for (var i = 0; i < 5; i++) {
        final alerts = await frame(i);
        expect(
          alerts.where((a) => a.hazard.type == DepthHazardType.lowObstacle),
          isEmpty,
        );
        expect(controller.lastLowObstacle?.laneHitFraction, isNull);
      }
    });
  });
}

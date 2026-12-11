// Ports of android/app/src/testResearch/.../LiveDepthLaneTest.kt for the Dart
// depth-sensor lane, plus checks of the walking heading and the frame
// pipeline. The full equivalence check against the frozen Java/Kotlin code
// on recorded walks is tool/lidar_port/compare_java_dart.py.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bagdar/safety/perception/depth_sensor/depth_lane.dart';
import 'package:bagdar/safety/perception/depth_sensor/float32.dart';
import 'package:bagdar/safety/perception/depth_sensor/low_obstacle_pipeline.dart';
import 'package:bagdar/safety/perception/depth_sensor/walking_heading.dart';
import 'package:flutter_test/flutter_test.dart';

Float32List _floats(List<double> values) => Float32List.fromList(values);

final Float32List _identity = _floats([
  1,
  0,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  0,
  1,
]);

/// 64×48 frame, camera 0.9 m above a floor, looking level along −z, with an
/// optional surface 1 m ahead over the columns in [obstacleX].
LaneObservation _scene(
  (int, int)? obstacleX, {
  int confidence = 255,
  bool roll = false,
  Float32List? laneDirection,
}) {
  const width = 64;
  const height = 48;
  final focal = _floats([45, 45]);
  final center = _floats([32, 24]);
  final depths = Int32List(width * height);
  final coordinates = Float32List(depths.length * 2);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final index = y * width + x;
      final floorDepth = y > 24 ? f32(f32(900 * 45) / (y - 24)).toInt() : 3500;
      final inObstacle =
          obstacleX != null &&
          x >= obstacleX.$1 &&
          x <= obstacleX.$2 &&
          y >= 16 &&
          y <= 31;
      depths[index] = inObstacle ? 1000 : math.min(floorDepth, 3500);
      coordinates[2 * index] = roll ? center[0] + center[1] - y : x.toDouble();
      coordinates[2 * index + 1] = roll
          ? center[1] + x - center[0]
          : y.toDouble();
    }
  }
  final pose = roll
      ? _floats([0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
      : _identity;
  return DepthLane.observe(
    width: width,
    height: height,
    depthMm: depths,
    confidence: Int32List(depths.length)
      ..fillRange(0, depths.length, confidence),
    imageCoordinates: coordinates,
    focalLength: focal,
    principalPoint: center,
    cameraToWorld: pose,
    laneDirection: laneDirection,
  );
}

enum _BoxGaps { none, missingDepth, measuredFloor }

/// 128×96 frame from a camera 1.2 m above the floor, pitched 20° down, with a
/// 34 cm wide box face [faceRange] metres ahead whose top is 12 cm high.
DepthSensorFrame _lowBoxFrame(
  double? centerX, {
  int confidence = 255,
  _BoxGaps gaps = _BoxGaps.none,
  bool tallerHalf = false,
  double faceRange = 1.4,
  double cameraZ = 0,
  int sourceNs = 1,
}) {
  const width = 128;
  const height = 96;
  final focal = _floats([85, 85]);
  final center = _floats([64, 48]);
  final angle = f32(20 * math.pi / 180);
  final c = f32(math.cos(angle));
  final s = f32(math.sin(angle));
  final pose = _floats([1, 0, 0, 0, 0, c, -s, 0, 0, s, c, 0, 0, 0, cameraZ, 1]);
  final depth = Int32List(width * height);
  final quality = Int32List(depth.length)
    ..fillRange(0, depth.length, confidence);
  final coordinates = Float32List(depth.length * 2);
  final range = f32(faceRange);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final i = y * width + x;
      final cameraY = f32(f32(center[1] - y) / focal[1]);
      final up = f32(f32(c * cameraY) - s);
      final floorDepth = up < 0 ? f32(f32(-1.2) / up) : double.infinity;
      final faceDepth = f32(range / f32(c + f32(s * cameraY)));
      final faceX = f32(f32(f32(x - center[0]) / focal[0]) * faceDepth);
      final boxHeight = f32(f32(1.2) + f32(up * faceDepth));
      final top = tallerHalf && centerX != null && faceX < centerX
          ? f32(0.30)
          : f32(0.12);
      final hitsBox =
          centerX != null &&
          faceX >= f32(centerX - f32(0.17)) &&
          faceX <= f32(centerX + f32(0.17)) &&
          boxHeight >= 0 &&
          boxHeight <= top;
      final gap = hitsBox && x.isEven && y.isEven;
      if (gap && gaps == _BoxGaps.missingDepth) quality[i] = 0;
      final hitsFace = hitsBox && !(gap && gaps == _BoxGaps.measuredFloor);
      depth[i] = f32(
        1000 * math.min(3.5, hitsFace ? faceDepth : floorDepth),
      ).toInt();
      coordinates[2 * i] = x.toDouble();
      coordinates[2 * i + 1] = y.toDouble();
    }
  }
  return DepthSensorFrame(
    sourceNs: sourceNs,
    width: width,
    height: height,
    depthMm: depth,
    confidence: quality,
    imageCoordinates: coordinates,
    focalLength: focal,
    principalPoint: center,
    cameraToWorld: pose,
  );
}

LaneObservation _lowBox(
  double? centerX, {
  int confidence = 255,
  _BoxGaps gaps = _BoxGaps.none,
  bool tallerHalf = false,
  bool collectLowWithOrdinary = false,
}) => _lowBoxFrame(
  centerX,
  confidence: confidence,
  gaps: gaps,
  tallerHalf: tallerHalf,
).observeLane(collectLowWithOrdinary: collectLowWithOrdinary);

LaneObservation _floorAndWall(
  FloorContinuity tracker,
  int timeNs,
  double wallRange, {
  double cameraRise = 0,
  int confidence = 255,
}) {
  const width = 128;
  const height = 96;
  final focal = _floats([85, 85]);
  final center = _floats([64, 48]);
  final angle = f32(14 * math.pi / 180);
  final c = f32(math.cos(angle));
  final s = f32(math.sin(angle));
  final rise = f32(cameraRise);
  final pose = _floats([1, 0, 0, 0, 0, c, -s, 0, 0, s, c, 0, 0, rise, 0, 1]);
  final depth = Int32List(width * height);
  final coordinates = Float32List(depth.length * 2);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final i = y * width + x;
      final cameraY = f32(f32(center[1] - y) / focal[1]);
      final downward = f32(s - f32(c * cameraY));
      final toFloor = downward > 0
          ? f32(f32(f32(1.2) + rise) / downward)
          : double.infinity;
      final toWall = f32(f32(wallRange) / f32(c + f32(s * cameraY)));
      depth[i] = f32(1000 * math.min(toFloor, toWall)).toInt();
      coordinates[2 * i] = x.toDouble();
      coordinates[2 * i + 1] = y.toDouble();
    }
  }
  return tracker.observe(
    timeNs,
    width: width,
    height: height,
    depthMm: depth,
    confidence: Int32List(depth.length)..fillRange(0, depth.length, confidence),
    imageCoordinates: coordinates,
    focalLength: focal,
    principalPoint: center,
    cameraToWorld: pose,
  );
}

void main() {
  group('DepthLane (ported from LiveDepthLaneTest.kt)', () {
    test('nearby surface inside the lane is observed at its forward range', () {
      final result = _scene((26, 37));
      expect(result.state, LaneState.obstacle);
      expect(result.nearRangeM, closeTo(1, 0.001));
      expect(result.floorBelowCameraM, closeTo(0.9, 0.01));
      expect(_scene((26, 37), roll: true), result);
    });

    test('floor and an object off to the side do not trigger an obstacle', () {
      expect(_scene(null).state, LaneState.noObservation);
      expect(_scene((52, 63)).state, LaneState.noObservation);
    });

    test(
      'lane direction changes which obstacle is ahead while using the same floor',
      () {
        final cameraAhead = _scene((26, 37));
        expect(_scene((26, 37), laneDirection: _floats([0, -2])), cameraAhead);
        final pathToTheRight = _floats([0.60, -0.80]);
        final centerNowBesidePath = _scene((
          26,
          37,
        ), laneDirection: pathToTheRight);
        expect(centerNowBesidePath.state, LaneState.noObservation);
        expect(
          centerNowBesidePath.floorBelowCameraM,
          cameraAhead.floorBelowCameraM,
        );
        final sideNowAhead = _scene((52, 63), laneDirection: pathToTheRight);
        expect(sideNowAhead.state, LaneState.obstacle);
        expect(
          sideNowAhead.floorBelowCameraM,
          _scene((52, 63)).floorBelowCameraM,
        );
        expect(
          _scene((26, 37), laneDirection: _floats([0, 0])).reason,
          'lane_direction_unresolved',
        );
      },
    );

    test('untrustworthy depth remains unavailable', () {
      expect(_scene((26, 37), confidence: 0).state, LaneState.unavailable);
    });

    test('a low box gives evidence only with usable depth inside the lane', () {
      final observation = _lowBox(0);
      expect(observation.state, LaneState.noObservation);
      expect(observation.lowObstacle!.nearRangeM, closeTo(1.4, 0.01));
      expect(_lowBox(null).lowObstacle, isNull);
      expect(_lowBox(0.65).lowObstacle, isNull);
      expect(_lowBox(0, confidence: 0).lowObstacle, isNull);
    });

    test(
      'a low box survives missing pixels but measured floor cannot fill a box patch',
      () {
        final partial = _lowBox(0, gaps: _BoxGaps.missingDepth);
        expect(partial.lowObstacle!.nearRangeM, closeTo(1.4, 0.01));
        expect(_lowBox(0, gaps: _BoxGaps.measuredFloor).lowObstacle, isNull);
        expect(_lowBox(0.65, gaps: _BoxGaps.missingDepth).lowObstacle, isNull);
      },
    );

    test(
      'a research scan can keep low support alongside an ordinary obstacle',
      () {
        final ordinary = _lowBox(0, tallerHalf: true);
        final withLowSupport = _lowBox(
          0,
          tallerHalf: true,
          collectLowWithOrdinary: true,
        );
        expect(ordinary.state, LaneState.obstacle);
        expect(ordinary.lowObstacle, isNull);
        expect(withLowSupport.withoutLowObstacle(), ordinary);
        expect(withLowSupport.lowObstacle!.nearRangeM, closeTo(1.4, 0.01));
      },
    );

    test('camera support must still be inside the movement lane', () {
      final evidence = LowObstacleEvidence(
        worldX: f32(0.08),
        worldZ: f32(-1.3),
        nearRangeM: f32(1.2),
        supportedCells: 10,
      );
      final straight = _floats([0, -2]);
      expect(DepthLane.containsLowSupport(evidence, 0, 0, straight), isTrue);
      expect(
        DepthLane.containsLowSupport(evidence, f32(0.6), 0, straight),
        isFalse,
      );
      expect(DepthLane.containsLowSupport(evidence, 0, 1, straight), isFalse);
      expect(
        DepthLane.containsLowSupport(evidence, 0, 0, _floats([0, 0])),
        isFalse,
      );
      expect(
        DepthLane.containsLowSupport(evidence, 0, 0, _floats([1, 0])),
        isFalse,
      );
    });

    test(
      'low obstacle confirmation needs fresh agreement and clears on lost depth',
      () {
        final confirmation = LowObstacleConfirmation();
        final box = _lowBox(0).lowObstacle!;
        expect(confirmation.observe(1, box), isFalse);
        expect(
          confirmation.observe(100000001, box.copyWith(nearRangeM: f32(1.3))),
          isTrue,
        );
        expect(confirmation.observe(100000001, box), isFalse);
        expect(confirmation.observe(200000001, box), isFalse);
        expect(
          confirmation.observe(
            300000001,
            box.copyWith(worldX: f32(box.worldX + f32(0.3))),
          ),
          isFalse,
        );
        expect(confirmation.observe(400000001, null), isFalse);
        expect(confirmation.observe(500000001, box), isFalse);
        expect(confirmation.observe(800000001, box), isFalse);
        expect(confirmation.observe(900000001, box), isTrue);
      },
    );

    test(
      'current floor support can keep positive returns after the direct fit fails',
      () {
        final tracker = FloorContinuity();
        expect(_floorAndWall(tracker, 1, 1.6).state, LaneState.unavailable);
        expect(
          _floorAndWall(tracker, 100000001, 3.4).state,
          LaneState.noObservation,
        );
        expect(
          _floorAndWall(tracker, 200000001, 1.6).state,
          LaneState.unavailable,
        );
        _floorAndWall(tracker, 300000001, 3.4);
        _floorAndWall(tracker, 400000001, 3.4);
        final result = _floorAndWall(tracker, 500000001, 1.6, cameraRise: 0.04);
        expect(result.floorFromReference, isTrue);
        expect(result.state, LaneState.obstacle);
        expect(result.floorBelowCameraM, closeTo(1.24, 0.01));
        expect(result.nearRangeM, closeTo(1.6, 0.01));
        expect(
          _floorAndWall(tracker, 600000001, 1.6, confidence: 0).state,
          LaneState.unavailable,
        );
        expect(
          _floorAndWall(tracker, 3400000002, 1.6).state,
          LaneState.unavailable,
        );
      },
    );

    test(
      'malformed frames are rejected and bad projections are unavailable',
      () {
        final frame = _lowBoxFrame(0);
        expect(
          () => DepthLane.observe(
            width: 200,
            height: frame.height,
            depthMm: frame.depthMm,
            confidence: frame.confidence,
            imageCoordinates: frame.imageCoordinates,
            focalLength: frame.focalLength,
            principalPoint: frame.principalPoint,
            cameraToWorld: frame.cameraToWorld,
          ),
          throwsArgumentError,
        );
        final pose = Float32List.fromList(frame.cameraToWorld)
          ..[12] = double.nan;
        expect(
          DepthLane.observe(
            width: frame.width,
            height: frame.height,
            depthMm: frame.depthMm,
            confidence: frame.confidence,
            imageCoordinates: frame.imageCoordinates,
            focalLength: frame.focalLength,
            principalPoint: frame.principalPoint,
            cameraToWorld: pose,
          ).reason,
          'invalid_projection',
        );
      },
    );
  });

  group('WalkingHeading', () {
    const frameNs = 1000000000 ~/ 30;

    test('a straight walk gives its direction after 0.9 s and 0.5 m', () {
      final heading = WalkingHeading();
      Float32List? direction;
      var firstNs = 0;
      for (var frame = 0; frame <= 45; frame++) {
        final ns = 1 + frame * frameNs;
        direction = heading.observePosition(ns, 0, f32(-0.8 * frame / 30));
        if (direction != null && firstNs == 0) firstNs = ns;
      }
      expect(direction, isNotNull);
      expect(direction![0], closeTo(0, 1e-6));
      expect(direction[1], closeTo(-0.8, 1e-3));
      // 0.5 m at 0.8 m/s takes 0.625 s, so the 0.9 s span decides.
      expect(firstNs, greaterThanOrEqualTo(900000000));
    });

    test(
      'a pause longer than 250 ms or a repeated time restarts the history',
      () {
        final heading = WalkingHeading();
        for (var frame = 0; frame <= 40; frame++) {
          heading.observePosition(
            1 + frame * frameNs,
            0,
            f32(-0.8 * frame / 30),
          );
        }
        expect(
          heading.observePosition(1 + 40 * frameNs + 300000000, 0, -1.2),
          isNull,
        );
        expect(
          heading.observePosition(1 + 40 * frameNs + 300000000, 0, -1.2),
          isNull,
        );
      },
    );

    test(
      'a slow straight walk gets a short heading from two independent fits',
      () {
        final heading = WalkingHeading();
        Float32List? fitted;
        Float32List? short;
        // 0.2 m/s never covers 0.5 m within the 2 s fit window.
        for (var frame = 0; frame <= 4 * 30; frame++) {
          fitted = heading.observePosition(
            1 + frame * frameNs,
            f32(0.2 * frame / 30),
            0,
          );
          short = heading.shortDirectionFromIndependentFits();
        }
        expect(fitted, isNull);
        expect(short, isNotNull);
        expect(short![0], closeTo(1, 1e-6));
        expect(short[1], closeTo(0, 1e-6));
      },
    );

    test('standing still gives no heading', () {
      final heading = WalkingHeading();
      for (var frame = 0; frame <= 5 * 30; frame++) {
        expect(
          heading.observePosition(1 + frame * frameNs, 0.01 * (frame % 2), 0),
          isNull,
        );
        expect(heading.shortDirectionFromIndependentFits(), isNull);
      }
    });
  });

  group('LowObstacleWarningPipeline', () {
    const frameNs = 1000000000 ~/ 30;

    test('a phone held still sees the box but gives no low warning', () {
      final pipeline = LowObstacleWarningPipeline();
      for (var frame = 0; frame < 30; frame++) {
        final result = pipeline.observe(
          _lowBoxFrame(0, sourceNs: 1 + frame * frameNs),
        );
        expect(result.camera.lowObstacle, isNotNull);
        expect(result.motion.reason, 'recent_motion_unresolved');
        expect(result.lowWarning, isNull);
      }
    });

    test('walking toward a low box warns once two fresh frames agree', () {
      final pipeline = LowObstacleWarningPipeline();
      const boxZ = -3.0;
      double? firstWarningRange;
      LowObstacleEvidence? firstWarning;
      for (var frame = 0; frame <= 60; frame++) {
        final cameraZ = f32(-0.8 * frame / 30);
        final result = pipeline.observe(
          _lowBoxFrame(
            0,
            faceRange: -boxZ + cameraZ,
            cameraZ: cameraZ,
            sourceNs: 1 + frame * frameNs,
          ),
        );
        final warning = result.lowWarning;
        if (warning != null && firstWarning == null) {
          firstWarning = warning;
          firstWarningRange = -boxZ + cameraZ;
        }
      }
      expect(firstWarning, isNotNull);
      expect(firstWarningRange, lessThanOrEqualTo(2.0));
      expect(firstWarningRange, greaterThan(1.5));
      expect(firstWarning!.worldZ, closeTo(boxZ, 0.1));
      expect(firstWarning.worldX, closeTo(0, 0.05));
    });

    test('an empty walk gives no low warning', () {
      final pipeline = LowObstacleWarningPipeline();
      for (var frame = 0; frame <= 60; frame++) {
        final cameraZ = f32(-0.8 * frame / 30);
        final result = pipeline.observe(
          _lowBoxFrame(null, cameraZ: cameraZ, sourceNs: 1 + frame * frameNs),
        );
        expect(result.lowWarning, isNull);
        expect(result.corroborated.state, isNot(LaneState.obstacle));
      }
    });
  });
}

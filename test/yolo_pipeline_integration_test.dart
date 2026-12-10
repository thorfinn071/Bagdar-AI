import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Float32List;

import 'package:bagdar/camera/alert_manager.dart';
import 'package:bagdar/camera/camera_session.dart';
import 'package:bagdar/camera/depth_pipeline_controller.dart';
import 'package:bagdar/camera/yolo_detection.dart';
import 'package:bagdar/camera/yuv420_frame.dart';
import 'package:bagdar/core/core_feature_policy.dart';
import 'package:bagdar/core/performance/perception_scheduler.dart';
import 'package:bagdar/models/constants.dart';
import 'package:bagdar/models/depth_frame.dart';
import 'package:bagdar/models/frame_packet.dart';
import 'package:bagdar/models/generic_obstacle.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/services/earcon_service.dart';
import 'package:bagdar/services/model_service.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/services/tts_service.dart';
import 'package:bagdar/simulation/simulation_bundle.dart';
import 'package:bagdar/tracker/tracker.dart';
import 'package:bagdar/utils/alert_filter.dart';
import 'package:bagdar/utils/depth_hazard.dart';
import 'package:bagdar/utils/distance_utils.dart';
import 'package:bagdar/viewmodels/camera_view_model.dart';
import 'package:bagdar/widgets/track_painter.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final class _Earcons extends EarconService {
  final played = <Earcon>[];

  @override
  Future<void> play(Earcon earcon, {double pan = 0.0, double? volume}) async {
    played.add(earcon);
  }
}

final class _NoCameraViewModel implements CameraViewModel {
  @override
  final CameraSession cameraSession = CameraSession();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

UprightYuv420Frame _image(FrameTransform transform, DateTime at) {
  final source = transform.sourceSize;
  final bytes = Uint8List(source.area * 3 ~/ 2);
  for (var y = 0; y < source.height; y++) {
    for (var x = 0; x < source.width; x++) {
      bytes[y * source.width + x] = 32 + ((x * 7 + y * 11) % 192);
    }
  }
  bytes.fillRange(source.area, source.area + source.area ~/ 4, 48);
  bytes.fillRange(source.area + source.area ~/ 4, bytes.length, 192);
  return Yuv420Frame(
    SimulationImage(
      sourceFrameId: 1,
      capturedAt: at,
      width: source.width,
      height: source.height,
      i420: bytes,
    ),
  ).toUpright(transform);
}

Rect _normalize(Rect box, FrameSize size) => Rect.fromLTRB(
  box.left / size.width,
  box.top / size.height,
  box.right / size.width,
  box.bottom / size.height,
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bagdar/yolo');
  final models = ModelService.instance;
  final t0 = DateTime.utc(2026, 11, 12, 8);
  final fixture =
      jsonDecode(
            File(
              'test/fixtures/yolo/flutter_vision_2_0_0_android.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  final captured = (fixture['detections'] as List).cast<Map<String, dynamic>>();
  final native = [
    for (final row in captured)
      {
        'tag': row['tag'],
        // Android StandardMessageCodec encodes float[] as Float32List.
        'box': Float32List.fromList((row['box'] as List).cast<double>()),
      },
  ];
  final transform = FrameTransform.forSensor(
    sourceSize: FrameSize(
      fixture['sourceWidth'] as int,
      fixture['sourceHeight'] as int,
    ),
    sensorRotationDeg: fixture['clockwiseRotation'] as int,
    mirrored: false,
  );
  late List<MethodCall> calls;
  Object? response;
  Completer<Object?>? pending;
  PlatformException? failure;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
    // Existing focal-distance formula, with a controlled calibration fixture:
    // 230 px on the fixture's 480 px long side. Saving a calibration is
    // research-only, so the fixture is loaded under that policy; the test
    // itself runs as Core.
    Settings.instance.debugSetPolicy(
      const CoreFeaturePolicy(BuildProfile.research),
    );
    await Settings.instance.setFocalPerLongSide(230.0 / 480);
    loadFocalLength();
    Settings.instance.debugResetPolicy();
    calls = [];
    response = native;
    pending = null;
    failure = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'yoloOnFrame') {
        if (failure case final error?) throw error;
        return pending != null ? pending!.future : response;
      }
      expectSync(call.method, anyOf('loadYoloModel', 'closeYoloModel'));
      return 'ok';
    });
    await models.loadYolo(useGpu: false, numThreads: 2);
  });

  tearDown(() async {
    await models.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'native person survives the production channel, tracker and alert admission',
    () async {
      final load = calls.singleWhere((c) => c.method == 'loadYoloModel');
      expect(
        load.arguments,
        containsPair('modelPath', 'assets/yolov8n_int8.tflite'),
      );
      expect(load.arguments, containsPair('labels', 'assets/labels.txt'));
      expect(load.arguments, containsPair('quantization', false));
      expect(load.arguments, containsPair('rotation', 0));
      expect(captured.every((row) => !row.containsKey('confidence')), isTrue);

      final upright = _image(transform, t0);
      final wholeReply = await models.inferYolo(upright);
      expect(wholeReply.status, YoloDecodeStatus.valid);
      expect(wholeReply.detections.map((d) => d.classId), [0, 5, 0, 0]);
      expect(
        buildYoloRawDetections(wholeReply.detections, upright, lowLight: false),
        hasLength(4),
      );
      final wire = calls.last.arguments as Map;
      expect(wire['imageWidth'], 320);
      expect(wire['imageHeight'], 480);
      expect(wire['classThreshold'], kDetConfThreshold);
      final chunks = (wire['bytesList'] as List).cast<Uint8List>();
      expect(chunks[0], upright.luma);
      expect(chunks[1], isEmpty);
      expect(chunks[2].take(6), [192, 48, 192, 48, 192, 48]);

      // Isolate the first person from the captured batch for the alert test.
      final tracker = Tracker()..isCalibrated = true;
      final candidates = <AlertCandidate>[];
      final alerts = AlertManager(
        tts: TtsService.forTesting(),
        earcon: _Earcons(),
      )..onObjectAlertCandidate = (candidate, _) => candidates.add(candidate);
      int? trackId;
      for (var i = 0; i < 4; i++) {
        response = [if (i < kTrackConfirmFrames) 17, native.first];
        final decoded = await models.inferYolo(upright);
        expect(decoded.complete, i >= kTrackConfirmFrames);
        final detection = decoded.detections.single;
        expect(detection.confidence, captured.first['box'][4]);
        final raw = buildYoloRawDetections(
          decoded.detections,
          upright,
          lowLight: false,
        );
        expect(raw.single.conf, detection.confidence);
        expect(raw.single.dist, 'very close');
        expect(raw.single.appearance, isNotNull);
        final at = t0.add(Duration(milliseconds: 160 * i));
        final tracks = tracker.update(raw, upright.width, upright.height, at);
        expect(tracks, hasLength(i + 1 < kTrackConfirmFrames ? 0 : 1));
        if (tracks.isNotEmpty) {
          final person = tracks.single;
          trackId ??= person.id;
          expect(person.id, trackId);
          expect(person.label, 'person');
          expect(person.avgConf, closeTo(detection.confidence, 1e-6));
          expect(person.x1, closeTo(detection.bounds.left, 1e-6));
          expect(person.y2, closeTo(detection.bounds.bottom, 1e-6));
        }
        alerts.processObjectFrame(
          tracks: tracks,
          imgW: upright.width,
          imgH: upright.height,
          now: at,
          frameCount: i + 1,
          completeObservation: decoded.complete,
        );
      }
      final candidate = candidates.single;
      expect(candidate.trackId, trackId);
      expect(candidate.category, AlertCategory.obstacleClose);
      expect(candidate.priority, SpeechPriority.critical);
      expect(
        candidate.pan,
        closeTo((1.9315624237060547 + 84.29450988769531) / 320 - 1, 1e-6),
      );
    },
  );

  test(
    'platform failure, malformed reply, valid empty and recovery stay distinct',
    () async {
      final frame = _image(transform, t0);
      failure = PlatformException(code: 'DETECTION_ERROR');
      await expectLater(
        models.inferYolo(frame),
        throwsA(isA<PlatformException>()),
      );
      failure = PlatformException(code: 'YOLO_OWNER_BUSY');
      await expectLater(
        models.inferYolo(frame),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'YOLO_OWNER_BUSY',
          ),
        ),
      );
      failure = null;
      response = null;
      expect((await models.inferYolo(frame)).status, YoloDecodeStatus.invalid);
      response = [17];
      expect((await models.inferYolo(frame)).status, YoloDecodeStatus.invalid);
      response = [17, native.first];
      final partial = await models.inferYolo(frame);
      expect(partial.status, YoloDecodeStatus.partial);
      expect(partial.detections.single.label, 'person');
      response = <Object>[];
      expect((await models.inferYolo(frame)).status, YoloDecodeStatus.empty);
      response = native;
      expect((await models.inferYolo(frame)).status, YoloDecodeStatus.valid);
    },
  );

  testWidgets(
    'YOLO timeout releases the caller and holds the native owner until reply',
    (tester) async {
      final frame = _image(transform, t0);
      final nativeReply = pending = Completer<Object?>();
      try {
        final result = models.inferYolo(frame);
        final timedOut = expectLater(
          result,
          throwsA(
            isA<PlatformException>().having(
              (error) => error.code,
              'code',
              'YOLO_INFERENCE_TIMEOUT',
            ),
          ),
        );
        await tester.pump();
        await tester.pump(perceptionResultDeadline);
        await timedOut;
        expect(models.yoloQuarantined, isTrue);
        expect(models.canInferYolo, isFalse);
        await expectLater(
          models.inferYolo(frame),
          throwsA(isA<PlatformException>()),
        );
        expect(
          calls.where((call) => call.method == 'yoloOnFrame'),
          hasLength(1),
        );

        final initialCloseCount = calls
            .where((call) => call.method == 'closeYoloModel')
            .length;
        final revision = models.yoloBackendRevision;
        final reload = models.loadYolo(useGpu: false, numThreads: 2);
        await tester.pump();
        expect(models.yoloBackendRevision, revision + 1);
        expect(
          calls.where((call) => call.method == 'closeYoloModel'),
          hasLength(initialCloseCount),
        );
        nativeReply.complete(<Object>[]);
        await tester.pump();
        await reload;
        expect(models.yoloQuarantined, isFalse);
        expect(models.canInferYolo, isTrue);
        expect(
          calls.where((call) => call.method == 'yoloOnFrame'),
          hasLength(1),
        );
        pending = null;
        response = native;
        expect((await models.inferYolo(frame)).status, YoloDecodeStatus.valid);
      } finally {
        if (!nativeReply.isCompleted) nativeReply.complete(native);
        await tester.pump();
      }
    },
  );

  test(
    'overlapping app calls cannot turn the plugin busy response into empty',
    () async {
      final frame = _image(transform, t0);
      pending = Completer<Object?>();
      final first = models.inferYolo(frame);
      await expectLater(
        models.inferYolo(frame),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'YOLO_INFERENCE_IN_FLIGHT',
          ),
        ),
      );
      pending!.complete(native);
      expect((await first).status, YoloDecodeStatus.valid);
      expect(calls.where((call) => call.method == 'yoloOnFrame'), hasLength(1));
    },
  );

  test('the retired path announcement preference has no effect', () async {
    SharedPreferences.setMockInitialValues({'pref_clear_path_announce': true});
    await Settings.instance.init();
    final tts = TtsService.forTesting();
    final earcons = _Earcons();
    final alerts = AlertManager(tts: tts, earcon: earcons);
    void emptyFrame(int seconds, {bool complete = true}) {
      alerts.processObjectFrame(
        tracks: [],
        imgW: 320,
        imgH: 480,
        now: t0.add(Duration(seconds: seconds)),
        frameCount: seconds + 1,
        completeObservation: complete,
      );
    }

    emptyFrame(0);
    emptyFrame(5);
    emptyFrame(60, complete: false);
    emptyFrame(61);
    emptyFrame(66);
    emptyFrame(115);
    expect(earcons.played, isEmpty);
    expect(tts.queueSnapshot, isEmpty);
  });

  const sourceBounds = Rect.fromLTRB(387, 13, 479, 146);
  const rotatedBounds = <int, Rect>{
    0: sourceBounds,
    90: Rect.fromLTRB(174, 387, 307, 479),
    180: Rect.fromLTRB(1, 174, 93, 307),
    270: Rect.fromLTRB(13, 1, 146, 93),
  };
  for (final entry in rotatedBounds.entries) {
    for (final mirrored in [false, true]) {
      test(
        'boundary box aligns with tracker, depth and preview at ${entry.key}°, mirror=$mirrored',
        () async {
          final transform = FrameTransform.forSensor(
            sourceSize: const FrameSize(480, 320),
            sensorRotationDeg: entry.key,
            mirrored: mirrored,
            crop: const CropTransform(topFraction: 0.4),
          );
          final size = transform.uprightSize;
          final rotated = entry.value;
          final expected = mirrored
              ? Rect.fromLTRB(
                  size.width - rotated.right,
                  rotated.top,
                  size.width - rotated.left,
                  rotated.bottom,
                )
              : rotated;
          response = [
            {
              'tag': 'person',
              'box': [
                expected.left,
                expected.top,
                expected.right,
                expected.bottom,
                0.875,
              ],
            },
          ];
          final frame = _image(transform, t0);
          final decoded = await models.inferYolo(frame);
          final raw = buildYoloRawDetections(
            decoded.detections,
            frame,
            lowLight: false,
          );
          final tracker = Tracker();
          tracker.update(
            raw,
            size.width,
            size.height,
            t0.subtract(const Duration(milliseconds: 160)),
          );
          final tracks = tracker.update(raw, size.width, size.height, t0);
          final track = tracks.single;
          expect(
            Rect.fromLTRB(track.x1, track.y1, track.x2, track.y2),
            expected,
          );

          final normalized = transform.mapSourceRectToUpright(
            _normalize(sourceBounds, transform.sourceSize),
          );
          final zone =
              HazardZone.values[(normalized.center.dx *
                      HazardZone.values.length)
                  .floor()];
          final depth = DepthPipelineController(
            vm: _NoCameraViewModel(),
            models: models,
          );
          depth.updateUprightYoloTracks(tracks, transform: transform, now: t0);
          expect(depth.yoloHazardConfByZoneForTesting.keys, [zone]);
          final depthFrame = DepthFrame(
            values: Float32List.fromList([0.8]),
            confidence01: Float32List.fromList([1]),
            width: 1,
            height: 1,
            timestampUs: t0.microsecondsSinceEpoch,
            provider: DepthProviderKind.ncnnRelative,
            semantics: DepthValueSemantics.relativeProximity,
            modelId: 'fixture',
            modelHash: 'fixture',
            preprocessId: 'fixture',
            cropTopFraction: 0.4,
            frameQuality: 1,
            alignedToImage: true,
            rotationDegrees: entry.key,
            mirrored: mirrored,
          );
          final match = depth.debugSemanticFor(
            observation: GenericObstacleObservation(
              geometry: ObstacleGeometry.unknown,
              zone: zone,
              normalizedBounds: normalized,
              corridorOverlap: 0.6,
              confidence: 0.8,
              relativeProximity: 0.8,
              source: DepthProviderKind.ncnnRelative,
            ),
            imageWidth: 480,
            imageHeight: 320,
            frame: depthFrame,
            now: t0,
          );
          expect(match?.yoloTrackId, track.id);

          final viewport = Size(size.width * 0.5, size.height * 0.75);
          final screenBox = mapImageToCanvas(
            canvasSize: viewport,
            imgW: size.width.toDouble(),
            imgH: size.height.toDouble(),
          ).toRect(track.x1, track.y1, track.x2, track.y2);
          expect(
            screenBox,
            Rect.fromLTRB(
              expected.left * 0.5,
              expected.top * 0.75,
              expected.right * 0.5,
              expected.bottom * 0.75,
            ),
          );
        },
      );
    }
  }
}

// The app replay tool (tool/app_replay) end to end on a synthetic walk: a
// flat floor with a 30 cm box 1.1 m ahead, written in the exporter's file
// format. The replay must run it through the real depth worker, controller,
// arbiter and dispatcher and record one live low-obstacle warning, and it
// must refuse a walk whose MiDaS crop differs from the one the app asks for.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bagdar/models/constants.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/utils/low_obstacle_detector.dart';

import '../tool/app_replay/app_replay.dart';

const _map = 256;
const _pitch = 68.0; // as in the recorded walks
const _crop = 0.55; // OrientationService.cropTopFracForPitch(68)
const _gravity = 9.81;

/// Inverse depth of a flat floor with a box on it, as in
/// test/low_obstacle_detector_test.dart.
Float32List _scene({double? boxHeight = 0.30, double boxForward = 1.1}) {
  const h = LowObstacleDetector.kCameraHeightM;
  const focal = kDefaultFocalPerLongSide;
  const boxWidth = 0.6, boxDepth = 0.3;
  const theta = (90 - _pitch) * math.pi / 180;
  final c = math.cos(theta), s = math.sin(theta);
  final out = Float32List(_map * _map);
  for (var y = 0; y < _map; y++) {
    final ty = (_crop + (y + 0.5) / _map * (1 - _crop) - 0.5) / focal;
    final down = ty * c + s;
    final along = c - ty * s;
    for (var x = 0; x < _map; x++) {
      final tx =
          ((x + 0.5) / _map - 0.5) *
          LowObstacleDetector.kPortraitAspect /
          focal;
      var inv = down > 1e-3 ? down / h : double.nan;
      if (boxHeight != null && along > 0) {
        final z = boxForward / along;
        final below = z * down;
        if (below >= h - boxHeight &&
            below <= h &&
            (tx * z).abs() <= boxWidth / 2) {
          inv = math.max(inv.isNaN ? 0 : inv, 1 / z);
        }
      }
      if (boxHeight != null && down > 1e-3) {
        final z = (h - boxHeight) / down;
        final forward = z * along;
        if (forward >= boxForward &&
            forward <= boxForward + boxDepth &&
            (tx * z).abs() <= boxWidth / 2) {
          inv = math.max(inv.isNaN ? 0 : inv, 1 / z);
        }
      }
      // MiDaS gives inverse depth in arbitrary units, around a few hundred.
      out[y * _map + x] = inv * 300;
    }
  }
  return out;
}

/// A centred person box (upright, 0..1) growing frame by frame, as a walker
/// closing in on someone who stands still would see.
List<Object> _growingPerson(int frame) {
  final height = 0.35 + 0.03 * frame;
  return [
    ['person', 0.9, 0.4, 0.85 - height, 0.6, 0.85],
  ];
}

/// Writes an IMU sidecar in export_imu.py's format for [_writeWalk]'s walk.
File _writeImu(Directory dir, {String sha256 = _walkSha}) {
  const radians = _pitch * math.pi / 180;
  return File('${dir.path}/imu.json')..writeAsStringSync(
    jsonEncode({
      'format': kImuFormat,
      'walk': 'synthetic/box_ahead.zip',
      'sha256': sha256,
      'dropped_duplicate_rows': 0,
      'imu': [
        for (var t = 0; t <= 1300000; t += 10000)
          () {
            final a = _gravity + 0.8 * math.sin(2 * math.pi * 1.25 * t / 1e6);
            return [
              t,
              0.0,
              a * math.sin(radians),
              a * math.cos(radians),
              0.0,
              0.0,
              0.0,
            ];
          }(),
      ],
      'scoring_only': {
        'speed_mps': [
          for (var i = 0; i < 12; i++) [i * 100000, 0.5],
        ],
      },
    }),
  );
}

const _walkSha =
    '0000000000000000000000000000000000000000000000000000000000000000';

/// Writes a 12-frame walk in the exporter's format and returns its JSON file.
File _writeWalk(
  Directory dir, {
  double crop = _crop,
  bool box = true,
  List<Object> Function(int frame)? detections,
}) {
  const cameraFrames = 12, stepUs = 100000, width = 640, height = 480;
  final random = math.Random(7);
  final luma = Uint8List(cameraFrames * width * height);
  for (var i = 0; i < luma.length; i++) {
    luma[i] = 90 + random.nextInt(60); // textured, mid-grey
  }
  File('${dir.path}/walk.y8').writeAsBytesSync(luma);
  final depth = BytesBuilder();
  final map = _scene(boxHeight: box ? 0.30 : null);
  for (var i = 0; i < cameraFrames ~/ 2; i++) {
    depth.add(map.buffer.asUint8List());
  }
  File('${dir.path}/walk.f32').writeAsBytesSync(depth.takeBytes());
  const radians = _pitch * math.pi / 180;
  final file = File('${dir.path}/walk.json')
    ..writeAsStringSync(
      jsonEncode({
        'format': kInputFormat,
        'walk': 'synthetic/box_ahead.zip',
        'sha256': _walkSha,
        'kind': 'ahead',
        'native_size': [1920, 1440],
        'luma_size': [width, height],
        'sensor_rotation_deg': 90,
        'map_size': _map,
        'camera_step': 6,
        'depth_every': 2,
        'models': {'yolo': 'synthetic'},
        'sensor': [
          for (var t = 0; t <= cameraFrames * stepUs; t += 60000)
            [
              t,
              0.0,
              _gravity * math.sin(radians),
              _gravity * math.cos(radians),
            ],
        ],
        'frames': [
          for (var i = 0; i < cameraFrames; i++)
            {
              'frame': i * 6,
              't_us': i * stepUs,
              'walking': true,
              'target_m': 1.1,
              'detections': detections?.call(i) ?? <Object>[],
              if (i.isEven) ...{'depth': i ~/ 2, 'crop': crop, 'pitch': _pitch},
            },
        ],
        'depth_frames': cameraFrames ~/ 2,
      }),
    );
  return file;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
    dir = Directory.systemTemp.createTempSync('bagdar_app_replay_');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('a box ahead gives one live low-obstacle warning', () async {
    final events = <Map<String, Object?>>[];
    await replayWalk(RecordedWalk.load(_writeWalk(dir)), events.add);

    // The baseline check compares runs only on identical inputs.
    final header = events.firstWhere((e) => e['type'] == 'walk');
    final inputs = header['inputs']! as Map<String, String>;
    expect(inputs.keys.toSet(), {'json', 'y8', 'f32'});
    expect(inputs.values.every(RegExp(r'^[0-9a-f]{64}$').hasMatch), isTrue);

    final depthFrames = events.where((e) => e['type'] == 'depth_frame');
    expect(depthFrames, hasLength(6));
    expect(
      depthFrames.map((e) => e['rejection']).toSet(),
      {null},
      reason: 'the controller accepts the replayed frames',
    );
    final dispatches = [
      for (final e in events)
        if (e['type'] == 'dispatch') e,
    ];
    expect(dispatches, hasLength(1));
    expect(dispatches.single['stream'], 'live');
    expect(dispatches.single['speech_key'], 'hazard_low_obstacle');
    expect(dispatches.single['source'], 'depthHazard');
    expect(
      events
          .where((e) => e['type'] == 'output' && e['stream'] == 'live')
          .map((e) => e['channel'])
          .toSet(),
      {'speech', 'earcon', 'haptic'},
    );
    expect(
      events.where(
        (e) =>
            e['type'] == 'trace' &&
            e['event'] == 'admitted' &&
            '${e['reason']}'.startsWith('suppressed:'),
      ),
      isNotEmpty,
      reason: 'later frames of the same box are not repeated',
    );
  });

  test('the same walk without the box gives no low-obstacle warning', () async {
    // Only the low-obstacle check is asserted: on this exact, noise-free floor
    // the legacy floor analyser reports stairsDown (seen 2026-12-08). Real
    // MiDaS floors look different; the walk replay measures that hazard.
    final events = <Map<String, Object?>>[];
    await replayWalk(
      RecordedWalk.load(_writeWalk(dir, box: false)),
      events.add,
    );
    final depthFrames = events.where((e) => e['type'] == 'depth_frame');
    expect(depthFrames, hasLength(6));
    expect(depthFrames.map((e) => (e['low']! as Map)['confirmed']).toSet(), {
      false,
    });
    expect(
      events.where(
        (e) =>
            e['type'] == 'dispatch' && e['speech_key'] == 'hazard_low_obstacle',
      ),
      isEmpty,
    );
  });

  test(
    'the H-07 shadow logs its trackers and never changes the warnings',
    () async {
      Future<List<Map<String, Object?>>> run({required bool imu}) async {
        final events = <Map<String, Object?>>[];
        await replayWalk(
          RecordedWalk.load(_writeWalk(dir, detections: _growingPerson)),
          events.add,
          imu: imu ? ReplayImu.load(_writeImu(dir)) : null,
        );
        return events;
      }

      final plain = await run(imu: false);
      final shadowed = await run(imu: true);

      final frames = shadowed
          .where((e) => e['type'] == 'camera_frame')
          .toList();
      final tracked = frames.where((e) => (e['tracks']! as List).isNotEmpty);
      expect(tracked, isNotEmpty);
      final track = (tracked.last['tracks']! as List).first as Map;
      expect(track['label'], 'person');
      expect(track['box'], hasLength(4));
      expect(
        track.keys,
        containsAll(['id', 'approaching', 'dynamic', 'dist_m']),
      );
      expect((track['shadow']! as Map).keys, {
        'imu',
        'true',
        'edge',
        'imu_edge',
        'true_edge',
        'static_rate',
        'side_cut',
      });
      expect((track['shadow']! as Map)['side_cut'], isFalse);
      expect((tracked.last['ego']! as Map)['true_speed'], 0.5);
      // The synthetic phone never turns.
      expect((tracked.last['ego']! as Map)['turn_1s'], closeTo(0, 1e-9));
      expect(
        shadowed.firstWhere((e) => e['type'] == 'walk')['imu'],
        isA<Map<String, Object?>>(),
      );
      expect(plain.firstWhere((e) => e['type'] == 'walk')['imu'], isNull);

      // Everything but the shadow's own fields is identical.
      Map<String, Object?> strip(Map<String, Object?> e) => switch (e['type']) {
        'walk' => {...e}..remove('imu'),
        'camera_frame' => {
          ...e,
          'tracks': [
            for (final t in e['tracks']! as List)
              {...(t as Map)}..remove('shadow'),
          ],
        }..remove('ego'),
        _ => e,
      };
      expect(
        jsonEncode(shadowed.map(strip).toList()),
        jsonEncode(plain.map(strip).toList()),
      );
    },
  );

  test('an IMU sidecar for another archive is refused', () async {
    await expectLater(
      replayWalk(
        RecordedWalk.load(_writeWalk(dir)),
        (_) {},
        imu: ReplayImu.load(_writeImu(dir, sha256: 'f' * 64)),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('the IMU ticker reads the newest sample at or before each tick', () {
    final ticker = ImuTicker([
      [0, 1],
      [30000, 2],
      [70000, 3],
    ], const Duration(milliseconds: 50));
    expect(ticker.until(120000).map((e) => (e.$1, e.$2[1])).toList(), [
      (0, 1),
      (50000, 2),
      (100000, 3),
    ]);
    expect(ticker.until(120000), isEmpty);
    expect(ticker.until(150000).map((e) => e.$1), [150000]);
  });

  test('a walk exported with another crop is refused', () async {
    final walk = RecordedWalk.load(_writeWalk(dir, crop: 0.40));
    await expectLater(
      replayWalk(walk, (_) {}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('the app asks for crop'),
        ),
      ),
    );
  });
}

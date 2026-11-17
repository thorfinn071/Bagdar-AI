import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bagdar/core/simulation_build.dart';
import 'package:bagdar/simulation/simulation_bundle.dart';
import 'package:bagdar/simulation/simulation_frame_stream.dart';
import 'package:bagdar/simulation/simulation_session.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory folder;
  late Map<String, dynamic> row;
  late Uint8List pixels;
  Future<SimulationBundle> load() async {
    final file = File('${folder.path}/manifest.json');
    await file.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'synthetic': true,
        'promotionAllowed': false,
        'sequences': [row],
      }),
    );
    return SimulationBundle.load(file.path);
  }

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('bagdar-stream-');
    pixels = Uint8List.fromList([40, 50, 60, 70, 128, 128]);
    await File('${folder.path}/pixels').writeAsBytes(pixels);
    final asset = {
      'path': 'pixels',
      'sha256': sha256.convert(pixels).toString(),
    };
    row = {
      'id': 'stream-test',
      'width': 2,
      'height': 2,
      'rotationDegrees': 0,
      'mirrored': false,
      'pixelFormat': 'i420-bt601-limited',
      'streamAssets': true,
      'frames': [
        for (var i = 0; i < 20; i++)
          {
            'frameId': i + 1,
            'offsetUs': i * 40000,
            'deliveryDelayUs': 0,
            'drop': false,
            'yuv': asset,
            'preview': asset,
          },
      ],
      'sensors': [
        {
          'offsetUs': 0,
          'accelerometer': [0, 9, 0],
          'gyroscope': [0, 0, 0],
        },
      ],
    };
  });
  tearDown(() async => folder.delete(recursive: true));
  test('long metadata is explicit and old limits remain enforced', () async {
    row['frames'][19]['offsetUs'] = 300000000;
    final bundle = await load();
    expect(bundle.sequences.single.streamAssets, true);
    row.remove('streamAssets');
    await expectLater(load(), throwsFormatException);
    row['streamAssets'] = true;
    row['frames'][19]['offsetUs'] = 310000001;
    await expectLater(load(), throwsFormatException);
    row['streamAssets'] = 'true';
    await expectLater(load(), throwsFormatException);
  });
  test(
    'bounded lookahead streams ordered immutable inputs instead of preloading',
    () async {
      final bundle = await load();
      final stream = SimulationFrameStream(
        sequence: bundle.sequences.single,
        read: (asset, limit) => bundle.readAsset(asset, maximumBytes: limit),
      );
      await stream.prepare();
      expect(stream.diagnostics['completedAssetReads'], 6);
      expect(stream.diagnostics['bufferedFrames'], 3);
      for (var i = 0; i < 20; i++) {
        await stream.idle;
        final value = stream.take(i)!;
        expect(value.index, i);
        expect(value.pixels, pixels);
        expect(() => value.pixels[0] = 0, throwsUnsupportedError);
      }
      await stream.idle;
      expect(stream.diagnostics['peakBufferedFrames'], lessThanOrEqualTo(3));
      expect(stream.diagnostics['peakBufferedBytes'], lessThanOrEqualTo(36));
      expect(stream.diagnostics['completedAssetReads'], 40);
      stream.dispose();
      expect(stream.diagnostics['bufferedBytes'], 0);
    },
  );
  test(
    'a later hash mismatch fails closed without substituting cached pixels',
    () async {
      final bundle = await load();
      final stream = SimulationFrameStream(
        sequence: bundle.sequences.single,
        read: (asset, limit) => bundle.readAsset(asset, maximumBytes: limit),
      );
      await stream.prepare();
      await File('${folder.path}/pixels').writeAsBytes([0, 0, 0, 0, 0, 0]);
      stream.take(0);
      await stream.idle;
      expect(stream.failure, isNotNull);
      expect(stream.take(1), isNull);
      final timing = stream.diagnostics['verifiedReadTiming'] as Map;
      expect((timing['model'] as Map)['attempts'], 4);
      expect((timing['model'] as Map)['completed'], 3);
      stream.dispose();
    },
  );

  test(
    'preview decimation preserves every verified model input in order',
    () async {
      row['previewEveryFrames'] = 5;
      final bundle = await load();
      final stream = SimulationFrameStream(
        sequence: bundle.sequences.single,
        read: (asset, limit) => bundle.readAsset(asset, maximumBytes: limit),
      );
      await stream.prepare();
      for (var i = 0; i < 20; i++) {
        await stream.idle;
        final value = stream.take(i)!;
        expect(value.pixels, pixels);
        expect(value.preview != null, i % 5 == 0);
        expect(value.modelReadUs, greaterThanOrEqualTo(0));
        expect(value.bufferResidenceUs, greaterThanOrEqualTo(0));
        if (i % 5 != 0) expect(value.previewReadUs, 0);
      }
      await stream.idle;
      expect(stream.diagnostics['completedAssetReads'], 24);
      expect(stream.diagnostics['completedPreviewReads'], 4);
      final timing = stream.diagnostics['verifiedReadTiming'] as Map;
      expect((timing['model'] as Map)['completed'], 20);
      expect((timing['preview'] as Map)['completed'], 4);
      stream.dispose();
      for (final value in [0, 16, '5']) {
        row['previewEveryFrames'] = value;
        await expectLater(load(), throwsFormatException);
      }
    },
  );
  test(
    'disposal during an outstanding read discards its eventual bytes',
    () async {
      final bundle = await load();
      final barrier = Completer<Uint8List>();
      var calls = 0;
      final stream = SimulationFrameStream(
        sequence: bundle.sequences.single,
        read: (a, l) {
          calls++;
          return barrier.future;
        },
      );
      final preparing = stream.prepare();
      expect(stream.diagnostics['pendingAssetReads'], 1);
      stream.dispose();
      barrier.complete(pixels);
      await preparing;
      await stream.idle;
      expect(calls, 1);
      expect(stream.diagnostics['pendingAssetReads'], 0);
      expect(stream.diagnostics['bufferedBytes'], 0);
      final timing = stream.diagnostics['verifiedReadTiming'] as Map;
      expect((timing['model'] as Map)['completed'], 1);
      expect((timing['preview'] as Map)['attempts'], 0);
      expect(stream.take(0), isNull);
    },
  );
  test(
    'wrong I420 size and oversized asset never become a usable frame',
    () async {
      final bundle = await load();
      for (final bytes in [
        Uint8List(5),
        Uint8List(SimulationFrameStream.maximumBytes + 1),
      ]) {
        final stream = SimulationFrameStream(
          sequence: bundle.sequences.single,
          read: (a, l) async => bytes,
        );
        await expectLater(stream.prepare(), throwsStateError);
        expect(stream.take(0), isNull);
        stream.dispose();
      }
    },
  );
  if (simulationBuild) {
    test(
      'preview notifications do not multiply with model frame cadence',
      () async {
        row['previewEveryFrames'] = 5;
        final bundle = await load();
        final session = SimulationSession(
          bundle: bundle,
          sequence: bundle.sequences.single,
          outputPath: '${folder.path}/preview-cadence.json',
        );
        await session.prepare();
        var notifications = 0;
        session.addListener(() => notifications++);
        final delivered = <SimulationImage>[];
        session.start((frame) async => delivered.add(frame));
        await session.finished.timeout(const Duration(seconds: 5));
        await session.waitForQuiescence();
        expect(
          delivered.map((f) => f.sourceFrameId),
          List.generate(20, (i) => i + 1),
        );
        expect(
          delivered.last.capturedAt
              .difference(delivered.first.capturedAt)
              .inMicroseconds,
          760000,
        );
        expect(session.diagnostics['previewNotifications'], 4);
        expect(
          notifications,
          5,
        ); // Four previews and the separate input-ended state.
        final timing = session.diagnostics['callbackInvocationTiming'] as Map;
        expect(timing['count'], 20);
        await session.writeReport();
        final receipt =
            jsonDecode(await File(session.outputPath).readAsString()) as Map;
        final events = (receipt['events'] as List).cast<Map>();
        final frames = events
            .where((e) => e['type'] == 'frame_delivered')
            .toList();
        expect(frames.length, 20);
        expect(frames.where((e) => e['previewUpdated'] == true).length, 4);
        expect(frames.every((e) => (e['bufferResidenceUs'] as int) >= 0), true);
        session.dispose();
      },
    );
    test(
      'streamed playback retains age through pause and drains disposal',
      () async {
        row['previewEveryFrames'] = 5;
        final bundle = await load();
        final session = SimulationSession(
          bundle: bundle,
          sequence: bundle.sequences.single,
          outputPath: '${folder.path}/receipt.json',
        );
        await session.prepare();
        final delivered = <SimulationImage>[];
        Future<void> onFrame(SimulationImage frame) async {
          delivered.add(frame);
        }

        session.start(onFrame);
        session.pause();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        session.start(onFrame);
        await session.finished.timeout(const Duration(seconds: 5));
        expect(
          delivered.map((v) => v.sourceFrameId),
          List.generate(20, (i) => i + 1),
        );
        expect(
          delivered.last.capturedAt
              .difference(delivered.first.capturedAt)
              .inMicroseconds,
          760000,
        );
        expect(session.diagnostics['preloadedBytes'], 0);
        session.dispose();
        await session.waitForQuiescence();
        expect(session.diagnostics['activeFrameCallbacks'], 0);
        expect((session.diagnostics['stream'] as Map)['bufferedBytes'], 0);
        expect((session.diagnostics['stream'] as Map)['pendingAssetReads'], 0);
      },
    );
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:bagdar/research/image_quality_observer.dart';
import 'package:bagdar/research/image_quality_observer_v2.dart';
import 'package:bagdar/utils/blur_detector.dart';
import 'package:crypto/crypto.dart';

const frozenPaths = {
  'lib/research/image_quality_observer_v2.dart',
  'lib/research/image_quality_observer.dart',
  'lib/utils/blur_detector.dart',
  'tool/simulation/quality_observer_v2_benchmark.dart',
  'tool/simulation/build_observer_v2_corpus.py',
  'tool/simulation/summarize_observer_v2.py',
  'tool/simulation/quality_protocol_v1.json',
  'tool/simulation/quality_observer_protocol_v1.json',
};

String digest(List<int> bytes) => sha256.convert(bytes).toString();

Future<Map> validateCorpus(Directory root, Directory repository) async {
  final manifest =
      jsonDecode(await File('${root.path}/manifest.json').readAsString())
          as Map;
  final protocol = await File('${root.path}/protocol.json').readAsBytes();
  final frozen = manifest['frozenSources'] as Map;
  if (manifest['schemaVersion'] != 2 ||
      manifest['promotionAllowed'] != false ||
      !{'development', 'holdout'}.contains(manifest['split']) ||
      digest(protocol) != manifest['protocolSha256'] ||
      frozen.keys.toSet().difference(frozenPaths).isNotEmpty ||
      frozenPaths.difference(frozen.keys.cast<String>().toSet()).isNotEmpty ||
      (manifest['images'] as List).isEmpty) {
    throw const FormatException('Invalid v2 corpus/freeze');
  }
  for (final path in frozenPaths) {
    final live = await File('${repository.path}/$path').readAsBytes();
    final snapshot = await File('${root.path}/frozen/$path').readAsBytes();
    if (digest(live) != frozen[path] || digest(snapshot) != frozen[path]) {
      throw FormatException('Source changed after freeze: $path');
    }
  }
  final ids = <String>{};
  for (final row in manifest['images'] as List) {
    final id = row['id'] as String, asset = row['asset'] as Map;
    final path = asset['path'] as String;
    final w = row['width'] as int, h = row['height'] as int;
    final stride = row['rowStride'] as int;
    if (!ids.add(id) ||
        w < 32 ||
        h < 32 ||
        w > 1280 ||
        h > 1280 ||
        stride < w ||
        stride > 2048 ||
        path.contains('..') ||
        path.contains('\\') ||
        path.contains(':') ||
        path.startsWith('/')) {
      throw const FormatException('Invalid image identity/layout/path');
    }
    final file = File('${root.path}/$path');
    final resolved = await file.resolveSymbolicLinks();
    if (!resolved.startsWith('${root.path}${Platform.pathSeparator}')) {
      throw const FormatException('Image path escaped corpus');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length != stride * h || digest(bytes) != asset['sha256']) {
      throw FormatException('Changed pixels: $id');
    }
  }
  return manifest;
}

Future<void> main(List<String> args) async {
  if (args.length != 1) throw ArgumentError('Pass a fresh v2 corpus directory');
  final root = Directory(await Directory(args.single).resolveSymbolicLinks());
  final target = File('${root.path}/results.json');
  final attempt = File('${root.path}/attempt.json');
  final partial = File('${root.path}/partial-results.jsonl');
  if (await target.exists() ||
      await attempt.exists() ||
      await partial.exists()) {
    throw StateError('Preserve first scoring attempt, including failures');
  }
  final repository = Directory.fromUri(Platform.script.resolve('../../'));
  final manifest = await validateCorpus(root, repository);
  final manifestHash = digest(
    await File('${root.path}/manifest.json').readAsBytes(),
  );
  final identity = {
    'schemaVersion': 2,
    'promotionAllowed': false,
    'manifestSha256': manifestHash,
    'frozenSources': manifest['frozenSources'],
    'protocolSha256': manifest['protocolSha256'],
    'runtime': Platform.version,
    'timingScope':
        'One desktop Dart/JIT observation per image, allocation and cold/JIT effects included, IO excluded; not Android latency',
  };
  await attempt.writeAsString(
    jsonEncode({
      ...identity,
      'startedUtc': DateTime.now().toUtc().toIso8601String(),
    }),
  );
  final sink = partial.openWrite();
  final rows = <Map<String, Object?>>[];
  try {
    for (final row in manifest['images'] as List) {
      final bytes = await File(
        '${root.path}/${row['asset']['path']}',
      ).readAsBytes();
      if (digest(bytes) != row['asset']['sha256']) {
        throw const FormatException('Pixels changed during evaluation');
      }
      final w = row['width'] as int, h = row['height'] as int;
      final stride = row['rowStride'] as int;
      final score = BlurDetector.sharpnessScore(
        bytes,
        width: w,
        height: h,
        rowStride: stride,
      );
      final dense = BlurDetector.sharpnessScore(
        bytes,
        width: w,
        height: h,
        rowStride: stride,
        stride: 1,
      );
      final timer = Stopwatch()..start();
      final v1 = const ImageQualityObserver().observe(
        bytes,
        width: w,
        height: h,
        rowStride: stride,
      );
      timer.stop();
      final v1Us = timer.elapsedMicroseconds;
      timer.reset();
      timer.start();
      final v2 = const ImageQualityObserverV2().observe(
        bytes,
        width: w,
        height: h,
        rowStride: stride,
      );
      timer.stop();
      final item = <String, Object?>{
        'input': row,
        'productionScore': score,
        'productionRejected': BlurDetector.isBlurry(score),
        'denseRejected': BlurDetector.isBlurry(dense),
        'v1': v1.toJson(),
        'v2': v2.toJson(),
        'v1ElapsedUs': v1Us,
        'v2ElapsedUs': timer.elapsedMicroseconds,
      };
      rows.add(item);
      sink.writeln(jsonEncode(item));
      if (rows.length % 100 == 0) {
        await sink.flush();
        stdout.writeln(
          'V2_PROGRESS ${rows.length}/${(manifest['images'] as List).length}',
        );
      }
    }
    await sink.flush();
    // Verify source and every input again before committing a complete result.
    await validateCorpus(root, repository);
    if (digest(await File('${root.path}/manifest.json').readAsBytes()) !=
        manifestHash) {
      throw const FormatException('Manifest changed during evaluation');
    }
    await target.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert({...identity, 'images': rows})}\n',
    );
  } finally {
    await sink.close();
  }
  stdout.writeln('V2_RESULT ${rows.length} images; ${target.path}');
}

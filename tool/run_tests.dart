// Runs the Flutter test suite faster than a plain `flutter test`.
//
//   dart run tool/run_tests.dart          quick: everything except the slow
//                                          replay and benchmark files
//   dart run tool/run_tests.dart --full   every test file, slowest first
//   dart run tool/run_tests.dart --list   show the plan without running it
//
// Why a plain run is slow: `flutter test` compiles test files one at a time,
// about 1.5 s each, and a few replay files run for minutes. Started in
// alphabetical order, the longest replay begins late and finishes last.
//
// This script compiles the ordinary files into a few bundles under
// .dart_tool/, so the compiler runs a handful of times instead of 250.
// Files in one bundle share one test process: state that one file leaves
// behind (a singleton, the app language) can reach the next file. A file
// that fails in a bundle is therefore run again in its own process before
// the failure counts. Full mode adds the slow files, each in its own
// process and started first. For recorded verification, plain
// `flutter test` (one process per file) remains the reference.
//
// Other arguments, such as --dart-define=..., --name=... or --reporter=...,
// are passed on to `flutter test`. To run particular files, call
// `flutter test <file>` directly.

import 'dart:convert';
import 'dart:io';

/// Replay, benchmark and experiment files whose tests take more than about
/// 5 s, slowest first (seconds measured 2026-12-08 in a parallel run on a
/// 6-core laptop). Quick mode leaves them out; full mode starts them before
/// everything else. When a new replay or benchmark test is that slow, add it
/// here. Widget and accessibility tests stay in quick mode even when slow,
/// because they cover the screens people change most.
const slowTests = <String>[
  'test/camera_visible_passage_replay_test.dart', // 304
  'test/camera_track_passage_replay_test.dart', // 94
  'test/camera_track_passage_development_test.dart', // 93
  'test/camera_processing_parity_test.dart', // 91
  'test/camera_scale_motion_replay_test.dart', // 89
  'test/camera_visible_passage_recovery_test.dart', // 86
  'test/camera_metric_motion_replay_test.dart', // 80
  'test/single_camera_minimal_scan_experiment_test.dart', // 79
  'test/blender_scan_complete_replay_test.dart', // 78
  'test/camera_temporal_passage_replay_test.dart', // 77
  'test/camera_processing_age_replay_test.dart', // 68
  'test/blender_visible_body_replay_test.dart', // 61
  'test/camera_scale_motion_development_test.dart', // 54
  'test/camera_typed_scan_replay_test.dart', // 51
  'test/blender_scan_coverage_replay_test.dart', // 48
  'test/single_camera_fresh_scan_experiment_test.dart', // 44
  'test/camera_scalar_scan_replay_test.dart', // 42
  'test/camera_indexed_scan_replay_test.dart', // 35
  'test/camera_metric_motion_development_test.dart', // 35
  'test/volume_authority_history_test.dart', // 32
  'test/camera_temporal_passage_development_test.dart', // 30
  'test/camera_passage_clearance_source_test.dart', // 26
  'test/blender_paired_scene_shadow_replay_test.dart', // 21
  'test/blender_paired_scene_correction_replay_test.dart', // 21
  'test/camera_fast_motion_packed_shadow_replay_test.dart', // 20
  'test/camera_fast_motion_shadow_replay_test.dart', // 17
  'test/camera_fast_motion_load_shadow_replay_test.dart', // 14
  'test/camera_scale_metric_motion_test.dart', // 13
  'test/depth_anything_shadow_bakeoff_test.dart', // 9
  'test/single_camera_observability_experiment_test.dart', // 9
  'test/path_clear_stop_diagnosis_test.dart', // 7
];

/// Files that quick mode still runs in their own process, because sharing a
/// process with other files changes their result. Add a file here when it
/// passes under `flutter test <file>` but fails in a bundle.
const ownProcessTests = <String>[
  // Pumps the whole app inside a fake clock, which starts a FieldLogger
  // session whose file I/O never completes. The singleton then queues every
  // later startSession/stopSession behind it, so later files hang.
  'test/bagdar_product_flow_test.dart',
  // Needs a FieldLogger singleton that no other test has used.
  'test/field_logger_test.dart',
  // Expect the app language and speech state of a fresh process; other
  // files switch the language and leave it switched.
  'test/fall_countdown_cancel_test.dart',
  'test/feedback_output_integration_test.dart',
  'test/inspection_scene_status_test.dart',
  'test/onboarding_native_speech_test.dart',
];

const bundleDirectory = '.dart_tool/bagdar_test_bundles';

const usage = '''
Usage: dart run tool/run_tests.dart [--full] [--list] [-j N] [flutter test options]

  (no flag)  Every test file except the slow replay and benchmark files,
             compiled together into a few bundles.
  --full     Every test file: the slow ones first, each in its own
             process, and the rest bundled as above.
  --list     Print which files would run, and how, then stop.
  -j N       Number of test processes at once (default: half the CPU
             threads, as in `flutter test`).

Other options are passed to `flutter test`, for example
--dart-define=BAGDAR_RC=true or --name=onboarding.''';

Future<void> main(List<String> args) async {
  var full = false;
  var listOnly = false;
  int? jobs;
  final passThrough = <String>[];
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    String? jobsText;
    if (arg == '--full') {
      full = true;
    } else if (arg == '--list') {
      listOnly = true;
    } else if (arg == '-h' || arg == '--help') {
      stdout.writeln(usage);
      return;
    } else if (arg == '-j' || arg == '--concurrency') {
      jobsText = i + 1 < args.length ? args[++i] : '';
    } else if (arg.startsWith('--concurrency=')) {
      jobsText = arg.substring('--concurrency='.length);
    } else if (arg.startsWith('-j')) {
      jobsText = arg.substring(2);
    } else if (arg.endsWith('.dart')) {
      _fail('To run particular files, use: flutter test $arg');
    } else {
      passThrough.add(arg);
    }
    if (jobsText != null) {
      jobs = int.tryParse(jobsText);
      if (jobs == null || jobs < 1) {
        _fail('-j needs a whole number above zero, not "$jobsText".');
      }
    }
  }

  if (!File('pubspec.yaml').existsSync() || !Directory('test').existsSync()) {
    _fail('Run this from the repository root.');
  }
  final processes = jobs ?? (Platform.numberOfProcessors ~/ 2).clamp(1, 64);

  final allTests =
      Directory('test')
          .listSync(recursive: true)
          .whereType<File>()
          .map((file) => file.path.replaceAll(r'\', '/'))
          .where((path) => path.endsWith('_test.dart'))
          .toList()
        ..sort();
  final present = allTests.toSet();
  for (final path in slowTests) {
    if (!present.contains(path)) {
      stderr.writeln('note: $path is listed as slow but does not exist.');
    }
  }
  for (final path in ownProcessTests) {
    if (!present.contains(path)) {
      stderr.writeln('note: $path is listed to run alone but does not exist.');
    }
  }
  final slow = slowTests.where(present.contains).toList();
  final slowSet = slow.toSet();
  final fast = allTests.where((path) => !slowSet.contains(path)).toList();
  final alone = ownProcessTests.where(fast.contains).toList();
  final bundled = fast.where((path) => !alone.contains(path)).toList();

  // Passing every file separately would also exceed the Windows command
  // line limit (8191 characters), so both modes bundle the ordinary files.
  final bundles = _splitIntoBundles(bundled, processes);
  final targets = [
    if (full) ...slow,
    ...alone,
    ...listOnly ? bundles.keys : _writeBundles(bundles),
  ];
  stdout.writeln(
    full
        ? 'Full run: all ${allTests.length} test files. The ${slow.length} '
              'slow files start first, each in its own process; '
              '${bundled.length} others run in ${bundles.length} bundles.'
        : 'Quick run: ${fast.length} test files, ${bundled.length} of them '
              'in ${bundles.length} bundles. Left out ${slow.length} slow '
              'files; add --full to run them.',
  );
  if (listOnly) {
    if (full) _printFiles('Slow, started first, own process each:', slow);
    _printFiles('Own process each:', alone);
    bundles.forEach((name, files) => _printFiles(name, files));
    if (!full) _printFiles('Left out:', slow);
    return;
  }

  // Results are recorded so that a failure inside a bundle can be checked
  // again in the file's own process (unless the caller already asked for a
  // file reporter: flutter test takes only one).
  const resultsPath = '$bundleDirectory/results.json';
  final recheck = !passThrough.any((arg) => arg.startsWith('--file-reporter'));
  final stopwatch = Stopwatch()..start();
  var code = await _flutterTest([
    '--concurrency=$processes',
    if (recheck) '--file-reporter=json:$resultsPath',
    ...passThrough,
    ...targets,
  ]);

  if (code != 0 && recheck) {
    final failures = _readFailures(resultsPath, bundled.toSet());
    final suspects = failures?.bundledFiles ?? const <String>[];
    if (suspects.length > 50) {
      stdout.writeln(
        '\n${suspects.length} bundled files have failures, too many to '
        'run again one by one. Use flutter test to check them in isolation.',
      );
    } else if (failures != null && suspects.isNotEmpty) {
      stdout.writeln(
        '\nRunning again, each in its own process, the '
        '${suspects.length} bundled file(s) with failures:',
      );
      for (final file in suspects) {
        stdout.writeln('  $file');
      }
      final recheckCode = await _flutterTest([
        '--concurrency=$processes',
        ...passThrough,
        ...suspects,
      ]);
      // A failure outside the bundles stands whatever the recheck shows.
      if (!failures.elsewhere) code = recheckCode;
      if (recheckCode == 0) {
        stdout.writeln(
          '\nThey pass on their own, so they failed only because '
          'another file in the same bundle changed shared state'
          '${failures.elsewhere ? '' : '; the run counts as passed'}. '
          'Add these files to ownProcessTests in tool/run_tests.dart:',
        );
        for (final file in suspects) {
          stdout.writeln("  '$file',");
        }
      }
    }
  }

  final seconds = stopwatch.elapsed.inSeconds;
  stdout.writeln(
    '\n${full ? 'Full' : 'Quick'} run finished in '
    '${seconds ~/ 60} min ${seconds % 60} s with exit code $code.',
  );
  exit(code);
}

void _printFiles(String heading, List<String> files) {
  stdout.writeln('\n$heading (${files.length})');
  for (final file in files) {
    stdout.writeln('  $file');
  }
}

Future<int> _flutterTest(List<String> args) async {
  final process = await Process.start(
    'flutter',
    ['test', '--no-pub', ...args],
    mode: ProcessStartMode.inheritStdio,
    runInShell: Platform.isWindows,
  );
  return process.exitCode;
}

/// Reads the JSON results: which bundled files had a failing test, and
/// whether anything failed outside the bundles. Returns null when a bundle
/// failure cannot be traced to one file, such as a bundle that did not
/// compile, so that the run is reported as it is.
({List<String> bundledFiles, bool elsewhere})? _readFailures(
  String resultsPath,
  Set<String> bundled,
) {
  final results = File(resultsPath);
  if (!results.existsSync()) return null;
  final suitePaths = <int, String>{};
  final tests = <int, ({int suite, String name})>{};
  final failed = <String>{};
  var elsewhere = false;
  for (final line in results.readAsLinesSync()) {
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      continue;
    }
    if (decoded is! Map<String, dynamic>) continue;
    switch (decoded['type']) {
      case 'suite':
        final suite = decoded['suite'] as Map<String, dynamic>;
        suitePaths[suite['id'] as int] = suite['path'] as String;
      case 'testStart':
        final test = decoded['test'] as Map<String, dynamic>;
        tests[test['id'] as int] = (
          suite: test['suiteID'] as int,
          name: test['name'] as String,
        );
      case 'testDone':
        if (decoded['result'] == 'success') continue;
        final test = tests[decoded['testID'] as int];
        if (test == null) return null;
        final suitePath = suitePaths[test.suite]?.replaceAll(r'\', '/') ?? '';
        if (!suitePath.contains(bundleDirectory)) {
          elsewhere = true;
          continue;
        }
        final file = 'test/${test.name.split(' ').first}';
        if (!bundled.contains(file)) return null;
        failed.add(file);
    }
  }
  return (bundledFiles: failed.toList()..sort(), elsewhere: elsewhere);
}

/// Deals the files out in turn, so neighbouring files, which tend to be
/// similar in size, land in different bundles.
Map<String, List<String>> _splitIntoBundles(List<String> files, int count) {
  final bundleCount = count.clamp(1, files.isEmpty ? 1 : files.length);
  final bundles = <String, List<String>>{
    for (var i = 0; i < bundleCount; i++)
      '$bundleDirectory/bundle_${i + 1}_test.dart': <String>[],
  };
  final names = bundles.keys.toList();
  for (var i = 0; i < files.length; i++) {
    bundles[names[i % bundleCount]]!.add(files[i]);
  }
  return bundles;
}

/// Writes one Dart file per bundle that runs each test file's `main` inside
/// a group named after that file, and returns the bundle paths.
List<String> _writeBundles(Map<String, List<String>> bundles) {
  final directory = Directory(bundleDirectory);
  if (directory.existsSync()) directory.deleteSync(recursive: true);
  directory.createSync(recursive: true);
  bundles.forEach((path, files) {
    final source = StringBuffer()
      ..writeln('// Generated by tool/run_tests.dart for one quick run.')
      ..writeln('// Do not edit; it is rewritten on every run.')
      ..writeln()
      ..writeln("import 'package:flutter_test/flutter_test.dart';")
      ..writeln();
    for (var i = 0; i < files.length; i++) {
      source.writeln("import '../../${files[i]}' as t$i;");
    }
    source
      ..writeln()
      ..writeln('void main() {');
    for (var i = 0; i < files.length; i++) {
      final name = files[i].substring('test/'.length);
      source.writeln("  group('$name', t$i.main);");
    }
    source.writeln('}');
    File(path).writeAsStringSync(source.toString());
  });
  return bundles.keys.toList();
}

Never _fail(String message) {
  stderr.writeln(message);
  stderr.writeln();
  stderr.writeln(usage);
  exit(64);
}

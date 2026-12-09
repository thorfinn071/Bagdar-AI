// Runs the app replay over every exported walk and writes the event log.
//
//     python -B tool/app_replay/export_inputs.py           # once, see README
//     flutter test --no-pub tool/app_replay/app_replay_test.dart
//     python -B tool/app_replay/evaluate.py
//
// Inputs: output/app-replay/inputs, or --dart-define=BAGDAR_APP_REPLAY_INPUTS=<dir>.
// Output: output/app-replay/replay.jsonl, or BAGDAR_APP_REPLAY_OUTPUT.
// BAGDAR_APP_REPLAY_ONLY=<text> replays only walks whose id contains it.
// Missing inputs fail the run; they are never skipped.
// A flutter test outside test/, so the analyzer does not see it as one.
// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/settings_service.dart';

import 'app_replay.dart';

const _inputs = String.fromEnvironment(
  'BAGDAR_APP_REPLAY_INPUTS',
  defaultValue: 'output/app-replay/inputs',
);
const _output = String.fromEnvironment(
  'BAGDAR_APP_REPLAY_OUTPUT',
  defaultValue: 'output/app-replay/replay.jsonl',
);
const _only = String.fromEnvironment('BAGDAR_APP_REPLAY_ONLY');
// The H-07 shadow's IMU sidecars (tool/app_replay/export_imu.py). Without
// this folder the shadow is off and the log says so (`"imu": null` per
// walk); with it, every replayed walk needs its sidecar.
const _imu = String.fromEnvironment(
  'BAGDAR_APP_REPLAY_IMU',
  defaultValue: 'output/app-replay/imu',
);

String _git(List<String> args) {
  final result = Process.runSync('git', args);
  if (result.exitCode != 0) throw StateError('git ${args.join(' ')} failed');
  return (result.stdout as String).trim();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'replay the exported walks through the app',
    () async {
      final inputs = Directory(_inputs);
      expect(
        inputs.existsSync(),
        isTrue,
        reason:
            '$_inputs is missing: run tool/app_replay/export_inputs.py first',
      );
      final files = RecordedWalk.list(inputs);
      expect(files, isNotEmpty, reason: 'no exported walks in $_inputs');

      // The app's default settings, as on a fresh install.
      SharedPreferences.setMockInitialValues({});
      await Settings.instance.init();
      AppStrings.setLanguage(AppLanguage.en);
      final imuDir = Directory(_imu);
      final withImu = imuDir.existsSync();
      final out = File(_output)..parent.createSync(recursive: true);
      final sink = out.openWrite()
        ..writeln(
          jsonEncode({
            'type': 'run',
            'format': 'bagdar-app-replay-log-v1',
            'commit': _git(['rev-parse', 'HEAD']),
            // Uncommitted app changes make the run unreproducible from the
            // commit alone; the report shows this.
            'lib_changes': _git(['status', '--porcelain', '--', 'lib']),
            'inputs': _inputs,
            'imu': withImu ? _imu : null,
            'only': _only,
          }),
        );
      var replayed = 0;
      try {
        for (final file in files) {
          final walk = RecordedWalk.load(file);
          if (_only.isNotEmpty && !walk.id.contains(_only)) continue;
          final started = DateTime.now();
          final spoken = <String, int>{};
          ReplayImu? imu;
          if (withImu) {
            final name = file.path.split(RegExp(r'[\\/]')).last;
            final sidecar = File('$_imu/$name');
            expect(
              sidecar.existsSync(),
              isTrue,
              reason:
                  '${sidecar.path} is missing: run '
                  'tool/app_replay/export_imu.py, or remove $_imu to replay '
                  'without the H-07 shadow',
            );
            imu = ReplayImu.load(sidecar);
          }
          await replayWalk(walk, imu: imu, (event) {
            if (event['type'] == 'output' && event['channel'] == 'speech') {
              final stream = event['stream']! as String;
              spoken[stream] = (spoken[stream] ?? 0) + 1;
            }
            sink.writeln(jsonEncode({'walk': walk.id, ...event}));
          });
          replayed++;
          // ignore: avoid_print
          print(
            '${walk.id}: ${walk.frames.length} frames, spoken: '
            'live ${spoken['live'] ?? 0}, object_sim ${spoken['object_sim'] ?? 0}, '
            '${DateTime.now().difference(started).inMilliseconds} ms',
          );
        }
      } finally {
        await sink.close();
      }
      expect(
        replayed,
        greaterThan(0),
        reason: 'BAGDAR_APP_REPLAY_ONLY matched no walk',
      );
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

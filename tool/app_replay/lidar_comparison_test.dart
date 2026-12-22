// Replay saved pre-arbitration Core alerts and paired LiDAR samples. The
// control must reproduce every dispatch AND simulated output exactly.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bagdar/camera/depth_pipeline_controller.dart';
import 'package:bagdar/models/speech_job.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/utils/alert_filter.dart';
import 'package:bagdar/utils/depth_hazard.dart';

import 'app_replay.dart';
import 'lidar_gate.dart';

const root = String.fromEnvironment(
  'BAGDAR_LIDAR_ROOT',
  defaultValue: 'output/app-lidar',
);
const control = 'output/app-replay/replay.jsonl';
const manifest = 'tool/app_replay/walks.json';
const samples = '$root/samples.json';
const baseline = 'tool/app_replay/baseline.json';

String digest(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();
LidarRow read(String path) =>
    jsonDecode(File(path).readAsStringSync()) as LidarRow;

typedef Cue = ({String key, bool critical, double pan});

Iterable<Cue> cameraCues(LidarRow frame) sync* {
  for (final row in frame['alerts'] as List) {
    final type = DepthHazardType.values.byName(row['type'] as String);
    if (type == DepthHazardType.escalatorRiding) continue;
    final hazard = DepthHazard(
      type: type,
      zone: HazardZone.values.byName(row['zone'] as String),
      midasScore: (row['score'] as num).toDouble(),
      coverage: 0,
    );
    yield (
      key: DepthPipelineController.hazardKeyFor(type),
      critical: row['critical'] as bool,
      pan: hazard.pan,
    );
  }
}

void submit(ReplayFeedbackStack stack, Cue cue, DateTime now) {
  stack.alerts.handleDepthHazard(
    text: S.alert(cue.key),
    speechKey: cue.key,
    priority: cue.critical ? SpeechPriority.critical : SpeechPriority.warning,
    pan: cue.pan,
    category: AlertCategory.obstacleClose,
    now: now,
  );
}

bool isDelivery(LidarRow e) => e['type'] == 'dispatch' || e['type'] == 'output';

Cue metricCue(String key) =>
    (key: key, critical: key == 'hazard_low_obstacle', pan: 0.0);

Future<void> compareWalk(
  LidarRow lidar,
  List<LidarRow> events,
  int generation,
  IOSink sink,
) async {
  final id = lidar['walk'] as String;
  final header = events.first;
  expect(header['type'], 'walk');
  expect(header['sha256'], lidar['sha256']);
  expect(header['inputs']['json'], lidar['meta_sha256']);
  final frames = (lidar['frames'] as List).cast<LidarRow>();
  final clock = ReplayClock();
  final vm = ReplayViewModel();
  final gate = LidarGate()..begin(generation);
  final faster = LidarGate()..begin(generation);
  final reproduced = <LidarRow>[];
  void log(LidarRow e) {
    if (isDelivery(e) && e['stream'] == 'camera') {
      reproduced.add({'walk': id, ...e, 'stream': 'live'});
    }
    sink.writeln(jsonEncode({'walk': id, ...e}));
  }

  final stacks = {
    for (final name in [
      'camera',
      'lidar',
      'combined',
      'path_low',
      'lidar_rgb_rate',
    ])
      name: ReplayFeedbackStack(name, vm, clock, log),
  };
  final depths = {
    for (final e in events.where((e) => e['type'] == 'depth_frame'))
      e['frame']: e,
  };
  expect(depths.length, (frames.length + 1) ~/ 2);
  var index = 0;
  for (final frame in events.where((e) => e['type'] == 'camera_frame')) {
    final t = frame['t_us'] as int;
    clock.now = kReplayEpoch.add(Duration(microseconds: t));
    for (final stack in stacks.values) {
      stack.output.advance();
    }
    // A speech completion can release a queued warning on an RGB-only tick.
    await Future<void>.delayed(Duration.zero);
    final depth = depths[frame['frame']];
    final sample = frames[index++];
    expect(sample['frame'], frame['frame']);
    expect(sample['t_us'], t);
    expect(depth != null, index.isOdd);
    LidarDecision measure(LidarGate g) => g.observe(
      rgb: (
        generation: generation,
        frameId: (frame['frame'] as int) + 1,
        timestampUs: t,
        transformId: 'native-rgb/90',
      ),
      nowUs: t,
      sample: sample,
      depthGeneration: generation,
      rotation: lidar['rotation'] as int,
      tracking: 'unreported',
    );
    final fast = measure(faster);
    log({
      'type': 'rate_decision',
      'frame': frame['frame'],
      't_us': t,
      'reason': fast.reason,
      'metric': fast.key,
      'support_frame': fast.supportFrame,
      'unavailable': fast.unavailable,
    });
    if (fast.key != null) {
      submit(stacks['lidar_rgb_rate']!, metricCue(fast.key!), clock.now);
      await Future<void>.delayed(Duration.zero);
    }
    if (depth == null) continue;
    expect(depth['t_us'], t);
    final decision = measure(gate);
    final cues = cameraCues(depth).toList();
    final key = decision.key;
    final addLow =
        cues.isEmpty &&
        key == 'hazard_low_obstacle' &&
        sample['low_in_travel'] == true;
    log({
      'type': 'decision',
      'frame': frame['frame'],
      't_us': t,
      'reason': decision.reason,
      'unavailable': decision.unavailable,
      'support_frame': decision.supportFrame,
      'metric': key,
      'path_low_added': addLow,
      'camera': [for (final cue in cues) cue.key],
      'combined_source': cues.isNotEmpty
          ? 'camera'
          : (key == null ? null : 'lidar'),
    });
    for (final cue in cues) {
      submit(stacks['camera']!, cue, clock.now);
      submit(stacks['combined']!, cue, clock.now);
      submit(stacks['path_low']!, cue, clock.now);
    }
    if (key != null) {
      final metric = metricCue(key);
      submit(stacks['lidar']!, metric, clock.now);
      // A simple additive candidate. Keep all current Core cues and avoid
      // issuing a second description of the same frame.
      if (cues.isEmpty) submit(stacks['combined']!, metric, clock.now);
      if (addLow) submit(stacks['path_low']!, metric, clock.now);
    }
    // Drain feedback callbacks without advancing simulated capture time.
    if (key != null || cues.isNotEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
  }
  expect(index, frames.length);
  clock.now = clock.now.add(kSpeechDuration);
  for (final stack in stacks.values) {
    stack.output.advance();
  }
  await Future<void>.delayed(Duration.zero);
  for (final stack in stacks.values) {
    stack.traces().forEach(log);
  }
  expect(
    reproduced,
    events.where((e) => e['stream'] == 'live' && isDelivery(e)).toList(),
    reason: '$id: output differs from the full Core replay',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'compare camera, LiDAR, combined and diagnostic streams on dev walks',
    () async {
      // This flutter test lives under tool/ alongside the other app replays.
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({});
      await Settings.instance.init();
      AppStrings.setLanguage(AppLanguage.en);
      final packet = read(samples);
      expect(packet['format'], 'bagdar-lidar-samples-v1');
      expect(packet['manifest_sha256'], digest(manifest));
      expect(packet['tracking'], 'unreported');
      expect(packet['depth_clock'], 'indexed_odometry');
      final walks = (read(manifest)['walks'] as List).cast<LidarRow>();
      final measured = (packet['walks'] as List).cast<LidarRow>();
      expect(measured.length, walks.length);
      final byWalk = <String, List<LidarRow>>{};
      for (final line in File(control).readAsLinesSync()) {
        final e = jsonDecode(line) as LidarRow;
        if (e['type'] == 'run') continue;
        byWalk.putIfAbsent(e['walk'] as String, () => []).add(e);
      }
      expect(byWalk.keys.toSet(), walks.map((w) => w['id']).toSet());
      final out = File('$root/comparison.jsonl').openWrite();
      try {
        out.writeln(
          jsonEncode({
            'type': 'comparison',
            'control': digest(control),
            'samples': digest(samples),
            'baseline': digest(baseline),
          }),
        );
        for (final (i, walk) in walks.indexed) {
          expect(walk['split'], 'dev');
          expect(measured[i]['walk'], walk['id']);
          expect(measured[i]['sha256'], walk['sha256']);
          await compareWalk(measured[i], byWalk[walk['id']]!, i + 1, out);
        }
        out.writeln(jsonEncode({'type': 'completed', 'walks': walks.length}));
      } finally {
        await out.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

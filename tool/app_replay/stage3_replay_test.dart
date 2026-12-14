// Replay Stage 2 unchanged alongside the chair and repetition experiments.
import 'dart:convert';
import 'dart:io';

import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_replay.dart';
import 'lidar_comparison_test.dart' as base;
import 'lidar_gate.dart';
import 'stage3_policy.dart';

const folder = 'output/app-lidar-stage3';
const featuresFile = '$folder/features.json';
const reference = '${base.root}/comparison.jsonl';
const variants = {
  'stage3': ReminderPolicy.original,
  'continuous_lane': ReminderPolicy.continuousLane,
  'chair_only': ReminderPolicy.chairOnly,
};
final streams = ['path_low', 'travel_chair', 'aligned_chair', ...variants.keys];

Future<void> replay(
  String id,
  List<LidarRow> features,
  List<LidarRow> samples,
  List<LidarRow> rows,
  List<LidarRow> camera,
  IOSink out,
) async {
  final clock = ReplayClock();
  final vm = ReplayViewModel();
  final filters = variants.map(
    (name, policy) => MapEntry(name, ReminderFilter(policy)),
  );
  final motion = ChairPair(requireOptical: false),
      aligned = ChairPair(requireOptical: true);
  final reproduced = <LidarRow>[];
  final requests = <(String, String), (RepeatGuard, Response)>{};
  void log(LidarRow event) {
    final e = {'walk': id, ...event};
    if (base.isDelivery(event) && event['stream'] == 'path_low') {
      reproduced.add(e);
    }
    if (event['type'] == 'output' && event['channel'] == 'speech') {
      final entry =
          requests[(event['stream'] as String, event['action_id'] as String)];
      if (entry != null) entry.$1.speechStarted(event['t_us'] as int, entry.$2);
    }
    out.writeln(jsonEncode(e));
  }

  final stacks = {
    for (final stream in streams)
      stream: ReplayFeedbackStack(stream, vm, clock, log),
  };
  final depth = {
    for (final e in rows.where((e) => e['type'] == 'decision')) e['frame']: e,
  };
  final rates = rows.where((e) => e['type'] == 'rate_decision').toList();
  final alerts = {
    for (final e in camera.where((e) => e['type'] == 'depth_frame'))
      e['frame']: e,
  };
  expect(features.length, samples.length);
  expect(rates.length, samples.length);
  expect(alerts.length, depth.length);
  for (final (i, feature) in features.indexed) {
    final sample = samples[i], frame = feature['frame'] as int;
    final t = feature['t_us'] as int;
    expect([sample['frame'], sample['t_us']], [frame, t]);
    expect([rates[i]['frame'], rates[i]['t_us']], [frame, t]);
    clock.now = kReplayEpoch.add(Duration(microseconds: t));
    requests.clear();
    for (final stack in stacks.values) {
      stack.output.advance();
    }
    await Future<void>.delayed(Duration.zero);
    final loose = motion.observe(feature, rates[i]);
    final chair = aligned.observe(feature, rates[i]);
    for (final filter in filters.values) {
      filter.chair.observe(t, chair);
    }
    final d = depth[frame];
    final primary = <Response>[];
    if (d != null) {
      expect(d['t_us'], t);
      final list = base.cameraCues(alerts[frame]!).toList();
      expect(list.map((c) => c.key).toList(), d['camera']);
      primary.addAll(list);
      if (d['path_low_added'] == true) {
        primary.add(base.metricCue('hazard_low_obstacle'));
      }
      final patch = sample['low_xzr'] as List?;
      final usable =
          d['reason'] == 'lowPair' &&
          feature['floor_cells'] >= 8 &&
          patch != null;
      final point = usable ? measuredPoint(patch, patch[2]) : null;
      for (final filter in filters.values) {
        filter.lowTick(t, point, inLane: sample['low_in_travel'] == true);
      }
    }
    for (final stream in streams) {
      final cues = [...primary];
      final hasChair = stream == 'travel_chair' ? loose != null : chair != null;
      final supplement = stream != 'path_low' && primary.isEmpty && hasChair;
      if (supplement) cues.add(base.metricCue('generic_obstacle_ahead'));
      for (final cue in cues) {
        final guard = filters[stream]?.guard(
          cue,
          chairAdded: supplement,
          singleLowInLane:
              primary.length == 1 && sample['low_in_travel'] == true,
        );
        final skip = guard?.redundant(t, cue) ?? false;
        final source = supplement
            ? 'chair'
            : d?['path_low_added'] == true
            ? 'low'
            : 'core';
        log({
          'type': 'request',
          'stream': stream,
          't_us': t,
          'frame': frame,
          'key': cue.key,
          'critical': cue.critical,
          'pan': cue.pan,
          'source': source,
          'repeat': skip,
        });
        if (skip) continue;
        if (guard != null) {
          // Only acknowledge this exact cue if its simulated speech starts on this tick.
          final side = cue.pan < -.25
              ? 'left'
              : cue.pan > .25
              ? 'right'
              : 'ahead';
          final action =
              'depth:${cue.key}:$side:${clock.now.microsecondsSinceEpoch}';
          requests[(stream, action)] = (guard, cue);
        }
        base.submit(stacks[stream]!, cue, clock.now);
      }
    }
    if (primary.isNotEmpty || loose != null || chair != null) {
      await Future<void>.delayed(Duration.zero);
    }
  }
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
    rows.where((e) => base.isDelivery(e) && e['stream'] == 'path_low').toList(),
    reason: '$id: stage 2 changed',
  );
  log({'type': 'end_walk', 'frames': features.length});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'stage 3 with exact Stage 2 output control',
    () async {
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({});
      await Settings.instance.init();
      AppStrings.setLanguage(AppLanguage.en);
      final data = base.read(featuresFile);
      final packet = base.read(base.samples);
      expect(data['samples'], base.digest(base.samples));
      expect(data['export'], base.digest('tool/app_replay/stage3_features.py'));
      expect(packet['manifest_sha256'], base.digest(base.manifest));
      final walks = (base.read(base.manifest)['walks'] as List)
          .cast<LidarRow>();
      final inputs = (packet['walks'] as List).cast<LidarRow>();
      expect(inputs.length, walks.length);
      final comparisons = File(
        reference,
      ).readAsLinesSync().map((s) => jsonDecode(s) as LidarRow).toList();
      expect(comparisons.first['samples'], data['samples']);
      expect(comparisons.first['control'], base.digest(base.control));
      expect(comparisons.last, {'type': 'completed', 'walks': walks.length});
      final frames = File(
        base.control,
      ).readAsLinesSync().map((s) => jsonDecode(s) as LidarRow).toList();
      final out = File('$folder/replay.jsonl').openWrite();
      try {
        out.writeln(
          jsonEncode({
            'type': 'run',
            'reference': base.digest(reference),
            'features': base.digest(featuresFile),
            'policy': base.digest('tool/app_replay/stage3_policy.dart'),
            'runner': base.digest('tool/app_replay/stage3_replay_test.dart'),
          }),
        );
        for (final (i, w) in walks.indexed) {
          final id = w['id'] as String;
          expect(w['split'], 'dev');
          expect(inputs[i]['sha256'], w['sha256']);
          expect(inputs[i]['walk'], id);
          await replay(
            id,
            (data['walks'][id] as List).cast<LidarRow>(),
            (inputs[i]['frames'] as List).cast<LidarRow>(),
            comparisons.where((e) => e['walk'] == id).toList(),
            frames.where((e) => e['walk'] == id).toList(),
            out,
          );
        }
        out.writeln(jsonEncode({'type': 'completed', 'walks': walks.length}));
      } finally {
        await out.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

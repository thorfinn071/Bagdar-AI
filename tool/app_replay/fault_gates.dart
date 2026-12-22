// Rerun both Stage 2 LiDAR gates on the depth each fault schedule admitted.
// Development replay only. A skipped tick never reaches either gate.
import 'dart:convert';
import 'dart:io';

import 'lidar_gate.dart';

const skip = -2, invalid = -1;

Map<String, Object?> encode(LidarDecision d) => {
  'reason': d.reason,
  'metric': d.key,
  'support_frame': d.supportFrame,
  'unavailable': d.unavailable,
};

Future<void> main() async {
  final walks = jsonDecode(await stdin.transform(utf8.decoder).join()) as List;
  final result = [];
  for (final walk in walks) {
    final samples = (walk['samples'] as List).cast<Map<String, dynamic>>();
    final rotation = walk['rotation'] as int;
    final runs = [];
    for (final costs in (walk['schedules'] as List).cast<List>()) {
      if (costs.length != samples.length) throw StateError('Unpaired schedule');
      // The same generation and gate pair as lidar_comparison_test.dart.
      final faster = LidarGate()..begin(1);
      final gate = LidarGate()..begin(1);
      final ticks = [];
      for (var i = 0; i < samples.length; i++) {
        final cost = costs[i] as int;
        if (cost == skip) {
          ticks.add(null);
          continue;
        }
        if (cost < invalid) throw StateError('Unknown cost $cost');
        var sample = samples[i];
        // The worker published explicit unavailability for this tick.
        if (cost == invalid) {
          sample = {...sample, 'state': 'UNAVAILABLE', 'reason': 'injected_gap'};
        }
        final t = sample['t_us'] as int;
        LidarDecision measure(LidarGate g) => g.observe(
          rgb: (
            generation: 1,
            frameId: (sample['frame'] as int) + 1,
            timestampUs: t,
            transformId: 'native-rgb/90',
          ),
          // A late result reaches the gate when the worker returns.
          nowUs: t + (cost < 0 ? 0 : cost),
          sample: sample,
          depthGeneration: 1,
          rotation: rotation,
          tracking: 'unreported',
        );
        ticks.add([encode(measure(faster)), i.isEven ? encode(measure(gate)) : null]);
      }
      runs.add(ticks);
    }
    result.add(runs);
  }
  stdout.writeln(jsonEncode(result));
}

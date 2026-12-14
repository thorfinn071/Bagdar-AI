// Apply the same Stage 3 chair gate to both turn hypotheses and the control.
import 'dart:convert';
import 'dart:io';

import 'stage3_policy.dart';

Future<void> main() async {
  final runs = jsonDecode(await stdin.transform(utf8.decoder).join()) as List;
  final results = <List<bool>>[];
  for (final run in runs) {
    final pairs = List.generate(3, (_) => ChairPair(requireOptical: true));
    for (final tick in run) {
      final rate = tick['rate'] as Map<String, dynamic>;
      final features = tick['features'] as List;
      results.add([
        for (var i = 0; i < pairs.length; i++)
          pairs[i].observe(features[i] as Map<String, dynamic>, rate) != null,
      ]);
    }
  }
  stdout.writeln(jsonEncode(results));
}

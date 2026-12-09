// The accuracy rules of docs/bagdar-speech-policy.md, checked on every alert
// and status line in Russian, Kazakh and English (2026-12-09):
//  * never say or imply the path is clear;
//  * no distance in metres;
//  * a line saying no obstacles were found also says to keep using the cane;
//  * a line telling the user to use the cane does so in every language.
// test/feedback_policy_test.dart checks the same on two critical keys only.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/models/strings.dart';

/// Keys of the alert and status lines: what Bagdar says while inspecting.
const _prefixes = <String>[
  'hazard_',
  'generic_obstacle_',
  'object_',
  'alert_',
  'scene_hazard_',
  'spatial_',
  'inspection_short_',
  'status_',
  'depth_',
  'observation_',
  'camera_',
];

/// Every key of the UI string table, read from the source.
List<String> _spokenKeys() {
  final source = File('lib/models/strings.dart').readAsStringSync();
  final start = source.indexOf('_ui = {');
  final end = source.indexOf('_labels = {');
  if (start < 0 || end < start) {
    throw StateError('lib/models/strings.dart: no _ui table before _labels');
  }
  final keys =
      RegExp(r"^\s*'([a-z0-9_A-Z]+)':", multiLine: true)
          .allMatches(source.substring(start, end))
          .map((m) => m.group(1)!)
          .where((k) => _prefixes.any(k.startsWith))
          .toSet()
          .toList()
        ..sort();
  return keys;
}

final _metres = RegExp(
  r'метр|meter|metre|\d\s*(?:m|м)(?![a-zа-яёәғқңөұүһі])',
  caseSensitive: false,
  unicode: true,
);

const _clearClaims = <String>[
  // Russian
  'путь свобод', 'дорога свобод', 'проход свобод', 'путь чист',
  'всё безопасно', 'все безопасно', 'безопасно идти',
  // Kazakh
  'жол бос', 'жол таза', 'бәрі қауіпсіз', 'қауіпсіз жүре',
  // English
  'path is clear', 'path clear', 'way is clear', 'all clear',
  'safe to walk', 'nothing in your way',
];

final _noObstacles = RegExp(
  r'no obstacle|препятстви[йяе] не|нет препятствий|кедергі (?:байқалмады|жоқ|табылмады)',
  caseSensitive: false,
  unicode: true,
);
final _cane = RegExp(
  r'cane|трост|таяқ|таяғ',
  caseSensitive: false,
  unicode: true,
);

void main() {
  final keys = _spokenKeys();

  test('the scan finds the alert and status lines', () {
    expect(keys.length, greaterThan(100)); // 119 on 2026-12-09
    expect(keys, contains('hazard_low_obstacle'));
    expect(keys, contains('inspection_short_noObstacleReported'));
  });

  test('a line that tells the user to use the cane does so in all three '
      'languages', () {
    // depth_unavailable_street lost "Use your cane" in Kazakh until
    // 2026-12-09.
    final source = File('lib/models/strings.dart').readAsStringSync();
    final all = RegExp(r"^\s*'([a-z0-9_A-Z]+)':", multiLine: true)
        .allMatches(source.substring(0, source.indexOf('_labels = {')))
        .map((m) => m.group(1)!)
        .toSet();
    final missing = [
      for (final k in all)
        if (_cane.hasMatch(AppStrings.inLanguage(AppLanguage.en, k)))
          for (final language in [AppLanguage.ru, AppLanguage.kk])
            if (AppStrings.hasKey(language, k) &&
                !_cane.hasMatch(AppStrings.inLanguage(language, k)))
              '${language.name}:$k',
    ];
    expect(missing, isEmpty);
  });

  for (final language in AppLanguage.values) {
    group(language.name, () {
      String text(String key) =>
          AppStrings.inLanguage(language, key).toLowerCase();

      test('no distance in metres', () {
        final found = [
          for (final k in keys)
            if (_metres.hasMatch(text(k))) '$k: ${text(k)}',
        ];
        expect(found, isEmpty);
      });

      test('never says the path is clear', () {
        final found = [
          for (final k in keys)
            for (final claim in _clearClaims)
              if (text(k).contains(claim)) '$k: ${text(k)}',
        ];
        expect(found, isEmpty);
      });

      test('"no obstacles" always comes with the cane', () {
        final lines = [
          for (final k in keys)
            if (_noObstacles.hasMatch(text(k))) k,
        ];
        // inspection_short_noObstacleReported is the line the policy names.
        expect(lines, contains('inspection_short_noObstacleReported'));
        final withoutCane = [
          for (final k in lines)
            if (!_cane.hasMatch(text(k))) '$k: ${text(k)}',
        ];
        expect(withoutCane, isEmpty);
      });
    });
  }
}

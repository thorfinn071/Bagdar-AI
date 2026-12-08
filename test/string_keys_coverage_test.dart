import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/models/spoken_numbers.dart';
import 'package:bagdar/models/strings.dart';

/// Keys that exist in one language on purpose.
const Map<String, String> _singleLanguageKeys = {
  // Spoken by the Russian voice when no Kazakh voice is installed, so it
  // is always Russian.
  'tts_fallback_ru': 'ru',
};

/// Literal string keys passed to a lookup in lib/. A missing key falls back
/// to Russian, or to the key itself, so a gap would be read aloud as the
/// wrong language or as "battery_low_depth_degraded".
Map<String, Set<String>> _literalKeysInLib() {
  final lookup = RegExp(
    r"""\b(?:S|AppStrings)\s*\.(?:get|alert|say)\(\s*'([a-z0-9_]+)'"""
    r"""|\bspeechKey:\s*'([a-z0-9_]+)'"""
    r"""|\bcountPhrase\(\s*'([a-z0-9_]+)'""",
  );
  final keys = <String, Set<String>>{};
  for (final entity in Directory('lib').listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final source = entity.readAsStringSync();
    for (final match in lookup.allMatches(source)) {
      final key = match.group(1) ?? match.group(2) ?? match.group(3)!;
      keys.putIfAbsent(key, () => {}).add(entity.path);
    }
  }
  return keys;
}

void main() {
  test('every literal key used in lib exists in RU, KK and EN', () {
    final keys = _literalKeysInLib();
    // Guards against the scan silently matching nothing.
    expect(keys.length, greaterThan(300));
    final missing = <String>[];
    keys.forEach((key, files) {
      for (final lang in AppLanguage.values) {
        final only = _singleLanguageKeys[key];
        if (only != null && only != lang.name) continue;
        if (!AppStrings.hasKey(lang, key)) {
          missing.add('${lang.name}.$key (${files.join(', ')})');
        }
      }
    });
    expect(missing, isEmpty);
  });

  test('language names exist for every language', () {
    for (final ui in AppLanguage.values) {
      for (final named in AppLanguage.values) {
        expect(AppStrings.hasKey(ui, 'language_name_${named.name}'), isTrue);
      }
    }
  });

  test('count templates keep their {count} slot', () {
    for (final lang in AppLanguage.values) {
      for (final key in ['sos_fall_countdown', 'vc_battery_status']) {
        expect(AppStrings.inLanguage(lang, key), contains('{count}'));
      }
    }
  });

  group('spoken numbers', () {
    test('Russian picks one, few and many forms', () {
      String sec(int n) =>
          spokenCount(n, SpokenUnit.second, language: AppLanguage.ru);
      expect(sec(1), '1 секунду');
      expect(sec(2), '2 секунды');
      expect(sec(5), '5 секунд');
      expect(sec(11), '11 секунд');
      expect(sec(21), '21 секунду');
      expect(sec(13), '13 секунд');
      String pct(int n) =>
          spokenCount(n, SpokenUnit.percent, language: AppLanguage.ru);
      expect(pct(1), '1 процент');
      expect(pct(42), '42 процента');
      expect(pct(50), '50 процентов');
      expect(pct(112), '112 процентов');
    });

    test('English adds -s except after one', () {
      expect(
        spokenCount(1, SpokenUnit.second, language: AppLanguage.en),
        '1 second',
      );
      expect(
        spokenCount(3, SpokenUnit.second, language: AppLanguage.en),
        '3 seconds',
      );
      expect(
        spokenCount(30, SpokenUnit.percent, language: AppLanguage.en),
        '30 percent',
      );
    });

    test('Kazakh keeps the noun singular', () {
      expect(
        spokenCount(5, SpokenUnit.second, language: AppLanguage.kk),
        '5 секунд',
      );
      expect(
        spokenCount(50, SpokenUnit.percent, language: AppLanguage.kk),
        '50 пайыз',
      );
    });

    test('battery and countdown sentences read naturally', () {
      expect(
        batteryStatusPhrase(1, language: AppLanguage.ru),
        'Заряд 1 процент.',
      );
      expect(
        batteryStatusPhrase(23, language: AppLanguage.ru),
        'Заряд 23 процента.',
      );
      expect(
        batteryStatusPhrase(64, language: AppLanguage.en),
        'Battery 64 percent.',
      );
      expect(
        countPhrase(
          'sos_fall_countdown',
          1,
          SpokenUnit.second,
          language: AppLanguage.ru,
        ),
        'SOS через 1 секунду.',
      );
      expect(
        countPhrase(
          'sos_fall_countdown',
          10,
          SpokenUnit.second,
          language: AppLanguage.kk,
        ),
        'SOS 10 секундтан кейін.',
      );
    });

    test('defaults to the spoken language', () {
      addTearDown(() {
        AppStrings.setLanguage(AppLanguage.ru);
        AppStrings.setAlertLanguage(null);
      });
      AppStrings.setLanguage(AppLanguage.kk);
      AppStrings.setAlertLanguage(AppLanguage.ru);
      expect(batteryStatusPhrase(2), 'Заряд 2 процента.');
    });
  });
}

import 'strings.dart';

/// Units Bagdar says after a number.
enum SpokenUnit { second, percent }

/// "[n] [unit]" with the unit word in the form [language] needs after that
/// number. Defaults to the spoken language, so speech and its voice match.
///
/// Russian has three forms (1 секунду, 2 секунды, 5 секунд); the second
/// form is the accusative one, because Bagdar only says it after "через".
/// Kazakh keeps the noun singular after a number. English adds -s.
String spokenCount(int n, SpokenUnit unit, {AppLanguage? language}) {
  final lang = language ?? AppStrings.alertLanguage;
  return '$n ${_unitWord(n, unit, lang)}';
}

/// The string [key] with `{count}` replaced by [spokenCount].
String countPhrase(
  String key,
  int n,
  SpokenUnit unit, {
  AppLanguage? language,
}) {
  final lang = language ?? AppStrings.alertLanguage;
  return AppStrings.inLanguage(
    lang,
    key,
  ).replaceAll('{count}', spokenCount(n, unit, language: lang));
}

/// "Battery 50 percent." in the spoken language.
String batteryStatusPhrase(int level, {AppLanguage? language}) => countPhrase(
  'vc_battery_status',
  level,
  SpokenUnit.percent,
  language: language,
);

String _unitWord(int n, SpokenUnit unit, AppLanguage lang) {
  switch (lang) {
    case AppLanguage.en:
      return switch (unit) {
        SpokenUnit.second => n.abs() == 1 ? 'second' : 'seconds',
        SpokenUnit.percent => 'percent',
      };
    case AppLanguage.kk:
      return switch (unit) {
        SpokenUnit.second => 'секунд',
        SpokenUnit.percent => 'пайыз',
      };
    case AppLanguage.ru:
      final (one, few, many) = switch (unit) {
        SpokenUnit.second => ('секунду', 'секунды', 'секунд'),
        SpokenUnit.percent => ('процент', 'процента', 'процентов'),
      };
      final mod10 = n.abs() % 10;
      final mod100 = n.abs() % 100;
      if (mod10 == 1 && mod100 != 11) return one;
      if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) {
        return few;
      }
      return many;
  }
}

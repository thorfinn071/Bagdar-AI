import '../models/a11y_prefs.dart';
import '../models/strings.dart';

/// Detector classes Bagdar names aloud, mapped to their spoken noun.
///
/// Only classes whose identity changes what a blind pedestrian does are
/// named: a person may step aside, a vehicle or bicycle will not. Cars,
/// buses and trucks share one word because the detector confuses them and
/// the difference does not change the response. Everything else is an
/// "obstacle".
const Map<String, String> kNamedAlertClasses = {
  'person': 'alert_what_person',
  'bicycle': 'alert_what_bicycle',
  'motorcycle': 'alert_what_motorcycle',
  'car': 'alert_what_vehicle',
  'bus': 'alert_what_vehicle',
  'truck': 'alert_what_vehicle',
  'dog': 'alert_what_dog',
};

/// A class is named only after it has been seen confidently for a few
/// frames. A wrong name is worse than "obstacle". Engineering defaults, to
/// be tuned against recordings.
const double kNameLabelMinConf = 0.60;
const int kNameLabelMinReliableFrames = 3;

/// The detector class to speak for a track, or null to say "obstacle".
String? nameableLabel(
  String label, {
  required double avgConf,
  required int reliableFrames,
}) =>
    kNamedAlertClasses.containsKey(label) &&
        avgConf >= kNameLabelMinConf &&
        reliableFrames >= kNameLabelMinReliableFrames
    ? label
    : null;

class AlertPhrase {
  /// Identity of the phrase, used to recognise a repeat of the same message.
  final String speechKey;

  /// The localized sentence to speak.
  final String text;

  /// True when [text] was assembled from parts, so [speechKey] alone cannot
  /// be looked up to get it back.
  final bool composed;

  const AlertPhrase(this.speechKey, this.text, {this.composed = false});

  /// Text to attach to a feedback command: null for a plain phrase, whose
  /// key is enough, so it still matches the same phrase from another source.
  String? get commandText => composed ? text : null;

  @override
  String toString() => 'AlertPhrase($speechKey, "$text")';
}

/// Chooses what Bagdar says about an object hazard.
///
/// Phrases put the action first, then the side, then what it is:
/// "Stop. Person on the left." With [Verbosity.minimal] only the action and
/// side are said: "Stop, left." No distance is spoken, because monocular
/// distance is not reliable enough to state in metres.
///
/// [side] is `left`, `right`, `ahead`, or `unplaced` when a STOP has no
/// side the detection supports. [label] must already have passed
/// [nameableLabel].
AlertPhrase objectAlertPhrase({
  required bool critical,
  required String side,
  required Verbosity verbosity,
  bool approaching = false,
  String? label,
}) {
  final minimal = verbosity == Verbosity.minimal;
  final whatKey = kNamedAlertClasses[label];

  if (critical) {
    if (minimal) return _plain('alert_stop_short_$side');
    if (whatKey == null) {
      return _plain(switch (side) {
        'ahead' => 'generic_obstacle_stop',
        _ => 'generic_obstacle_stop_$side',
      });
    }
    return _filled('object_stop_$side', whatKey);
  }

  final placed = side == 'unplaced' ? 'ahead' : side;
  if (approaching) {
    if (minimal) return _plain('alert_approaching_short_$placed');
    return _filled(
      'object_approaching_$placed',
      whatKey ?? 'alert_what_something',
    );
  }
  if (minimal) return _plain('alert_side_short_$placed');
  if (whatKey == null) return _plain('generic_obstacle_$placed');
  return _filled('object_side_$placed', whatKey);
}

AlertPhrase _plain(String key) => AlertPhrase(key, S.alert(key));

AlertPhrase _filled(String templateKey, String whatKey) {
  final template = S.alert(templateKey);
  var what = S.alert(whatKey);
  final at = template.indexOf('{what}');
  final before = at < 0 ? '' : template.substring(0, at).trimRight();
  final startsSentence =
      before.isEmpty || '.!?'.contains(before[before.length - 1]);
  if (startsSentence && what.isNotEmpty) {
    what = what[0].toUpperCase() + what.substring(1);
  }
  return AlertPhrase(
    '$templateKey:$whatKey',
    template.replaceAll('{what}', what),
    composed: true,
  );
}

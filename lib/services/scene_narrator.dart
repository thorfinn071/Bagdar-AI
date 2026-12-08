import '../camera/alert_phrases.dart';
import '../models/a11y_prefs.dart';
import '../models/strings.dart';
import '../utils/alert_filter.dart' show HazardSide;
import '../utils/depth_hazard.dart';

enum SceneFilter { all, left, right, forward }

class SceneObject {
  final String label;

  /// Which third of the view the object's box occupies, by the same rule
  /// as obstacle alerts: a box touching the middle third is ahead.
  final HazardSide side;
  final bool approaching;
  final double threatScore;

  /// Detector confidence and stable frames, used to decide whether the
  /// object may be named or is just "an obstacle".
  final double avgConf;
  final int reliableFrames;

  const SceneObject({
    required this.label,
    required this.side,
    required this.approaching,
    required this.threatScore,
    required this.avgConf,
    required this.reliableFrames,
  });
}

class SceneSnapshot {
  final List<SceneObject> objects;
  final List<DepthHazard> hazards;
  final String? ocrText;
  final bool isIndoor;
  final SceneFilter filter;

  const SceneSnapshot({
    required this.objects,
    required this.hazards,
    this.ocrText,
    required this.isIndoor,
    this.filter = SceneFilter.all,
  });
}

/// Describes what the camera recognises, on request.
///
/// It uses the obstacle alerts' words and limits (docs/bagdar-speech-policy.md):
/// ground hazards first, then objects by side (left, ahead, right), no
/// distances, and a name only for an object seen confidently for several
/// frames. Traffic-light colour is never described: a wrong colour is
/// dangerous and the detector is not validated for it.
class SceneNarrator {
  /// Objects described per verbosity level, most threatening first.
  static const Map<Verbosity, int> maxObjects = {
    Verbosity.minimal: 2,
    Verbosity.normal: 3,
    Verbosity.detailed: 5,
  };

  String narrate(SceneSnapshot snapshot, Verbosity verbosity) {
    final hazards = snapshot.hazards
        .where((h) => _matches(_hazardSide(h.zone), snapshot.filter))
        .toList();
    final objects =
        snapshot.objects
            .where((o) => _matches(o.side, snapshot.filter))
            .toList()
          ..sort((a, b) => b.threatScore.compareTo(a.threatScore));
    final ocr = snapshot.ocrText;

    if (objects.isEmpty && hazards.isEmpty && (ocr == null || ocr.isEmpty)) {
      return S.say('scene_see_none');
    }

    final sentences = <String>{};
    for (final h in hazards) {
      final noun = _hazardNounKey(h.type);
      sentences.add(
        noun == null
            ? S.say('scene_hazard_near_feet')
            : _fill('object_side_${_hazardSide(h.zone).name}', S.say(noun)),
      );
    }
    for (final obj in objects.take(maxObjects[verbosity]!)) {
      sentences.add(_objectSentence(obj));
    }
    if (ocr != null && ocr.isNotEmpty) {
      sentences.add(S.say('scene_ocr_read').replaceAll('{text}', ocr));
    }

    final intro = switch (snapshot.filter) {
      SceneFilter.all => null,
      SceneFilter.left => S.say('scene_left_only'),
      SceneFilter.right => S.say('scene_right_only'),
      SceneFilter.forward => S.say('scene_ahead_only'),
    };
    return [if (intro != null) intro, ...sentences].join(' ');
  }

  /// "Person on the left." / "Chair ahead." / "Obstacle on the right."
  String _objectSentence(SceneObject obj) {
    final side = obj.side.name;
    final confident =
        obj.avgConf >= kNameLabelMinConf &&
        obj.reliableFrames >= kNameLabelMinReliableFrames;
    if (!confident) {
      return obj.approaching
          ? _fill('object_approaching_$side', S.say('alert_what_something'))
          : S.say('generic_obstacle_$side');
    }
    final whatKey = kNamedAlertClasses[obj.label];
    final what = whatKey != null ? S.say(whatKey) : S.alertLabel(obj.label);
    return _fill(
      obj.approaching ? 'object_approaching_$side' : 'object_side_$side',
      what,
    );
  }

  String _fill(String templateKey, String what) {
    final template = S.say(templateKey);
    final startsSentence = template.startsWith('{what}');
    final word = startsSentence && what.isNotEmpty
        ? what[0].toUpperCase() + what.substring(1)
        : what;
    return template.replaceAll('{what}', word);
  }

  static bool _matches(HazardSide side, SceneFilter filter) => switch (filter) {
    SceneFilter.all => true,
    SceneFilter.left => side == HazardSide.left,
    SceneFilter.right => side == HazardSide.right,
    SceneFilter.forward => side == HazardSide.ahead,
  };

  static HazardSide _hazardSide(HazardZone zone) => switch (zone) {
    HazardZone.left || HazardZone.centerLeft => HazardSide.left,
    HazardZone.center => HazardSide.ahead,
    HazardZone.right || HazardZone.centerRight => HazardSide.right,
  };

  /// A noun for the hazard, said with its side ("Step down on the left."),
  /// or null for hazards at the user's feet, which have no side.
  static String? _hazardNounKey(DepthHazardType type) => switch (type) {
    DepthHazardType.deadZone || DepthHazardType.nearFieldIntrusion => null,
    DepthHazardType.stepDown => 'scene_hazard_step_down',
    DepthHazardType.stepUp => 'scene_hazard_step_up',
    DepthHazardType.pothole => 'scene_hazard_pothole',
    DepthHazardType.curb => 'scene_hazard_curb',
    DepthHazardType.lowCurb => 'scene_hazard_low_curb',
    DepthHazardType.stairsDown => 'scene_hazard_stairs_down',
    DepthHazardType.overhead => 'scene_hazard_overhead',
    DepthHazardType.lowObstacle => 'scene_hazard_low_obstacle',
    DepthHazardType.glassDoor => 'scene_hazard_glass_door',
    DepthHazardType.slippery => 'scene_hazard_slippery',
    DepthHazardType.unknown ||
    DepthHazardType.escalatorRiding => 'scene_hazard_unknown',
  };
}

import 'package:flutter_test/flutter_test.dart';
import 'package:bagdar/models/a11y_prefs.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/scene_narrator.dart';
import 'package:bagdar/utils/alert_filter.dart' show HazardSide;
import 'package:bagdar/utils/depth_hazard.dart';

SceneObject _object(
  String label, {
  HazardSide side = HazardSide.ahead,
  bool approaching = false,
  double threat = 1,
  double conf = 0.9,
  int frames = 10,
}) => SceneObject(
  label: label,
  side: side,
  approaching: approaching,
  threatScore: threat,
  avgConf: conf,
  reliableFrames: frames,
);

DepthHazard _hazard(DepthHazardType type, HazardZone zone) =>
    DepthHazard(midasScore: 0.9, type: type, zone: zone, coverage: 0.3);

void main() {
  late SceneNarrator narrator;

  setUp(() {
    AppStrings.setLanguage(AppLanguage.en);
    AppStrings.setAlertLanguage(null);
    narrator = SceneNarrator();
  });
  tearDown(() => AppStrings.setLanguage(AppLanguage.ru));

  String narrate(
    List<SceneObject> objects, {
    List<DepthHazard> hazards = const [],
    Verbosity verbosity = Verbosity.normal,
    SceneFilter filter = SceneFilter.all,
  }) => narrator.narrate(
    SceneSnapshot(
      objects: objects,
      hazards: hazards,
      isIndoor: false,
      filter: filter,
    ),
    verbosity,
  );

  test('an empty scene is "nothing recognized", never "clear"', () {
    final text = narrate([]);
    expect(text, 'Nothing recognized.');
    expect(text.toLowerCase(), isNot(contains('clear')));
  });

  test('objects use the alert words and sides, with no distance', () {
    final text = narrate([
      _object('person', side: HazardSide.left),
      _object('car', side: HazardSide.right),
    ]);
    expect(text, contains('Person on the left.'));
    expect(text, contains('Vehicle on the right.'));
    expect(text, isNot(matches(RegExp(r'\d'))));
    expect(text, isNot(contains("o'clock")));
  });

  test('approaching objects say so', () {
    expect(
      narrate([_object('person', approaching: true)]),
      'Person approaching ahead.',
    );
  });

  test('a confidently tracked everyday object keeps its name', () {
    expect(narrate([_object('bench')]), 'Bench ahead.');
  });

  test('a low-confidence or new detection is only an obstacle', () {
    expect(narrate([_object('bench', conf: 0.4)]), 'Obstacle ahead.');
    expect(
      narrate([_object('person', side: HazardSide.left, frames: 1)]),
      'Obstacle on the left.',
    );
    expect(
      narrate([_object('dog', conf: 0.3, approaching: true)]),
      'Something approaching ahead.',
    );
  });

  test('ground hazards come before objects', () {
    final text = narrate(
      [_object('person', threat: 3)],
      hazards: [_hazard(DepthHazardType.stepDown, HazardZone.centerLeft)],
    );
    expect(text, 'Step down on the left. Person ahead.');
  });

  test('hazards at the feet have no side', () {
    expect(
      narrate(
        [],
        hazards: [_hazard(DepthHazardType.deadZone, HazardZone.center)],
      ),
      'Something near your feet.',
    );
  });

  test('alert sentences are not reused as hazard names', () {
    final text = narrate(
      [],
      hazards: [_hazard(DepthHazardType.stairsDown, HazardZone.center)],
    );
    expect(text, 'Stairs down ahead.');
    expect(text, isNot(contains('Stop')));
  });

  test('verbosity limits how many objects are described, most urgent first', () {
    final objects = [
      for (final (i, label) in [
        'bench',
        'person',
        'bicycle',
        'dog',
        'car',
        'suitcase',
      ].indexed)
        _object(label, threat: i == 0 ? 0.1 : 6.0 - i),
    ];
    String text(Verbosity v) => narrate(objects, verbosity: v);
    expect(text(Verbosity.minimal), 'Person ahead. Bicycle ahead.');
    expect(text(Verbosity.normal), 'Person ahead. Bicycle ahead. Dog ahead.');
    expect(
      text(Verbosity.detailed),
      'Person ahead. Bicycle ahead. Dog ahead. Vehicle ahead. Suitcase ahead.',
    );
  });

  test('the same sentence is not repeated', () {
    expect(
      narrate([_object('suitcase', conf: 0.1), _object('bench', conf: 0.1)]),
      'Obstacle ahead.',
    );
  });

  test('filters keep only their side', () {
    final objects = [
      _object('person', side: HazardSide.left),
      _object('dog', side: HazardSide.right),
    ];
    expect(
      narrate(objects, filter: SceneFilter.left),
      'On the left: Person on the left.',
    );
    expect(
      narrate(objects, filter: SceneFilter.forward),
      'Nothing recognized.',
    );
  });

  test('the description is in the spoken language', () {
    AppStrings.setLanguage(AppLanguage.kk);
    AppStrings.setAlertLanguage(AppLanguage.ru);
    addTearDown(() => AppStrings.setAlertLanguage(null));
    expect(
      narrate([_object('person', side: HazardSide.left)]),
      'Слева человек.',
    );
  });
}

import 'package:flutter_test/flutter_test.dart';

import 'package:bagdar/camera/inspection_scene_status.dart';
import 'package:bagdar/camera/inspection_system_status.dart';
import 'package:bagdar/core/core_health_coordinator.dart';
import 'package:bagdar/models/a11y_prefs.dart';
import 'package:bagdar/models/strings.dart';

void main() {
  final now = DateTime(2026, 12, 7);

  setUp(() {
    AppStrings.setLanguage(AppLanguage.en);
    AppStrings.setAlertLanguage(null);
  });
  tearDown(() {
    AppStrings.setLanguage(AppLanguage.ru);
    AppStrings.setAlertLanguage(null);
  });

  InspectionSystemStatus status({
    ComponentState geometry = ComponentState.available,
  }) {
    final coordinator = CoreHealthCoordinator();
    for (final component in CoreComponent.values) {
      coordinator.note(
        component: component,
        state: component == CoreComponent.genericGeometry
            ? geometry
            : ComponentState.available,
        reasonCode: 'test',
        now: now,
        announce: false,
      );
    }
    return InspectionSystemStatus.fromHealth(
      coordinator.snapshot(now),
      cameraReady: true,
      permissionDenied: false,
    );
  }

  int words(String text) => text.split(RegExp(r'\s+')).length;

  test('every observation has a short spoken form in every language', () {
    for (final lang in AppLanguage.values) {
      for (final state in InspectionObservationState.values) {
        expect(
          AppStrings.hasKey(lang, 'inspection_short_${state.name}'),
          isTrue,
          reason: '${lang.name} ${state.name}',
        );
      }
      expect(AppStrings.hasKey(lang, 'inspection_short_limited'), isTrue);
    }
  });

  test('when everything works, minimal and normal are one or two lines', () {
    final value = status();
    expect(value.spokenTextFor(Verbosity.minimal), 'No camera results yet.');
    expect(
      value.spokenTextFor(Verbosity.normal),
      'No camera results yet. Services are running.',
    );
    expect(value.spokenTextFor(Verbosity.detailed), value.spokenText);
    expect(value.spokenText, startsWith(S.get('core_health_status')));
  });

  test('normal names only the services with a problem', () {
    final normal = status(
      geometry: ComponentState.degraded,
    ).spokenTextFor(Verbosity.normal);
    expect(normal, contains(S.get('inspection_geometry')));
    expect(normal, contains(S.get('inspection_state_degraded')));
    expect(normal, isNot(contains(S.get('inspection_haptics'))));
    expect(normal, isNot(contains(S.get('inspection_camera'))));
  });

  test('minimal says that services are limited without listing them', () {
    final minimal = status(
      geometry: ComponentState.unavailable,
    ).spokenTextFor(Verbosity.minimal);
    expect(minimal, contains(S.get('inspection_short_limited')));
    expect(minimal, isNot(contains(S.get('inspection_geometry'))));
  });

  test('each verbosity is shorter than the next', () {
    final value = status(geometry: ComponentState.degraded);
    final minimal = words(value.spokenTextFor(Verbosity.minimal));
    final normal = words(value.spokenTextFor(Verbosity.normal));
    final detailed = words(value.spokenTextFor(Verbosity.detailed));
    expect(minimal, lessThan(normal));
    expect(normal, lessThan(detailed));
  });

  test('a missing camera permission is always mentioned', () {
    final coordinator = CoreHealthCoordinator();
    final value = InspectionSystemStatus.fromHealth(
      coordinator.snapshot(now),
      cameraReady: true,
      permissionDenied: true,
    );
    expect(
      value.spokenTextFor(Verbosity.normal),
      contains(S.get('inspection_permission_denied')),
    );
  });

  test('the status is spoken in the spoken language', () {
    final value = status();
    AppStrings.setLanguage(AppLanguage.kk);
    AppStrings.setAlertLanguage(AppLanguage.ru);
    expect(
      value.spokenTextFor(Verbosity.normal),
      '${AppStrings.inLanguage(AppLanguage.ru, 'inspection_short_notChecked')} '
      '${AppStrings.inLanguage(AppLanguage.ru, 'inspection_run_operational')}.',
    );
  });

  test('sentences end with exactly one full stop', () {
    final value = status(geometry: ComponentState.degraded);
    for (final verbosity in Verbosity.values) {
      final text = value.spokenTextFor(verbosity);
      expect(text, endsWith('.'));
      expect(text, isNot(contains('..')));
    }
  });
}

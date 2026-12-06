import 'dart:async';

import 'package:bagdar/camera/inspection_system_status.dart';
import 'package:bagdar/camera/sos_ui_state.dart';
import 'package:bagdar/features/onboarding_v2/bagdar_home.dart';
import 'package:bagdar/features/onboarding_v2/bagdar_introduction.dart';
import 'package:bagdar/features/onboarding_v2/bagdar_product_copy.dart';
import 'package:bagdar/features/onboarding_v2/bagdar_settings.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_controller.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_copy.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_entry.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_gateway.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_screen.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_state.dart';
import 'package:bagdar/features/onboarding_v2/onboarding_store.dart';
import 'package:bagdar/models/strings.dart';
import 'package:bagdar/services/settings_service.dart';
import 'package:bagdar/theme/bagdar_theme.dart';
import 'package:bagdar/theme/bagdar_tokens.dart';
import 'package:bagdar/widgets/inspection_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'onboarding_v2_test.dart' show TestGateway;

class _SettingsGateway extends TestGateway {
  int settingsOpened = 0;
  final speechLanguages = <AppLanguage>[];

  _SettingsGateway() : super(DateTime.now);

  @override
  Future<OnboardingSpeechResult> speak(
    String text,
    AppLanguage language, {
    bool critical = false,
  }) {
    speechLanguages.add(language);
    return super.speak(text, language, critical: critical);
  }

  @override
  Future<bool> openSettings() async {
    settingsOpened++;
    return true;
  }
}

void main() {
  late SharedPreferences preferences;
  late _SettingsGateway gateway;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'language': AppLanguage.en.index,
      'num_threads': 2,
    });
    await Settings.instance.init();
    preferences = await SharedPreferences.getInstance();
    gateway = _SettingsGateway();
    S.setLanguage(AppLanguage.en);
  });

  Future<void> show(
    WidgetTester tester,
    Widget home, {
    Size size = const Size(390, 844),
    double scale = 1,
    BagdarThemeName theme = BagdarThemeName.dark,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: BagdarTheme.buildMaterialTheme(theme),
        builder: (context, child) => BagdarThemeScope(
          name: theme,
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: true,
              textScaler: TextScaler.linear(scale),
            ),
            child: child!,
          ),
        ),
        home: home,
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Finder introText(OnboardingText text) =>
      find.text(OnboardingCopy(S.current).t(text));

  Future<void> goToCamera(WidgetTester tester) async {
    for (var step = 0; step < 3; step++) {
      await tap(tester, introText(OnboardingText.next));
    }
  }

  BagdarHome home({Future<void> Function(BuildContext)? openScan}) =>
      BagdarHome(
        preferences: preferences,
        gateway: gateway,
        openScan: openScan ?? (_) async {},
      );

  testWidgets('intro narrates on demand, explains access, and opens home', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    gateway.access = CameraAccess.denied;
    await show(tester, home());
    expect(
      find.bySemanticsLabel('Step 1 of 4. Welcome to Bagdar AI'),
      findsOneWidget,
    );
    expect(gateway.requests, 0);
    await tap(tester, find.text(readStepAloud));
    expect(gateway.spokenTexts.single, contains('Welcome to Bagdar AI'));
    await tap(tester, introText(OnboardingText.next));
    await tap(tester, find.widgetWithText(TextButton, S.get('ui_back')));
    expect(find.text('Welcome to Bagdar AI'), findsOneWidget);
    await goToCamera(tester);
    expect(find.text(cameraPurpose), findsOneWidget);
    expect(gateway.requests, 0);
    await tap(tester, introText(OnboardingText.cameraRequest));
    expect(gateway.requests, 1);
    expect(introText(OnboardingText.cameraDenied), findsOneWidget);
    await tap(tester, find.text('Continue without camera'));
    expect(preferences.getBool(BagdarHome.introductionKey), isTrue);
    expect(find.text('Start scanning'), findsOneWidget);
    expect(find.text('Camera access needed'), findsOneWidget);
    expect(gateway.cameraChecks, 0);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    semantics.dispose();
  });

  testWidgets(
    'permanent denial offers system settings and rechecks on resume',
    (tester) async {
      gateway.access = CameraAccess.permanentlyDenied;
      await show(tester, home());
      await goToCamera(tester);
      await tap(tester, find.text('Open device settings'));
      expect(gateway.settingsOpened, 1);
      expect(gateway.requests, 0);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      gateway.access = CameraAccess.granted;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(introText(OnboardingText.cameraGranted), findsOneWidget);
      await tap(tester, find.text(returnHome));
      expect(find.text('Start scanning'), findsOneWidget);
    },
  );

  testWidgets('returning user opens scan once and can replay from Settings', (
    tester,
  ) async {
    await preferences.setBool(BagdarHome.introductionKey, true);
    var scans = 0;
    await show(
      tester,
      home(
        openScan: (context) async {
          scans++;
          await Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('Scan setup')),
            ),
          );
        },
      ),
    );
    expect(find.text('Welcome to Bagdar AI'), findsNothing);
    await tap(tester, find.byKey(const Key('bagdar-start-scan')));
    expect(find.text('Scan setup'), findsOneWidget);
    expect(scans, 1);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip(S.get('settings')));
    await tap(tester, find.text(replayIntroduction));
    await goToCamera(tester);
    expect(introText(OnboardingText.cameraRequest), findsNothing);
    await tap(tester, find.text(returnHome));
    expect(gateway.requests, 0);
    expect(find.text(replayIntroduction), findsOneWidget);
    expect(preferences.getBool(BagdarHome.introductionKey), isTrue);
  });

  testWidgets('settings preview plays localized runtime warnings on demand', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await preferences.setBool(BagdarHome.introductionKey, true);
    await show(tester, home(), size: const Size(360, 800), scale: 1.6);
    await tap(tester, find.byTooltip(S.get('settings')));
    expect(gateway.spokenTexts, isEmpty);
    await tap(tester, find.text('Play warning sample'));
    expect(gateway.spokenTexts.single, 'Stop. Obstacle ahead.');
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

    await tap(tester, find.text('Русский'));
    await tap(tester, find.text('Кадр с камеры'));
    expect(
      find.text('Изображение с камеры не подходит для осмотра.'),
      findsOneWidget,
    );
    await tap(tester, find.text('Прослушать предупреждение'));
    expect(
      gateway.spokenTexts.last,
      S.get('observation_camera_image_unavailable'),
    );

    await tap(tester, find.text('Қазақша'));
    await tap(tester, find.text('Шолу қолжетімсіз'));
    await tap(tester, find.text('Ескертуді тыңдау'));
    expect(gateway.spokenTexts.last, 'Тоқтаңыз. Айналаны бағалай алмаймын.');
    expect(gateway.speechLanguages, [
      AppLanguage.en,
      AppLanguage.ru,
      AppLanguage.kk,
    ]);
    expect(gateway.cameraChecks, 0);
    expect(gateway.requests, 0);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('warning preview waits for stop before enabling playback', (
    tester,
  ) async {
    await preferences.setBool(BagdarHome.introductionKey, true);
    await show(tester, home());
    await tap(tester, find.byTooltip(S.get('settings')));
    final speech = gateway.pendingSpeech = Completer<bool>();
    final stop = gateway.pendingStop = Completer<void>();
    await tap(tester, find.text('Play warning sample'));
    final stopButton = find.widgetWithText(
      OutlinedButton,
      OnboardingCopy(S.current).t(OnboardingText.stopSpeech),
    );
    await tap(tester, stopButton);
    expect(gateway.stops, 1);
    expect(tester.widget<OutlinedButton>(stopButton).onPressed, isNull);
    stop.complete();
    speech.complete(true);
    await tester.pumpAndSettle();
    await tap(tester, find.text('Obstacle on the left'));
    await tap(tester, find.text('Play warning sample'));
    expect(gateway.spokenTexts, [
      'Stop. Obstacle ahead.',
      'Obstacle on the left.',
    ]);
  });

  test('completing first-scan practice opens fresh session checks', () async {
    final store = MemoryOnboardingStore()
      ..progress = OnboardingProgress(
        language: AppLanguage.en,
        checkpoint: OnboardingStep.practice,
        completedExercises: 4,
        modules: {
          for (final step in OnboardingSessionGate.requiredSetup)
            if (step != OnboardingStep.practice) step: ModuleStatus.completed,
        },
      );
    final controller = OnboardingController(
      store: store,
      gateway: gateway,
      useSessionCheck: true,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.progressLabel, 'Step 7 of 7');
    await controller.next();
    expect(controller.isQuickCheck, isTrue);
    expect(store.progress?.checkpoint, OnboardingStep.summary);
    expect(controller.admission, Admission.recheckRequired);
    expect(gateway.cameraChecks, 0);
  });

  testWidgets('production setup keeps its controller across route rebuilds', (
    tester,
  ) async {
    await preferences.setBool(BagdarHome.introductionKey, true);
    final load = await loadBagdarEntry();
    await show(tester, load());
    await tap(tester, find.byKey(const Key('bagdar-start-scan')));
    final setup = find.byType(OnboardingV2Screen);
    final context = tester.element(setup);
    final controller = tester.widget<OnboardingV2Screen>(setup).controller;
    final route = ModalRoute.of(context)! as MaterialPageRoute<void>;
    final rebuilt = route.builder(context) as OnboardingV2Screen;
    expect(rebuilt.controller, same(controller));
    expect(controller.loading, isFalse);
    await tap(tester, find.text(returnHome));
    expect(find.byKey(const Key('bagdar-start-scan')), findsOneWidget);
    // Closing the real route gives the native speech adapter time to stop.
    await tester.pump(const Duration(seconds: 3));
  });

  for (final language in AppLanguage.values) {
    for (final width in [320.0, 375.0, 414.0, 768.0]) {
      testWidgets('$language introduction at 200% and $width dp', (
        tester,
      ) async {
        S.setLanguage(language);
        gateway.access = CameraAccess.restricted;
        await show(
          tester,
          home(),
          size: Size(width, 620),
          scale: 2,
          theme: BagdarThemeName.highContrast,
        );
        await goToCamera(tester);
        expect(introText(OnboardingText.cameraRestricted), findsOneWidget);
        expect(introText(OnboardingText.cameraRequest), findsNothing);
        await tap(tester, find.text(returnHome));
        expect(find.byKey(const Key('bagdar-start-scan')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('scan action changes with camera state and urgent warning', (
    tester,
  ) async {
    final phase = ValueNotifier(InspectionScanPhase.scanning);
    addTearDown(phase.dispose);
    var stopped = false;
    void empty() {}
    await show(
      tester,
      Scaffold(
        body: ValueListenableBuilder(
          valueListenable: phase,
          builder: (_, state, _) => InspectionSurface(
            background: const ColoredBox(
              color: Colors.black,
              key: Key('preview'),
            ),
            screenCurtain: false,
            sosState: const SosUiState.idle(),
            status: const InspectionSystemStatus('', []),
            scanPhase: state,
            criticalProximity: state == InspectionScanPhase.scanning,
            onPause: () => phase.value = InspectionScanPhase.paused,
            onResume: () => phase.value = InspectionScanPhase.scanning,
            onRecoverPermission: () => phase.value = InspectionScanPhase.paused,
            onStatus: empty,
            onSettings: empty,
            onHelp: empty,
            onSos: empty,
            onCancelSos: empty,
            onDismissSos: empty,
            onFinish: () => stopped = true,
          ),
        ),
      ),
      size: const Size(320, 620),
      scale: 2,
    );
    expect(find.byKey(const Key('preview')), findsOneWidget);
    expect(find.text('Urgent obstacle warning. Stay still.'), findsOneWidget);
    await tap(tester, find.text('Pause'));
    expect(find.text(scanPausedLabel), findsOneWidget);
    expect(find.byKey(const Key('preview')), findsNothing);
    expect(find.text('Urgent obstacle warning. Stay still.'), findsNothing);
    await tap(tester, find.text('Resume scan'));
    expect(find.byKey(const Key('preview')), findsOneWidget);
    phase.value = InspectionScanPhase.permissionPermanent;
    await tester.pumpAndSettle();
    await tap(tester, find.text(S.get('inspection_system_settings')));
    expect(find.text(scanPausedLabel), findsOneWidget);
    await tap(tester, find.byKey(const Key('inspection-finish')));
    expect(stopped, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings choices read as single radio options of a group', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final chosen = <AppLanguage>[];
    await show(
      tester,
      BagdarSettings(
        gateway: gateway,
        onLanguageChanged: (language) async => chosen.add(language),
      ),
      size: const Size(360, 800),
    );
    expect(
      tester.getSemantics(find.text('English')),
      isSemantics(
        label: 'English',
        isInMutuallyExclusiveGroup: true,
        hasCheckedState: true,
        isChecked: true,
        hasTapAction: false,
      ),
    );
    expect(
      tester.getSemantics(find.text('Русский')),
      isSemantics(
        label: 'Русский',
        isInMutuallyExclusiveGroup: true,
        hasCheckedState: true,
        isChecked: false,
        hasTapAction: true,
      ),
    );
    tester.semantics.tap(find.semantics.byLabel('Русский'));
    await tester.pumpAndSettle();
    expect(chosen, [AppLanguage.ru]);

    // Each stepper button is one named stop, with no unlabelled twin.
    expect(find.bySemanticsLabel('Increase: Speech rate'), findsOneWidget);
    expect(find.bySemanticsLabel('Decrease: Speech rate'), findsOneWidget);
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    semantics.dispose();
  });

  testWidgets('home announces camera access only when it changes', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await preferences.setBool(BagdarHome.introductionKey, true);
    await show(tester, home());
    Finder status() => find.text(checkBeforeScan);
    expect(tester.getSemantics(status()), isSemantics(isLiveRegion: false));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    gateway.access = CameraAccess.denied;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Camera access needed'), findsOneWidget);
    expect(tester.getSemantics(status()), isSemantics(isLiveRegion: true));
    semantics.dispose();
  });

  for (final language in AppLanguage.values) {
    testWidgets('$language guided setup header fits at 200% and 320 dp', (
      tester,
    ) async {
      S.setLanguage(language);
      final controller = OnboardingController(
        store: MemoryOnboardingStore(),
        gateway: gateway,
        initialLanguage: language,
      );
      await controller.initialize();
      await controller.goTo(OnboardingStep.limits);
      await show(
        tester,
        OnboardingV2Screen(controller: controller),
        size: const Size(320, 620),
        scale: 2,
      );
      expect(
        find.text(OnboardingCopy(language).t(OnboardingText.back)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('first intro step offers languages as named radio options', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await show(tester, home());
    expect(find.text('Тіл · Язык · Language'), findsOneWidget);
    expect(
      tester.getSemantics(find.text('English')),
      isSemantics(
        label: 'English',
        isInMutuallyExclusiveGroup: true,
        hasCheckedState: true,
        isChecked: true,
      ),
    );
    tester.semantics.tap(find.semantics.byLabel('Русский'));
    await tester.pumpAndSettle();
    expect(S.current, AppLanguage.ru);
    expect(Settings.instance.language, AppLanguage.ru.index);
    expect(
      find.bySemanticsLabel('Шаг 1 из 4. Добро пожаловать в Bagdar AI'),
      findsOneWidget,
    );
    expect(
      tester.getSemantics(find.text('Русский')),
      isSemantics(
        label: 'Русский',
        isInMutuallyExclusiveGroup: true,
        hasCheckedState: true,
        isChecked: true,
      ),
    );
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

    // Later steps and the replay from Settings do not repeat the choice.
    await tap(tester, introText(OnboardingText.next));
    expect(find.byKey(const Key('intro-language')), findsNothing);
    semantics.dispose();
  });

  testWidgets('intro replayed from settings has no language choice', (
    tester,
  ) async {
    await show(
      tester,
      BagdarIntroduction(gateway: gateway, replay: true, onDone: () async {}),
    );
    expect(find.text('Welcome to Bagdar AI'), findsOneWidget);
    expect(find.byKey(const Key('intro-language')), findsNothing);
  });
}

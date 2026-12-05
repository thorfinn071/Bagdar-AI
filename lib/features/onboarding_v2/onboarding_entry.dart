import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../camera_screen.dart';
import '../../models/app_mode.dart';
import '../../models/strings.dart';
import '../../services/feature_usage_tracker.dart';
import '../../services/language_pack_manager.dart';
import '../../services/native_tts_bridge.dart';
import '../../services/settings_service.dart';
import 'bagdar_home.dart';
import 'onboarding_controller.dart';
import 'onboarding_inspection_route.dart';
import 'native_onboarding_gateway.dart';
import 'onboarding_screen.dart';
import 'onboarding_state.dart';
import 'onboarding_store.dart';

typedef OnboardingEntryFactory = Widget Function();

Future<OnboardingEntryFactory> loadBagdarEntry() async {
  await Settings.instance.init();
  final preferences = await SharedPreferences.getInstance();
  final store = PreferencesOnboardingStore(preferences);
  return () {
    AppStrings.setLanguage(_settingsLanguage);
    return BagdarHome(
      preferences: preferences,
      gateway: NativeOnboardingGateway(),
      openScan: (context) async {
        final setup = _setup(
          store,
          fromHome: true,
          preferredLanguage: _settingsLanguage,
        );
        final route = MaterialPageRoute<void>(builder: (_) => setup);
        await Navigator.of(context).push(route);
        await route.completed;
        AppStrings.setLanguage(_settingsLanguage);
      },
    );
  };
}

AppLanguage get _settingsLanguage =>
    AppLanguage.values[Settings.instance.language.clamp(0, 2)];

/// Loading returns inert data in a factory. A timed-out boot attempt cannot
/// create a controller, start a gateway, or replace the visible recovery UI.
OnboardingV2Screen _setup(
  PreferencesOnboardingStore store, {
  bool fromHome = false,
  AppLanguage? preferredLanguage,
}) => OnboardingV2Screen(
  controller: OnboardingController(
    store: store,
    gateway: NativeOnboardingGateway(),
    initialLanguage: _settingsLanguage,
    preferredLanguage: preferredLanguage,
    useSessionCheck: fromHome,
    onLanguageSelected: fromHome
        ? (language) async {
            await Settings.instance.setLanguage(language.index);
            AppStrings.setLanguage(language);
          }
        : null,
  ),
  showHomeExit: fromHome,
  onInspect: (context, controller) async {
    if (controller.admission != Admission.inspectionOnly) return;
    await controller.gateway.stop();
    await Settings.instance.setLanguage(controller.progress.language.index);
    AppStrings.setLanguage(controller.progress.language);
    await FeatureUsageTracker.instance.init();
    await LanguagePackManager.instance.init();
    await NativeTtsBridge.instance.init();
    // Setup checks may expire during initialization. Runtime checks its own
    // Core health; onboarding does not seed it with a stale "ready" snapshot.
    if (!context.mounted || controller.admission != Admission.inspectionOnly) {
      return;
    }
    final opened = await openOnboardingInspection(
      context,
      controller,
      builder: (_) => AiCameraScreen(
        initialMode: AppMode.scan,
        managedInspection: fromHome,
      ),
    );
    if (opened &&
        fromHome &&
        context.mounted &&
        ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  },
);

Future<OnboardingV2Screen> createOnboardingV2Entry() async {
  await Settings.instance.init();
  return _setup(
    PreferencesOnboardingStore(await SharedPreferences.getInstance()),
  );
}

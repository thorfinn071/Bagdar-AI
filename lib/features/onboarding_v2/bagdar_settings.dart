import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/a11y_prefs.dart';
import '../../models/strings.dart';
import '../../services/haptic_service.dart';
import '../../services/settings_service.dart';
import '../../services/tts_service.dart';
import '../../theme/bagdar_theme.dart';
import '../../theme/bagdar_tokens.dart';
import '../../widgets/a11y/stepper_field.dart';
import '../../widgets/bagdar_ui.dart';
import 'bagdar_introduction.dart';
import 'bagdar_product_copy.dart';
import 'onboarding_copy.dart';
import 'onboarding_gateway.dart';

enum _WarningSample {
  stop('generic_obstacle_stop'),
  left('generic_obstacle_left'),
  camera('observation_camera_image_unavailable'),
  sensingLost('spatial_stop_sensing_unavailable');

  const _WarningSample(this.key);

  final String key;

  String get label => switch (this) {
    stop => bagdarText(
      'Obstacle ahead',
      'Препятствие впереди',
      'Алдағы кедергі',
    ),
    left => bagdarText(
      'Obstacle on the left',
      'Препятствие слева',
      'Сол жақтағы кедергі',
    ),
    camera => bagdarText('Camera image', 'Кадр с камеры', 'Камерадағы көрініс'),
    sensingLost => bagdarText(
      'Scan unavailable',
      'Осмотр недоступен',
      'Шолу қолжетімсіз',
    ),
  };
}

class BagdarSettings extends StatefulWidget {
  final OnboardingGateway gateway;
  final Future<void> Function(AppLanguage) onLanguageChanged;

  const BagdarSettings({
    super.key,
    required this.gateway,
    required this.onLanguageChanged,
  });

  @override
  State<BagdarSettings> createState() => _BagdarSettingsState();
}

class _BagdarSettingsState extends State<BagdarSettings>
    with WidgetsBindingObserver {
  final _settings = Settings.instance;
  bool _supportsHaptics = false;
  bool _sampling = false;
  int _sample = 0;
  _WarningSample _warning = _WarningSample.stop;
  Future<void>? _sampleStop;
  String? _voiceMessage;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(
      HapticService.safetyCapabilities().then((caps) {
        if (mounted) setState(() => _supportsHaptics = caps.hasVibrator);
      }),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _sampling) {
      unawaited(_stopSample());
    }
  }

  Future<void> _stopSample() async {
    final pending = _sampleStop;
    if (pending != null) return pending;
    ++_sample;
    final stop = widget.gateway.stop();
    setState(() {
      _sampleStop = stop;
    });
    try {
      await stop;
    } finally {
      if (mounted) {
        setState(() {
          _sampleStop = null;
          _sampling = false;
        });
      }
    }
  }

  Future<void> _previewVoice() async {
    if (_sampling) {
      await _stopSample();
      return;
    }
    final sample = ++_sample;
    final language = S.current;
    final text = S.get(_warning.key);
    setState(() {
      _sampling = true;
      _voiceMessage = null;
    });
    await TtsService.instance.setUserRate(_settings.speechRate);
    await TtsService.instance.setUserVolume(_settings.ttsVolume);
    if (!mounted || sample != _sample) return;
    final result = await widget.gateway.speak(text, language);
    if (!mounted || sample != _sample) return;
    final message = switch (result) {
      OnboardingSpeechResult.played ||
      OnboardingSpeechResult.interrupted => null,
      OnboardingSpeechResult.voiceUnavailable => OnboardingText.voiceMissing,
      OnboardingSpeechResult.engineUnavailable =>
        OnboardingText.speechEngineUnavailable,
      OnboardingSpeechResult.timedOut => OnboardingText.speechTimedOut,
      OnboardingSpeechResult.failed => OnboardingText.speechFailed,
    };
    setState(() {
      _sampling = false;
      _voiceMessage = message == null
          ? null
          : OnboardingCopy(language).t(message);
    });
  }

  Future<void> _openIntroduction() async {
    if (_sampling) await _stopSample();
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => BagdarIntroduction(
          gateway: widget.gateway,
          replay: true,
          onDone: () async => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_sampling && _sampleStop == null) unawaited(widget.gateway.stop());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    localeForSubtree: Locale(S.current.name),
    child: BagdarPage(
      title: S.get('settings'),
      children: [
        _section(S.get('settings_lang_label')),
        _choices(bagdarLanguages, S.current, (language) async {
          if (_sampling) await _stopSample();
          if (!mounted) return;
          await widget.onLanguageChanged(language);
          if (mounted) setState(() => _voiceMessage = null);
        }, itemLocale: (language) => Locale(language.name)),
        const Divider(height: BagdarSpacing.xl),
        _section(
          bagdarText(
            'Spoken feedback',
            'Голосовые предупреждения',
            'Дауыстық ескертулер',
          ),
        ),
        StepperField(
          label: S.get('settings_speech_rate'),
          value: _settings.speechRate,
          min: kSpeechRateMin,
          max: kSpeechRateMax,
          divisions: 9,
          formatValue: (value) => '${value.toStringAsFixed(1)}×',
          onChanged: (value) {
            unawaited(_settings.setSpeechRate(value));
            unawaited(TtsService.instance.setUserRate(value));
            setState(() {});
          },
        ),
        StepperField(
          label: S.get('settings_tts_volume'),
          value: _settings.ttsVolume,
          min: kTtsVolumeMin,
          max: kTtsVolumeMax,
          divisions: 5,
          formatValue: (value) => '${(value * 100).round()}%',
          onChanged: (value) {
            unawaited(_settings.setTtsVolume(value));
            unawaited(TtsService.instance.setUserVolume(value));
            setState(() {});
          },
        ),
        Text(
          bagdarText(
            'Choose a practice warning to hear while standing still.',
            'Выберите учебное предупреждение. Слушайте, оставаясь на месте.',
            'Жаттығуға арналған ескертуді таңдап, орныңызда тұрып тыңдаңыз.',
          ),
        ),
        _choices(
          {for (final warning in _WarningSample.values) warning: warning.label},
          _warning,
          (warning) async {
            setState(() {
              _warning = warning;
              _voiceMessage = null;
            });
          },
          enabled: !_sampling,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: BagdarSpacing.s),
          child: Text(S.get(_warning.key)),
        ),
        OutlinedButton.icon(
          icon: Icon(_sampling ? Icons.stop_rounded : Icons.volume_up_outlined),
          onPressed: _sampleStop == null ? _previewVoice : null,
          label: Text(
            _sampling
                ? OnboardingCopy(S.current).t(OnboardingText.stopSpeech)
                : bagdarText(
                    'Play warning sample',
                    'Прослушать предупреждение',
                    'Ескертуді тыңдау',
                  ),
          ),
        ),
        if (_voiceMessage != null)
          Padding(
            padding: const EdgeInsets.only(top: BagdarSpacing.s),
            child: BagdarStatusLine(
              icon: Icons.info_outline,
              title: _voiceMessage!,
              announce: true,
            ),
          ),
        if (_supportsHaptics) ...[
          const Divider(height: BagdarSpacing.xl),
          _section(S.get('settings_haptic_strength')),
          _choices(
            {
              for (final strength in HapticStrength.values)
                strength: S.get('haptic_${strength.name}'),
            },
            _settings.hapticStrength,
            (strength) async {
              await _settings.setHapticStrength(strength);
              HapticService.setStrengthMultiplier(strength.multiplier);
              if (mounted) setState(() {});
            },
          ),
        ],
        const Divider(height: BagdarSpacing.xl),
        _section(
          bagdarText(
            'Appearance and accessibility',
            'Оформление и доступность',
            'Көрініс және қолжетімділік',
          ),
        ),
        _choices(
          {
            for (final theme in BagdarThemeName.values)
              theme: S.get('theme_${theme.id}'),
          },
          bagdarThemeNotifier.value,
          (theme) async {
            await setBagdarTheme(theme);
            if (mounted) setState(() {});
          },
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(S.get('pitch_black_ui')),
          value: _settings.pitchBlackUi,
          onChanged: (enabled) async {
            await _settings.setPitchBlackUi(enabled);
            if (mounted) setState(() {});
          },
        ),
        const Divider(height: BagdarSpacing.xl),
        _section(S.get('inspection_help')),
        OutlinedButton.icon(
          onPressed: _openIntroduction,
          icon: const Icon(Icons.replay_rounded),
          label: Text(replayIntroduction),
        ),
      ],
    ),
  );

  Widget _section(String label) => Padding(
    padding: const EdgeInsets.only(bottom: BagdarSpacing.s),
    child: Semantics(
      header: true,
      child: Text(label, style: Theme.of(context).textTheme.titleLarge),
    ),
  );

  Widget _choices<T>(
    Map<T, String> labels,
    T selected,
    Future<void> Function(T) change, {
    bool enabled = true,
    Locale Function(T)? itemLocale,
  }) => Wrap(
    spacing: BagdarSpacing.s,
    runSpacing: BagdarSpacing.xs,
    children: [
      for (final entry in labels.entries)
        // Read as one radio option of a group ("checked"/"not checked"),
        // not as an independent button. The chip's own node is hidden so
        // each option is a single stop.
        Semantics(
          container: true,
          inMutuallyExclusiveGroup: true,
          checked: entry.key == selected,
          enabled: enabled,
          label: entry.value,
          localeForSubtree: itemLocale?.call(entry.key),
          onTap: enabled && entry.key != selected
              ? () => unawaited(change(entry.key))
              : null,
          child: ExcludeSemantics(
            child: ChoiceChip(
              label: Text(entry.value),
              selected: entry.key == selected,
              materialTapTargetSize: MaterialTapTargetSize.padded,
              visualDensity: VisualDensity.standard,
              onSelected: enabled
                  ? (selected) {
                      if (selected) unawaited(change(entry.key));
                    }
                  : null,
            ),
          ),
        ),
    ],
  );
}

class BagdarHelp extends StatelessWidget {
  const BagdarHelp({super.key});

  @override
  Widget build(BuildContext context) => Semantics(
    localeForSubtree: Locale(S.current.name),
    child: BagdarPage(
      title: S.get('inspection_help'),
      children: [
        BagdarStatusLine(
          icon: Icons.center_focus_weak_rounded,
          title: bagdarText(
            'Scan while standing still',
            'Сканируйте, оставаясь на месте',
            'Орныңызда тұрып сканерлеңіз',
          ),
          detail: '$scanPurpose $checkBeforeScan',
        ),
        const SizedBox(height: BagdarSpacing.l),
        BagdarStatusLine(
          icon: Icons.hearing_rounded,
          title: bagdarText(
            'Listen for warnings',
            'Слушайте предупреждения',
            'Ескертулерге құлақ түріңіз',
          ),
          detail: '$scanLimits $silenceLimit',
        ),
        const SizedBox(height: BagdarSpacing.l),
        BagdarStatusLine(
          icon: Icons.shield_outlined,
          title: bagdarText(
            'Use your usual mobility aids',
            'Пользуйтесь привычными средствами ориентирования',
            'Үйреншікті көмекші құралдарыңызды қолданыңыз',
          ),
          detail: mobilityAids,
        ),
      ],
    ),
  );
}

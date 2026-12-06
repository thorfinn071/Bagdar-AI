import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/strings.dart';
import '../../theme/bagdar_theme.dart';
import '../../theme/bagdar_tokens.dart';
import '../../widgets/bagdar_ui.dart';
import 'bagdar_product_copy.dart';
import 'onboarding_copy.dart';
import 'onboarding_gateway.dart';
import 'onboarding_state.dart';

class BagdarIntroduction extends StatefulWidget {
  final OnboardingGateway gateway;
  final Future<void> Function() onDone;
  final Future<void> Function(AppLanguage)? onLanguageChanged;
  final bool replay;

  const BagdarIntroduction({
    super.key,
    required this.gateway,
    required this.onDone,
    this.onLanguageChanged,
    this.replay = false,
  });

  @override
  State<BagdarIntroduction> createState() => _BagdarIntroductionState();
}

class _BagdarIntroductionState extends State<BagdarIntroduction>
    with WidgetsBindingObserver {
  final _scroll = ScrollController();
  final _heading = FocusNode(skipTraversal: true);
  int _step = 0;
  int _narration = 0;
  int _permissionRead = 0;
  bool _speaking = false;
  bool _busy = false;
  bool _permissionAsked = false;
  CameraAccess _access = CameraAccess.notRequested;
  String? _message;

  OnboardingCopy get _copy => OnboardingCopy(S.current);

  ({String title, String body, IconData icon}) get _page => switch (_step) {
    0 => (
      title: bagdarText(
        'Welcome to Bagdar AI',
        'Добро пожаловать в Bagdar AI',
        'Bagdar AI қолданбасына қош келдіңіз',
      ),
      body: scanPurpose,
      icon: Icons.center_focus_weak_rounded,
    ),
    1 => (
      title: bagdarText(
        'How scanning works',
        'Как работает сканирование',
        'Сканерлеу қалай жұмыс істейді',
      ),
      body: bagdarText(
        'Point your phone’s rear camera ahead while standing still. Bagdar analyzes the image on your phone and can speak a warning when it detects a possible obstacle.',
        'Оставаясь на месте, направьте заднюю камеру вперёд. Bagdar анализирует изображение на телефоне и может предупредить голосом о возможном препятствии.',
        'Орныңызда тұрып, телефонның артқы камерасын алға бағыттаңыз. Bagdar кескінді телефонда талдайды және ықтимал кедергі байқаса, дауыспен ескерте алады.',
      ),
      icon: Icons.hearing_rounded,
    ),
    2 => (
      title: bagdarText(
        'Know the limits',
        'Возможности и ограничения',
        'Қолданбаның шектеулері',
      ),
      body: scanLimits,
      icon: Icons.shield_outlined,
    ),
    _ => (
      title: bagdarText('Camera access', 'Доступ к камере', 'Камераға рұқсат'),
      body: cameraPurpose,
      icon: Icons.videocam_outlined,
    ),
  };

  String get _stepLabel => bagdarText(
    'Step ${_step + 1} of 4',
    'Шаг ${_step + 1} из 4',
    '${_step + 1}-қадам, барлығы 4',
  );

  String get _detail => switch (_step) {
    2 => '$silenceLimit $mobilityAids',
    3 => checkBeforeScan,
    _ => '',
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _step == 3 && !_busy) {
      unawaited(_readPermission());
    } else if (state != AppLifecycleState.resumed && _speaking) {
      unawaited(_stopNarration());
    }
  }

  Future<void> _readPermission() async {
    final read = ++_permissionRead;
    final result = await widget.gateway.cameraPermission();
    if (!mounted || read != _permissionRead || _step != 3) return;
    setState(() {
      _access = result == CameraAccess.denied && !_permissionAsked
          ? CameraAccess.notRequested
          : result;
    });
  }

  Future<void> _stopNarration() async {
    if (!_speaking) return;
    ++_narration;
    setState(() => _speaking = false);
    await widget.gateway.stop();
  }

  Future<void> _listen() async {
    if (_speaking) {
      await _stopNarration();
      return;
    }
    final read = ++_narration;
    final page = _page;
    setState(() {
      _speaking = true;
      _message = null;
    });
    final result = await widget.gateway.speak(
      '$_stepLabel. ${page.title}. ${page.body} $_detail',
      S.current,
    );
    if (!mounted || read != _narration) return;
    setState(() {
      _speaking = false;
      if (result != OnboardingSpeechResult.played &&
          result != OnboardingSpeechResult.interrupted) {
        _message = _copy.t(OnboardingText.speechEngineUnavailable);
      }
    });
  }

  Future<void> _changeStep(int step) async {
    if (_busy) return;
    if (_speaking) {
      setState(() => _busy = true);
      await _stopNarration();
      if (!mounted) return;
    }
    setState(() {
      _step = step;
      _message = null;
      _busy = false;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _heading.requestFocus();
    if (step == 3 && !widget.replay) await _readPermission();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await _stopNarration();
      if (mounted) await action();
    } catch (_) {
      if (mounted) _message = _copy.t(OnboardingText.saveError);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _allowCamera() => _run(() async {
    ++_permissionRead;
    _permissionAsked = true;
    if (_access == CameraAccess.permanentlyDenied) {
      if (!await widget.gateway.openSettings() && mounted) {
        _message = _copy.t(OnboardingText.cameraSettingsUnavailable);
      }
      await _readPermission();
      return;
    }
    final result = await widget.gateway.cameraPermission(request: true);
    if (mounted) _access = result;
  });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_speaking) unawaited(widget.gateway.stop());
    _heading.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = BagdarTheme.colorsOf(context);
    final type = Theme.of(context).textTheme;
    final page = _page;
    final camera = _step == 3;
    final granted = _access == CameraAccess.granted;
    final cameraAction =
        camera &&
        !widget.replay &&
        !granted &&
        _access != CameraAccess.restricted;
    return PopScope(
      canPop: widget.replay && _step == 0 && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _step > 0) unawaited(_changeStep(_step - 1));
      },
      child: Semantics(
        localeForSubtree: Locale(S.current.name),
        child: Scaffold(
          body: BagdarFlow(
            controller: _scroll,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // One compact header row: Back (from step 2) and the step
                // counter share a fixed-height line, so the page does not
                // jump between steps and the first step keeps its main
                // action on screen.
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(
                    children: [
                      if (_step > 0 || widget.replay)
                        BagdarBackButton(
                          onPressed: _busy
                              ? null
                              : () {
                                  if (_step > 0) {
                                    unawaited(_changeStep(_step - 1));
                                  } else {
                                    Navigator.of(context).maybePop();
                                  }
                                },
                        ),
                      const SizedBox(width: BagdarSpacing.m),
                      // Spoken as part of the heading instead. Wraps rather
                      // than pushing Back off screen at large text sizes.
                      Expanded(
                        child: ExcludeSemantics(
                          child: Text(
                            _stepLabel,
                            textAlign: TextAlign.end,
                            style: type.bodySmall,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: BagdarSpacing.s),
                ExcludeSemantics(
                  child: Row(
                    children: [
                      for (var segment = 0; segment < 4; segment++)
                        Expanded(
                          child: Container(
                            height: 4,
                            margin: EdgeInsets.only(right: segment < 3 ? 6 : 0),
                            color: segment <= _step
                                ? colors.accentPrimary
                                : colors.divider,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: BagdarSpacing.xl),
                BagdarMark(size: 64, icon: page.icon),
                const SizedBox(height: BagdarSpacing.l),
                Focus(
                  focusNode: _heading,
                  includeSemantics: false,
                  child: Semantics(
                    header: true,
                    liveRegion: !_speaking,
                    child: Text(
                      page.title,
                      semanticsLabel: '$_stepLabel. ${page.title}',
                      style: type.headlineLarge,
                    ),
                  ),
                ),
                if (_step == 0 && widget.onLanguageChanged != null) ...[
                  const SizedBox(height: BagdarSpacing.l),
                  // Language comes before any other text: someone who got the
                  // wrong language cannot follow the rest of the page. The
                  // group title is in all three languages for the same reason.
                  Semantics(
                    header: true,
                    child: Text(
                      'Тіл · Язык · Language',
                      key: const Key('intro-language-title'),
                      style: type.titleSmall,
                    ),
                  ),
                  const SizedBox(height: BagdarSpacing.s),
                  BagdarChoiceGroup<AppLanguage>(
                    key: const Key('intro-language'),
                    labels: bagdarLanguages,
                    selected: S.current,
                    enabled: !_busy,
                    itemLocale: (language) => Locale(language.name),
                    onChanged: (language) =>
                        _run(() => widget.onLanguageChanged!(language)),
                  ),
                ],
                const SizedBox(height: BagdarSpacing.m),
                Text(page.body, style: type.bodyLarge),
                if (_detail.isNotEmpty) ...[
                  const SizedBox(height: BagdarSpacing.m),
                  Text(_detail, style: type.bodyMedium),
                ],
                const SizedBox(height: BagdarSpacing.s),
                TextButton.icon(
                  onPressed: _busy ? null : _listen,
                  icon: Icon(
                    _speaking ? Icons.stop_rounded : Icons.volume_up_outlined,
                  ),
                  label: Text(
                    _speaking
                        ? _copy.t(OnboardingText.stopSpeech)
                        : readStepAloud,
                  ),
                ),
                if (_message != null) ...[
                  const SizedBox(height: BagdarSpacing.s),
                  BagdarStatusLine(
                    icon: Icons.info_outline,
                    title: _message!,
                    announce: true,
                  ),
                ],
              ],
            ),
            actions: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (camera &&
                    !widget.replay &&
                    _access != CameraAccess.notRequested) ...[
                  BagdarStatusLine(
                    icon: granted
                        ? Icons.check_circle_outline
                        : Icons.info_outline,
                    title: _copy.cameraAccessDescription(_access),
                    announce: true,
                  ),
                  const SizedBox(height: BagdarSpacing.m),
                ],
                if (!camera)
                  FilledButton(
                    onPressed: _busy ? null : () => _changeStep(_step + 1),
                    child: Text(_copy.t(OnboardingText.next)),
                  )
                else ...[
                  FilledButton(
                    onPressed: _busy
                        ? null
                        : cameraAction
                        ? _allowCamera
                        : () => _run(widget.onDone),
                    child: Text(
                      cameraAction
                          ? (_access == CameraAccess.permanentlyDenied
                                ? bagdarText(
                                    'Open device settings',
                                    'Открыть настройки устройства',
                                    'Құрылғы баптауларын ашу',
                                  )
                                : _copy.t(OnboardingText.cameraRequest))
                          : returnHome,
                    ),
                  ),
                  if (cameraAction)
                    TextButton(
                      onPressed: _busy ? null : () => _run(widget.onDone),
                      child: Text(
                        bagdarText(
                          'Continue without camera',
                          'Продолжить без камеры',
                          'Камерасыз жалғастыру',
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

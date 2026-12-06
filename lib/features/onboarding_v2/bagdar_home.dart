import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/strings.dart';
import '../../services/settings_service.dart';
import '../../theme/bagdar_tokens.dart';
import '../../widgets/bagdar_ui.dart';
import 'bagdar_introduction.dart';
import 'bagdar_product_copy.dart';
import 'bagdar_settings.dart';
import 'onboarding_copy.dart';
import 'onboarding_gateway.dart';
import 'onboarding_state.dart';

class BagdarHome extends StatefulWidget {
  static const introductionKey = 'bagdar_introduction_v1_complete';

  final SharedPreferences preferences;
  final OnboardingGateway gateway;
  final Future<void> Function(BuildContext) openScan;

  const BagdarHome({
    super.key,
    required this.preferences,
    required this.gateway,
    required this.openScan,
  });

  @override
  State<BagdarHome> createState() => _BagdarHomeState();
}

class _BagdarHomeState extends State<BagdarHome> with WidgetsBindingObserver {
  late bool _introduced =
      widget.preferences.getBool(BagdarHome.introductionKey) == true;
  CameraAccess _permission = CameraAccess.notRequested;
  // The first read only replaces the placeholder state and is not news.
  // Later changes (e.g. access revoked in Android Settings) are announced.
  bool _permissionKnown = false;
  bool _announcePermission = false;
  bool _opening = false;
  int _permissionRead = 0;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_introduced) unawaited(_readPermission());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _introduced && !_opening) {
      unawaited(_readPermission());
    }
  }

  Future<void> _readPermission() async {
    final read = ++_permissionRead;
    final permission = await widget.gateway.cameraPermission();
    if (mounted && read == _permissionRead) {
      setState(() {
        if (_permissionKnown && permission != _permission) {
          _announcePermission = true;
        }
        _permissionKnown = true;
        _permission = permission;
      });
    }
  }

  Future<void> _finishIntroduction() async {
    if (!await widget.preferences.setBool(BagdarHome.introductionKey, true)) {
      throw StateError('introduction_write_failed');
    }
    if (!mounted) return;
    setState(() => _introduced = true);
    await _readPermission();
  }

  Future<void> _setLanguage(AppLanguage language) async {
    await Settings.instance.setLanguage(language.index);
    if (mounted) setState(() => S.setLanguage(language));
  }

  Future<void> _openScan() async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _message = null;
    });
    try {
      await widget.openScan(context);
      if (mounted) await _readPermission();
    } catch (_) {
      if (mounted) {
        _message = OnboardingCopy(S.current).t(OnboardingText.bootError);
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_introduced) {
      return BagdarIntroduction(
        gateway: widget.gateway,
        onDone: _finishIntroduction,
        onLanguageChanged: _setLanguage,
      );
    }
    final type = Theme.of(context).textTheme;
    final access = _permission == CameraAccess.granted;
    final permissionCopy = OnboardingCopy(S.current);
    return Semantics(
      localeForSubtree: Locale(S.current.name),
      child: Scaffold(
        body: BagdarFlow(
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const BagdarMark(),
                  const SizedBox(width: BagdarSpacing.m),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text('Bagdar AI', style: type.titleLarge),
                    ),
                  ),
                  IconButton(
                    tooltip: S.get('settings'),
                    onPressed: _opening
                        ? null
                        : () => Navigator.of(context).push<void>(
                            MaterialPageRoute(
                              builder: (_) => BagdarSettings(
                                gateway: widget.gateway,
                                onLanguageChanged: _setLanguage,
                              ),
                            ),
                          ),
                    icon: const Icon(Icons.settings_outlined),
                  ),
                ],
              ),
              const SizedBox(height: BagdarSpacing.xl * 2),
              Semantics(
                header: true,
                child: Text(
                  bagdarText(
                    'Check your surroundings',
                    'Осмотрите пространство вокруг',
                    'Айналаңызды шолыңыз',
                  ),
                  style: type.displayLarge,
                ),
              ),
              const SizedBox(height: BagdarSpacing.m),
              Text(scanPurpose, style: type.bodyLarge),
              const SizedBox(height: BagdarSpacing.xl),
              const Divider(),
              const SizedBox(height: BagdarSpacing.m),
              BagdarStatusLine(
                icon: access
                    ? Icons.check_circle_outline
                    : Icons.videocam_outlined,
                title: _permission == CameraAccess.denied
                    ? bagdarText(
                        'Camera access needed',
                        'Нужен доступ к камере',
                        'Камераға рұқсат қажет',
                      )
                    : permissionCopy.cameraAccessDescription(_permission),
                detail: checkBeforeScan,
                announce: _announcePermission,
              ),
              if (_message != null) ...[
                const SizedBox(height: BagdarSpacing.m),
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
              FilledButton.icon(
                key: const Key('bagdar-start-scan'),
                onPressed: _opening ? null : _openScan,
                icon: const Icon(Icons.center_focus_weak_rounded),
                label: Text(
                  bagdarText(
                    'Start scanning',
                    'Начать сканирование',
                    'Сканерлеуді бастау',
                  ),
                ),
              ),
              const SizedBox(height: BagdarSpacing.s),
              TextButton.icon(
                onPressed: _opening
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute(builder: (_) => const BagdarHelp()),
                      ),
                icon: const Icon(Icons.help_outline_rounded),
                label: Text(S.get('inspection_help')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';

import '../camera/inspection_scene_status.dart';
import '../camera/inspection_system_status.dart';
import '../camera/sos_ui_state.dart';
import '../services/sos_service.dart';
import '../features/onboarding_v2/bagdar_product_copy.dart';
import '../models/strings.dart';
import '../theme/bagdar_theme.dart';
import '../theme/bagdar_tokens.dart';
import 'sos_controls.dart';
import 'bagdar_ui.dart';

Locale get inspectionLocale => switch (S.current) {
  AppLanguage.ru => const Locale('ru', 'RU'),
  AppLanguage.kk => const Locale('kk', 'KZ'),
  AppLanguage.en => const Locale('en', 'US'),
};

enum InspectionScanPhase {
  starting,
  scanning,
  paused,
  cameraUnavailable,
  permissionDenied,
  permissionPermanent,
  permissionRestricted,
}

/// The production camera composition. Its ordinary actions are siblings of
/// the physical gesture region, so activating a button cannot invoke a gesture.
class InspectionSurface extends StatelessWidget {
  final Widget background;
  final Widget? recovery;
  final List<Widget> overlays;
  final Widget? researchControls;
  final Widget? voiceControls;
  final bool screenCurtain;
  final SosUiState sosState;
  final InspectionSystemStatus status;
  final VoidCallback onStatus;
  final VoidCallback onSettings;
  final VoidCallback onHelp;
  final VoidCallback? onFinish;
  final VoidCallback onSos;
  final VoidCallback onCancelSos;
  final VoidCallback onDismissSos;
  final SosActions? sosActions;
  final SosReadiness? sosReadiness;
  final InspectionScanPhase? scanPhase;
  final bool criticalProximity;
  final bool obstacleWarning;
  final VoidCallback? onPause;
  final VoidCallback? onResume;
  final VoidCallback? onRecoverPermission;

  const InspectionSurface({
    super.key,
    required this.background,
    this.recovery,
    this.overlays = const [],
    this.researchControls,
    this.voiceControls,
    required this.screenCurtain,
    required this.sosState,
    required this.status,
    required this.onStatus,
    required this.onSettings,
    required this.onHelp,
    required this.onFinish,
    required this.onSos,
    required this.onCancelSos,
    required this.onDismissSos,
    this.sosActions,
    this.sosReadiness,
    this.scanPhase,
    this.criticalProximity = false,
    this.obstacleWarning = false,
    this.onPause,
    this.onResume,
    this.onRecoverPermission,
  });

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      if (scanPhase == null) background,
      if (screenCurtain)
        const IgnorePointer(child: ColoredBox(color: Colors.black)),
      Semantics(
        localeForSubtree: inspectionLocale,
        child: Opacity(
          opacity: screenCurtain ? 0 : 1,
          alwaysIncludeSemantics: true,
          child: SafeArea(
            child: scanPhase != null
                ? _productSurface(context)
                : Column(
                    children: [
                      if (sosState.phase == SosUiPhase.idle)
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: SosControls(
                            state: sosState,
                            onSend: onSos,
                            onCancelCountdown: onCancelSos,
                            onDismiss: onDismissSos,
                            actions: sosActions,
                            readiness: sosReadiness,
                          ),
                        ),
                      Expanded(
                        child: LayoutBuilder(
                          builder: (context, bounds) => Column(
                            children: [
                              Expanded(
                                child: recovery ?? const SizedBox.expand(),
                              ),
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight:
                                      bounds.maxHeight *
                                      (recovery == null ? .8 : .6),
                                ),
                                child: SingleChildScrollView(
                                  key: const Key('inspection-commands-scroll'),
                                  padding: const EdgeInsets.all(16),
                                  child: InspectionControls(
                                    status: status,
                                    onStatus: onStatus,
                                    onSettings: onSettings,
                                    onHelp: onHelp,
                                    onFinish: onFinish,
                                    researchControls: researchControls,
                                    voiceControls: voiceControls,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
      ...overlays,
      if (sosState.phase != SosUiPhase.idle)
        SosSurface(
          state: sosState,
          screenCurtain: screenCurtain,
          onSend: onSos,
          onCancelCountdown: onCancelSos,
          onDismiss: onDismissSos,
          actions: sosActions,
        ),
    ],
  );

  Widget _productSurface(BuildContext context) {
    final scanning = scanPhase == InspectionScanPhase.scanning;
    return LayoutBuilder(
      builder: (context, bounds) {
        // Leave room for the primary controls at large text sizes and in
        // landscape while preserving the existing interactive preview area.
        final previewHeight = scanning
            ? (bounds.maxHeight * .34).clamp(48.0, 320.0)
            : 0.0;
        return Column(
          children: [
            if (scanning)
              SizedBox(
                height: previewHeight,
                width: double.infinity,
                child: ClipRect(child: background),
              ),
            Expanded(
              child: Material(
                color: BagdarTheme.colorsOf(context).surfaceBg,
                child: SingleChildScrollView(
                  key: const Key('inspection-commands-scroll'),
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: BagdarSpacing.contentMaxWidth,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _scanControls(context),
                          const SizedBox(height: 16),
                          if (sosState.phase == SosUiPhase.idle)
                            SosControls(
                              state: sosState,
                              onSend: onSos,
                              onCancelCountdown: onCancelSos,
                              onDismiss: onDismissSos,
                              actions: sosActions,
                              readiness: sosReadiness,
                            ),
                          if (voiceControls != null) voiceControls!,
                          if (researchControls != null) researchControls!,
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _scanControls(BuildContext context) {
    final colors = BagdarTheme.colorsOf(context);
    final phase = scanPhase!;
    final (label, icon, detail) = switch (phase) {
      InspectionScanPhase.starting => (
        bagdarText(
          'Starting camera',
          'Запуск камеры',
          'Камера іске қосылып жатыр',
        ),
        Icons.videocam_outlined,
        bagdarText(
          'Hold the phone steady.',
          'Держите телефон неподвижно.',
          'Телефонды қозғалмай ұстаңыз.',
        ),
      ),
      InspectionScanPhase.scanning => (
        scanningLabel,
        Icons.center_focus_weak_rounded,
        null,
      ),
      InspectionScanPhase.paused => (
        scanPausedLabel,
        Icons.pause_circle_outline,
        bagdarText(
          'Stand still and hold the phone steady before resuming.',
          'Прежде чем продолжить, остановитесь и держите телефон неподвижно.',
          'Жалғастырмас бұрын орныңызда тұрып, телефонды қозғалмай ұстаңыз.',
        ),
      ),
      InspectionScanPhase.cameraUnavailable => (
        S.get('inspection_run_camera_unavailable'),
        Icons.videocam_off_outlined,
        S.get('inspection_camera_recovery'),
      ),
      InspectionScanPhase.permissionDenied ||
      InspectionScanPhase.permissionPermanent ||
      InspectionScanPhase.permissionRestricted => (
        S.get('camera_perm_title'),
        Icons.no_photography_outlined,
        phase == InspectionScanPhase.permissionRestricted
            ? bagdarText(
                'This device restricts access to the camera.',
                'Устройство ограничивает доступ к камере.',
                'Бұл құрылғы камераға кіруді шектейді.',
              )
            : cameraPurpose,
      ),
    };
    final observation = status.scene.observation;
    final caution =
        obstacleWarning ||
        observation == InspectionObservationState.possibleObstacle ||
        observation == InspectionObservationState.stale ||
        observation == InspectionObservationState.unavailable ||
        observation == InspectionObservationState.adjustPhone;
    final action = switch (phase) {
      InspectionScanPhase.scanning => (
        bagdarText('Pause', 'Пауза', 'Кідірту'),
        Icons.pause_rounded,
        onPause,
      ),
      InspectionScanPhase.paused => (
        bagdarText(
          'Resume scan',
          'Продолжить сканирование',
          'Сканерлеуді жалғастыру',
        ),
        Icons.play_arrow_rounded,
        onResume,
      ),
      InspectionScanPhase.cameraUnavailable => (
        S.get('inspection_retry_camera'),
        Icons.refresh_rounded,
        onResume,
      ),
      InspectionScanPhase.permissionDenied => (
        S.get('inspection_retry_permission'),
        Icons.videocam_outlined,
        onRecoverPermission,
      ),
      InspectionScanPhase.permissionPermanent => (
        S.get('inspection_system_settings'),
        Icons.settings_outlined,
        onRecoverPermission,
      ),
      _ => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BagdarStatusLine(
          header: true,
          icon: icon,
          title: label,
          detail: detail,
          announce: true,
        ),
        if (phase == InspectionScanPhase.scanning) ...[
          const SizedBox(height: 12),
          BagdarCard(
            child: BagdarStatusLine(
              key: const Key('inspection-observation'),
              icon: criticalProximity
                  ? Icons.warning_rounded
                  : caution
                  ? Icons.info_outline_rounded
                  : Icons.visibility_outlined,
              title: criticalProximity
                  ? bagdarText(
                      'Urgent obstacle warning. Stay still.',
                      'Срочное предупреждение о препятствии. Оставайтесь на месте.',
                      'Кедергі туралы шұғыл ескерту. Орныңызда тұрыңыз.',
                    )
                  : obstacleWarning
                  ? S.get('inspection_observation_possibleObstacle')
                  : status.observationText,
              color: criticalProximity
                  ? colors.stateDanger
                  : caution
                  ? colors.stateWarning
                  : null,
            ),
          ),
        ],
        const SizedBox(height: 16),
        if (action != null)
          FilledButton.icon(
            key: const Key('inspection-scan-action'),
            onPressed: action.$3,
            icon: Icon(action.$2),
            label: Text(action.$1),
          ),
        if (action != null && onFinish != null) const SizedBox(height: 8),
        if (onFinish != null)
          OutlinedButton.icon(
            key: const Key('inspection-finish'),
            onPressed: onFinish,
            icon: const Icon(Icons.stop_rounded),
            label: Text(
              bagdarText(
                'Stop scan',
                'Завершить сканирование',
                'Сканерлеуді аяқтау',
              ),
            ),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: onStatus,
              child: Text(S.get('core_health_status')),
            ),
            TextButton(onPressed: onSettings, child: Text(S.get('settings'))),
            TextButton(
              onPressed: onHelp,
              child: Text(S.get('inspection_help')),
            ),
          ],
        ),
        const Divider(),
      ],
    );
  }
}

class InspectionControls extends StatelessWidget {
  final InspectionSystemStatus status;
  final VoidCallback onStatus, onSettings, onHelp;
  final VoidCallback? onFinish;
  final Widget? researchControls;
  final Widget? voiceControls;

  const InspectionControls({
    super.key,
    required this.status,
    required this.onStatus,
    required this.onSettings,
    required this.onHelp,
    required this.onFinish,
    this.researchControls,
    this.voiceControls,
  });

  @override
  Widget build(BuildContext context) {
    const style = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(48, 56)),
      padding: WidgetStatePropertyAll(EdgeInsets.all(16)),
      alignment: Alignment.centerLeft,
    );
    Widget action(
      String key,
      String label,
      IconData icon,
      VoidCallback? run, {
      String? semanticsLabel,
    }) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: OutlinedButton.icon(
        key: Key(key),
        style: style,
        onPressed: run,
        icon: Icon(icon),
        label: Text(S.get(label), semanticsLabel: semanticsLabel),
      ),
    );
    return BagdarCard(
      padding: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Text(
                S.get('inspection_title'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (voiceControls != null) voiceControls!,
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                status.observationText,
                key: const Key('inspection-observation'),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                status.movementText,
                key: const Key('inspection-movement-limit'),
              ),
            ),
            action(
              'inspection-status',
              'core_health_status',
              Icons.info_outline,
              onStatus,
              semanticsLabel:
                  '${S.get('core_health_status')}. '
                  '${status.observationText}. ${status.movementText}',
            ),
            action(
              'inspection-settings',
              'settings',
              Icons.settings_outlined,
              onSettings,
            ),
            action(
              'inspection-help',
              'inspection_help',
              Icons.help_outline,
              onHelp,
            ),
            action(
              'inspection-finish',
              'inspection_finish',
              Icons.stop_circle_outlined,
              onFinish,
            ),
            if (researchControls != null) researchControls!,
          ],
        ),
      ),
    );
  }
}

class InspectionPermissionRecovery extends StatelessWidget {
  final VoidCallback onRetry, onSystemSettings;
  const InspectionPermissionRecovery({
    super.key,
    required this.onRetry,
    required this.onSystemSettings,
  });

  @override
  Widget build(BuildContext context) => Material(
    color: BagdarTheme.colorsOf(context).surfaceBg,
    child: SingleChildScrollView(
      key: const Key('inspection-recovery-scroll'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(header: true, child: Text(S.get('camera_perm_title'))),
          const SizedBox(height: 12),
          Text(S.get('inspection_permission_recovery')),
          const SizedBox(height: 12),
          OutlinedButton(
            key: const Key('inspection-permission-retry'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 56)),
            onPressed: onRetry,
            child: Text(S.get('inspection_retry_permission')),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            key: const Key('inspection-system-settings'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 56)),
            onPressed: onSystemSettings,
            child: Text(S.get('inspection_system_settings')),
          ),
        ],
      ),
    ),
  );
}

class InspectionCameraRecovery extends StatelessWidget {
  final VoidCallback? onRetry;
  const InspectionCameraRecovery({super.key, required this.onRetry});

  @override
  Widget build(BuildContext context) => Material(
    color: BagdarTheme.colorsOf(context).surfaceBg,
    child: SingleChildScrollView(
      key: const Key('inspection-camera-recovery-scroll'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(S.get('inspection_camera_paused')),
          ),
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: Text(S.get('inspection_camera_recovery')),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            key: const Key('inspection-camera-retry'),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(48, 56),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
            ),
            onPressed: onRetry,
            child: Text(S.get('inspection_retry_camera')),
          ),
        ],
      ),
    ),
  );
}

class InspectionHelpDialog extends StatelessWidget {
  const InspectionHelpDialog({super.key});

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(S.get('inspection_help')),
    content: SingleChildScrollView(child: Text(S.get('inspection_help_body'))),
    actions: [
      TextButton(
        style: TextButton.styleFrom(minimumSize: const Size(48, 56)),
        onPressed: () => Navigator.pop(context),
        child: Text(S.get('inspection_close')),
      ),
    ],
  );
}

class InspectionStatusDialog extends StatelessWidget {
  final InspectionSystemStatus status;
  final VoidCallback onRepeat;
  const InspectionStatusDialog({
    super.key,
    required this.status,
    required this.onRepeat,
  });

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(S.get('core_health_status')),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(status.observationText),
          const SizedBox(height: 12),
          Text(status.clearanceText),
          const SizedBox(height: 12),
          Text(status.movementText),
          const SizedBox(height: 16),
          Text(status.summary),
          for (final line in status.details)
            Padding(padding: const EdgeInsets.only(top: 12), child: Text(line)),
          const SizedBox(height: 12),
          Text(S.get('inspection_status_limits')),
        ],
      ),
    ),
    actions: [
      TextButton(
        key: const Key('inspection-repeat-status'),
        style: TextButton.styleFrom(minimumSize: const Size(48, 56)),
        onPressed: onRepeat,
        child: Text(S.get('inspection_repeat_status')),
      ),
      TextButton(
        style: TextButton.styleFrom(minimumSize: const Size(48, 56)),
        onPressed: () => Navigator.pop(context),
        child: Text(S.get('inspection_close')),
      ),
    ],
  );
}

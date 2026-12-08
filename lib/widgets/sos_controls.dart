import 'package:flutter/material.dart';

import '../camera/sos_ui_state.dart';
import '../models/strings.dart';
import '../services/sos_service.dart';
import '../theme/bagdar_theme.dart';
import '../theme/bagdar_tokens.dart';

Locale _sosLocale() => switch (S.current) {
  AppLanguage.ru => const Locale('ru', 'RU'),
  AppLanguage.kk => const Locale('kk', 'KZ'),
  AppLanguage.en => const Locale('en', 'US'),
};

class SosActions {
  final VoidCallback dial;
  final VoidCallback draft;
  final VoidCallback configureContact;
  final VoidCallback allowSms;
  final VoidCallback repeatStatus;

  const SosActions({
    required this.dial,
    required this.draft,
    required this.configureContact,
    required this.allowSms,
    required this.repeatStatus,
  });
}

/// Mounted last in the camera Stack. The curtain keeps the idle control dark
/// while retaining its position, hit target and accessible action.
class SosSurface extends StatelessWidget {
  final SosUiState state;
  final bool screenCurtain;
  final VoidCallback onSend;
  final VoidCallback onCancelCountdown;
  final VoidCallback onDismiss;
  final SosActions? actions;

  const SosSurface({
    super.key,
    required this.state,
    required this.screenCurtain,
    required this.onSend,
    required this.onCancelCountdown,
    required this.onDismiss,
    this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final controls = Semantics(
      localeForSubtree: _sosLocale(),
      child: SosControls(
        state: state,
        onSend: onSend,
        onCancelCountdown: onCancelCountdown,
        onDismiss: onDismiss,
        actions: actions,
      ),
    );
    if (state.phase == SosUiPhase.idle) {
      return Positioned(
        top: 0,
        right: 0,
        left: 0,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Opacity(
              opacity: screenCurtain ? 0 : 1,
              alwaysIncludeSemantics: true,
              child: controls,
            ),
          ),
        ),
      );
    }
    // Preserve the existing visible emergency override of the screen curtain.
    return Positioned.fill(
      child: BlockSemantics(
        child: ColoredBox(
          color: Colors.black.withValues(alpha: 0.7),
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: controls,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Explicit SOS controls, also mounted when the camera's screen curtain is on.
/// Speech is delivered by the existing emergency coordinator, not this view.
class SosControls extends StatefulWidget {
  final SosUiState state;
  final VoidCallback onSend;
  final VoidCallback onCancelCountdown;
  final VoidCallback onDismiss;
  final SosActions? actions;
  final SosReadiness? readiness;

  const SosControls({
    super.key,
    required this.state,
    required this.onSend,
    required this.onCancelCountdown,
    required this.onDismiss,
    this.actions,
    this.readiness,
  });

  @override
  State<SosControls> createState() => _SosControlsState();
}

enum _ManualSosAction { send, dial }

class _SosControlsState extends State<SosControls> {
  bool _confirming = false;
  DialogRoute<_ManualSosAction>? _confirmationRoute;

  void _closeConfirmation() {
    final route = _confirmationRoute;
    _confirmationRoute = null;
    if (route == null) return;
    // State changes can dispose this surface while Navigator is building.
    // Remove this exact dialog after the frame, never a newer route.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = route.navigator;
      if (navigator != null && navigator.mounted && route.isActive) {
        navigator.removeRoute(route);
      }
    });
  }

  @override
  void didUpdateWidget(covariant SosControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state.phase != SosUiPhase.idle) _closeConfirmation();
  }

  @override
  void dispose() {
    _closeConfirmation();
    super.dispose();
  }

  Future<void> _confirmSend(BuildContext context) async {
    if (_confirming) return;
    setState(() => _confirming = true);
    var decisionTaken = false;
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<_ManualSosAction>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierColor:
          DialogTheme.of(context).barrierColor ??
          Theme.of(context).dialogTheme.barrierColor ??
          Colors.black54,
      builder: (dialogContext) => Semantics(
        localeForSubtree: _sosLocale(),
        child: AlertDialog(
          scrollable: true,
          title: Text(S.get('sos_manual_title')),
          content: Text(S.get('sos_manual_body')),
          actions: [
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(48, 56)),
              onPressed: () {
                if (decisionTaken) return;
                decisionTaken = true;
                Navigator.pop(dialogContext);
              },
              child: Text(S.get('sos_keep_using')),
            ),
            if (widget.actions != null)
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 56),
                ),
                onPressed: () {
                  if (decisionTaken) return;
                  decisionTaken = true;
                  Navigator.pop(dialogContext, _ManualSosAction.dial);
                },
                child: Text(S.get('sos_call_112')),
              ),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(48, 56)),
              onPressed: () {
                if (decisionTaken) return;
                decisionTaken = true;
                Navigator.pop(dialogContext, _ManualSosAction.send);
              },
              child: Text(S.get('sos_send_action')),
            ),
          ],
        ),
      ),
    );
    _confirmationRoute = route;
    try {
      final action = await navigator.push(route);
      if (!mounted || widget.state.phase != SosUiPhase.idle) return;
      if (action == _ManualSosAction.send) widget.onSend();
      if (action == _ManualSosAction.dial) widget.actions?.dial();
    } finally {
      if (identical(_confirmationRoute, route)) _confirmationRoute = null;
      if (mounted) setState(() => _confirming = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final actions = widget.actions;
    final colors = BagdarTheme.colorsOf(context);
    const buttonStyle = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(48, 56)),
      padding: WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      ),
    );
    if (state.phase == SosUiPhase.idle) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          OutlinedButton.icon(
            key: const Key('sos-open'),
            style: buttonStyle.copyWith(
              backgroundColor: WidgetStatePropertyAll(colors.surfaceElevated),
              foregroundColor: WidgetStatePropertyAll(colors.textPrimary),
            ),
            onPressed: _confirming ? null : () => _confirmSend(context),
            icon: const Icon(Icons.sos),
            label: Text(S.get('sos_action')),
          ),
          if (actions != null && widget.readiness == SosReadiness.noContact)
            TextButton(
              style: buttonStyle,
              onPressed: actions.configureContact,
              child: Text(S.get('sos_settings')),
            ),
          if (actions != null &&
              widget.readiness == SosReadiness.smsPermissionRequired)
            TextButton(
              style: buttonStyle,
              onPressed: actions.allowSms,
              child: Text(S.get('sos_allow_sms')),
            ),
        ],
      );
    }
    final countdown = state.phase == SosUiPhase.countdown;
    final message = countdown
        ? '${S.get('sos_fall_countdown')} ${state.secondsLeft} ${S.get('sos_fall_seconds')}'
        : S.get(state.messageKey);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        color: colors.surfaceElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(BagdarRadius.card),
          side: BorderSide(color: colors.stateDanger, width: 2),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The seconds left are the most important thing to see at a
              // glance. The numeral is visual only: the heading below already
              // says it, and no new speech or live region is added.
              if (countdown) ...[
                ExcludeSemantics(
                  child: Text(
                    '${state.secondsLeft}',
                    key: const Key('sos-countdown-number'),
                    textAlign: TextAlign.center,
                    style: BagdarTypography.display.copyWith(
                      fontSize: 96,
                      height: 1.05,
                      letterSpacing: 0,
                      color: colors.stateDanger,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(height: 4),
              ],
              // No live region: countdown ticks must not compete with the
              // coordinator's critical speech or move accessibility focus.
              Semantics(
                header: true,
                child: Text(
                  message,
                  textAlign: countdown ? TextAlign.center : TextAlign.start,
                  style:
                      (countdown
                              ? BagdarTypography.section
                              : BagdarTypography.title)
                          .copyWith(color: colors.textPrimary),
                ),
              ),
              if (countdown) ...[
                const SizedBox(height: 12),
                Text(
                  S.get(
                    state.cancelConfirmationPending
                        ? 'sos_cancel_pending_hint'
                        : 'sos_cancel_action_hint',
                  ),
                  textAlign: TextAlign.center,
                  style: BagdarTypography.body.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('sos-cancel'),
                  style: buttonStyle,
                  onPressed: widget.onCancelCountdown,
                  child: Text(
                    S.get(
                      state.cancelConfirmationPending
                          ? 'sos_confirm_cancel_action'
                          : 'sos_cancel_action',
                    ),
                  ),
                ),
              ] else if (state.phase != SosUiPhase.sending) ...[
                const SizedBox(height: 16),
                if (state.followUpProblem && state.result != null) ...[
                  Text(S.get('sos_follow_up_unconfirmed')),
                  const SizedBox(height: 8),
                ],
                if (actions != null && state.phase == SosUiPhase.result) ...[
                  if (state.result?.smsAccepted != true ||
                      state.followUpProblem)
                    OutlinedButton(
                      key: const Key('sos-dial-112'),
                      style: buttonStyle,
                      onPressed: actions.dial,
                      child: Text(S.get('sos_call_112')),
                    ),
                  if (state.offersSmsDraft)
                    OutlinedButton(
                      key: const Key('sos-open-draft'),
                      style: buttonStyle,
                      onPressed: actions.draft,
                      child: Text(S.get('sos_open_sms_draft')),
                    ),
                  if (state.result == SosResult.noContact)
                    OutlinedButton(
                      style: buttonStyle,
                      onPressed: actions.configureContact,
                      child: Text(S.get('sos_settings')),
                    ),
                  TextButton(
                    style: buttonStyle,
                    onPressed: actions.repeatStatus,
                    child: Text(S.get('inspection_repeat_status')),
                  ),
                ],
                OutlinedButton(
                  key: const Key('sos-dismiss'),
                  style: buttonStyle,
                  onPressed: widget.onDismiss,
                  child: Text(S.get('sos_dismiss_action')),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

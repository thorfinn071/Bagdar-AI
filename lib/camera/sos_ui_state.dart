import '../models/spoken_numbers.dart';
import '../models/strings.dart';
import '../services/sos_service.dart';

/// "SOS in 10 seconds." for a fall countdown at [seconds]. Speech uses the
/// spoken language (the default); on-screen text passes the UI language.
String fallCountdownPhrase(int seconds, {AppLanguage? language}) => countPhrase(
  'sos_fall_countdown',
  seconds,
  SpokenUnit.second,
  language: language,
);

enum SosUiPhase { idle, countdown, cancelled, sending, result }

/// Presentation of an SOS attempt. Opening another app is not delivery.
class SosUiState {
  final SosUiPhase phase;
  final int secondsLeft;
  final bool cancelConfirmationPending;
  final SosResult? result;
  final bool afterFall;
  final bool followUpProblem;

  const SosUiState._(
    this.phase, {
    this.secondsLeft = 0,
    this.cancelConfirmationPending = false,
    this.result,
    this.afterFall = false,
    this.followUpProblem = false,
  });

  const SosUiState.idle() : this._(SosUiPhase.idle);

  const SosUiState.countdown(
    int secondsLeft, {
    required bool cancelConfirmationPending,
  }) : this._(
         SosUiPhase.countdown,
         secondsLeft: secondsLeft,
         cancelConfirmationPending: cancelConfirmationPending,
         afterFall: true,
       );

  const SosUiState.cancelled() : this._(SosUiPhase.cancelled, afterFall: true);

  const SosUiState.sending() : this._(SosUiPhase.sending);

  const SosUiState.result(SosResult value, {bool afterFall = false})
    : this._(SosUiPhase.result, result: value, afterFall: afterFall);

  SosUiState withFollowUpProblem(bool value) => value
      ? SosUiState._(
          phase == SosUiPhase.idle ? SosUiPhase.result : phase,
          result: result,
          afterFall: afterFall,
          followUpProblem: true,
        )
      : this;

  bool get offersSmsDraft =>
      result == SosResult.smsPermissionRequired ||
      result == SosResult.error ||
      result == SosResult.launchFailed;

  String get messageKey => switch (phase) {
    SosUiPhase.idle => 'sos_action',
    SosUiPhase.countdown => 'sos_fall_countdown',
    SosUiPhase.cancelled => 'sos_fall_cancelled',
    SosUiPhase.sending => 'sos_sending',
    SosUiPhase.result => switch (result) {
      null => 'sos_follow_up_unconfirmed',
      SosResult.sent => afterFall ? 'sos_fall_sent' : 'sos_sent',
      SosResult.sentWithoutLocation => 'sos_sent_no_location',
      SosResult.sendUnconfirmed => 'sos_send_unconfirmed',
      SosResult.noContact => 'sos_no_contact',
      SosResult.smsPermissionRequired => 'sos_sms_permission_required',
      SosResult.launchFailed => 'sos_launch_failed',
      SosResult.dialerUnavailable => 'sos_dialer_unavailable',
      SosResult.error => 'sos_error',
      SosResult.composerOpened => 'sos_composer_opened',
      SosResult.dialerOpened => 'sos_dialer_opened',
    },
  };
}

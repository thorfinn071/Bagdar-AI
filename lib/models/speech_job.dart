import 'dart:async';

enum SpeechPriority { info, warning, critical }

/// Playback milestones for one speech request, including requests dropped
/// before the native engine starts them.
class SpeechPlayback {
  final Completer<bool> _started = Completer<bool>();
  final Completer<bool> _completed = Completer<bool>();
  final void Function(SpeechPlayback)? _onCancel;

  SpeechPlayback({void Function(SpeechPlayback)? onCancel})
    : _onCancel = onCancel;

  Future<bool> get started => _started.future;
  Future<bool> get completed => _completed.future;

  void markStarted() {
    if (!_started.isCompleted) _started.complete(true);
  }

  void finish({bool playedToEnd = false}) {
    final hadStart = _started.isCompleted;
    if (!_started.isCompleted) _started.complete(false);
    if (!_completed.isCompleted) _completed.complete(hadStart && playedToEnd);
  }

  void cancel() {
    if (_completed.isCompleted) return;
    _onCancel?.call(this);
    finish();
  }
}

class SpeechJob {
  final String text;
  final SpeechPriority priority;
  final double pan;

  final double rate;

  final int? trackId;
  final String? actionId;
  final String? hazardId;

  final DateTime enqueuedAt;
  final DateTime expiresAt;
  final bool skipHaptic;
  final int? deliverySubmittedAtUs;
  final bool Function()? isRelevant;
  final SpeechPlayback? playback;
  final bool emergency;

  SpeechJob(
    this.text,
    this.priority, {
    this.pan = 0.0,
    this.rate = 0.50,
    this.trackId,
    this.actionId,
    this.hazardId,
    DateTime? enqueuedAt,
    DateTime? expiresAt,
    this.skipHaptic = false,
    this.deliverySubmittedAtUs,
    this.isRelevant,
    this.playback,
    this.emergency = false,
  }) : enqueuedAt = enqueuedAt ?? DateTime.now(),
       expiresAt =
           expiresAt ??
           (enqueuedAt ?? DateTime.now()).add(
             priority == SpeechPriority.critical
                 ? const Duration(seconds: 4)
                 : const Duration(seconds: 5),
           );

  bool isExpiredAt(DateTime now) =>
      now.isAfter(expiresAt) || !(isRelevant?.call() ?? true);
}

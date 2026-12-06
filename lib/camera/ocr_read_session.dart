import 'dart:async';

import 'yuv420_frame.dart';

typedef OcrRecognize = Future<String?> Function(UprightYuv420Frame frame);

/// One "read text" request: its own single-flight slot, a time limit per
/// attempt and an overall deadline, and the checks a late result must pass
/// before it is spoken.
///
/// The camera callback only [offer]s frames and never awaits recognition, so
/// a slow or stuck OCR backend cannot hold the hazard detector's slot.
final class OcrReadSession {
  OcrReadSession({
    required OcrRecognize recognize,
    required void Function(String text) speakText,
    required void Function() onTimeout,
    required bool Function(int generation) generationIsCurrent,
    void Function()? onActiveChanged,
    this.deadline = const Duration(seconds: 10),
    this.attemptTimeout = const Duration(seconds: 4),
  }) : _recognize = recognize,
       _speakText = speakText,
       _onTimeout = onTimeout,
       _generationIsCurrent = generationIsCurrent,
       _onActiveChanged = onActiveChanged;

  final OcrRecognize _recognize;
  final void Function(String text) _speakText;
  final void Function() _onTimeout;
  final bool Function(int generation) _generationIsCurrent;

  /// Called when a request begins with none active, and when the active
  /// one ends for any reason: text, timeout or cancel. Replacing an active
  /// request does not call it.
  final void Function()? _onActiveChanged;

  /// Time from [start] after which the request ends with a timeout message,
  /// whether or not frames keep arriving.
  final Duration deadline;

  /// Longest wait for one recognition before its slot is given up.
  final Duration attemptTimeout;

  int _request = 0;
  bool _active = false;
  bool _inFlight = false;
  Timer? _deadlineTimer;

  bool get active => _active;
  bool get inFlight => _inFlight;

  /// Begins a new request, replacing any earlier one.
  void start() {
    final request = ++_request;
    final wasActive = _active;
    _active = true;
    _deadlineTimer?.cancel();
    _deadlineTimer = Timer(deadline, () {
      if (!_active || request != _request) return;
      _end();
      _onTimeout();
    });
    if (!wasActive) _onActiveChanged?.call();
  }

  /// Ends the request; a recognition still running is ignored when it ends.
  void cancel() {
    _request++;
    _end();
  }

  /// Starts recognition of [frame], taken in camera session [generation],
  /// unless no request is active or a recognition is still running. Returns
  /// whether it started.
  bool offer(UprightYuv420Frame frame, {required int generation}) {
    if (!_active || _inFlight) return false;
    _inFlight = true;
    unawaited(_attempt(frame, generation, _request));
    return true;
  }

  Future<void> _attempt(
    UprightYuv420Frame frame,
    int generation,
    int request,
  ) async {
    // A failure or a reply after the attempt timeout counts as no text.
    final reply = Completer<String?>();
    void settle(String? value) {
      if (!reply.isCompleted) reply.complete(value);
    }

    final limit = Timer(attemptTimeout, () => settle(null));
    try {
      _recognize(frame).then(settle, onError: (Object _) => settle(null));
    } catch (_) {
      settle(null);
    }
    final text = await reply.future;
    limit.cancel();
    _inFlight = false;
    // A result for a cancelled or replaced request, or from a camera session
    // that has since ended, describes a scene the user may no longer face.
    if (!_active || request != _request) return;
    if (!_generationIsCurrent(generation)) return;
    if (text == null || text.isEmpty) return;
    _end();
    _speakText(text);
  }

  void _end() {
    final wasActive = _active;
    _active = false;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    if (wasActive) _onActiveChanged?.call();
  }

  void dispose() => cancel();
}

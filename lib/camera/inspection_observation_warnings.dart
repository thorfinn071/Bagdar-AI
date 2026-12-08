import '../core/performance/observation_freshness.dart';

/// Loss is shown immediately. Speech waits for a stable state. A loss that
/// leaves the app unable to warn at all ([repeatingKeys]) is said again every
/// [repeatInterval] until it ends; any other message is said once, with a
/// single retry after audio recovery if the first attempt never started.
class InspectionObservationWarnings {
  static const dwell = Duration(milliseconds: 750);
  static const cooldown = Duration(seconds: 30);
  static const _recoveryDelay = Duration(seconds: 4);

  /// docs/bagdar-speech-policy.md: camera blocked or failed, every 15 s until
  /// fixed. Live warnings come from the camera image and relative depth, so
  /// without either of them the app is silent about every hazard.
  static const repeatInterval = Duration(seconds: 15);
  static const repeatingKeys = {
    'observation_camera_unavailable',
    'observation_camera_image_unavailable',
    'observation_camera_dark',
    'observation_depth_unavailable',
  };

  /// The image rejection [FrameQualityGuard] gives for a very dark image,
  /// which is a covered lens or a dark room.
  static const darkImageReason = 'camera_blocked';
  final ObservationFreshness observations;
  final Map<ObservationSource, _WarningEpisode> _pending = {};
  final Map<String, int> _lastAttempted = {};

  InspectionObservationWarnings(this.observations);

  void reset() => _pending.clear();

  String? keyFor(ObservationSource source) {
    final status = observations.status(source);
    if (status.awaitingFirstObservation ||
        status.readiness == ObservationReadiness.ready ||
        status.reason == 'camera_suspended') {
      return null;
    }
    final camera = observations.status(ObservationSource.rgb);
    if (source != ObservationSource.rgb &&
        camera.readiness != ObservationReadiness.ready) {
      return null;
    }
    final missing = status.readiness == ObservationReadiness.unavailable;
    return switch (source) {
      ObservationSource.rgb when missing && !observations.hasRecentCallbacks =>
        'observation_camera_unavailable',
      ObservationSource.rgb when status.reason == darkImageReason =>
        'observation_camera_dark',
      ObservationSource.rgb =>
        missing
            ? 'observation_camera_image_unavailable'
            : 'observation_camera_limited',
      ObservationSource.semantic =>
        missing
            ? 'observation_objects_unavailable'
            : 'observation_objects_limited',
      ObservationSource.relativeDepth
          when status.reason.startsWith('depth_paused_') =>
        'observation_depth_paused',
      ObservationSource.relativeDepth =>
        missing ? 'observation_depth_unavailable' : 'observation_depth_limited',
      ObservationSource.geometry
          when observations.status(ObservationSource.relativeDepth).readiness ==
              ObservationReadiness.ready =>
        'observation_geometry_limited',
      _ => null,
    };
  }

  void publish(
    void Function(
      String key,
      bool Function() isCurrent,
      void Function() onSpeechStarted,
    )
    submit, {
    required bool speechAvailable,
  }) {
    final now = observations.nowUs();
    for (final source in ObservationSource.values) {
      final key = keyFor(source);
      if (key == null) {
        _pending.remove(source);
        continue;
      }
      final existing = _pending[source];
      final episode = existing?.key == key
          ? existing!
          : _WarningEpisode(key, now);
      _pending[source] = episode;
      if (now - episode.sinceUs < dwell.inMicroseconds) continue;

      final firstAttempt = episode.firstAttemptUs;
      if (firstAttempt == null) {
        final previous = _lastAttempted[key];
        final wait = repeatingKeys.contains(key) ? repeatInterval : cooldown;
        if (previous != null && now - previous < wait.inMicroseconds) {
          continue;
        }
        episode.firstAttemptUs = now;
        episode.audioWasUnavailable = !speechAvailable;
      } else if (repeatingKeys.contains(key)) {
        // Repeats also cover audio recovery; the cue plays even without it.
        if (now - episode.lastAttemptUs! < repeatInterval.inMicroseconds) {
          continue;
        }
      } else {
        if (!speechAvailable) episode.audioWasUnavailable = true;
        if (episode.speechStarted ||
            episode.retried ||
            !episode.audioWasUnavailable ||
            !speechAvailable ||
            now - firstAttempt < _recoveryDelay.inMicroseconds) {
          continue;
        }
        episode.retried = true;
      }
      episode.lastAttemptUs = now;
      _lastAttempted[key] = now;
      bool isCurrent() =>
          identical(_pending[source], episode) && keyFor(source) == key;
      submit(key, isCurrent, () {
        if (isCurrent()) episode.speechStarted = true;
      });
    }
  }
}

class _WarningEpisode {
  final String key;
  final int sinceUs;
  int? firstAttemptUs;
  int? lastAttemptUs;
  bool audioWasUnavailable = false;
  bool speechStarted = false;
  bool retried = false;

  _WarningEpisode(this.key, this.sinceUs);
}

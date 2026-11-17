import '../core/performance/observation_freshness.dart';

/// Loss is shown immediately. Speech waits for a stable state and is issued
/// once per episode, with a cooldown for recurring interruptions.
class InspectionObservationWarnings {
  static const dwell = Duration(milliseconds: 750);
  static const cooldown = Duration(seconds: 30);
  final ObservationFreshness observations;
  final Map<ObservationSource, ({String key, int sinceUs})> _pending = {};
  final Map<String, int> _lastAnnounced = {};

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

  void publish(void Function(String key, bool Function() isCurrent) submit) {
    final now = observations.nowUs();
    for (final source in ObservationSource.values) {
      final key = keyFor(source);
      if (key == null) {
        _pending.remove(source);
        continue;
      }
      var episode = _pending[source];
      if (episode == null || episode.key != key) {
        episode = (key: key, sinceUs: now);
        _pending[source] = episode;
      }
      final announced = _lastAnnounced[key];
      if (now - episode.sinceUs < dwell.inMicroseconds ||
          (announced != null &&
              (announced >= episode.sinceUs ||
                  now - announced < cooldown.inMicroseconds))) {
        continue;
      }
      final since = episode.sinceUs;
      _lastAnnounced[key] = now;
      submit(
        key,
        () => _pending[source]?.sinceUs == since && keyFor(source) == key,
      );
    }
  }
}

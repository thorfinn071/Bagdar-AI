import 'dart:math' as math;

import 'perception_scheduler.dart';

enum ObservationSource { rgb, semantic, relativeDepth, metricDepth, geometry }

enum ObservationReadiness { ready, degraded, unavailable }

enum ObservationValidation { usable, invalid, stale, timeout }

/// All elapsed times in this tracker use the same camera host clock. Source
/// timestamps, when known, are retained for diagnosis and never compared to it.
class ObservationFreshness {
  final int Function() nowUs;
  final Map<ObservationSource, _SourceState> _sources;
  int _generation = -1;
  int _transformRevision = 0;
  bool _active = false;
  int? _lastCallbackUs;

  ObservationFreshness(this.nowUs)
    : _sources = {
        for (final source in ObservationSource.values) source: _SourceState(),
      };

  int get transformRevision => _transformRevision;
  int? get callbackAgeUs =>
      _lastCallbackUs == null ? null : nowUs() - _lastCallbackUs!;
  bool get hasRecentCallbacks =>
      _active &&
      (callbackAgeUs ?? double.infinity) <
          _sources[ObservationSource.rgb]!.missingAfterUs;

  void beginSession(int generation) {
    _generation = generation;
    _active = true;
    _lastCallbackUs = null;
    _resetSources('awaiting_observation');
  }

  void suspend() {
    _active = false;
    _lastCallbackUs = null;
    _resetSources('camera_suspended');
  }

  void invalidateTransform() {
    _transformRevision++;
    _resetSources('transform_changed');
  }

  void _resetSources(String reason) {
    final now = nowUs();
    for (final state in _sources.values) {
      state.invalidate(now, reason);
      state.update(now, _active);
    }
  }

  void callbackReceived(int receivedUs) => _lastCallbackUs = receivedUs;

  void configure(
    ObservationSource source, {
    required Duration freshness,
    required Duration missingAfter,
    int backendRevision = 0,
    String? unavailableReason,
    String? limitedReason,
  }) {
    assert(freshness > Duration.zero && missingAfter >= freshness);
    final now = nowUs();
    final state = _sources[source]!;
    if (backendRevision != state.backendRevision) {
      state.backendRevision = backendRevision;
      state.invalidate(now, 'backend_changed');
    }
    if (unavailableReason != null && state.blocked != unavailableReason) {
      state.usable = null;
      if (state.latest?.validation != ObservationValidation.timeout) {
        state.latest = null;
      }
    }
    if (state.blocked != null && unavailableReason == null) {
      state.startedUs = now;
      state.waitingReason = 'awaiting_fresh_observation';
    }
    state
      ..freshnessUs = freshness.inMicroseconds
      ..missingAfterUs = missingAfter.inMicroseconds
      ..blocked = unavailableReason
      ..limited = limitedReason;
  }

  /// The frame must belong to the current camera, transform, and backend.
  /// Late exceptions/replies remain diagnostic and cannot downgrade a new
  /// session or restore readiness. Invalid results never renew the TTL.
  void record(
    ObservationSource source,
    PerceptionFrameIdentity frame,
    ObservationValidation validation,
    String reason, {
    int backendRevision = 0,
  }) {
    final now = nowUs();
    final state = _sources[source]!;
    if (validation == ObservationValidation.timeout) state.timeouts++;
    if (!_active ||
        frame.generation != _generation ||
        frame.transformRevision != _transformRevision ||
        backendRevision != state.backendRevision ||
        frame.frameNumber <= (state.latest?.frame.frameNumber ?? 0)) {
      state.stale++;
      return;
    }
    if (state.blocked != null && validation != ObservationValidation.timeout) {
      return;
    }
    state.update(now, _active);
    final age = frame.timing.ageUs;
    if (validation == ObservationValidation.usable &&
        (age < 0 || age >= state.freshnessUs)) {
      validation = ObservationValidation.stale;
      reason = age < 0 ? 'clock_mismatch' : 'result_past_freshness';
    }
    final attempt = _ObservationEvidence(frame, now, validation, reason);
    state.latest = attempt;
    switch (validation) {
      case ObservationValidation.usable:
        state.usable = attempt;
        state.lastUsable = attempt;
        state.accepted++;
        state.windowAccepted++;
      case ObservationValidation.invalid:
        state.invalid++;
      case ObservationValidation.stale:
        state.stale++;
      case ObservationValidation.timeout:
        // A later valid observation, rather than an idle worker, restores it.
        state.usable = null;
    }
    state.update(now, _active);
  }

  ObservationStatus status(ObservationSource source) {
    final state = _sources[source]!;
    state.update(nowUs(), _active);
    return state.status;
  }

  bool hasFreshObservation(ObservationSource source) {
    final state = _sources[source]!;
    final age = state.usable?.frame.timing.ageUs;
    return _active &&
        state.blocked == null &&
        identical(state.latest, state.usable) &&
        age != null &&
        age >= 0 &&
        age < state.freshnessUs;
  }

  Map<String, Object?> takeWindow() {
    final now = nowUs();
    return {
      'clock': 'camera_host_monotonic_elapsed',
      'generation': _generation,
      'transformRevision': _transformRevision,
      'callbackAgeUs': _lastCallbackUs == null ? null : now - _lastCallbackUs!,
      'sources': {
        for (final entry in _sources.entries)
          entry.key.name: entry.value.takeWindow(now, _active),
      },
    };
  }
}

class ObservationStatus {
  final ObservationReadiness readiness;
  final String reason;
  final bool awaitingFirstObservation;

  const ObservationStatus(
    this.readiness,
    this.reason, {
    this.awaitingFirstObservation = false,
  });
}

class _ObservationEvidence {
  final PerceptionFrameIdentity frame;
  final int validatedUs;
  final ObservationValidation validation;
  final String reason;

  const _ObservationEvidence(
    this.frame,
    this.validatedUs,
    this.validation,
    this.reason,
  );

  Map<String, Object?> toDiagnosticMap() => {
    'generation': frame.generation,
    'frameId': frame.frameNumber,
    'captureTimestampUs': frame.timing.captureTimestampUs,
    'captureClock': frame.timing.captureTimestampUs == null
        ? null
        : 'replay_epoch',
    'receivedUs': frame.timing.receivedUs,
    'validatedUs': validatedUs,
    'validation': validation.name,
    'reason': reason,
  };
}

class _SourceState {
  int freshnessUs = 2000000;
  int missingAfterUs = 2000000;
  int backendRevision = 0;
  String? blocked, limited;
  _ObservationEvidence? usable, latest;
  _ObservationEvidence? lastUsable;
  int startedUs = 0;
  String waitingReason = 'awaiting_observation';
  int accepted = 0, timeouts = 0, invalid = 0, stale = 0;
  int windowStartedUs = 0, windowAccepted = 0;
  int degradedUs = 0, unavailableUs = 0;
  int? recoveryUs;
  int? lossStartedUs;
  int changedUs = 0;
  ObservationStatus status = const ObservationStatus(
    ObservationReadiness.unavailable,
    'camera_suspended',
  );

  void invalidate(int now, String reason) {
    startedUs = now;
    waitingReason = reason;
    usable = latest = null;
  }

  void update(int now, bool active) {
    final next = _read(now, active);
    if (next.readiness != status.readiness) {
      if (status.readiness == ObservationReadiness.degraded) {
        degradedUs += now - changedUs;
      }
      if (status.readiness == ObservationReadiness.unavailable) {
        unavailableUs += now - changedUs;
      }
      if (next.readiness == ObservationReadiness.ready) {
        final lostAt = lossStartedUs;
        recoveryUs = lostAt == null ? null : now - lostAt;
        lossStartedUs = null;
      } else {
        lossStartedUs ??= now;
      }
      changedUs = now;
    }
    if (next.reason != status.reason ||
        next.readiness != status.readiness ||
        next.awaitingFirstObservation != status.awaitingFirstObservation) {
      status = next;
    }
  }

  ObservationStatus _read(int now, bool active) {
    const unavailable = ObservationReadiness.unavailable;
    const degraded = ObservationReadiness.degraded;
    if (!active) {
      return const ObservationStatus(unavailable, 'camera_suspended');
    }
    if (blocked != null) return ObservationStatus(unavailable, blocked!);
    final good = usable;
    final last = latest;
    if (last?.validation == ObservationValidation.timeout) {
      return ObservationStatus(unavailable, last!.reason);
    }
    final age = good?.frame.timing.ageUs;
    if ((age ?? now - startedUs) >= missingAfterUs) {
      return ObservationStatus(
        unavailable,
        good != null && identical(last, good)
            ? 'observation_expired'
            : last?.reason ?? 'no_usable_observation',
      );
    }
    if (limited != null) return ObservationStatus(degraded, limited!);
    if (last != null && !identical(last, good)) {
      return ObservationStatus(degraded, last.reason);
    }
    if (age != null) {
      return age < freshnessUs
          ? ObservationStatus(ObservationReadiness.ready, good!.reason)
          : const ObservationStatus(degraded, 'observation_delayed');
    }
    return ObservationStatus(
      unavailable,
      waitingReason,
      awaitingFirstObservation: true,
    );
  }

  Map<String, Object?> takeWindow(int now, bool active) {
    update(now, active);
    final elapsed = now - windowStartedUs;
    final out = <String, Object?>{
      'state': status.readiness.name,
      'reason': status.reason,
      'backendRevision': backendRevision,
      'latestAttempt': latest?.toDiagnosticMap(),
      'latestUsable': usable?.toDiagnosticMap(),
      'ageUs': usable?.frame.timing.ageUs,
      'lastUsable': lastUsable?.toDiagnosticMap(),
      'lastUsableAgeUs': lastUsable?.frame.timing.ageUs,
      'acceptedCount': accepted,
      'acceptedHz': elapsed <= 0 ? 0 : 1000000 * windowAccepted / elapsed,
      'timeoutCount': timeouts,
      'invalidCount': invalid,
      'staleCount': stale,
      'degradedUs':
          degradedUs +
          (status.readiness == ObservationReadiness.degraded
              ? math.max(0, now - changedUs)
              : 0),
      'unavailableUs':
          unavailableUs +
          (status.readiness == ObservationReadiness.unavailable
              ? math.max(0, now - changedUs)
              : 0),
      'lastRecoveryUs': recoveryUs,
    };
    windowStartedUs = now;
    windowAccepted = 0;
    return out;
  }
}

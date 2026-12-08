import '../core/core_health.dart';
import '../models/a11y_prefs.dart';
import '../models/strings.dart';
import 'inspection_scene_status.dart';

/// One service line of the status, such as "Camera: available".
class InspectionStatusLine {
  final String labelKey;
  final String stateKey;

  /// True when the line reports nothing the user has to know about, so the
  /// shorter spoken status can leave it out.
  final bool ok;

  const InspectionStatusLine(this.labelKey, this.stateKey, {required this.ok});

  String render(String Function(String key) text) =>
      '${text(labelKey)}: ${text(stateKey)}';
}

/// A readable service snapshot, never an admission or a clear-path decision.
class InspectionSystemStatus {
  final String summary;
  final List<String> details;
  final InspectionSceneStatus scene;

  /// String key of [summary], when the status was built from health.
  final String? runKey;

  /// The structured form of [details], when the status was built from health.
  final List<InspectionStatusLine> lines;

  const InspectionSystemStatus(
    this.summary,
    this.details, {
    this.scene = const InspectionSceneStatus.notChecked(),
    this.runKey,
    this.lines = const [],
  });

  String get observationText =>
      S.get('inspection_observation_${scene.observation.name}');
  String get clearanceText =>
      S.get('inspection_clearance_${scene.clearance.name}');
  String get movementText => S.get('inspection_movement_stationary_only');

  /// The full status, in the spoken language. Said at detailed verbosity.
  String get spokenText => _sentences([
    S.say('core_health_status'),
    S.say('inspection_observation_${scene.observation.name}'),
    S.say('inspection_clearance_${scene.clearance.name}'),
    S.say('inspection_movement_stationary_only'),
    runKey == null ? summary : S.say(runKey!),
    if (runKey == null) ...details else ...lines.map((l) => l.render(S.say)),
  ]);

  /// What Bagdar says when the user asks for the status.
  ///
  /// Minimal: the observation, and "some services are limited" when they
  /// are. Normal: the observation, the overall service state, and only the
  /// services that have a problem. Detailed: everything, as [spokenText].
  String spokenTextFor(Verbosity verbosity) {
    final observation = S.say('inspection_short_${scene.observation.name}');
    final limited = runKey != null && runKey != 'inspection_run_operational';
    return switch (verbosity) {
      Verbosity.minimal => _sentences([
        observation,
        if (limited) S.say('inspection_short_limited'),
      ]),
      Verbosity.normal => _sentences([
        observation,
        runKey == null ? summary : S.say(runKey!),
        for (final line in lines)
          if (!line.ok) line.render(S.say),
      ]),
      Verbosity.detailed => spokenText,
    };
  }

  static String stateKey(ComponentHealth? health) {
    final reason = health?.reasonCode;
    if (reason != null && reason.startsWith('depth_paused_')) {
      return 'inspection_state_paused';
    }
    if (reason == 'no_aligned_metric_source') {
      return 'inspection_state_unsupported';
    }
    return 'inspection_state_${health?.state.name ?? 'unchecked'}';
  }

  static String stateText(ComponentHealth? health) => S.get(stateKey(health));

  /// States that need no mention in the shorter status: working, not part
  /// of this mode, or not reported yet.
  static const Set<String> _quietStates = {
    'inspection_state_available',
    'inspection_state_unsupported',
    'inspection_state_unchecked',
  };

  factory InspectionSystemStatus.fromHealth(
    CoreHealthSnapshot health, {
    required bool cameraReady,
    required bool permissionDenied,
    InspectionSceneStatus scene = const InspectionSceneStatus.notChecked(),
  }) {
    InspectionStatusLine line(String labelKey, CoreComponent component) {
      final key = stateKey(health.components[component]);
      return InspectionStatusLine(
        labelKey,
        key,
        ok: _quietStates.contains(key),
      );
    }

    final camera = permissionDenied
        ? const InspectionStatusLine(
            'inspection_camera',
            'inspection_permission_denied',
            ok: false,
          )
        : !cameraReady
        ? const InspectionStatusLine(
            'inspection_camera',
            'inspection_camera_waiting',
            ok: false,
          )
        : line('inspection_camera', CoreComponent.imageStream);
    final run = permissionDenied || !cameraReady
        ? 'camera_unavailable'
        : health.runState.name;
    final lines = [
      camera,
      line('inspection_objects', CoreComponent.semanticObjects),
      line('inspection_geometry', CoreComponent.genericGeometry),
      line('inspection_relative_depth', CoreComponent.relativeDepth),
      line('inspection_metric_depth', CoreComponent.metricDepth),
      line('inspection_audio', CoreComponent.alertAudio),
      line('inspection_earcons', CoreComponent.alertEarcon),
      line('inspection_haptics', CoreComponent.haptics),
    ];
    return InspectionSystemStatus(
      S.get('inspection_run_$run'),
      [for (final l in lines) l.render(S.get)],
      scene: cameraReady && !permissionDenied
          ? scene
          : const InspectionSceneStatus.unavailable(),
      runKey: 'inspection_run_$run',
      lines: lines,
    );
  }
}

/// Joins sentences with one full stop each, whatever their own ending.
String _sentences(Iterable<String> parts) {
  final kept = [
    for (final part in parts)
      if (part.trim().isNotEmpty)
        part.trim().replaceFirst(RegExp(r'[.]+$'), ''),
  ];
  return kept.isEmpty ? '' : '${kept.join('. ')}.';
}

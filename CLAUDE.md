# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Bagdar is a Flutter assistive app for blind and low-vision people. It runs on-device
vision (YOLOv8n INT8 detection, MiDaS Small relative depth through NCNN) and turns it
into speech, vibration and earcons, in Kazakh, Russian and English. It is an
Android-first **development prototype for stationary inspection; walking guidance is
disabled.** Start with `README.md`, `CONTRIBUTING.md`, `docs/README.md` (documentation
index) and `docs/repository-structure.md`.

Development happens on Windows. Run every command from the repository root in PowerShell.

## Commands

```powershell
flutter pub get
python tool/datasets/datasets.py restore   # large research payloads; needs GitHub credentials; run before the full suite
flutter analyze --no-pub
dart run tool/run_tests.dart               # quick loop (~1 min): every test except the slow replays, bundled
dart run tool/run_tests.dart --full        # adds the slow replay/benchmark files
flutter test --no-pub test/alert_filter_same_category_critical_test.dart                   # one file
flutter test --no-pub test/alert_filter_same_category_critical_test.dart --name "SAME side"  # tests whose name matches
flutter test --no-pub --concurrency=1      # reference run: use this for recorded verification
powershell -File tool/verify_core.ps1      # aggregate Core verifier (see tool/verify_core.md)
powershell -File tool/verify_core.ps1 -Rc  # release-candidate mode: missing Core fixtures fail instead of skip
```

- `tool/run_tests.dart` bundles test files into shared processes. A test slower than
  about 5 s goes in its `slowTests` list. A test that passes alone but fails in a
  bundle (singletons, app language, pending timers) goes in `ownProcessTests`.
- `--dart-define=BAGDAR_RC=true` turns missing fixtures into failures, for example
  `test/ncnn_reference_correlation_test.dart`.
- Python tool tests use unittest:
  `python -m unittest discover -s tool/datasets -p "test_*.py" -v`. The same pattern
  works for `tool/blender`, `tool/model_benchmark` and `tool/device_performance`.

Android has three product flavors (`core` default, `research`, `simulation`). Pass
`--flavor` explicitly:

```powershell
flutter build apk --flavor core --debug --no-pub
flutter run --flavor core -d <device-serial>
flutter build apk --flavor research --debug --no-pub --dart-define=BAGDAR_RESEARCH=true
./tool/simulation/lab.ps1 -Action run -Corpus output/simulation-lab/render-v2 -StartEmulator
```

The NCNN depth wrapper only compiles when `tools/ncnn/download_ncnn_android.ps1` has
fetched the libraries into `android/app/src/main/cpp/third_party/ncnn/`. Without them,
CMake silently leaves depth out. Model conversion steps are in `tools/ncnn/README.md`.

## Build profiles

- `BuildProfile.current` (`lib/core/build_profile.dart`) is fixed at compile time from
  `BAGDAR_RESEARCH`. Core is the default and the release candidate.
- `CoreFeaturePolicy` (`lib/core/core_feature_policy.dart`) is the single gate for
  deferred experiments (sonar, BLE, GTFS, payment SMS, Kazakh stack v2, and others). A
  saved user preference must never enable something it excludes. Its Core permission
  list must stay in sync with `docs/bagdar-core-scope.md`.
- Simulation (`lib/simulation_main.dart`) needs `BAGDAR_SIMULATION=true` and a
  debug/profile build. It uses a separate application ID, and emergency dispatch is
  blocked in code.

## Architecture

**Host.** `lib/main.dart` opens the onboarding/home flow (`lib/features/onboarding_v2/`).
Starting a scan opens `AiCameraScreen` (`lib/camera_screen.dart`, ~4,600 lines). That
screen owns the camera, readiness and expiry, and wires up the controllers in
`lib/camera/`. Camera runtime services start only after inspection admission.

**Frame lifecycle.** Each physical camera open increments `CameraSession.generation`.
YOLO, depth and tracker results stamped with an older generation are dropped.
`PerceptionScheduler` (`lib/core/performance/`) runs YOLO and depth as two lanes: at
most one active job per model, and camera frames are never queued. Freshness is
measured on the camera host clock (`ObservationFreshness`). Native timeouts free the
scheduling slot but keep ownership of the unfinished model work.

**Perception.**
- Detection: the pinned `flutter_vision` YOLOv8 plugin, whose wire contract is in
  `lib/camera/yolo_detection.dart`. Tracking uses `lib/tracker/` (Kalman + Hungarian).
- Depth: `lib/services/ncnn_depth_*` runs MiDaS in a persistent worker, never on the
  UI isolate. The C++ side is in `android/app/src/main/cpp/`.
  `DepthPipelineController` publishes a diagnostic state per result. Floor and
  low-obstacle analysis is in `lib/utils/` (`ground_plane_analyzer`,
  `low_obstacle_detector`, `depth_hazard`).
- Image usability: `FrameQualityGuard`.
- Kotlin platform plugins (YOLO, audio capture, espeak-ng, hardware depth) are in
  `android/app/src/main/kotlin/com/example/bagdar/`.

**Health.** `CoreHealthCoordinator` tracks readiness separately for usable images,
detection, depth and feedback delivery. A running camera does not make a model ready.
Stale or failed sources lose their ready status.

**Feedback.** Detectors never call TTS. Candidates go through
`AlertManager`/`AlertFilter`, then `AlertArbiter` (the single admission point, with
priority lanes: emergency/SOS > imminent collision or drop > system degraded >
ordinary obstacle > informational), then `FeedbackDispatcher`, then
TTS/haptics/earcons. Queued status speech is re-checked before delivery.

**Spatial safety (`lib/safety/`).** The flow is `world/` (scene fusion) → `planning/`
(corridors, guidance state machine) → `runtime/` (`SpatialSafetyRuntime`). Every
planner action runs in **shadow mode**: it goes through the real arbiter, but the
feedback policy suppresses it before any output. Generic obstacle alerts stay in
shadow until a validation report names a build.

**Text.** All UI and spoken text lives in `lib/models/strings.dart` (`AppStrings`,
alias `S`), keyed per `AppLanguage { ru, kk, en }` with Russian as the fallback. The
spoken/alert language can differ from the UI language: speech falls back to Russian
when no Kazakh voice is installed. The status line uses string keys, never raw
exceptions or hard-coded text.

**Patched TTS.** `third_party/flutter_tts/` is a patched copy of flutter_tts 4.2.5 that
adds request-ID correlation (see its `BAGDAR_PATCH.md`). Change it there, never in the
pub cache.

## Safety and wording rules

These rules come from `docs/bagdar-speech-policy.md`, `docs/bagdar-core-alert-policy.md`
and `docs/bagdar-core-scope.md`. Read the relevant one before changing speech, alerts or
feature scope.

- Never say or imply the path is clear. Use "No obstacles reported. Keep using your
  cane."
- Never speak distances in metres from the single camera or MiDaS relative depth.
- Name an object only after 3 frames at average confidence ≥ 0.6; otherwise say
  "obstacle". Alerts name only person, bicycle, motorcycle, vehicle and dog.
- Missing, invalid or stale observations never establish clear space. Keep the
  freshness limits.
- Pedestrian navigation code must not suppress hazard alerts.
- Write action first, reason second ("Wipe the lens. It looks smeared.").

## Evidence and reporting

- Report software, replay, emulator and physical-device results separately. Never
  present an older passing count as a claim about the current checkout.
- Never turn a missing-corpus failure into a silent skip.
- Save verification output under `scratch/` or `output/` (both ignored). Add new
  documents to `docs/README.md`.

## Repository hygiene

- Hash-pinned evidence must keep its bytes and paths. That covers
  `docs/_baseline_logs/`, `docs/_baseline_sources/`, test fixtures and frozen replay
  sources. `.gitattributes` forces LF line endings, and a line-ending change alone
  breaks their hashes. Do not move benchmark families.
- Never run anything in `tool/archive/`.
- Review `git status --short` and the diff, then stage specific paths. Never stage the
  whole tree.
- Commit messages use Conventional Commits with a scope, for example
  `feat(depth): ...`, `fix(a11y): ...`, `chore(test): ...`. Audit finding IDs go in
  parentheses, for example `(H-09, H-14)`.

# App replay: the app's own warnings on the dev walks

This tool runs the 41 dev Stray Scanner walks through the app's Dart code and counts the
warnings a user would hear and feel. Use it to measure false warnings and missed objects
before and after an app change.

It does not touch the research. The frozen research protocol
(`tool/research_capture/corridor_08/frozen.json`) scores a Python port of the camera-only
method. This tool scores the app's own code. The scripts here only import frozen research
helpers, read-only. Only `dev` walks are allowed (`walk_geometry.read_walks` refuses anything
else), so corridor_08 and the other `test` walks stay unseen.

## What runs

Every camera frame goes through the same chain as `lib/camera_screen.dart`:

1. The camera frame passes through YOLO decoding and the tracker into `DepthPipelineController`.
2. The real NCNN depth worker isolate runs, but the backend returns the recorded MiDaS output
   instead of running MiDaS.
3. The floor analyser and the low-obstacle check produce depth alerts.
4. The alerts go to `AlertManager.handleDepthHazard`, then `SafetyFeedbackRuntime` (arbiter and
   dispatcher), then a recording output port that stands in for TTS, earcons and the vibrator.

The app's settings start from defaults, as on a fresh install.

Two streams are scored apart:

- **`live`** is what the Core app says on a phone today: depth hazards and the low-obstacle check.
- **`object_sim`** is YOLO object warnings (`AlertManager.processObjectFrame`). These are
  spoken only in simulation builds, so they run through a second, separate alert manager.

## Inputs

| Path | What |
| --- | --- |
| `walks.json` | The 41 dev walks: archive, sha256, frames, kind (`empty`, `beside`, `ahead`), notes. Each `ahead` walk also stores its object position (`target`). The railing walk is marked `real_hazard`. |
| `derive_targets.py` | Finds each `ahead` object's floor position from the frozen LiDAR method's per-frame rows, and writes `target`. |
| `export_inputs.py` | Builds the per-walk inputs into `output/app-replay/inputs/`, described below. |

`export_inputs.py` writes three files per walk:

- **Camera frames, `.y8`.** Every 6th frame is kept (10 Hz). Each is the luma of the native
  frame at 640 × 480.
- **Model outputs and sensors, `.json`.** For each camera frame: the YOLO detections from the
  app's `assets/yolov8n_int8.tflite`. Also the accelerometer readings the phone would report,
  one every 60 ms, and the walking flag.
- **Depth maps, `.f32`.** MiDaS Small NCNN runs on every 2nd camera frame (5 Hz), using the top
  crop the app picks for the smoothed pitch.

If the crop the app asks for differs from the exported one, the replay fails instead of carrying on.

## Running it

From the repository root in PowerShell:

```powershell
$env:PYTHONPATH = (Resolve-Path 'scratch/stray-second-deps').Path   # NCNN and TFLite, if not installed
python -B tool/app_replay/export_inputs.py                          # about 25 s a walk; skips walks already exported
flutter test --no-pub tool/app_replay/app_replay_test.dart          # about 3 minutes; writes output/app-replay/replay.jsonl
python -B tool/app_replay/evaluate.py                               # writes output/app-replay/report/
```

`check.ps1` (below) runs the last two commands and compares the result with the baseline.

You only need to export again when a walk, a model or the MiDaS crop rule changes. After an app
change, run only the last two commands.

`app_replay_test.dart` takes these `--dart-define` options:

- `BAGDAR_APP_REPLAY_ONLY=<text>` replays only the walks whose id contains `<text>`.
- `BAGDAR_APP_REPLAY_INPUTS` and `BAGDAR_APP_REPLAY_OUTPUT` move the input folder and the log.

Missing inputs fail the run. `evaluate.py` refuses a log that lacks some of the walks unless you
pass `--partial`, and the report then names the missing walks.

## The report

`report.md`, `summary.json` and `walks.csv` give these figures for each stream:

- **Empty walks:** warnings per minute, by warning type. Every one is a false warning.
- **Beside walks:** how many walks had any warning (all are false warnings).
- **Ahead walks:** a walk counts as caught when a warning comes while the object is 2.5 m away or
  closer. The report gives the distance at the first warning and the number of warnings before
  the object came within 2.5 m.
- **Before the arbiter:** alert-frame episodes on empty walks, both found by the analysers and
  passed on by the controller. These can be compared with the 2026-12-08 camera-gap numbers.
- **The run header:** the git commit, and whether `lib/` had uncommitted changes.

## Baseline and regression check

`baseline.json` records what the app said on every walk at the commit in its `measured` field.
It holds each walk's warnings with their times, the distance at the first warning, the report's
metrics, and the SHA-256 of every exported input file. The replay is deterministic, so the
check is exact:

```powershell
powershell -File tool/app_replay/check.ps1                   # replay, then compare; exit 1 on failure
```

The check fails in three cases:

- **Different inputs.** The exported inputs differ from the baseline's, so the runs can't be
  compared. Export again from the same archives, or update the baseline on purpose.
- **A regression in the live app.** Examples: a new false warning on an empty or beside walk, a
  caught object now missed, a first warning more than 0.1 m closer to the object, more early
  warnings, or the railing no longer warned.
- **Any other change in the live app's warnings.** This includes improvements.

The `object_sim` stream is reported but never fails the check. `evaluate.py --check` writes the
result to `output/app-replay/report/check.json`.

When an app change alters the warnings on purpose, update the baseline in the same commit:

```powershell
powershell -File tool/app_replay/check.ps1 -UpdateBaseline
```

The update refuses a run whose live warnings got worse. `-AcceptRegressions` records such a run
anyway, and lists the accepted regressions in the file, so the commit's diff shows them.
`tool/verify_core.ps1` runs the check when the inputs are present. Without them, an ordinary
run reports `missing_inputs` and a `-Rc` run fails.

The inputs (about 1.5 GB) stay local and are not in the research data release yet. Anyone else
who runs the check needs the same Stray Scanner archives (hashes in `walks.json`) and an export
that reproduces the baseline's input hashes.

## Limits

This is a software replay. Do not present it as a phone result. Known differences:

- iPhone frames are used instead of an Android camera.
- NCNN and TFLite run on a laptop.
- There are no native capture or inference delays.
- Chroma is flat grey; the app's depth and YOLO paths only read luma.
- Motion comes from the recorded walking speed, not the app's IMU classifier.
- Speech is assumed to last 1.5 s.
- Every walk was held at 61–89° pitch. The app advises 60–75°; no walk was held flatter than
  60°. See [the pitch note](../../docs/app-pitch-range-2026-12-08.md).

## Pitch sweep

```powershell
flutter test --no-pub tool/app_replay/pitch_sweep_test.dart   # writes output/app-replay/pitch-sweep.json
```

This needs no inputs. For each phone pitch from 30° to 89°, it renders exact synthetic floor
scenes for the app's crop and camera model. It records how far the depth view reaches, the floor
analyser's zone, the low-obstacle lane, and whether 12 cm and 30 cm boxes are found. Real MiDaS
output is not exact geometry, so the detector results are an upper bound.

## Approach flags (H-07)

Audit finding H-07: the tracker reads box growth as "approaching" without separating the phone's
own walking. Each `camera_frame` event lists every track the app's tracker returned, with its
`id`, `box` (upright, 0–1), `dist_m`, and the two flags `AlertManager._handleApproaching` reads,
`approaching` and `dynamic`. These fields are logging only.

With the IMU sidecars, the replay also runs five shadow trackers on the same detections. Their
flags are logged per track under `shadow`, and the motion per frame under `ego`. They never feed
the alerts, so the check above is unaffected.

- `imu` sets `Tracker.egoMotion` from only what a phone knows: `EgoMotionEstimator` on the
  recorded accelerometer and gyroscope, read every 50 ms as `FallDetector` does, and the pitch of
  a second `OrientationService` fed the recorded accelerometer every 60 ms.
- `true` swaps in the odometry speed. It is an oracle for scoring, not something the app can do.
- `edge`, `imu_edge` and `true_edge` are today's rule, `imu` and `true` with
  `Tracker.ignoreSideCutGrowth`: no growth evidence from a box that touched a side edge of the
  frame within its size window. `shadow.side_cut` says whether the app track's window holds such
  a box. `ego.turn_1s` is the heading change the gyroscope saw over the previous second.

```powershell
python -B tool/app_replay/export_imu.py                         # once: output/app-replay/imu/, a few seconds a walk
powershell -File tool/app_replay/check.ps1                      # the replay now runs the shadow too
python -B tool/app_replay/approach_flags.py                     # writes output/app-replay/approach-flags/
flutter test --no-pub tool/app_replay/approach_sensitivity_test.dart   # synthetic: how late real approaches are flagged
```

The sweep writes `output/app-replay/approach-sensitivity.json` (walking speed) and
`output/app-replay/side-cut-sensitivity.json` (a person approaching from off-centre bearings).

Without `output/app-replay/imu` the shadow is off and every walk header says `"imu": null`.
`approach_flags.py` refuses such a log. If the folder exists, every replayed walk needs its
sidecar. The results are in
[the H-07 note](../../docs/approach-flags-ego-motion-2026-12-09.md).

## Tests

```powershell
python -m unittest discover -s tool/app_replay -p "test_*.py" -v
flutter test --no-pub test/app_replay_tool_test.dart
flutter test --no-pub test/tracker_ego_motion_test.dart test/ego_motion_estimator_test.dart
```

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

## Reviewing each warning

`review_page.py` turns `replay.jsonl` into one page with a card per warning, live and simulated YOLO:

- the camera frame with YOLO boxes (red at confidence 0.6 or more), the top of the depth view, floor
  distance ticks and the low-obstacle lane (yellow 0.8–1.2 m, orange slices 1.2–1.8 m);
- the frames 0.4, 0.8 and 1.2 s before, the MiDaS map with the same lane, and what the app saw;
- right / wrong / unsure buttons with a note. The browser keeps the marks; **Save marks** writes
  `review-marks.json`, which **Load marks** reads back.

```powershell
python -B tool/app_replay/review_page.py      # about 10 s; writes output/app-replay/review/index.html
```

Open `index.html` in a browser. The frames show real corridors and can show people, so keep
`output/` private.

## Where YOLO's warned objects stand

`object_ground.py` puts the bottom of each simulated YOLO warning's box on the floor with the app's
camera model, and counts which warnings a lane gate (0.4 m half-width, within 2.5 m) would keep. See
[the note](../../docs/yolo-object-warnings-floor-2026-12-09.md).

```powershell
python -B tool/app_replay/object_ground.py    # about 5 s; writes output/app-replay/object-ground/report.md
```

## Privacy scan

`privacy_scan.py` lists the walks where YOLO sees a person, with a contact sheet, and checks each
video for an audio track and location, device or date tags. It is a first pass before sharing, not a
clearance. See [the note](../../docs/dataset-privacy-check-2026-12-09.md).

```powershell
python -B tool/app_replay/privacy_scan.py     # about 1 minute; writes output/app-replay/privacy/report.md
```

## Demo video: LiDAR method and camera only

`demo_video.py` plays recorded walks with what two frozen research methods decided on every frame:
the depth-sensor method `flat_plus_continued_low` (LiDAR fused with YOLO boxes, plus the
low-obstacle rule) and `camera_only` (YOLO + MiDaS). It reads the per-frame rows of the
2026-12-08 camera-gap replay and recomputes nothing. A warning is red when it points within 0.6 m
of the walk's object (`walks.json` `target`) and orange when it points elsewhere, such as a wall
at a turn. Each method's warning start is a beep: high for LiDAR, low for camera only. See
[the note](../../docs/lidar-demo-video-2026-12-09.md).

```powershell
python -B tool/app_replay/demo_video.py --replay output/camera-gap-2026-12-08/replay        # the reel, about 75 s
python -B tool/app_replay/demo_video.py corridor_07/ahead_1_12cm.zip --replay output/camera-gap-2026-12-08/replay
```

It writes `output/demo-video/reel.mp4` (or one video per named walk) and `summary.json`. It
refuses walks that the privacy scan found people in, unless `--allow-people` is given for a video
that stays private.

## Low-obstacle slices

`lowobs_bands_test.dart` runs the app's floor fit on every exported MiDaS frame and writes, per
0.1 m distance band, the lane pixels and raised pixels for several floor models and residual
thresholds. It fails if the shipped model doesn't reproduce `LowObstacleDetector.analyzeFrame`
exactly. `lowobs_bands.py` tries slice rules on those counts, chooses one leaving each corridor
out in turn, and fails if the rule chosen on all walks is not the one the app ships. See
[the slice note](../../docs/low-obstacle-slices-2026-12-09.md).

```powershell
flutter test --no-pub tool/app_replay/lowobs_bands_test.dart   # about 4 minutes; writes output/app-replay/lowobs-bands/features.jsonl
python -B tool/app_replay/lowobs_bands.py                      # about 30 s; writes report.md and report.json next to it
```

## Recorded LiDAR comparison

The [development report](../../docs/bagdar-lidar-replay-2026-12-12.md) explains the five
streams, known reference errors and limits. Run from the repository root after exporting the
app inputs above. Use Python 3.11+ with NumPy and Pillow, a JDK 17+ and the existing Android
research Kotlin classes. To rebuild those classes, run `.\gradlew.bat :app:compileResearchDebugKotlin`
in `android/`. The exporter locates Kotlin's standard library in the Gradle cache.

```powershell
powershell -File tool/app_replay/check.ps1
python -B tool/app_replay/export_lidar.py --jdk 'C:/Program Files/Android/Android Studio/jbr'
flutter test --no-pub tool/app_replay/lidar_comparison_test.dart
python -B tool/app_replay/evaluate_lidar.py
python -B tool/app_replay/review_lidar.py
```

Stop on any failed step. The exporter and reviewer accept `--captures` pointing to the
local BagdarCaptures folder. Keep `output/app-lidar/` private. The review sheet can show
people. The run reads development ZIPs listed in `walks.json` and leaves the frozen pilot alone.

- `samples.json` contains per-frame measurements, pose, calibration and hashes. Raw depth
  and confidence go through temporary binary files to the compiled Kotlin detector.
- `comparison.jsonl` records the decisions, output channels and arbitration traces.
  The replay must reproduce Core camera dispatches and outputs before completing.
- `summary.json`, `walks.csv`, `walks.md` and `warnings.csv` contain paired scores, times
  and input identities. A blank channel time means there was no recorded output on that channel.
- `review.png` groups dispatched requests by capture frame. C, L, B, P and F stand for
  camera, LiDAR, combined, travel-checked low and faster LiDAR. Cyan marks the saved target,
  red a low patch when present. Each line spans the estimated floor to 15 cm above it.
  `patches.csv` compares high-confidence returns near the two positions for LiDAR additions
  to the travel-checked stream. These review steps run after scoring.

## Stage 3 geometry and reminders

Run the recorded LiDAR comparison above first. Stage 3 reads those outputs, the saved
Core log, exported camera inputs and the same development ZIPs. Stop if any command fails.

```powershell
python -B tool/app_replay/stage3_features.py
flutter test --no-pub tool/app_replay/stage3_replay_test.dart
python -B tool/app_replay/stage3_results.py
python -B tool/app_replay/stage3_fixtures.py
```

Use `--captures` on the first command for a different local BagdarCaptures folder.
Keep `output/app-lidar-stage3/` private. It contains the following files.

- `features.json` records floor support, chair positions, heading, head-height coverage
  and motion diagnostics per camera tick. Overhead and person estimates never request speech.
- `replay.jsonl` contains requests including filtered repeats, arbitration, dispatches and
  simulated outputs. The runner checks every Stage 2 control dispatch and output.
- `summary.json` includes source hashes and a separate scoring check with manually
  marked box edges in `stage3_results.py`. This check leaves the saved labels unchanged.
  `walks.csv` has six streams per walk. `warnings.csv` links dispatched warnings
  to supporting frames, target offsets, camera and depth evidence, delivery times
  and a check for matching requests while a command waited in the queue.
- `review.png` can show people. P, T, A and 3 mark Stage 2, travel-only chairs, aligned
  chairs and the first reminder rule. L requires continuous lane support. C filters
  only ordinary chair repeats. Yellow outlines show candidate chairs.
  The upper tag marks a return above the body band without enough support below it.
- `fixtures.json` contains the separate synthetic overhead and velocity checks. The
  last command can also run by itself with the restored Blender fixture assets.
  It only reads validation layouts for metric motion.

See the [first Stage 3 report](../../docs/bagdar-stage3-geometry-2026-12-12.md)
and the [follow-up decision](../../docs/bagdar-stage3-followup-2026-12-12.md).
The scorer rejects a change in critical deliveries for `chair_only` compared
with `aligned_chair`, including changes to channel timing.

## Stationary Android Research comparison

After the Stage 3 replay, run from the repository root with the same local ZIPs.
This replays the Research worker and its speech sequence. It has no phone output.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
Push-Location android
.\gradlew.bat :app:testResearchDebugUnitTest
Pop-Location
python -B tool/app_replay/audit_side_check.py --full
```

Stop on any failure. Omitting `--full` runs just the 3,543 camera ticks.
The full comparison adds all 21,151 indexed frames for depth-only policies.
The hybrid comparison consumes the exact 345 pre-arbitration `aligned_chair`
requests from 12 December. Camera evidence is unavailable between sampled frames.
The tool verifies both original control traces by SHA-256 and checks the
overlapping frame identities, raw detector states and patch comparisons.
Keep `output/side-check/audit/` private.

- `sampled.json` and `full.json` give group totals, unmatched patches, durations
  and the measurements that interrupted each run of side evidence.
- `*-frames.csv` contains the original `request` and each parallel speech
  sequence. A dash means no new cue. Floor columns count fully supported cells
  out of 16. The mask contains four bits per band from low to head height.
- `*-walks.csv` separates the first warning anywhere from the first within 2.5 m.
  Positive time differences mean a later request. Blank fields mean missing data.

See the [warning audit](../../docs/research-warning-audit-2026-12-14.md)
for the interpretation, limitations and required follow-up.

## Investigating the 17 later warning requests

Use the frozen development inputs from the recorded LiDAR, Stage 3 and
stationary comparisons above. The tool checks hashes, the Core baseline,
the camera and depth schedules, and the recorded Stage 3 support stream.

```powershell
python -B tool/app_replay/investigate_delays.py --replay --images
```

Omit `--replay` for frame analysis alone. With `--replay`, set `JAVA_HOME`
as above or pass `--jdk`. The fresh sampled control must reproduce the
entire audited CSV before the four comparisons run. The optional `--images`
sheets may show people. Keep all of `output/side-check/delays/` private.

- `delays.csv` compares first in-range requests and reports the first
  sampled distance below 1.5 m. `timeline.csv` covers both endpoints
  and every intervening camera tick. Blank slow decisions mean no scheduled
  check. The three `near_*` columns are scoring diagnostics only.
- `review-*.png` shows the original request, first compatible return at
  30 cm, middle tick, preceding tick and trial request. Cyan marks the
  saved target and red marks a low return. Short intervals repeat images.
- `opportunities.csv` lists additional low evidence before the first
  trial warning. `--replay` tests all qualifying ticks, including later
  ones. Read `probe-frames.csv` and `probe-walks.csv` for actual requests
  and `summary.json` for input hashes and group totals.

See the [delay investigation](../../docs/research-warning-delays-2026-12-14.md)
for the definition of each comparison and the per-recording findings.

## Turn timing and movement direction

Run after `investigate_delays.py --replay`. Keep the same JDK and put
the Flutter SDK's `dart` executable on PATH. Run from the repository root.

```powershell
python -B tool/app_replay/replay_turns.py
```

The tool checks the frozen inputs and reproduces every `first_low` cue
before comparing motion and paused-view supplements. It calls the existing
Dart chair pairing policy and the Kotlin Research warning sequence. Keep
`output/side-check/turns/` local.

- `directions.csv` contains the reason for each estimate, axes in degrees
  from world −Z toward +X, and retrospective errors against subsequent
  phone motion. Blank estimates or errors mean unavailable.
- `frames.csv` compares every request and follow-up. `walks.csv` gives the
  first request anywhere and within 2.5 m. Positive `gain_vs_first_low_us`
  means earlier than the delay experiment. The `delta_*` columns retain
  the original Research reference and are positive for later requests.
- `summary.json` includes stream totals, counts of added evidence,
  movement diagnostics and input hashes. See the [turn report](../../docs/research-turn-heading-2026-12-14.md)
  for timing, limitations and test coverage.

### Side-unknown follow-up hold

Run after `replay_turns.py`, with the rebuilt Research Kotlin classes
(`.\gradlew.bat :app:compileResearchDebugKotlin` in `android/`).

```powershell
python -B tool/app_replay/replay_followups.py
```

The tool replays each turn stream twice: unchanged, and with
`SideCheckSequence(holdUnknownWhileClosing = true)`. It stops if an
unchanged stream differs from the saved turn `frames.csv` or if the hold
moves any warning request. Output goes to `output/side-check/followups/`.

- `frames.csv` adds a `_hold` column for each stream.
- `interruptions.csv` lists requests that another request replaced before
  the 1.5 s simulated utterance ended. A cancellation with no new request
  is not listed.
- `unknown_outcomes.csv` shows what became of each unchanged side-unknown
  request: same tick, delayed, the nearer warning first, or dropped.
- See the [follow-up report](../../docs/research-followup-hold-2026-12-15.md).

## Tests

```powershell
python -m unittest discover -s tool/app_replay -p "test_*.py" -v
flutter test --no-pub test/app_replay_tool_test.dart
flutter test --no-pub tool/app_replay/lidar_gate_test.dart test/rgbd_replay_admission_test.dart test/recorded_rgbd_test.dart
flutter test --no-pub tool/app_replay/stage3_policy_test.dart
flutter test --no-pub test/tracker_ego_motion_test.dart test/ego_motion_estimator_test.dart
```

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

### Follow-up speech timing

Run after the follow-up hold comparison. Rebuild the Research classes
after changing the Kotlin sequence. Use the same JDK as above.

```powershell
Push-Location android
.\gradlew.bat :app:testResearchDebugUnitTest
Pop-Location
python -B tool/app_replay/replay_speech_timing.py
```

The [timing experiment](../../docs/research-speech-timing-2026-12-15.md)
compares immediate speech, the existing hold, a selective hold and the
selective hold with completion of a neutral phrase during detector reset.
It verifies the saved 1.5 s traces and checks warning and side requests on
every tick within each timing pair. Keep `output/side-check/speech-timing/` local.

- `counts.csv` groups requests, replacements, cancellations and incomplete
  observations by evidence stream, policy and simulated phrase duration.
- `unknown.csv` describes each neutral follow-up. `observed_us` runs to
  the next event or clip end. It can exceed the duration of the phrase.
- `nominal.csv` aligns all four policies at 1.5 s per phrase. `CANCEL`
  indicates a request stopped without replacement. A dash means no event.
- `summary.json` records the input hashes, modes and sample counts.

### Four interrupted box recordings

Run from the repository root with the development captures, frozen follow-up
trace and the same JDK as above. This [investigation](../../docs/research-interruptions-2026-12-17.md)
uses the previous `finish` policy as the control. Only the new replay trial
enables `holdAcrossRenewalGap`.

```powershell
Push-Location android
try {
    .\gradlew.bat :app:testResearchDebugUnitTest
    if ($LASTEXITCODE -ne 0) { throw 'Research tests failed' }
} finally {
    Pop-Location
}
python -B tool/app_replay/investigate_interruptions.py
```

The runner checks warning and side cues at every tick and reconstructs
the three December 15 control CSVs in temporary storage. It writes to
`output/side-check/interruption-audit/` and leaves the controls untouched.

- `comparison.csv` and `followups.csv` cover the original 12 duration
  pairs on each of the three streams. Filter `stream` to `moving_and_paused`
  and `control` to `replaced` for the four recordings.
- `sweep.csv` and `sweep-followups.csv` include all 176 duration pairs for
  that combined stream. The original 12 pairs are included.
- `gap_at_request_us` measures time since the latest accepted confirmation
  when the control requested a neutral phrase. `gap_at_warning_us` uses
  the last accepted confirmation before the next warning. `start_only`
  evidence cannot refresh an active warning. `margin_us` is time to the
  next event or clip end minus simulated phrase duration.
- `summary.json` records the input and result hashes.

For the fixed-schedule sensitivity check, count retained requests with
less spare time than the extra playback duration. The December 17 sweep
had no cancellations, delayed requests or directional cues.

```powershell
$intervals = @(Import-Csv output/side-check/interruption-audit/sweep-followups.csv |
    Where-Object { $_.trial -eq 'time_available' -and $_.next_warning -and $_.delay_us -eq '0' })
foreach ($extra in 250000, 500000) {
    $overlaps = @($intervals | Where-Object { [long]$_.margin_us -lt $extra })
    "Extra $extra microseconds overlaps $($overlaps.Count) of $($intervals.Count) later warnings"
}
```

### Approach speed and time to contact

Run after the [interruption investigation](#four-interrupted-box-recordings).
Keep the camera inputs, depth exports and frozen comparison files in place.
Use the Gradle JDK. The longer depth lane is an offline option only.

```powershell
Push-Location android
try {
    .\gradlew.bat :app:testResearchDebugUnitTest
    if ($LASTEXITCODE -ne 0) { throw 'Research tests failed' }
} finally {
    Pop-Location
}
python -B tool/app_replay/replay_approach_speed.py
```

The [speed comparison](../../docs/research-approach-speed-2026-12-17.md)
uses the same 41 development walks and writes to `output/side-check/speed/`.
It checks the historical control before scoring and reconstructs the
176-pair comparison in temporary storage.

- `frames.csv` records motion, available estimates, current patch positions
  and requests at the nominal 1.5 s warning and follow-up lengths. `null`
  means no estimate. The target column is for scoring only.
- `walks.csv` gives first request and first in-range request separately.
  Positive `gain_us` means an earlier in-range request. `camera-check.csv`
  repeats scoring with the two previously marked camera positions.
- `timings.csv` compares the original 12 speech-duration pairs.
  `cutoffs.csv` lists interrupted neutral messages. `warning_overlap` in
  the timing report counts warnings that would start over another warning.
- `stable-sweep.csv` checks the final trial across 176 duration pairs.
  `cadence.csv` is a separate idealized calculation of sampling limits.
  `summary.json` gives nominal totals, coverage and hashes.

### Recorded depth sampling rates

Run the [depth frequency comparison](../../docs/research-depth-cadence-2026-12-18.md)
after the speed replay above. Use the same Gradle JDK and Research classes.
Keep the December 17 `speed/frames.csv`, `walks.csv` and `stable-sweep.csv`
in place. The script checks their hashes before running.

```powershell
python -B tool/app_replay/replay_depth_cadence.py
```

The driver decodes all 41 development archives into temporary files. It
recomputes the ordinary and extended depth geometry, then updates independent
motion and confirmation histories for each stride and starting offset. The
original camera requests, reminders and follow-ups keep their own timestamps.
Only the extended low-object check uses the additional frames. Nothing here
measures the rate of the live Android worker.

Look under `output/side-check/cadence/` for the following files.

- `measurements.csv` contains every indexed frame. Each stride column uses
  the history for that frame's offset within the stride.
- `controls.csv` contains the frozen ordinary request streams reconstructed
  for 176 simulated duration pairs.
- `walks.csv` and `phases.csv` give results for each recording and totals
  per starting offset at 1.5 seconds per phrase. `stride` counts source frames
  per sample. `step=scaled` adjusts the 1 cm step for intervals under 100 ms.
  `timed=False` omits only the predicted time to 1.5 m. `gain_us` compares
  the first in-range request with the ordinary 2 m detector and `vs_previous_us`
  with December 17's extended preview. Positive values mean earlier.
- `sweep.csv` varies speech lengths for each combination starting at frame zero.
  `ideal.csv` models perfect detections on the measured clocks at hypothetical
  speeds. `summary.json` records input, code and result hashes.

### Missing depth, processing delays and consecutive obstacles

Run the [stress tests](../../docs/research-depth-stress-2026-12-18.md)
after the recorded sampling-rate comparison above. Use the same Research
build, Gradle JDK, Dart SDK, original archives and saved replay inputs.

```powershell
python -B tool/app_replay/stress_depth.py
python -B -m unittest discover -s tool/app_replay -p "test_stress_depth.py" -v
```

The command checks the cadence input hashes and clean request stream.
It reconstructs depth from the 41 development archives, replays the
Kotlin confirmation and speech logic and scores scripted observations.
The script writes only local reports under `output/side-check/stress/`.

- `runs.csv` totals each schedule over all recordings. `ordinary_only=True`
  marks a separate worker run without preview jobs. Compare runs with the
  same `mode` and `phase`.
- `walks.csv` separates an in-range miss from a raw warning outside 2.5 m.
  Positive `change_us` means later than the clean candidate, including
  processing time. Empty values mean the comparison is unavailable.
- `requests.csv` preserves the sample and completion timestamps. The
  `ordinary` column is the detector on that worker's admitted frames.
  `candidate` includes any early request and duplicate filtering.
  `injected_us=-1` indicates explicit missing depth. Skipped frames have
  no request row.
- `pairs.csv` records synthetic second-object requests and same-object
  controls. `suppressed` means the preview removed an ordinary request.
  A missing second warning in both columns is a separate outcome.
  `summary.json` records file hashes and scope.

### Ordinary depth priority

The [priority comparison](../../docs/research-depth-priority-2026-12-18.md)
uses the stress and cadence reports above. Rebuild the Research classes
with the Gradle JDK, then run from the repository root.

```powershell
Push-Location android
try {
    .\gradlew.bat :app:testResearchDebugUnitTest
    if ($LASTEXITCODE -ne 0) { throw 'Research tests failed' }
} finally {
    Pop-Location
}
python -B tool/app_replay/replay_depth_priority.py
```

Each of 47 schedules has three independent traces. These cover ordinary
work alone, ordinary work with priority and optional preview work. The
runner checks every ordinary admission and decision against the isolated
trace. It also verifies the previous 20 ordinary-only request streams.
It writes under `output/side-check/priority/`.

- `runs.csv` compares each schedule with the previous `shared_` totals.
- `walks.csv` records each trial. `ordinary_only=True` means ordinary
  requests alone determine the published score. `shadow_` fields show
  what the earlier preview and duplicate rule would have requested.
  Positive `change_us` still means later than the clean early-warning
  candidate from the cadence study.
- `requests.csv` lists source and completion times. Only `ordinary`
  carries the primary speech decision. `preview=true` marks an early
  proposal in the comparison stream. `summary.json` records hashes.

### Low obstacle tracking

Follow the [ordinary priority setup](#ordinary-depth-priority) above,
including the Research build and the stress inputs. Run the tracker from
the repository root with the same JDK and capture directory.

```powershell
python -B tool/app_replay/replay_obstacle_tracking.py
```

The [identity study](../../docs/research-obstacle-tracking-2026-12-18.md)
runs after ordinary detection. It compares all three priority reports
with their frozen hashes and checks the previous scripted requests.
Results go to `output/side-check/tracking/`.

- `pairs.csv` scores the 71 scripts. Times are microseconds since the
  script began. A blank second request means none in the labelled window.
  `conflict` marks distinct ordinary support during the first simulated
  1.5 s phrase. A change of ID after expiry can still be unresolved.
- `walks.csv` counts associations by recording and schedule. `missing_ticks`
  includes frames without a usable low component. `skip_ticks` counts
  inputs for which neither worker delivered a result.
- `decisions.csv` lists speech events and selected tracking transitions.
  `ordinary` is authoritative. `shadow` is the older preview comparison.
  `relation` links the preview to the first ordinary warning when available.
  Track numbers are local to one recording and schedule. Zero means unknown.
- `summary.json` records source, trace and report hashes.

### Speech for a second obstacle

Use the [ordinary priority setup](#ordinary-depth-priority) and rebuild
the Research classes. Run from the repository root with the same JDK.

```powershell
python -B tool/app_replay/replay_tracked_speech.py
```

The [speech comparison](../../docs/research-tracked-speech-2026-12-18.md)
keeps the optional preview silent. Each alternative uses ordinary
evidence and an independent speech sequence. The script checks the
original tracking trace hash and writes to `output/side-check/tracked-speech/`.

- `pairs.csv` reuses the 71 scripts at three warning durations.
  Filter to `ordinary` and `brief` for the 47 two-warning tests. For
  `handoff` and `expiry`, only the second window has ordinary support.
- `sensitivity.csv` varies distance, visibility and processing. The
  `repeat` rows hold the original surface in place. `timing.csv` varies
  onset and includes five approaches to the second obstacle.
- `second_us` is the first warning decision in the scripted second
  window. `warning_cut` and `neutral_cut` count interrupted phrases.
  `after` counts later requests. `warnings_us` retains all warning times.
- `events.csv` and `walks.csv` cover the 41 recordings across 47 schedules
  with 1.5 s phrases. `summary.json` lists trace, source and report hashes.

### Short warnings for consecutive obstacles

Use the [same Research build and inputs](#speech-for-a-second-obstacle).
The fixed-duration [comparison](../../docs/research-short-warning-2026-12-19.md)
requires the new Kotlin classes. Run from the repository root.

```powershell
python -B tool/app_replay/replay_short_warning.py
```

To include desktop audio, use a Python environment with
`espeakng-loader==0.2.4` installed. The renderer uses synchronous
synthesis to files without system playback. It reads the exact phrases
from the JVM. These samples use eSpeak NG at 175 words per minute.

```powershell
python -B tool/app_replay/render_short_warning.py
python -B tool/app_replay/replay_short_warning.py
python -B tool/app_replay/listen_short_warning.py
```

Outputs are local under `output/side-check/short-warning/`.

- `audio/durations.json` and six WAV files enable language-specific
  comparisons when present. The replay checks sample hashes and uses
  the entire file duration rounded up to the next millisecond.
- `scripts.csv` records individual trials. `totals.csv` groups them.
  `full` uses the original phrase, `short` advances the follow-up clock,
  and `keep` preserves its original timing. `second_cut` counts when
  the second warning request is interrupted. `repeat_requests` counts
  subsequent warnings within the second window, including legitimate
  near reminders in the approach scripts.
- `walks.csv`, `events.csv` and `summary.json` verify the 1,500/500 ms
  comparison against the previous recording trace.
- `listen.html` embeds isolated and consecutive audio samples for
  offline listening. It checks the replay timestamps before mixing.

### Trajectory warnings with an off-axis phone

The [development comparison](../../docs/research-trajectory-warnings-2026-12-19.md)
uses the existing December 12–18 replay inputs and Research Kotlin classes.
Keep the original comparison log, Stage 3 features and request stream,
side-check audit and cadence exports. Use the same JDK, Dart SDK, Python
environment and local development ZIPs as the priority replay. Run at the
repository root in PowerShell.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
powershell -File tool/app_replay/check.ps1
if ($LASTEXITCODE -ne 0) { throw 'Core replay failed' }
python -B tool/app_replay/replay_trajectory.py
python -B -m unittest discover -s tool/app_replay -p 'test_trajectory.py' -v
```

The runner verifies the fresh Core dispatches against the pinned comparison
and reconstructs all 47 priority schedules before evaluating the candidate.
It accepts `--captures` and `--jdk`. Keep the generated files in
`output/trajectory/` local.

- `walks.csv` compares Core dispatches with the ordinary Research requests
  (`old`), the 20 cm candidate (`new`) and the 40 cm comparison (`wide`).
  The widths are maximum lateral distances of patch centres from the fitted
  travel axis. `first_us` includes out-of-range warnings. `us` and `metres`
  describe the first request within 2.5 m, if any.
- `schedules.csv` contains each recording and schedule. Positive `gain_us`
  means earlier than the ordinary control. Check `added` for extra requests
  even when `regressions` is empty. An overlap assumes 1.5 s per warning.
- `events.csv` preserves request, source and decision times. Distances are
  estimated at the source frame. The saved target is used only for scoring.
- `summary.json` records scope, totals, checksums and verified controls.

### Box and railing recovery during simulated failures

The [paired development report](../../docs/research-warning-recovery-2026-12-19.md)
uses the 20 cm trajectory candidate above as its reference. Keep the same
recordings, Core replay log, pinned research inputs and environment, including
NumPy for checking the two disputed box positions. Run at the repository root.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
python -B tool/app_replay/replay_warning_recovery.py
if ($LASTEXITCODE -ne 0) { throw 'Recovery replay failed' }
python -B -m unittest discover -s tool/app_replay -p 'test_*.py' -v
```

The runner accepts `--captures` and `--jdk`. It regenerates the trajectory
comparison in a temporary directory and checks the hashes of all three
CSVs. It does not overwrite `output/trajectory/`. Outputs are local under
`output/trajectory-recovery/`.

- `schedules.csv` pairs every recording, mode and phase. `walks.csv` is the
  clean subset and `changes.csv` includes any changed cue. `before` refers
  to the trajectory candidate and `after` includes recovery. `gain_us` is
  positive for earlier warnings within 2.5 m or earlier first warnings on
  the railing. A blank means the comparison lacks a time on one or both sides.
- `events.csv` retains the original request even if the candidate combines
  two starts. Check `source_us`, `decision_us`, `input_status` and `reason`.
  The target and alternate distances are for scoring only. `return_m` is a
  measured lane return and can refer to a different surface.
- `summary.json` records counts and checksums. A cut means another cue starts
  within 1.5 s. A final phrase extending past the clip has unknown completion.
  Inspect changes in neutral messages separately from warning regressions.

### Late warnings after simulated failures

The [late-warning report](../../docs/research-late-warnings-2026-12-19.md)
uses the recovery result above as its reference. Keep the same inputs and
environment. Run at the repository root.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
python -B tool/app_replay/replay_late_warnings.py
if ($LASTEXITCODE -ne 0) { throw 'Late-warning replay failed' }
python -B -m unittest discover -s tool/app_replay -p 'test_*.py' -v
```

The runner accepts `--captures` and `--jdk`. It rebuilds the recovery
comparison in a temporary directory and checks all four of its CSV hashes.
It then reruns the ordinary worker with `-Dbagdar.poseAcrossGaps=true` and
passes the new requests through the unchanged trajectory and recovery
layers. The property is off by default, so the other runners in this folder
keep their outputs. Outputs are local under `output/late-warnings/`.

- `schedules.csv` pairs every recording, mode and phase. `before` is the
  recovery result and `after` adds the pose history. `faulted` marks a
  schedule with at least one invalid or stale ordinary tick.
- `late.csv` lists every first in-range warning below 1.5 m in the recovery
  result, with its cause, the clean run's first warning frame and the first
  admitted tick after it. The cause is assigned after both policies finish.
- `changes.csv` holds the changed pairs. `events.csv` is the new cue trace,
  in the recovery format.
- `summary.json` records counts and hashes. `label_partner_faults` counts
  ordinary warnings that used a LiDAR-derived label after a removed tick.

### Support labels rebuilt for each fault schedule

The [fault-label report](../../docs/research-fault-labels-2026-12-19.md)
replaces the shared Stage 2 and Stage 3 labels with labels rebuilt from the
depth each schedule admitted. Keep the same inputs and environment, plus the
Dart SDK. Run at the repository root.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
python -B tool/app_replay/replay_fault_labels.py
if ($LASTEXITCODE -ne 0) { throw 'Fault-label replay failed' }
python -B -m unittest discover -s tool/app_replay -p 'test_*.py' -v
```

The runner accepts `--captures` and `--jdk`. It first rebuilds and checks
the recovery comparison, as the late-warning runner does. `fault_gates.dart`
then reruns both Stage 2 LiDAR gates on every schedule.
`fault_labels.py` rebuilds the Stage 3 heading, the chair localization and
the post-turn estimate, and `turn_pairs.dart` applies ChairPair. A skipped
tick reaches no gate or estimator. An invalid or expired tick is observed as
unavailable. Camera labels are kept. On the clean schedule the runner
requires an exact match with the Stage 2 decision log, the Stage 3 features
and all 378 shared labels.

The new labels go into `<capture>.fault.plan`, one column per schedule. The
ordinary worker reads that file only with `-Dbagdar.faultLabels=true`,
which is off by default. The runner replays the worker with the rebuilt
labels, with and without `-Dbagdar.poseAcrossGaps=true`, through the
unchanged trajectory and recovery layers. Outputs are local under
`output/fault-labels/`.

- `labels.csv` lists every tick whose label changed, with its cost.
- `shared_vs_rebuilt.csv` pairs every recording, mode and phase. `before`
  is the recovery result on shared labels and `after` uses rebuilt labels.
  A schedule whose observed labels did not change must keep its ordinary cues.
- `pose_on_rebuilt.csv` adds the pose history on rebuilt labels.
- `late.csv` lists first in-range warnings below 1.5 m on rebuilt labels,
  with the cause rules of the late-warning runner.
- `events.csv` and `pose_events.csv` are the two new cue traces.
- `summary.json` records label counts, both comparisons and hashes.

### Movement history during depth failures

The [motion comparison](../../docs/research-motion-history-2026-12-19.md)
uses the same inputs and tools as the fault-label replay. Run from the
repository root.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
python -B tool/app_replay/replay_motion_history.py
if ($LASTEXITCODE -ne 0) { throw 'Motion replay failed' }
python -B -m unittest discover -s tool/app_replay -p 'test_*.py' -v
```

The runner accepts `--captures` and `--jdk`. It checks the hash of the
rebuilt-label worker output and the full reference cue trace before
comparing 41 recordings under the 47 schedules in `stress_depth.PRIMARY`.
The extra pose updates are opt-in and supply no depth measurements.
The other replay commands retain their previous defaults.

Local results go to `output/motion-history/`. Both comparisons use the
rebuilt-label reference in the `before` columns. Positive `gain_us` means
an earlier first in-range warning, or an earlier first warning for the
railing. A blank means at least one side lacks a comparable time.

- `schedules.csv` tests the Stage 3 and post-turn heading changes.
  `changes.csv` keeps pairs with changed requests or final cues.
- `combined.csv` also enables the existing forward trial's
  `-Dbagdar.poseAcrossGaps=true` option.
- `supplement.csv` keeps all original support and lets new labels
  start an episode only. `supplement_forward.csv` also enables the
  forward trial. Their traces are `supplement_events.csv` and
  `supplement_forward_events.csv`. Both use `supplement_labels.csv`.
- `labels.csv` lists the changes in obstacle support by frame.
  `reference.csv`, `events.csv` and `combined_events.csv` contain the
  respective cue traces. Read `after` for each trace's final output.
- `summary.json` records totals, source identities and output hashes.

### First warnings after depth failures

The [16-case investigation](../../docs/research-first-support-2026-12-19.md)
uses the same inputs as the movement comparison above. The second command
requires the first command's outputs and the pinned cadence measurements.
Both are development experiments. Neither enables phone feedback.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
python -B tool/app_replay/replay_first_support.py
if ($LASTEXITCODE -ne 0) { throw 'First warning replay failed' }
python -B tool/app_replay/replay_gap_recheck.py
if ($LASTEXITCODE -ne 0) { throw 'Extra depth check failed' }
```

- `output/first-support/` contains the reconstructed motion reference,
  ordinary replay comparisons (`chair.csv`, `broad.csv`, `schedules.csv`),
  the corresponding event streams, supplemental labels in `support.csv`,
  and the 16 original cases in `late.csv` with their `frames.csv` audit.
- `output/gap-recheck/` contains a separate timing simulation over the
  ordinary result. See `schedules.csv` for the restricted recheck,
  `changes.csv` for its changed cues, and `unrestricted.csv` for the
  rejected version without a pre-gap match.
- In that second directory, `comparison.csv` links all three stages and
  `late.csv` selects the 16 original cases. Positive `gain_us` means a
  request moved earlier relative to the motion reference. Positive
  `margin_us` means the simulated final request precedes the interpolated
  first inward crossing of 1.5 m. Missing comparisons are blank.
  Each directory's `summary.json` includes scores and result hashes.

## Tests

```powershell
python -m unittest discover -s tool/app_replay -p "test_*.py" -v
flutter test --no-pub test/app_replay_tool_test.dart
flutter test --no-pub tool/app_replay/lidar_gate_test.dart test/rgbd_replay_admission_test.dart test/recorded_rgbd_test.dart
flutter test --no-pub tool/app_replay/stage3_policy_test.dart
flutter test --no-pub test/tracker_ego_motion_test.dart test/ego_motion_estimator_test.dart
```

# Bagdar obstacle warning reliability plan for LiDAR, ARKit and ARCore

**12 December 2026 · Engineering plan · Starting revision `62f5ffe`**

**Goal.** Warn early enough about obstacles that intersect the user's path,
avoid interruptions from objects beside it, and tell the user when sensing
is unreliable. The first scenario is a straight indoor corridor with a
stationary obstacle. Turns, moving people and changes in floor height need
separate tests.

**Progress on 12 December.** Stages 1 and 2 ran on all 41 development walks.
The [paired replay report](bagdar-lidar-replay-2026-12-12.md) records the
starting comparison. The [first Stage 3 replay](bagdar-stage3-geometry-2026-12-12.md)
recovered the missed chair and improved the first in-range dispatch on five
chair approaches. The count at 1.5 m or farther rose from 11/20 to 16/20.
The [follow-up](bagdar-stage3-followup-2026-12-12.md) selected `chair_only`
for further replay. It filters repeated chair warnings and preserves all 39
critical deliveries from the comparison without repeat filtering. Simulated
speech rose from 40 starts in Stage 2 to 46. Core is unchanged.

**Update on 14 December.** The [Android Research comparison](research-warning-audit-2026-12-14.md)
keeps `early_patch` for replay. It depends on synchronized Stage 3 requests.
It retained the railing and reduced control interruptions on the development
set, but the first in-range warning came later on 17/20 recordings. The
depth-only alternative still interrupted controls. No stable side preference
emerged in 21,151 frames. Keep the side checks unchanged and measure mirrored
stationary scenes with independently labelled sides.

The [delay investigation](research-warning-delays-2026-12-14.md) added
`first_low` as a replay control. The [turn experiment](research-turn-heading-2026-12-14.md)
then moved three warning requests earlier during movement and two more
after pauses. First requests at 1.5 m or farther rose from 17/20 to 18/20.
The combined rule also requested four extra side-unknown messages. Keep
both branches offline and test phone pans, angled approaches and follow-up
timing before selecting a candidate for unseen locations.

**Update on 15 December.** A nearer warning cut off three of those four
requests, and 8 of the control's 25. The [follow-up hold](research-followup-hold-2026-12-15.md)
waits while the range is still closing on an armed nearer warning. In
replay it removed all 11 cut-off requests in the combined rule and moved
no warning. Side-unknown requests fell from 29 to 16. Measure stopping
behaviour and speech duration on a phone before any live use.

The [speech timing comparison](research-speech-timing-2026-12-15.md)
retained the three avoided turn interruptions and restored two slow-approach
follow-ups. The final replay also let an ongoing neutral phrase continue
when detection reset. At 1.5 s per phrase, all 37 warnings stayed on the
same frames. Six recordings ended too early to verify completion. Other
speech durations still produced interruptions away from the turn examples.

The [stationary Android speech test](physical-speech-timing-2026-12-15.md)
is ready for English, Russian and Kazakh. It measures the four existing
phrases and tests replacement warnings at 300, 500 and 1,000 ms. Physical
timings and audible interruption checks remain pending. Keep the current
replay assumptions until a phone run has been reviewed for each voice.

**Update on 17 December.** The [four box recordings](research-interruptions-2026-12-17.md)
accounted for 15 cutoffs across 12 simulated duration pairs. Confirmation
returning after a gap caused 12 and the one-metre warning caused three.
Waiting during a gap prevented all 15 without moving a warning, at the
cost of five neutral messages that could have finished. Keep this option
in replay and test how errors in the speech estimate affect interruption
and lost feedback.

The [approach-speed experiment](research-approach-speed-2026-12-17.md)
advanced the first in-range warning by 0.60 to 1.30 seconds on five of
20 approaches. The other 15 were unchanged. With a separate 2.5 m depth
pass and repeated confirmations, removing the time threshold gave identical
requests across 12 speech settings. Keep this in replay. Compare sampling
rates and interrupted depth observations before testing faster approaches.

**Update on 18 December.** The [sampling-rate comparison](research-depth-cadence-2026-12-18.md)
tested every indexed depth frame. Checking every second frame, scaling
the minimum movement by elapsed time and omitting the time threshold
advanced seven first in-range requests compared with the previous preview
when starting at frame zero. Shifting the start by one frame made two
requests about 17 ms later than the previous preview. Every-frame replay
added one warning on a slow approach. Keep these options offline. Test
timing jitter, gaps and a second obstacle near the two-second duplicate
limit before selecting a new rate.

The [depth stress tests](research-depth-stress-2026-12-18.md) found ten
missed in-range requests across 940 repeated approaches under 47 timing
and depth schedules, including the clean run. The railing warning was
lost in 14 schedules. On irregular delays, giving the worker only ordinary
checks recovered both missed approaches and all seven lost railing warnings.
Scripted pairs also showed that the duplicate filter can suppress a second
object. Keep the preview offline. Test priority for ordinary depth checks,
follow-up handling during missing depth and separate confirmation for a
new object before considering live use.

The [ordinary priority replay](research-depth-priority-2026-12-18.md)
matched the ordinary-only schedule and requests across all 166,521
ordinary ticks. Misses fell from ten to five in 940 repeated approach
trials. Railing warnings rose from 33 to 42 in 47 runs. Keep optional
proposals silent. They still suggest seven earlier clean warnings, but
the previous merge rule would also produce 75 overlaps across the
stress schedules. Test brief second objects and neutral follow-ups
during missing depth next. Device resource contention remains unmeasured.

The [low obstacle tracker](research-obstacle-tracking-2026-12-18.md)
recognized all six scripted repeats and 53 of 65 changes. It left 12
long gaps unresolved. The ordinary detector issued its warning in all
12. Tracking stayed silent across 1,927 recording and schedule pairs.
Next, test how to handle a confirmed second obstacle during speech,
including the two brief cases that currently end without a second
warning. Collect independent labels for both objects and repeated views
of one object before relying on these IDs in the app.

The [second warning comparison](research-tracked-speech-2026-12-18.md)
recovered all 16 missing requests in the original scripts when a
confirmed obstacle within 1 m could interrupt the first warning. That
rule missed 26 of 60 switches in a separate test around the distance
threshold. Interrupting on every switch cut off all 60 first warnings.
Keep both options offline. Test a shorter second cue, measure intelligibility
on hardware and collect independent labels for consecutive obstacles.

The [short warning replay](research-short-warning-2026-12-19.md)
tested the opening stop command alone after a confirmed switch. A
500 ms command with the original follow-up timing avoided five repeat
requests. In 12 three-object scripts, interruptions of the second
warning fell from six to one. The 100 ms reminder conflict and the
26 missed switches in the separate distance test remain. Measure
clipping and comprehension on a stationary device before changing live
speech.

The [short warning phone test](physical-short-warning-2026-12-19.md)
is ready in Bagdar Speech Timing 1.1. Compare the nine groups with
the [listener sheet](short-warning-listener.html). The emulator
checked English callback handling and missing Russian and Kazakh voices.
Physical timing, listener recognition and TalkBack remain open in all
three languages.

**Stage 3 remains open.** The synthetic geometry checks cover overhead
objects and moving blocks. The recorded scenes lack independently labelled
head-height obstacles and moving people. Use the [development recording
checklist](bagdar-stage3-followup-2026-12-12.md#next-development-recordings)
to test those cases, two close objects, late reminders and conflicting
chair descriptions. Independently measure the disputed box positions if
possible. The camera cross-check shares the phone's pose data.

**Current boundary.** Core remains a stationary inspection prototype. Keep
experimental decisions in shadow mode, where they are logged without guiding
the user. Silence, missing depth and a lack of detected obstacles never
establish a clear path. Walking guidance stays disabled.

## 1. Starting evidence

The [saved app baseline](../tool/app_replay/baseline.json) covers 41 development
walks. The [app replay](../tool/app_replay/README.md) runs the Dart warning
logic with recorded model outputs and simulated speech and vibration.

| Measure | Saved Core replay |
| --- | ---: |
| Walks with a warning within 2.5 m of an obstacle ahead | 18/20 |
| Walks with a first in-range warning at least 1.5 m away | 2/20 |
| Median first warning distance among detected obstacles | 1.20 m |
| Empty-walk warnings | 0 in 1.69 minutes |
| Side-object walks with a warning | 0/8 |

The two misses were `corridor_02/11cm_box_ahead_camera_to_right.zip` and
`first-test/scene_with_chair.zip`. Keep both as regression cases. Preserve the
warning on the real railing in `corridor_03/90turn_no_box_but_railing.zip`.
The short empty-walk sample leaves considerable uncertainty about false alarms.

### Why test LiDAR first

On two matched development recordings of a 12 cm backpack, the first events
occurred at these times relative to crossing the **1.50 m distance mark**.

| Recording | App replay dispatch | LiDAR-assisted detector decision |
| --- | ---: | ---: |
| `corridor_07/ahead_1_12cm.zip` | 0.70 s after | 0.90 s before |
| `corridor_07/ahead_2_12cm.zip` | 0.63 s after | 1.07 s before |

The archive hashes matched. The app and detector used different sampling
schedules and processing stages. These figures motivate a controlled comparison.
They cannot establish a gain in audible warning time. The crossing times were
reconstructed and checked against side video. The local sources under
`BagdarCaptures/obstacle-warning-pilot/analysis-corridor_07/` are
`capture-manifest.json`, `annotations.json` and `continuity/journal.csv`
for `flat_plus_continued_low`. App event times come from the baseline above.

## 2. First milestone on the computer

**Question.** Can metric depth recover the two misses and improve on 2/20
warnings at 1.5 m or farther without losing existing catches or adding
false warnings?

- [x] Reproduce the saved Core result using the [development manifest](../tool/app_replay/walks.json).
      Record the revision, local changes, model and input hashes, settings and
      run outcome. Investigate any mismatch before comparing candidates.
- [x] Add a replay-only input for depth in metres, confidence, valid pixels,
      camera calibration, pose, tracking state and capture times. Reuse the
      [recorded frame checks](../lib/research/recorded_rgbd.dart) and
      [frame pairing rules](../lib/research/rgbd_replay_admission.dart) where
      compatible. Record any fields the source cannot supply.
- [x] Reject stale, duplicate, reprojected, out-of-order or misaligned samples.
      Test missing depth, tracking loss, rotation and session restart. Verify
      that old evidence cannot extend a warning or restore readiness.
- [x] Run three variants on the same walks and comparison schedule. Use the
      existing Core camera logic, metric geometry alone, and combined geometry
      with camera evidence. Preserve original sample timestamps. Never use
      future frames or count a repeated depth map as new evidence.
- [x] Route each variant through its own clean instance of the same alert
      arbitration and simulated output code. Log the first supporting frame,
      confirmed decision, suppression reason if any, and output time. Keep
      simulated YOLO object speech separate from the Core baseline.
- [x] Produce a table for every walk, review all changed warnings against the
      scene, and publish a dated development report. Include misses, late
      warnings, new false alarms, repeats, unavailable time and regressions.

Run the existing baseline check from the repository root with exported inputs
present. The [replay setup](../tool/app_replay/README.md) explains how to
rebuild them.

```powershell
powershell -File tool/app_replay/check.ps1
```

**Completion criterion.** Account for all 41 walks in every variant, including
failed or unavailable runs. Reproduce the unchanged Core baseline and explain
which warnings changed and why. Keep candidate results separate from the
baseline. A negative finding is a valid outcome. Decide whether to advance
the candidate using both timing and false alarms.

## 3. Architecture for live testing

Keep Flutter for the interface, accessibility and warning policy. Use a single
native camera session on each platform to supply aligned images, depth,
confidence, camera position and orientation. The existing
[camera ownership rule](../lib/services/model_service.dart) blocks a second
independent camera in Core.

| Component | Responsibility |
| --- | --- |
| iOS, Swift and ARKit | Check support for [scene depth](https://developer.apple.com/documentation/arkit/arframe/scenedepth). Start from the [research recorder](../tool/research_capture/README_ARKIT.md). The existing [Flutter bridge](../ios/Runner/HardwareDepthBridge.swift) sends a resampled depth map without the full frame metadata. |
| Android, Kotlin and ARCore | Extend [live research inspection](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveRgbdInspection.kt). Check [Depth API support](https://developers.google.com/ar/develop/depth) and pair [Raw Depth](https://developers.google.com/ar/reference/java/com/google/ar/core/Frame) with confidence. Track fresh depth timestamps separately from camera updates. Android devices may estimate depth from motion without a dedicated sensor. |
| Shared sensor checks | Preserve source-specific confidence scales. Verify time alignment, camera calibration, image orientation, tracking and coverage where the obstacle could be. Keep sensor time and processing time distinct. |
| 3D geometry | Estimate the floor and travel direction. Test the object's occupied space against the projected body path. Distinguish a chair beside the path from one blocking it. The [current research lane](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveDepthLane.kt) stops at 1.30 m above the floor. Extend and test head-height coverage separately. |
| Recognition and tracking | Use YOLO to identify objects when possible. Allow geometry to flag unfamiliar objects. Compensate for [the phone's own motion](approach-flags-ego-motion-2026-12-09.md) before calling an object approaching. MiDaS supplies relative depth only. |
| Warning policy | Estimate time to contact using path overlap and relative closing speed when reliable. Budget for confirmation, delivery, user reaction and stopping. Expire stale alerts and suppress unnecessary repetition. |

When sensing fails, withdraw affected estimates and communicate the limitation
through accessible feedback. Test camera blockage, tilt, weak coverage, tracking
loss, overheating, interrupted speech and recovery. A camera-only fallback
retains its stationary scope and cannot inherit metric distance claims.

## 4. Roadmap and evidence required

| Stage | Work | Evidence to retain |
| --- | --- | --- |
| 1. Recorded input | Connect LiDAR frames to app replay | Baseline reproduction, alignment checks and fault tests |
| 2. Paired comparison | Compare all three variants | Per-walk report and review of changed warnings |
| 3. Geometry and timing | Improve floor, low and overhead coverage, turns and moving-object tracking on development data | Results by hazard and failures that remain |
| 4. Unseen locations | Freeze the candidate and evaluation rules before inspecting test outputs | Independent distance marks, side video, long controls and per-location results |
| 5. Live ARKit | Use macOS, Xcode and a LiDAR iPhone. Start stationary, then log controlled motion by a sighted operator | Alignment, distance error, coverage, tracking loss and recovery on a named device |
| 6. Live ARCore | Repeat the protocol on a supported Android phone | Separate device results including sparse depth, startup and reprojected samples |
| 7. Physical acceptance | Run 30-minute sessions, restarts, interruptions, screen reader and feedback tests | Actual sound and vibration onset, missed outputs, battery, temperature, memory and queue delays |
| 8. Supervised evaluation | After device acceptance, agree on a controlled protocol with a mobility specialist and participants using their usual mobility aids | Comprehension, missed hazards, interventions, incidents and participant feedback |

Stop a supervised trial on a critical miss, dangerous instruction, late stop
warning or silent sensor failure. Investigate in shadow mode before resuming.
Each device and operating condition needs its own evidence.

## 5. How to judge reliability

- **Timeliness.** Report first target-confirmed warning distance and time to
  contact at the recorded pace. The 1.5 m development measure and the 1.5 s
  pilot threshold answer different questions. Measure physical capture-to-cue
  latency separately, including median, 95th and 99th percentiles and maximum.
- **Misses and false alarms.** Count independent passes and warning episodes.
  Report empty-route episodes per minute, side-object passes warned, repeats
  and real hazards separately. State the observation duration and episode rule.
- **Sensor reliability.** Measure distance error against independent references,
  missing coverage, unavailable time and time to recover. Report gaps even
  when no warning was issued.
- **Generalization.** Break down results by device, location, lighting, floor,
  obstacle type and speed. Test low objects, ordinary obstacles, thin poles,
  overhead hazards, glass and drop-offs separately. Evaluate moving pedestrians
  in a separate controlled series. Use a rig for drop-offs.

Keep `corridor_08` and later test locations out of development. Preserve the
[frozen pilot](../tool/research_capture/corridor_08/frozen.json) and its
[capture protocol](../tool/research_capture/corridor_08/README.md). The pilot's
`camera_only` research method differs from the app's Dart replay. Any new
app comparison needs a separately versioned protocol. Follow the
[research plan v2](bagdar-research-plan-v2-2026-12-06.md) for user-informed
lead time and false-alarm limits, and the [RGB-D roadmap](bagdar-rgbd-roadmap-2026-11-10.md)
for physical acceptance and supervised testing.

# Android Research warning and side evidence audit

**14 December 2026 · 41 development recordings · Offline only**

**Decision.** Keep the `early_patch` experiment in replay. It removed the
13 control interruptions and preserved the railing warning in this sample.
The first in-range request came later on 17 of 20 obstacle recordings.
Some earlier requests were triggered by walls before turns. The recordings
cannot establish the correct warning time in every case. The experiment
also depends on camera analysis currently absent from the Android Research
worker. Live warning and side-selection rules remain unchanged.

The [follow-up investigation](research-warning-delays-2026-12-14.md)
traces all 17 delays to individual frames and compares four changes to
low-obstacle confirmation on the same 41 recordings.

## Paired comparison

The [original Research test](stationary-side-check-2026-12-13.md) and
each variant use their own speech sequence, identical 1.5 s simulated
utterance duration and the same measured depth input. The first table
uses 3,543 ticks at the existing camera replay cadence. Each entry under
empty or beside counts recordings with one or more warning requests.
The separate railing recording contains a real hazard.

| Rule | In range / 20 | First at ≥1.5 m / 20 | Empty / 12 | Beside / 8 | Railing | Requests beyond 2.5 m | All warnings |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| Original Research | 20 | 15 | 6 | 4 | Yes | 5 | 52 |
| Pair ordinary returns | 20 | 15 | 6 | 4 | No | 4 | 50 |
| Pair and require alignment | 18 | 15 | 5 | 2 | No | 3 | 44 |
| Alignment or within 1.5 m | 20 | 15 | 6 | 4 | Yes | 4 | 53 |
| Low profile or close (`profile_depth`) | 20 | 14 | 4 | 2 | Yes | 3 | 48 |
| Same-tick Stage 3 support | 20 | 16 | 0 | 0 | No | 2 | 35 |
| Same tick or within 1.5 m | 20 | 16 | 4 | 2 | Yes | 3 | 48 |
| Allow one recent centre stop | 20 | 16 | 0 | 0 | Yes | 2 | 36 |
| Also accept low profile continuously | 18 | 15 | 0 | 0 | Yes | 2 | 35 |
| Low profile only to start (`early_patch`) | 20 | 17 | 0 | 0 | Yes | 2 | 37 |

The first five rows use depth and pose only. The other five also use
the same 345 pre-arbitration `aligned_chair` requests from the [Stage 3
replay](bagdar-stage3-followup-2026-12-12.md). Those include camera
alerts, travel-checked low patches and localized chairs. They share
sensor inputs with the Android detector. This comparison does not run
Flutter inference on Android or establish independent agreement.

The [scorer](../tool/app_replay/audit_side_check.py) measures horizontal
distance to the unchanged saved position at request time. A request within
2.5 m counts even if it was about a different obstacle. The median first
in-range distance fell from 1.99 m to 1.79 m. Three requests came earlier
and 17 later. On the two corridor 05 chair approaches the original detector
responded to the wall before the turn. Waiting for the chair delayed these
requests by 3.37 and 3.92 s. On the 12 cm box in `third-test` the delay was
1.80 s, moving the estimate from 2.09 to 1.52 m. Review that delay with
independent distance marks before drawing a timing conclusion.

The three first requests below 1.5 m were the angled 11 cm box (1.19 m),
the box after a turn in corridor 04 (1.49 m) and the already-close
stationary chair (0.92 m). The two requests beyond 2.5 m involve the
[disputed box positions](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions).
The 12 empty recordings cover only 1.69 minutes. Zero interruptions on
this sample cannot predict the false alarm rate in a new location.

## Why the rules differ

- **Depth alone.** The [Kotlin trial](../android/app/src/research/kotlin/com/example/bagdar/capture/ForwardWarningTrial.kt)
  pairs ordinary returns less than 250 ms apart and within 20 cm of range.
  Low obstacles retain the worker's world-coordinate confirmation. The
  alignment check uses up to 0.8 s of past poses, the camera axis when
  stationary and the recent direction of travel when it is consistent.
  Ordinary returns need eight supported 2 × 2 cells within the inner
  40 cm of the view and the 80 cm travel lane. Walls facing the camera
  can pass both tests. Requiring two samples also lost the intermittent
  railing on the sampled schedule.
- **Close fallback.** Keeping every native positive within 1.5 m protects
  the railing but also keeps warnings when the camera points at a nearby
  side object. The depth-only profile trial keeps those close warnings,
  aligned confirmed low objects and centred low-profile returns. It still
  interrupted four empty and two side recordings on both schedules.
- **Recent centre stop.** In the railing recording the camera requested a
  centre stop at frame 480 while depth could not resolve the floor. At
  frame 486, 100 ms later, fresh depth measured an obstacle at 1.20 m.
  The exact-tick comparison lost this warning. The trial accepts a
  critical centre request on the immediately preceding camera-analysis
  tick only once, under 250 ms, with at most 20 cm displacement and about
  4° rotation. It requires current positive depth. No depth sample or
  side preference carries over. The warning returned at 8.103 s, matching
  the original. Different objects can still produce matching responses.
- **Early low profile.** The laptop fell from 1.98 to 1.09 m when waiting
  for the camera. The added trigger requires lower returns at 0.15–0.55 m
  height and measured rays at 0.55–1.30 m extending over 20 cm farther,
  with a veto for a central tall return. Each set needs at least eight
  supported cells. This moved the request to 1.94 m, 0.10 s after the
  original. Counting that support throughout the episode postponed
  reminders on both disputed box recordings. Using it only when the
  sequence awaits its initial warning preserved those reminders.

The trial passes a withheld positive to the speech sequence without a
qualifying inspection. It retains the original lane state. Withholding a
warning cannot count as observed absence. An object with no supporting
camera request or low-profile return could go entirely unannounced.
In particular the hybrid has no general guarantee for walls, unfamiliar
objects, poles, motion, tracking loss or a failed camera pipeline.

## Why no side was sustained

The full-rate trace processed all **21,151** indexed depth frames. The
3,543 overlapping timestamps, raw states and patch results agreed.
Only the native alternatives could be tested at full rate. The original
again warned on 6/12 empty and 4/8 side recordings. The profile trial
warned on 4/12 and 2/8, retained the railing and had first requests at
least 1.5 m away on 15/20. Pairing alone regained the railing only at
full rate, 83 ms later than the original full-rate request.

The [patch diagnostics](../android/app/src/research/kotlin/com/example/bagdar/capture/FloorSideCheck.kt)
distinguish missing measurements from a failed comparison.

| Full-rate frame disposition | Frames |
| --- | ---: |
| No range and floor available together | 14,698 |
| Outside the side check's 1.15–2.00 m range | 2,125 |
| Nearer obstruction veto | 85 |
| Possible floor drop veto | 9 |
| Completed both patches | 4,234 |

Of 8,468 evaluated side patches, 4,158 were obstructed, 4,210 were unknown
and 100 met the floor and ray requirements. Within the unknown group,
3,758 lacked complete head-height rays, 3,133 lacked middle rays, 3,000
lacked floor coverage, 1,909 lacked lower rays and 177 had some obstruction
returns. These failures overlap.

Only 92 frames across five recordings had opposite floor and obstruction
observations. They formed 30 runs. The longest lasted 233.408 ms in
`third-test/30_cm_box.zip`, frames 257–271. At frame 272 the previously
supported side still had all 16 floor cells and zero obstruction hits.
One missing lower ray column changed its mask from 4095 to 4094.

Across the 30 runs, 10 ended on lower-ray loss alone, eight on floor
coverage alone, two on both, eight on new obstruction returns, one on
head-ray loss and one with no further comparison. Only two of the 52
original warnings started during an asymmetric frame. No run reached
400 ms, let alone sustained support through the simulated warning.
The check therefore issued zero left or right cues. These recordings
lack side labels. Reducing the confirmation threshold would not demonstrate
that a side was appropriate to inspect.

## Next check

Use a fixed camera, a centred obstacle and mirrored side obstructions.
Record the same setup with both sides obstructed, both visible and one
side obscured. Measure actual floor boundaries, camera tilt, target
distance and height independently. Log raw high-confidence coverage at
the three heights from warning onset through speech completion. Test
separate near walls, poles, railings and camera dropout before any live
trial of a warning filter. Keep the experiment stationary and silent.

## Reproduction

Follow the [replay instructions](../tool/app_replay/README.md#stationary-android-research-comparison).
The Gradle Research suite passed 67 tests. All 101 app-replay Python tests
passed. A full Core replay matched the saved baseline and original log.
Both Android control traces matched the 13 December files byte for byte.
Generated files stay local. No held-out corridor, physical ARCore device,
live audio, TalkBack or walking acceptance test was used.

- Sampled frame CSV SHA-256 `5be17c0adddad9055398bebc6e34f220ed8593f3208910ca49e4cdd9f6637e92`
- All-frame CSV SHA-256 `48c856c91748719ffae7b4d38d2931953ff2304d97897e395643844b9b130163`

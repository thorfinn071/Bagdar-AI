# Approach flags while the phone moves (H-07), 2026-12-09

Audit finding [H-07](bagdar-logic-reliability-safety-audit-2026-11-12.md#h-07): the tracker
calls an object "approaching" when its box grows, without separating the phone's own motion. This
note measures how often that happens to static objects on the 41 dev walks. It then tests two
corrections that use only what an Android phone knows live:

- an IMU correction for the phone's walking speed;
- a side-cut rule for boxes cut by a side edge of the frame.

**Evidence scope.** Every number below comes from a software replay of the 41 dev Stray Scanner
walks (iPhone recordings) or from synthetic geometry. Nothing was run on an emulator or a phone.
Both corrections are prototypes and are off in the app: `Tracker.egoMotion` is null and
`Tracker.ignoreSideCutGrowth` is false. The app's behaviour is unchanged, and H-07 stays open.

Replay run: commit `a030ae3`, no uncommitted `lib/` changes, 41 walks. The live-warning check
(`tool/app_replay/check.ps1`) passed against `baseline.json` with the new logging and the shadow
trackers running.

## What the app does today

`Tracker._applyMatch` keeps the last 6 box sizes of each track. Over at least 0.35 s it computes
the growth rate of box area and box height, as fractions of the frame per second. Two flags come
out of it:

- `approaching`: only for vehicles and person, dog, cat, above per-class thresholds;
- `dynamic`: any label, above the pedestrian thresholds.

While `userWalking`, every threshold is multiplied by 1.8. That fixed factor is the only
allowance for the phone's own motion. `AlertManager._handleApproaching` reads both flags. It
considers an approaching track at confidence ≥ 0.5 within 15 m, and a dynamic track at confidence
≥ 0.45 within 0–8 m. It says nothing for a track that is already `very close`.

YOLO object warnings are off in the Core build. The replay runs them as the simulated
`object_sim` stream.

## Step 1: what the replay now logs

Each `camera_frame` event now lists, for every track the app's tracker returns, its `id`, its box
(upright frame, 0–1), its `dist_m`, and both flags (`approaching`, and `dynamic` for
`Track.dynamicThreat`). This is logging only. The exact baseline check passed: the live warnings
are the ones `baseline.json` records. A unit test also checks that every other event is identical
with and without the shadow trackers below.

## Step 2: how often static objects are flagged today

Every object in the dev walks stands still, so every flag is false. A **candidate** is a flag
that passes `_handleApproaching`'s own gates (confidence, distance, not `very close`). The motion
split uses the replay's walking flag: odometry speed above 0.3 m/s over the previous second.

| Walks | Motion | Camera frames | Minutes | Track frames | Frames with a candidate | Share |
| --- | --- | --- | --- | --- | --- | --- |
| empty (13) | walking | 620 | 1.14 | 139 | 0 | 0.0% |
| empty | standing | 384 | 0.71 | 131 | 4 | 1.0% |
| beside (8) | walking | 324 | 0.64 | 104 | 0 | 0.0% |
| beside | standing | 339 | 0.66 | 94 | 0 | 0.0% |
| ahead (20) | walking | 865 | 1.48 | 455 | 13 | 1.5% |
| ahead | standing | 1,011 | 1.76 | 552 | 6 | 0.6% |
| **all 41** | | **3,543** | **6.39** | **1,475** | **23** | **0.65%** |

Before the gates, the raw flags are more common. Approaching was raised on 36 track frames and
dynamic on 62. Most of them fail the confidence or distance gates.

**None of these reached the user.** A `_handleApproaching` warning carries no track id, so its
arbiter action id names `approachingVehicle`. No `object_sim` admission or dispatch on any walk
has such an id. Something stopped each one before the arbiter: the approach cooldown, a
`very close` top track, or the alert filter. The replay does not log which.

**Where they come from.** All 23 frames are in 5 of the 41 walks: the 90° turn corridors
(`corridor_05`, `corridor_06`). Every flagged track is a YOLO `person` box on something static.

- **21 frames: a box cut by a side edge of the frame.** In 20 of them the box touched the left
  edge in that frame. In the other, it had touched an edge earlier in its size window.
- **2 frames: slow walking, inside the frame.** The phone moved at 0.17 and 0.30 m/s, below the
  replay's 0.3 m/s walking flag, so the tracker applied no walking boost at all.

The "standing" rows above are therefore mostly slow walking, not a still phone.

**The phone was mostly not turning.** The replay logs the heading change the gyroscope saw over
the previous second (`EgoMotionEstimator.headingChangeDeg`). On 18 of the 21 side-cut frames it
was 0.6–6.0°. Over all frames it was 2.4° at the median and 16° at the 95th percentile. The
other 3 frames came mid-turn, at 39–70°.

The growth comes from the detector re-fitting a partly visible object. In
`corridor_05/90turn_chair_ahead`, one box's bottom jumped from row 0.46 to 0.75 within 100 ms.
Its floor depth went from 4.2 m to 2.0 m while the phone moved about 5 cm, and its height doubled
in the same frame. In the second take of that walk, the box bottom flipped between rows of about
0.41 and 0.55 from one frame to the next.

## Step 3: an IMU correction

A static object at optical-axis depth z grows in height at d(ln h)/dt = v·cos θ / z, and in area
twice as fast. Here v is the phone's speed over the floor and θ is the camera's downward tilt.
The prototype replaces the fixed 1.8 factor with this expected growth, plus margins for
uncertainty.

- **Depth.** The floor point under the box bottom, with the app's camera model: 1.35 m height,
  focal length 0.72 of the long side, pitch from `OrientationService`. This is the same model as
  `LowObstacleDetector.analyzeFrame`. The prototype takes the nearest depth the pitch error
  allows, and uses cos θ ≤ 1.
- **Pitch error.** 5° plus the smoothing lag at the gyroscope's tilt rate. The 5° comes from these
  walks. The app's accelerometer pitch, fed the recorded accelerometer, was off from the odometry
  pitch by 3.9° (95th percentile) and 5.9° (99th percentile) while walking. This was a one-off
  exploratory measurement; the script is not committed.
- **Speed.** `EgoMotionEstimator` reads the accelerometer and gyroscope every 50 ms, as
  `FallDetector` does. It gives an upper bound on speed:
  - walking with a clear step rhythm: step rate × 0.75 m;
  - moving without a clear rhythm: 1.6 m/s;
  - still: no allowance, so the tracker keeps today's standing rule.
- **Rule.** Each approach threshold rises by r·h (height) and 2r·a (area), where r = v_high / z
  and h, a are the newest box height and area. If the box bottom is cut off by the frame or lies
  above the horizon, the depth is unknown and the old 1.8 factor applies.

**The speed bound on the replay.** On the 2,747 frames the IMU judged moving, the bound was never
below the odometry speed. It was loose: while walking it ran at 1.3×, 1.84× and 4.15× the true
speed (5th, 50th and 95th percentile). On 582 of the 2,747 moving frames (21%) it found no clear
step rhythm and sat at the 1.6 m/s cap. These walks are short and slow: an exploratory look, not
committed, put them at about 1.0–1.4 steps/s and 0.3–0.6 m/s. On the 169 frames the IMU judged
still, the phone was moving at up to 0.26 m/s, around walk starts and stops.

In the replay, two shadow trackers ran on the app's own detections:

- `imu`: the speed bound and pitch from the recorded IMU only;
- `true`: the odometry speed instead. This is an oracle for scoring, not something the app can
  do.

## Step 4: a side-cut rule

Most false flags are a detection problem, not a speed problem, so the second prototype uses only
the box. With `Tracker.ignoreSideCutGrowth`, a track gets no `approaching` or `dynamic` flag from
growth when its box touched a side edge of the frame (within 1% of the frame width) at any of the
size samples its growth rate is measured over. A box cut by the frame does not show the object's
full size. The absolute vehicle size rule (a vehicle box over 35% of the frame) still applies.

A gyroscope condition ("only while the phone turns") was considered and left out. With any
threshold above 6° a second, it would have kept 18 of the 21 side-cut frames, because the phone
was barely turning on them.

The replay runs the rule alone (`edge`), with the IMU correction (`imu_edge`) and with the oracle
(`true_edge`). It also logs, for every app track, whether its size window holds a side-cut box
(`shadow.side_cut`).

None of the shadow trackers feeds the alerts.

## Before and after

Camera frames with an approach candidate on static objects. Software replay, 41 dev walks, 3,543
frames.

| Walks | Motion | Today | IMU | Oracle | Side-cut | Side-cut + IMU | Side-cut + oracle |
| --- | --- | --- | --- | --- | --- | --- | --- |
| empty | walking | 0 | 0 | 0 | 0 | 0 | 0 |
| empty | standing | 4 (1.0%) | 0 | 2 (0.5%) | 1 (0.3%) | 0 | 1 (0.3%) |
| beside | walking | 0 | 0 | 0 | 0 | 0 | 0 |
| beside | standing | 0 | 0 | 0 | 0 | 0 | 0 |
| ahead | walking | 13 (1.5%) | 9 (1.0%) | 11 (1.3%) | 0 | 0 | 0 |
| ahead | standing | 6 (0.6%) | 0 | 4 (0.4%) | 1 (0.1%) | 0 | 0 |
| **all** | | **23 (0.65%)** | **9 (0.25%)** | **17 (0.48%)** | **2 (0.06%)** | **0** | **1 (0.03%)** |

**IMU correction.** It removes 14 of the 23 frames. The 9 that remain are all side-cut `person`
boxes in two turn walks. Their floor depth was known, so the old factor was not used for them.
The oracle shows where most of the reduction comes from: with the exact speed, only 6 frames go
away. The IMU prototype removes more because its speed bound is loose, so it raises every
threshold further. That is less sensitivity in general, not a better model of the phone's own
motion. 16 of the oracle's 17 remaining frames are side-cut boxes.

**Side-cut rule.** It removes 21 of the 23 frames. The 2 left are the slow-walking frames inside
the frame. With the IMU correction as well, none is left.

## The cost: real approaches flagged later or not at all

The dev walks hold no moving objects, so they cannot show the other side. The sweep
`tool/app_replay/approach_sensitivity_test.dart` uses exact synthetic geometry: pitch 70°, a
1.7 m person 0.5 m wide, boxes every 100 ms from 8 m, the app's camera model and the real
`Tracker`. Boxes are exact. Real YOLO boxes jitter and drop out, so real distances would be
shorter.

### IMU correction

The sweep reports the ground distance at the first `approaching` flag for a person straight
ahead. The prototype column uses 1.8× the user's speed (the replay's median IMU bound). The cap
column uses 1.6 m/s.

| User (m/s) | Person (m/s) | Today | Exact speed | IMU prototype | At the 1.6 m/s cap |
| --- | --- | --- | --- | --- | --- |
| 0 | 0 | none | none | none | – |
| 0 | 0.5 | 2.9 m | 2.9 m | 2.9 m | – |
| 0 | 1.0 | 4.2 m | 4.2 m | 4.2 m | – |
| 0 | 1.5 | 5.1 m | 5.1 m | 5.1 m | – |
| 0.5 | 0 (static) | **2.0 m (false)** | none | none | none |
| 0.5 | 0.5 | 3.0 m | 2.1 m | **none** | none |
| 0.5 | 1.0 | 3.6 m | 3.3 m | **none** | none |
| 0.5 | 1.5 | 4.2 m | 4.4 m | 2.8 m | none |
| 1.0 | 0 (static) | **3.0 m (false)** | none | none | none |
| 1.0 | 0.5 | 3.6 m | none | none | none |
| 1.0 | 1.0 | 4.2 m | 2.2 m | none | none |
| 1.0 | 1.5 | 4.5 m | 3.3 m | none | none |

- **Standing users keep today's behaviour.** The still case gets no allowance. This matters
  because Core is a stationary-inspection build. An allowance of 0.3 m/s would have moved the
  first flag on a person walking at 0.5 m/s from 2.9 m to 1.4 m.
- **Walking users lose most real approach flags with the IMU bound.** A person walking at 1 m/s
  towards a user walking at 0.5 m/s is never flagged. Today that person is flagged at 3.6 m.
- **With the exact speed, the same rule does what H-07 asks.** The false flags on a static person
  disappear, and most real approaches are still flagged at 2.1–4.4 m.

### Side-cut rule

**On the replay** the rule takes growth evidence away often. 619 of the 1,475 track frames (42%)
had a side-cut box in their size window. So did 131 of the 189 track frames with a label the
approach rule can flag (person, dog, cat, vehicles). Those `person` boxes are detections on
static things at the frame edge in narrow corridors. The replay holds no real person, so it cannot
say what the rule costs on one.

**In the sweep** a person walks towards the user on a collision course from a bearing right of
the optical axis. The detector box is clipped at the frame edge. The frame's half width is about
27.5°. "Last" is the nearest distance at which the track was still flagged. The sweep stops at
about 1.3 m, where the person's head leaves the top of the frame.

| User (m/s) | Person (m/s) | Bearing | Today: first (last) | Side-cut rule: first (last) | Box first cut |
| --- | --- | --- | --- | --- | --- |
| 0 | 1.0 | 0° | 4.2 m (1.4 m) | 4.2 m (1.4 m) | never |
| 0 | 1.0 | 10° | 4.2 m (1.4 m) | 4.2 m (1.4 m) | never |
| 0 | 1.0 | 15° | 4.2 m (1.4 m) | 4.2 m (1.6 m) | 1.5 m |
| 0 | 1.0 | 20° | 4.3 m (1.5 m) | 4.3 m (2.9 m) | 2.8 m |
| 0 | 1.0 | 25° | 4.4 m (1.5 m) | **none** | 8.0 m |
| 0 | 0.5 | 20° | 3.0 m (1.4 m) | 3.0 m (2.9 m) | 2.8 m |
| 0 | 0.5 | 25° | 3.0 m (1.5 m) | **none** | 8.0 m |
| 1.0 | 1.0 | 20° | 4.2 m (1.6 m) | 4.2 m (3.0 m) | 2.8 m |
| 1.0 | 1.0 | 25° | 4.4 m (1.6 m) | **none** | 8.0 m |

- **Straight ahead, and up to 15° off, nothing changes** down to 1.6 m.
- **At 20° the first flag is unchanged, but the flag ends at about 2.9 m,** when the head reaches
  the frame edge. Today it lasts to about 1.5 m.
- **Within about 2.5° of the frame edge, the person is never flagged.** The box is cut from the
  start.

## Decision

Do not turn either prototype on yet.

- Both remove false flags that are rare (0.65% of frames) and that never reached the arbiter on
  these walks. YOLO object warnings are off in the Core build, so neither changes what a Core
  user hears today.
- **The side-cut rule is the better candidate.** It needs only the box, removes 21 of the 23
  false frames, and changes nothing for a person approaching from straight ahead. Its cost is at
  the sides of the frame: no flag near the edge, and the flag ends once the box reaches it. That
  cost has only been measured on synthetic boxes.
- **The IMU correction should wait for a tighter speed.** It removes false flags mainly by being
  loose, and in the sweep that same looseness hides real approaches while the user walks.

Next steps:

1. **Moving-object recordings.** A person or bicycle approaching from ahead and from the side,
   while the user stands and while the user walks. This measures both costs on real YOLO boxes,
   which the dev walks cannot.
2. **A tighter speed.**
   - Per-user step-length calibration.
   - The hardware depth sensor or ARCore pose on phones that have them (see the
     [RGB-D roadmap](bagdar-rgbd-roadmap-2026-11-10.md)).
   - Using a speed estimate instead of an upper bound, and accepting some false flags.
3. **If the side-cut rule is turned on,** say what it means for the user: a person at the edge of
   the view is not reported as approaching until more of them is in view.

## Limits

- Software replay of dev walks only, with iPhone frames and the iPhone IMU (about 100 Hz,
  resampled to the app's 50 and 60 ms reads). This is not an Android sensor or a phone result.
- The app tracker's `userWalking` comes from the recorded speed, as in the rest of the replay, not
  from `FallDetector`.
- The walks are short (about 6 s of walking each) and slow. A real user's steps may give a clearer
  or a less clear rhythm.
- The 5° pitch margin was measured on these same walks. The 0.75 m step bound is a generic adult
  value. The still allowance of zero was chosen from the synthetic sweep.
- The 1% side-cut margin was not tuned. The side-cut candidate boxes on these walks end within
  0.2% of the edge.
- The synthetic boxes are exact and clipped at the edge. A detector's box for a partly visible
  person may be shaped differently.
- Corridor_08 and the `test` split were not used.

## Reproduce

From the repository root, with the replay inputs exported (see
[the app replay README](../tool/app_replay/README.md)):

```powershell
python -B tool/app_replay/export_imu.py
powershell -File tool/app_replay/check.ps1
python -B tool/app_replay/approach_flags.py
flutter test --no-pub tool/app_replay/approach_sensitivity_test.dart
```

`approach_flags.py` writes `output/app-replay/approach-flags/report.md`, `summary.json` and
`walks.json`. The sweep writes `output/app-replay/approach-sensitivity.json` and
`output/app-replay/side-cut-sensitivity.json`.

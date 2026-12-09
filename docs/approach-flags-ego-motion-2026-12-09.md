# Approach flags while the phone moves (H-07), 2026-12-09

Audit finding [H-07](bagdar-logic-reliability-safety-audit-2026-11-12.md#h-07): the tracker
calls an object "approaching" when its box grows, without separating the phone's own motion. This
note measures how often that happens to static objects on the 41 dev walks. It then tests a
correction that uses only what an Android phone knows live.

**Evidence scope.** Every number below comes from a software replay of the 41 dev Stray Scanner
walks (iPhone recordings) or from synthetic geometry. Nothing was run on an emulator or a phone.
The correction is a prototype: `Tracker.egoMotion` is null in the app, so the app's behaviour is
unchanged. H-07 stays open.

Replay run: commit `c4799fa`, no uncommitted `lib/` changes, 41 walks. The live-warning check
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

- **20 frames: a box cut by the left frame edge during the turn.** The box grows because more of
  the object comes into view as the phone turns, not because of forward motion.
- **3 frames: slow walking.** The phone moved at 0.17–0.30 m/s, below the replay's 0.3 m/s walking
  flag, so the tracker applied no walking boost at all.

The "standing" rows above are therefore mostly slow walking, not a still phone.

## Step 3: the correction prototype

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

Neither shadow feeds the alerts.

## Before and after

Camera frames with an approach candidate on static objects. Software replay, 41 dev walks, 3,543
frames.

| Walks | Motion | Today | IMU prototype | True-speed oracle |
| --- | --- | --- | --- | --- |
| empty | walking | 0 | 0 | 0 |
| empty | standing | 4 (1.0%) | 0 | 2 (0.5%) |
| beside | walking | 0 | 0 | 0 |
| beside | standing | 0 | 0 | 0 |
| ahead | walking | 13 (1.5%) | 9 (1.0%) | 11 (1.3%) |
| ahead | standing | 6 (0.6%) | 0 | 4 (0.4%) |
| **all** | | **23 (0.65%)** | **9 (0.25%)** | **17 (0.48%)** |

The IMU prototype removes 14 of the 23 frames. The 9 that remain are all edge-cut `person` boxes
in two turn walks. Their floor depth was known, so the old factor was not used for them.

The oracle shows where most of the reduction comes from. With the exact speed, only 6 frames go
away. The IMU prototype removes more because its speed bound is loose, so it raises every
threshold further. That is less sensitivity in general, not a better model of the phone's own
motion. The edge-cut boxes are not a speed problem at all: 16 of the oracle's 17 remaining frames
are edge-cut boxes.

## The cost: real approaches flagged later

The dev walks hold no moving objects, so they cannot show the other side. The sweep
`tool/app_replay/approach_sensitivity_test.dart` uses exact synthetic geometry: pitch 70°, a
1.7 m person, boxes every 100 ms from 8 m, the app's camera model and the real `Tracker`. It
reports the ground distance at the first `approaching` flag. The prototype column uses 1.8× the
user's speed (the replay's median IMU bound). The cap column uses 1.6 m/s.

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

Boxes in this sweep are exact. Real YOLO boxes jitter and drop out, so real distances would be
shorter.

- **Standing users keep today's behaviour.** The still case gets no allowance. This matters
  because Core is a stationary-inspection build. An allowance of 0.3 m/s would have moved the
  first flag on a person walking at 0.5 m/s from 2.9 m to 1.4 m.
- **Walking users lose most real approach flags with the IMU bound.** A person walking at 1 m/s
  towards a user walking at 0.5 m/s is never flagged. Today that person is flagged at 3.6 m.
- **With the exact speed, the same rule does what H-07 asks.** The false flags on a static person
  disappear, and most real approaches are still flagged at 2.1–4.4 m.

## Decision

Do not turn the prototype on in the app.

- On these walks the false approach flags are rare (0.65% of frames) and none reached the
  arbiter.
- The IMU-only bound removes them mainly by being loose. In the synthetic sweep, that same
  looseness hides real approaches while the user walks.

The limit is speed accuracy, not the growth model. Next steps:

1. **A tighter speed.**
   - Per-user step-length calibration.
   - The hardware depth sensor or ARCore pose on phones that have them (see the
     [RGB-D roadmap](bagdar-rgbd-roadmap-2026-11-10.md)).
   - Using a speed estimate instead of an upper bound, and accepting some false flags.
2. **A frame-edge rule.** Do not read growth as approach while the box touches a side edge and the
   gyroscope shows the phone turning. That is where all 9 remaining replay flags come from.
3. **Moving-object recordings.** A person or bicycle approaching while the user walks and while
   the user stands, to measure the sweep's other side on real YOLO boxes.

## Limits

- Software replay of dev walks only, with iPhone frames and the iPhone IMU (about 100 Hz,
  resampled to the app's 50 and 60 ms reads). This is not an Android sensor or a phone result.
- The app tracker's `userWalking` comes from the recorded speed, as in the rest of the replay, not
  from `FallDetector`.
- The walks are short (about 6 s of walking each) and slow. A real user's steps may give a clearer
  or a less clear rhythm.
- The 5° pitch margin was measured on these same walks. The 0.75 m step bound is a generic adult
  value. The still allowance of zero was chosen from the synthetic sweep.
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
`walks.json`. The sweep writes `output/app-replay/approach-sensitivity.json`.

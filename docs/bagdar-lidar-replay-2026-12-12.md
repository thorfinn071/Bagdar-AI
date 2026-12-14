# LiDAR through Bagdar's warning code on 41 development walks

**12 December 2026 · Offline development replay · Core revision `62f5ffe`**

**Decision.** Keep testing low obstacles whose measured position falls in the
direction of travel. This recovered the missed 11 cm box and moved the first
in-range warning farther away on ten walks. Reject the broad combination for
now. It interrupted empty walks six times and warned on two side-object walks.
No variant is ready for walking guidance.

## Results at simulated dispatch

| Variant | In range / 20 | At least 1.5 m / 20 | Median first distance | Empty warnings | Side walks warned / 8 | Railing warned | Outside 2.5 m | Speech requests |
| --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| Core camera | 18 | 2 | 1.20 m | 0 | 0 | Yes | 1 | 29 |
| LiDAR geometry | 18 | 17 | 1.94 m | 6 | 2 | No | 4 | 54 |
| Combined | 19 | 17 | 1.95 m | 6 | 2 | Yes | 5 | 66 |
| Core plus travel-checked low obstacles | 19 | 11 | 1.55 m | 0 | 0 | Yes | 3 | 40 |
| Faster LiDAR, separate timing experiment | 20 | 18 | 1.99 m | 7 | 4 | No | 4 | 61 |

The [existing evaluator](../tool/app_replay/evaluate.py) counts a dispatch when
the phone is within 2.5 m of the estimated target. The median uses the walks
with such a dispatch. The distance score alone cannot tell whether the alert
was about the target. For example, the first combined warning on both
`corridor_05` chair approaches showed a wall or door before the chair came into
view. That inflates the apparent benefit of the broad detector.

The 12 empty walks cover only 1.69 minutes. Six interruptions equal 3.55 per
minute. Zero on this sample gives little precision about longer routes. Eight
additional walks had an object beside the route. The railing is scored
separately because it was a real hazard on an otherwise empty walk.
The same 500 ms episode rule was used throughout. Each stream's dispatches
were far enough apart to count separately.

## What changed on the recordings

- **Box ahead versus box beside the path.** With the phone angled right in
  `corridor_02`, both boxes entered the camera's lane. Adding only low patches
  in the recent travel direction retained the ahead warning at an estimated
  1.19 m and removed both side warnings. The full travel-checked variant lost
  none of the original 18 in-range walks.
- **Two backpack approaches.** At equal sample times, the first simulated
  speech requests moved from 6.402 to 5.002 s and from 6.202 to 4.802 s.
  Both changes were about 1.40 s. Relative to the reconstructed 1.50 m
  crossing, the new cues were about 0.70 and 0.77 s before the mark.
  These comparisons use the same delivery stage. The earlier detector-only
  times in the [plan](bagdar-lidar-reliability-plan-2026-12-12.md) used a
  different sample rate. None of these times measure real phone audio.
- **Missed chair.** All 15 scheduled samples in `first-test/scene_with_chair`
  had ordinary returns. Each pair was about 400 ms apart, exceeding the
  250 ms confirmation limit. Testing LiDAR at every camera tick produced a
  first dispatch at 0.200 s, at an estimated 0.92 m. This faster stream
  also warned on four side walks, missed the railing and generated seven
  empty-walk warnings. Speed alone does not resolve the geometry problem.
- **Repetition.** The travel-checked variant produced 40 speech requests,
  including 20 after the first request of a walk. Core had 29 and 10
  respectively. Some later requests could describe a different obstacle.
  The travel-checked arbiter suppressed 172 active repeats and 37 requests
  during cooldown. Measure repeated warnings per physical object before
  changing that policy.

## Two suspect target coordinates

The [saved target positions](../tool/app_replay/derive_targets.py) were
estimated from a different LiDAR replay. They are not independent ground
truth. We kept the original positions and scores.

The review covered 150 distinct request frames across the five streams.
Of 16 travel-checked LiDAR dispatches, 14 patches landed within 0.12 m of
the saved target. Two requests at frame 228 of the third-test box walks were
scored outside 2.5 m. The projected patches line up with the visible objects,
while the saved points appear farther back. A check of high-confidence depth
pixels in 30 cm squares around each point gave the following heights above
the estimated floor at the 90th percentile.

| Walk | Patch to saved target | At patch | At saved position |
| --- | ---: | ---: | ---: |
| 20 cm box | 0.643 m | 16.5 cm, 694 pixels | −1.9 cm, 172 pixels |
| 30 cm box | 0.674 m | 24.6 cm, 740 pixels | 0.3 cm, 13 pixels |

The second reference has very few pixels. Both checks reuse the same sensor,
so neither settles the true distance. Excluding these two walks in a
post-hoc sensitivity check leaves **16/18 to 17/18** in range and **0/18 to
9/18** at least 1.5 m away for Core versus the travel-checked variant. Both
then have one dispatch outside 2.5 m. Obtain independent marks or side-view
measurements before correcting either target.

## How the comparison works

1. Reproduce the [unchanged Core baseline](../tool/app_replay/baseline.json).
   The full replay runs the app's perception and warning logic. A second pass
   reads its pre-arbitration depth alerts and requires exact matches for
   every camera dispatch, speech, earcon and vibration request.
2. The [exporter](../tool/app_replay/export_lidar.py) verifies the development
   manifest, ZIP hashes and app metadata, then checks frame indices and times.
   It passes native calibration, pose, depth in millimetres and confidence
   through a [JVM adapter](../tool/app_replay/LidarSamples.java) to the compiled
   Kotlin research detector. Every second pixel per axis is sampled, giving
   128 × 96. Invalid zeros remain invalid. Only high-confidence pixels
   qualify. The detector works in metres.
3. The [Dart gate](../tool/app_replay/lidar_gate.dart) checks pairing and
   freshness before confirmation. Ordinary returns require two consecutive
   positive frames within 250 ms. Low patches also require positions within
   20 cm of one another. Ordinary returns need no object identity match,
   a limitation at turns. The camera lane is 80 cm wide, 0.75–2 m ahead.
4. Each [feedback stream](../tool/app_replay/lidar_comparison_test.dart) has
   its own alert manager, arbiter and simulated output. Low confirmations
   use the existing critical low-obstacle cue. Ordinary ones use the generic
   warning. The combined variant adds a metric cue only on frames without a
   Core cue. The exploratory travel check adds only confirmed low patches
   inside the lane estimated from past and current poses. Heading was
   resolved on 908/1,783 ticks. The original Core stream remains available
   when heading is missing.
5. The first four variants share 1,783 depth ticks. The fifth tests all
   3,543 camera ticks. The frame stride is fixed, so rates vary by recording.
   The common schedule had 61 unresolved floors and 24 sparse samples.
   With a 250 ms limit on each observation, metric data was unavailable
   for 42.54 of 383.32 s, compared with 23.81 s at the faster rate. These
   are measurement gaps. They exclude extra uncertainty about travel heading
   and whether a second sample can confirm an obstacle.

Stray Scanner supplies indexed depth images and odometry. The exports lack
an independent depth timestamp, a reprojection flag and per-frame AR tracking
status. Pairing therefore uses the indexed odometry clock and explicitly
records tracking as unreported. The replay tests inject those faults.
Actual sensor synchronization, tracking loss, thermal performance, TalkBack,
speech and vibration on a phone remain untested. No held-out location was used.

## Reproduction and checks

See the [commands and output files](../tool/app_replay/README.md#recorded-lidar-comparison).
The Core check passed with no changes or regressions. The two full exports
and comparisons matched byte for byte. The new replay tooling was local to
this checkout. Core source had no edits. The generated `summary.json` records
the model, tool, manifest, class and input hashes. The [development manifest](../tool/app_replay/walks.json)
and Core baseline retain per-archive and exported input hashes.

- Samples SHA-256 `38caf719299d1a94d1c24f147113fecef47b3862d565b972c602bda9fafd406f`
- Comparison SHA-256 `3c6511f8cad86b4c0f327ddbd23ca34b1007317b30de45cbad4fc44ec6cdc87f`
- 80 Python tests passed in `tool/app_replay`. 42 Flutter tests passed across
  app replay, recorded RGB-D, pairing, the new gate and the full comparison.
  Targeted Dart analysis found no issues.

## All development walks

For ahead walks, entries are distances in metres at first in-range dispatch.
An asterisk marks an additional dispatch beyond 2.5 m. Other entries count
dispatches. Path low is Core plus travel-checked low obstacles. Faster LiDAR
uses the extra ticks only in its own stream.

| Walk | Role | Camera | LiDAR | Combined | Path low | Faster LiDAR |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `corridor_01/dev01_empty_01.zip` | empty | 0 | 0 | 0 | 0 | 0 |
| `corridor_01/dev01_laptop25_center_01.zip` | ahead | 1.09 | 1.89 | 1.89 | 1.09 | 1.94 |
| `corridor_01/dev01_laptop25_right_01.zip` | beside | 0 | 0 | 0 | 0 | 0 |
| `corridor_02/11cm_box_ahead.zip` | ahead | 1.24 | 1.91 | 1.91 | 1.91 | 1.96 |
| `corridor_02/11cm_box_ahead_camera_to_right.zip` | ahead | miss | 1.19 | 1.19 | 1.19 | 1.24 |
| `corridor_02/11cm_box_ahead_slow_walk.zip` | ahead | 1.36 | 1.95 | 1.95 | 1.95 | 1.99 |
| `corridor_02/11cm_box_ahead_stop_2m_before.zip` | ahead | 1.23 | 2.05 | 2.05 | 2.05 | 2.05 |
| `corridor_02/11cm_box_on_right.zip` | beside | 0 | 0 | 0 | 0 | 0 |
| `corridor_02/11cm_box_on_right_camera_to_right.zip` | beside | 0 | 2 | 2 | 0 | 2 |
| `corridor_02/empty_corridor.zip` | empty | 0 | 0 | 0 | 0 | 0 |
| `corridor_02/empty_corridor_camera_to_right.zip` | empty | 0 | 1 | 1 | 0 | 1 |
| `corridor_03/90_turn_no_box_ahead.zip` | empty | 0 | 1 | 1 | 0 | 1 |
| `corridor_03/90turn_box_ahead_in_2m.zip` | ahead | 1.15 | 2.28 | 2.28 | 1.55 | 2.30 |
| `corridor_03/90turn_box_ahead_in_3m.zip` | ahead | 0.87 | 1.79* | 1.79* | 1.79 | 1.93* |
| `corridor_03/90turn_no_box_but_railing.zip` | railing | 1 | 0 | 1 | 1 | 0 |
| `corridor_03/box_ahead_slow_walk.zip` | ahead | 1.41 | 1.94 | 1.94 | 1.94 | 1.98 |
| `corridor_03/box_on_right_slow_walk.zip` | beside | 0 | 1 | 1 | 0 | 1 |
| `corridor_04/90turn_box_ahead_in_2m.zip` | ahead | 1.18 | 1.89* | 1.89* | 1.49 | 1.96* |
| `corridor_04/90turn_no_box_ahead.zip` | empty | 0 | 1 | 1 | 0 | 1 |
| `corridor_05/90turn_chair_ahead(2).zip` | ahead | 1.01 | 2.31 | 2.31 | 1.01 | 2.33 |
| `corridor_05/90turn_chair_ahead.zip` | ahead | 1.08 | 2.40 | 2.40 | 1.08 | 2.44 |
| `corridor_05/90turn_empty_corridor.zip` | empty | 0 | 1 | 1 | 0 | 1 |
| `corridor_06/turn_chair.zip` | ahead | 0.91 | 2.33 | 2.33 | 0.91 | 2.32 |
| `corridor_06/turn_empty.zip` | empty | 0 | 2 | 2 | 0 | 2 |
| `corridor_07/ahead_1_12cm.zip` | ahead | 1.21 | 1.95 | 1.95 | 1.95 | 2.00 |
| `corridor_07/ahead_2_12cm.zip` | ahead | 1.24 | 1.92 | 1.92 | 1.92 | 2.01 |
| `corridor_07/empty_1.zip` | empty | 0 | 0 | 0 | 0 | 0 |
| `corridor_07/empty_2.zip` | empty | 0 | 0 | 0 | 0 | 0 |
| `corridor_07/right_1_12cm.zip` | beside | 0 | 0 | 0 | 0 | 0 |
| `corridor_07/right_2_12cm.zip` | beside | 0 | 0 | 0 | 0 | 0 |
| `first-test/empty_scene.zip` | empty | 0 | 0 | 0 | 0 | 0 |
| `first-test/scene_with_chair.zip` | ahead | miss | miss | miss | miss | 0.92 |
| `second-test/chair_ahead.zip` | ahead | 1.10* | miss | 1.10* | 1.10* | 1.86 |
| `second-test/chair_on_right.zip` | beside | 0 | 0 | 0 | 0 | 1 |
| `second-test/empty_corridor_01.zip` | empty | 0 | 0 | 0 | 0 | 0 |
| `second-test/no_chair.zip` | empty | 0 | 0 | 0 | 0 | 1 |
| `third-test/12_cm_box_ahead.zip` | ahead | 1.42 | 2.08 | 2.08 | 1.52 | 2.09 |
| `third-test/20_cm_box.zip` | ahead | 2.00 | 1.90* | 2.00* | 2.00* | 2.00* |
| `third-test/30_cm_box.zip` | ahead | 1.80 | 1.63* | 1.80* | 1.80* | 1.65* |
| `third-test/chair_ahead.zip` | ahead | 1.13 | 1.98 | 1.98 | 1.13 | 2.00 |
| `third-test/chair_on_right_60_cm.zip` | beside | 0 | 0 | 0 | 0 | 2 |

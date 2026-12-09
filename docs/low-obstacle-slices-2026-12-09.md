# Earlier low-obstacle warnings: lane slices, 2026-12-09

The low-obstacle check warned a median 1.03 m before the object on the dev walks, about one
second at walking pace. Only 2 of 20 obstacle walks were warned at 1.5 m or more. This note
records what was tried, what the app now does, and what it could not do. It is a software
replay of iPhone dev recordings, not a phone result.

## What changed in the app

`LowObstacleDetector` keeps its lane check: a warning when more than 20% of the whole lane,
0.8–1.8 m ahead, sticks up from the floor. It adds a **slice check**:

- The lane from 1.2 to 1.8 m is cut into 0.2 m slices. A frame counts when more than 35% of one
  slice sticks up by more than 10% above the floor.
- MiDaS bends the far floor. Before the slice check, each row's median residual over the fit width
  is subtracted, smoothed over 3 rows each side.
- The slice check confirms on its own 3 of 4 frames. Either check confirming gives the same warning
  as before: "Low obstacle ahead. Stop."

Why it helps: an object entering the far part of the lane covers too little of the whole lane to
reach 20%, but it fills a slice. Before the change, the warning waited until the object was
near enough to cover a fifth of the lane.

## How it was chosen

`tool/app_replay/lowobs_bands_test.dart` runs the app's own floor fit on all 1,783 recorded MiDaS
frames of the 41 dev walks. It saves the lane pixels and raised pixels in 0.1 m distance bands,
for five floor models and eight residual thresholds. It checks that the shipped model reproduces
`LowObstacleDetector.analyzeFrame` exactly on every frame, for both checks.

`tool/app_replay/lowobs_bands.py` then tries 2,625 rule families × 9 thresholds in about 30 s. A
simulation of the old rule from these features matched the full replay's first-warning distance
on all 20 obstacle walks.

The rule was chosen leaving one corridor out at a time (10 groups). On the other corridors a rule
had to:

- keep every caught object and the railing warning;
- add no warning before an object is within 2.5 m;
- keep every empty and beside walk **under 70% of the threshold**.

The held-out corridor was then scored with the rule chosen without it. The rule chosen on all
walks is the one the app ships, and the script fails if they differ.

## Results (dev walks only)

| | Before | Held out (each corridor left out) | Shipped rule, all walks |
| --- | --- | --- | --- |
| Obstacle walks caught | 16 of 20 | 17 of 20 | 18 of 20 |
| Median distance at the first warning | 1.03 m | 1.15 m | 1.20 m |
| Warned at 1 m or more | 9 | 15 | 16 |
| Warned at 1.5 m or more | 2 | 2 | 2 |
| Warnings before the object was within 2.5 m | 0 | 0 | 0 |
| Empty walks warned | 0 | 0 | 0 |
| Beside walks warned | 0 of 8 | 0 of 8 | 0 of 8 |
| Railing walk warned | yes | yes | yes |

The held-out column is the honest estimate. The shipped column is tuned on the same walks it scores.

**Full replay** (`check.ps1`, the whole Dart chain through the arbiter, 2026-12-09): the same as
the simulation. 18 of 20 ahead walks were warned within 2.5 m, 16 at 1 m or more and 2 at 1.5 m
or more. The median first warning was at 1.2 m. 0 of 8 beside walks were warned, and the railing
walk still was. The missed walks are `corridor_02/11cm_box_ahead_camera_to_right.zip` and
`first-test/scene_with_chair.zip`. The one warning on empty walks is the old `hazard_overhead` stop on
`second-test/empty_corridor_01.zip`, which this change leaves as it was. Four walks
(`corridor_01/dev01_laptop25_center_01`, `corridor_03/90turn_box_ahead_in_2m`,
`corridor_03/box_ahead_slow_walk`, `third-test/20_cm_box`) now repeat the warning about 2 s after
the first, about the same object. `tool/app_replay/baseline.json` holds these results.

## What did not work

- **Looking past 1.8 m.** MiDaS makes the far floor look raised. On empty and beside walks, the
  95th percentile of the raised share of a 0.3 m window was:
  - 0.26 starting at 1.4 m, 0.43 at 1.5 m and above 0.6 from 1.6 m, with the shipped floor model;
  - about the same when the floor is fitted out to 3 m (0.44 at 1.5 m), and worse with a cubic term
    (0.54);
  - 0.12 at 1.5 m, 0.25 at 1.7 m and 0.31 at 1.8 m with the row correction, which still leaves too
    much noise to reach further.
- **Objects far away barely show.** In exact geometry the top of a 12 cm box rises
  0.12 / (1.35 − 0.12) ≈ 0.10 above the floor at any distance, right at the threshold. Near the
  objects on the obstacle walks, mostly 11–12 cm boxes, the median raised share was 0.08 at
  1.4–1.7 m and 0.05 at 1.7–2.0 m, inside the floor noise.
- **A more eager rule.** Allowing empty and beside walks up to 80% of the threshold gave a held-out
  median of 1.21 m and 4 walks warned at 1.5 m or more. But it warned on 2 of 8 beside walks in the
  held-out corridors. The most eager rule on all walks put one beside walk at 0.199 against a
  threshold of 0.20, which is overfitting.

LiDAR warned about these objects at about 2 m in the research replays. The camera-only gain here is:

- 0.06–0.43 m earlier for 11 of the 16 objects caught before, and no change for the other 5;
- two objects warned that weren't warned at all: a chair at 0.91 m and a 12 cm box at 1.42 m.

That is still short of the 1.5 s the research plan assumes until the interviews set it.

## Limits

- Dev walks only: 10 corridors, one walker, iPhone frames at 61–89° pitch. Leaving a corridor out
  is a check against overfitting, not a held-out test. corridor_08 and the other `test` walks were
  not used.
- The slice check reads 1.2–1.8 m. At the advised 60–75° pitch that part of the floor is in view;
  at flatter angles it is not measured.
- No phone result. The extra work per depth frame (a median per row for about 40 rows) was not
  timed on a phone.

## Reproducing

```powershell
flutter test --no-pub tool/app_replay/lowobs_bands_test.dart   # about 4 minutes, needs output/app-replay/inputs
python -B tool/app_replay/lowobs_bands.py                      # about 30 s, writes output/app-replay/lowobs-bands/report.md
powershell -File tool/app_replay/check.ps1                     # the full replay against baseline.json
```

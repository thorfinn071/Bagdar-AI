# Why 17 Research warnings came later

**14 December 2026 · Offline development replay · 41 recordings**

The [warning audit](research-warning-audit-2026-12-14.md) found 17 later
first in-range requests with `early_patch`. All 17 were waiting for sensor
confirmation. None had an earlier experimental warning occupying the
simulated speech sequence. The audio delay on a phone remains unmeasured.

**Six improved in a second replay.** Reusing a confirmed low obstacle
with a current travel check recovered 200 ms in five cases. Allowing a
stationary pair to start an episode recovered 1.60 s on the 12 cm box.
The combined experiment kept all 20 in-range requests, the railing
warning and zero interruptions on 12 empty and eight side-obstacle
recordings. It left 12 requests later than the original Research rule,
including the 12 cm box by 200 ms. Keep this change in replay pending
independent checks of turns and stationary scans.

## Recording review

The first two frame numbers are the original Research and `early_patch`
requests within 2.5 m of the saved position. Distances use the same order.
“Match” is the first positive depth observation compatible with that
position in the interval. “Wait” starts at that match. All times are in
seconds from recorded timestamps. File names omit `.zip`.

| Recording | Frames | Delay | Distance (m) | Match | Wait | Main reason |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| corridor_01/dev01_laptop25_center_01 | 240 → 246 | 0.10 | 1.98 → 1.94 | 240 | 0.10 | Second return for low-profile check |
| corridor_02/11cm_box_ahead | 210 → 216 | 0.10 | 1.96 → 1.91 | 210 | 0.10 | Between travel checks |
| corridor_02/11cm_box_ahead_camera_to_right | 354 → 360 | 0.10 | 1.24 → 1.19 | 354 | 0.10 | Between travel checks, already close |
| corridor_02/11cm_box_ahead_slow_walk | 384 → 396 | 0.20 | 1.99 → 1.95 | 384 | 0.20 | Slower pair confirmation |
| corridor_02/11cm_box_ahead_stop_2m_before | 240 → 252 | 0.20 | 2.05 → 2.05 | 240 | 0.20 | Slower pair confirmation |
| corridor_03/90turn_box_ahead_in_2m | 198 → 360 | 2.70 | 2.30 → 1.55 | 270 | 1.50 | Turn, then travel lane |
| corridor_03/90turn_box_ahead_in_3m | 408 → 420 | 0.20 | 1.93 → 1.79 | 408 | 0.20 | Slower pair confirmation |
| corridor_03/box_ahead_slow_walk | 360 → 372 | 0.20 | 1.98 → 1.94 | 360 | 0.20 | Slower pair confirmation |
| corridor_05/90turn_chair_ahead(2) | 180 → 414 | 3.92 | 2.35 → 1.59 | 306 | 1.80 | Turn, unstable direction breaks chair pair |
| corridor_05/90turn_chair_ahead | 210 → 408 | 3.37 | 2.47 → 1.70 | 324 | 1.40 | Turn, unstable direction breaks chair pair |
| corridor_06/turn_chair | 168 → 354 | 3.15 | 2.37 → 1.52 | 270 | 1.40 | Turn, direction and lane checks |
| corridor_07/ahead_1_12cm | 294 → 300 | 0.10 | 2.00 → 1.94 | 294 | 0.10 | Between travel checks |
| corridor_07/ahead_2_12cm | 276 → 288 | 0.20 | 2.01 → 1.92 | 276 | 0.20 | Slower pair confirmation |
| first-test/scene_with_chair | 0 → 18 | 0.60 | 0.92 → 0.92 | 0 | 0.60 | 400 ms stationary history, then second chair |
| second-test/chair_ahead | 150 → 162 | 0.40 | 1.94 → 1.78 | 150 | 0.40 | Centre at 2.05 m, then two valid samples |
| third-test/12_cm_box_ahead | 348 → 456 | 1.80 | 2.09 → 1.52 | 348 | 1.80 | Pause, missing returns, travel estimate |
| third-test/chair_ahead | 270 → 438 | 2.80 | 2.02 → 1.61 | 270 | 2.80 | Chair centre range and interrupted confirmation |

## What the longest waits mean

**Four turns.** At the original request the camera faced a wall or door.
The saved target was 2.25–2.32 m to the side of the camera axis. It was
absent from those four images and visible at the first compatible return.
The earlier cue may have described a genuine surface. Giving it credit
for the obstacle around the corner overstates how early that object was
detected.

- On the box turn, the low patch matched the target at frame 270.
  Seven consecutive slower pairs at frames 276–348 were outside the
  estimated travel lane. Frame 360 was the first to pass.
- On the three chair turns, single qualifying observations at 354, 378
  and 294 respectively lost support on the following tick. The next
  consecutive pairs were 408/414, 402/408 and 348/354. The extra wait
  includes changes in camera direction and short pauses during the turn.

**12 cm box.** At frame 348 the measured patch was 11 cm from the saved
target. At 360 and 372 the slow pair passed while the phone was nearly
still and the travel estimate was missing. The next samples included
gaps in the depth returns. After motion resumed, the pairs at 432 and
444 still lacked a travel estimate. Frame 456 passed at 1.52 m.

**Straight chair approach in third-test.** The camera detected chairs
throughout. Of the 29 ticks, 14 failed the centre range check, seven
lacked a coherent depth cluster, five lacked enough movement history
after localization and three qualified. These are ordered diagnostics,
so a tick can have additional limitations. While paused, several centre
estimates were 2.004–2.067 m ahead even as nearer surfaces were inside
2 m. Frame 420 qualified, 426 lost localization, and 432/438 formed
the first consecutive pair. Multiple chairs appear in the room, so
the highest camera score alone cannot identify the intended chair.

**Small delay, late start.** The angled 11 cm box was already below
1.5 m at frame 324. Its saved position was 57 cm off the camera axis.
The first low patch came at 348 and native confirmation at 354.
The extra 100 ms accounts for only the last part of the delay. Even
the separate all-frame depth control first requested at frame 349
(1.28 m). The stationary chair also began inside 1.5 m. In the corridor
06 turn and the third-test 12 cm recording, the next sample after
`early_patch` was already below 1.5 m, about 100 ms later. This is a
sampling landmark, with no allowance for actual speech or reaction time.

## Four replay experiments

Each run uses the same 3,543 timestamped samples and a fresh Research
warning sequence on every recording. All four require current positive
native low evidence, a confirmed pair on the camera schedule, and no
existing Stage 3 cue on the tick. Only the extra low evidence changes.
The first two columns of results count obstacle recordings out of 20.

| Rule | In range | At ≥1.5 m | Empty / 12 | Beside / 8 | Railing | Total requests |
| --- | ---: | ---: | ---: | ---: | --- | ---: |
| Original Research | 20 | 15 | 6 | 4 | Yes | 52 |
| Prior experiment, `early_patch` | 20 | 17 | 0 | 0 | Yes | 37 |
| Faster pair with current travel check | 20 | 17 | 0 | 0 | Yes | 37 |
| Stationary pair throughout an episode | 19 | 16 | 0 | 0 | Yes | 36 |
| Pair alone, no direction check | 19 | 17 | 0 | 1 | Yes | 38 |
| Faster or stationary pair to start only, `first_low` | 20 | 17 | 0 | 0 | Yes | 37 |

- **Faster pair.** The camera and native detector run every sixth frame.
  The slower low-obstacle check runs every twelfth. On five delayed
  approaches a pair already existed at the faster rate and the current
  travel lane passed. The slower check was waiting for another sample.
  This experiment reuses only the current travel result. It cannot
  accelerate the three cases between travel checks.
- **Stationary pair.** Require a slower confirmed pair, missing low
  travel direction and the Stage 3 stationary test. This moves the
  12 cm request to frame 360. On the 20 cm box, accepting extra evidence
  at 276 and 288 keeps the episode active. At 396 only 1.80 s had passed
  since that evidence, below the 2 s reminder threshold. The only
  remaining request was beyond the saved 2.5 m boundary.
- **Pair alone.** Dropping the direction requirement also produces two
  requests for the box beside the path with the camera angled right.
- **Start only.** The [replay driver](../tool/app_replay/SideCheckReplay.java)
  allows either extra source while the episode awaits its first warning.
  The 20 cm reminder returns at 396. The 12 cm requests move from 456/552
  to 360/492. Its first estimated distance increases from 1.52 to 2.08 m.
  Across 20 obstacle recordings the median rises from 1.79 to 1.85 m.
  Relative to original Research, five are tied, three earlier and 12
  later. Two first requests outside 2.5 m also move 200 ms earlier, on the
  [disputed 20 and 30 cm references](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions).
  Both keep the same first in-range reminder.

## Evidence and next check

The [diagnostic](../tool/app_replay/investigate_delays.py) aligned the
212 ticks between the paired requests, including both endpoints. The
image review covered all 17 cases. The position
check is retrospective. A native positive must have a low patch within
30 cm of the saved position or at least eight high-confidence 2 × 2
cells there in the camera lane, 0.15–1.30 m above the estimated floor
and within 20 cm of the reported forward range. Changing the scoring
radius to 20 or 40 cm gave the same first frame in all 17 cases.
The saved positions share depth and pose inputs with the detector.
These checks support attribution but cannot prove object identity or
validate a warning deadline.

Next, test a paused camera facing a side object, a turn past a wall,
and an angled approach with independently marked distances. Include
matched empty scenes, the railing and repeated starts. Prioritize the
three chair turns and the angled box. Check each original and additional
warning against the intended object and record actual audio onset
separately. Keep walking guidance disabled.

See [reproduction instructions](../tool/app_replay/README.md#investigating-the-17-later-warning-requests).
The sampled control matched the [frozen audit](research-warning-audit-2026-12-14.md).
Two runs reproduced all ten output files byte for byte. All 108 Python
replay tests passed. No held-out captures,
physical ARKit or ARCore session, live audio or walking trial were used.
Core, Android live behavior and thresholds are unchanged.

| Local output | SHA-256 |
| --- | --- |
| `delays.csv` | `084af76191766e5045e612b2bf5779d44831811e8940a595d42976bbab88ea6c` |
| `timeline.csv` | `3f6388fc0abbb403127de46dfdcffefebbb799378b3da833caa78e39c4c7cdf0` |
| `probe-frames.csv` | `0cf198a2269ad550b5754fd43583d50242d54121dde70c67e75e32ab41b2fa9d` |

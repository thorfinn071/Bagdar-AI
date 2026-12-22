# Investigating the 16 late warnings after depth failures

**19 December 2026 · Offline development replay**

**The ordinary replay moved 15 of the 16 first warnings to at least
1.5 m, including all 11 from the same chair approach.** The last box
needed an extra depth reading between ordinary frames. A separate
timing simulation moved it to 1.503 m with only 7.8 ms to spare.
Keep that result experimental.

## What changed across all 1,927 scenarios

The [previous motion result](research-motion-history-2026-12-19.md)
is the reference. Each column uses **41 recordings × 47 schedules**.
The schedules include the original timing and 46 variations in depth
availability or processing time. The same 20 approaches, 12 empty clips,
eight beside-object clips and one railing clip appear in each schedule.

| Measure | Previous | Chair changes only | Chair and low obstacles | With extra reading simulation |
|---|---:|---:|---:|---:|
| Approaches warned within 2.5 m | 940/940 | 940/940 | 940/940 | 940/940 |
| First in-range request at least 1.5 m away | 877 | 890 | 892 | 893 |
| First in-range request below 1.5 m | 63 | 50 | 48 | 47 |
| Of the 16 investigated, reached 1.5 m | 0 | 13 | 15 | 16 |
| Earlier first in-range requests vs previous | — | 32 | 100 | 108 |
| Delayed or lost first requests | — | 0 | 0 | 0 |
| Warnings in empty or beside-object runs | 0/940 | 0/940 | 0/940 | 0/940 |
| Railing runs warned | 47/47 | 47/47 | 47/47 | 47/47 |
| Total warning starts | 1,778 | 1,783 | 1,787 | 1,787 |
| Starts beyond 2.5 m | 94 | 94 | 94 | 94 |
| Warning pairs under 1.5 s apart | 0 | 0 | 0 | 0 |
| Final warnings extending past recording end | 235 | 235 | 232 | 232 |
| Uncertainty messages started | 1,017 | 1,028 | 1,032 | 1,032 |
| Uncertainty messages interrupted within 1.5 s | 256 | 266 | 270 | 270 |
| Final uncertainty messages extending past recording end | 262 | 262 | 264 | 264 |

All 41 original replays kept the same cues. The 47 runs still below
1.5 m in the last column are all `first-test/scene_with_chair.zip`.
The target stays around 0.923 m away throughout that recording.
It remains in the denominator.

The ordinary changes advanced 100 first in-range requests across 11
recordings by a median of 106 ms. The timing simulation advanced 13
requests further, five on runs that had already improved. That gives
108 distinct earlier requests with a median gain of 111 ms. Six other
runs moved a warning outside 2.5 m earlier with no change in the first
in-range time.

**Speech tradeoff.** Earlier starts allowed nine additional warnings
on three recordings. Five were on the third-test chair, three on the
corridor_02 box and one on the third-test 12 cm box. Interruptions of
uncertainty messages increased in 17 runs, up 14 in total. The broader
version of the recovery window also reached 892/940 but produced 49
additional warnings and 23 additional interruptions. The narrower
version ends recovery on a fresh observation with no obstacle evidence
and limits the stationary check to the first returning pair.

## Why the chair warnings were late

On `second-test/chair_ahead.zip` the ordinary readings are about 200 ms
apart. A delay above 50 ms can break the 250 ms confirmation window.
After a break, a short estimate of phone movement sometimes put a
visibly centered chair outside the travel lane. In jitter phase 0,
frame 162 took 105 ms, so it could no longer confirm frame 156. Frames
162 and 168 formed a fresh pair. A longer fit to the recorded motion
kept the chair in the lane and advanced the warning from 198 to 168.
The 11 gains ranged from **600 to 1,208 ms**, with a median of **800 ms**.

The [new checks](../tool/app_replay/first_support.py) use a recent
400 ms fit and a longer 0.8–1.6 s fit. Each chair pair must pass on
the same estimate. The long fit also requires 10 cm recent forward
progress. A separate stationary check requires a stable view. It helped
on the third-test chair, where the median depth inside the chair box
was behind a nearer measured surface. After the corridor_05 turn,
the short fit already worked on frames 402 and 408 before a missing
reading at 414.

The chair center and the measured patch must both lie within 20 cm of
the camera centerline. The patch needs at least eight supported cells
in the chair interior and must agree with the ordinary range within
10 cm. The original chair pair, travel lane and freshness checks still
apply. A new label fills only an empty slot and can only start a warning
episode. The depth gates see only the observations their schedule admits.

For low obstacles the ordinary replay requires a confirmed low pair
and checks both points against the current lane. In the 12 cm case,
processing frame 420 took 105 ms and frame 426 was skipped. Frame 432
still confirmed 420 within 225.1 ms. In the combined corridor_03 run,
frames 348 and 354 confirmed the box after the gap within 205.1 ms.

## All 16 cases

The distances below use the saved target estimate at the source frame.
Gain uses the time of the simulated request. Margin estimates the time
from that request until the first inward 1.5 m crossing, interpolating
between adjacent recorded positions. Only the final row uses the extra
reading. The other 15 results hold at ordinary cadence.

| Recording | Schedule and phase | Before → after frame | Before → after (m) | Gain (ms) | Margin (ms) |
|---|---|---:|---:|---:|---:|
| second-test chair | single 1 | 192 → 174 | 1.444 → 1.665 | 600 | 481 |
| second-test chair | single 8 | 192 → 168 | 1.444 → 1.714 | 800 | 681 |
| second-test chair | gap_300 2 | 192 → 168 | 1.444 → 1.714 | 800 | 681 |
| second-test chair | gap_600 2 | 192 → 174 | 1.444 → 1.665 | 600 | 481 |
| second-test chair | silent_300 2 | 192 → 168 | 1.444 → 1.714 | 800 | 681 |
| second-test chair | jitter 0 | 198 → 168 | 1.357 → 1.714 | 990 | 663 |
| second-test chair | jitter 4 | 192 → 156 | 1.444 → 1.862 | 1,208 | 1,069 |
| second-test chair | jitter 9 | 192 → 168 | 1.444 → 1.714 | 818 | 669 |
| second-test chair | stall 2 | 192 → 168 | 1.444 → 1.714 | 800 | 669 |
| second-test chair | combined 0 | 198 → 168 | 1.357 → 1.714 | 990 | 663 |
| second-test chair | combined 2 | 192 → 168 | 1.444 → 1.714 | 810 | 666 |
| corridor_05 chair (2) | single 7 | 426 → 408 | 1.477 → 1.651 | 300 | 252 |
| third-test chair | gap_600 2 | 468 → 342 | 1.399 → 1.953 | 2,101 | 1,852 |
| third-test 12 cm box | combined 3 | 468 → 432 | 1.423 → 1.740 | 605 | 413 |
| corridor_03 2 m box | combined 3 | 372 → 354 | 1.478 → 1.580 | 250 | 136 |
| corridor_03 2 m box | gap_600 3 | 372 → 368 | 1.478 → 1.503 | 67 | 7.8 |

## Why the last box is still borderline

The 600 ms outage removed ordinary frames 330 through 360. The first
return was at frame 366 (1.514 m). The next ordinary frame was 372
(1.478 m). There was only one fresh ordinary observation before the
comparison point.

The [extra reading trial](../tool/app_replay/replay_gap_recheck.py)
uses the recorded depth stream sampled every two frames and checks
that the priority scheduler actually completed the extra work. After
the gap, both readings must be fresh, supported, and consistent in
world position and range. The view must be settled and the patch must
lie in both the travel and camera lanes. This trial evaluates an
alternative motion check to the existing preview's turn classification.

Allowing newly visible patches produced three overlapping warnings,
all on `third-test/20_cm_box.zip`. Requiring a match to the last
observed patch before the gap on a continuous pose track eliminated
those overlaps. The pre-gap patch can only veto a recheck. The two
fresh observations still have to confirm the obstacle independently.
The timing simulation keeps the ordinary stream fixed and counts an
immediate ordinary confirmation of the same patch as already speaking.
It preserves distinct, near and emergency requests.

In the final case frames 366 and 368 agreed. The simulated request
moved from 6.202038 s to 6.135350 s with zero modeled processing delay
on that reading. The estimated 1.5 m crossing was at 6.143176 s.
Even **8 ms** of additional latency would put the request beyond that
crossing. The measured depth to the low patch itself was already
1.418 m at frame 368. The 1.503 m figure uses the same saved target
as every other timing comparison. It cannot establish physical clearance.

## Verification and limitations

The [replay commands and file guide](../tool/app_replay/README.md#first-warnings-after-depth-failures)
cover both stages. The ordinary runner regenerated the previous worker
and cue stream and checked their hashes. All 1,927 previous scores
matched the saved motion comparison. The extra timing trial checked the
ordinary events against the paired scores before applying the recheck.
The [tests](../tool/app_replay/test_first_support.py) cover pose resets,
chair support, disrupted pairs, side objects, preview admission,
emergency cues and timing interpolation. The Python replay suite passed
261 tests and the seven targeted Flutter test files passed 77 tests.

| Local result under `output/` | SHA-256 |
|---|---|
| `first-support/reference.csv` | `dbe8262f114be645b8b68dc8fee29eeb47339348678729285deefc80b4b7ba43` |
| `first-support/schedules.csv` | `a2ed9d212c745596224f4a57fb2e50fa2f2ec4eb8ecb09833c328dbcc8e1896f` |
| `first-support/events.csv` | `f4a6f70ce144c0902c7d43ac5304d57a2ac3b61decfb9e7f56d541b76a3707d5` |
| `gap-recheck/comparison.csv` | `3a4979b5847426c2e8eacc9265a89455e21390f2ed4eedeec0d371b06b615629` |
| `gap-recheck/late.csv` | `1830fe95e2ba22c8de89980fb2771d48c7c38441c6ec97cfe497a1d4e9f3ecb4` |

These changes were developed on the same five recordings that produced
the 16 cases. Repeating the same walks with different failures cannot
establish performance on new routes. The trial assumes the recorded
camera poses keep arriving when simulated LiDAR fails. The archives
lack live tracking status. The existing side-check constraints and
[two disputed box positions](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions)
still apply. Target distances are used only for scoring the new checks.
The 1.5 m comparison does not measure stopping distance or speech onset.
No held-out recording, device, audio or walking trial was run. Core
and walking guidance are unchanged.

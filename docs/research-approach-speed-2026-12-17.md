# Approach speed and earlier obstacle warnings

**17 December 2026 · Offline Research replay · 41 development recordings**

Five of 20 approaches had an earlier first warning within 2.5 m of the saved
obstacle position. Gains ranged from **0.60 to 1.30 seconds**. The other
15 were unchanged. The experiment extended depth measurement to 2.5 m,
required repeated observations and advanced only the first low-obstacle
speech request. The same rule without a time threshold produced identical
requests in all 12 speech settings. These recordings show no additional
benefit from the time threshold.

Keep both versions in replay. The results cover low objects at relatively
slow speeds. The faster-speed calculation below shows why a half metre
of extra range can be too little. Live Research keeps its 2 m lane and
existing voice behavior. Core and walking guidance are unchanged.

## Comparison at 1.5 seconds per simulated phrase

The control uses the [previous wait during gaps in confirmation](research-interruptions-2026-12-17.md)
with the [combined turn and pause rule](research-turn-heading-2026-12-14.md).
Requests are timed on recorded samples. The first in-range request is the
first warning within 2.5 m of the saved target. The saved points and later
poses are used only for scoring.

| Measure | Control | Advance first after three confirmations |
| --- | ---: | ---: |
| Approaches with an in-range warning | 20/20 | 20/20 |
| First in-range warning at least 1.5 m away | 18/20 | 18/20 |
| Median distance at first in-range warning | 1.92 m | 1.93 m |
| At least 1.5 s before the first sample below 1.5 m | 6/20 | 9/20 |
| Empty recordings with a warning | 0/12 | 0/12 |
| Beside-object recordings with a warning | 0/8 | 0/8 |
| Railing warning | Yes | Yes |
| Warning requests, including repeats | 37 | 37 |
| Warnings beyond the saved 2.5 m boundary | 2 | 2 |
| Interrupted neutral follow-ups | 0 | 0 |

The time to the first sample below 1.5 m includes pauses. One new result
cleared 1.5 s by just 0.481 ms. At a 1.75 s comparison point the count
changed from 5/20 to 7/20. Neither comparison measures a person's reaction
or stopping time. The two approaches already close at the first request
remain the angled 11 cm box and the stationary chair. The empty and
beside-object controls cover only 101.30 s and 77.72 s respectively.

## Which requests moved

All six changes involved low patches. The first five also improved the
in-range score. Speed is the fitted phone speed when the new request
started. Frame numbers are original recording indices.

| Recording | Frame before → after | Phone speed | Request gain | Distance before → after |
| --- | ---: | ---: | ---: | ---: |
| `corridor_02/11cm_box_ahead.zip` | 216 → 174 | 0.53 m/s | 0.70 s | 1.91 → 2.31 m |
| `corridor_02/11cm_box_ahead_stop_2m_before.zip` | 240 → 174 | 0.53 m/s | 1.10 s | 2.05 → 2.32 m |
| `corridor_07/ahead_1_12cm.zip` | 300 → 258 | 0.49 m/s | 0.70 s | 1.94 → 2.28 m |
| `corridor_07/ahead_2_12cm.zip` | 276 → 240 | 0.52 m/s | 0.60 s | 2.01 → 2.32 m |
| `third-test/12_cm_box_ahead.zip` | 360 → 282 | 0.47 m/s | 1.30 s | 2.08 → 2.22 m |
| `third-test/20_cm_box.zip` | 216 → 198 | 0.59 m/s | 0.30 s | 2.63 → 2.70 m |

The first five early patch centres were within 2.4 cm of the corresponding
saved points. These points share sensor inputs with the detector. For the
20 cm box, both first requests were outside the scoring interval. The first
in-range request stayed at frame 396. The patch at frame 198 was 63 cm
from the [disputed saved point](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions)
and 1 cm from the earlier camera estimate. Scoring against the camera
estimate gives 1.99 → 2.06 m and a 0.30 s gain. That estimate also shares
the phone poses. Keep the original score pending independent measurements.

## How the experiment works

1. The [speed estimator](../android/app/src/research/kotlin/com/example/bagdar/capture/ApproachSpeedTrial.kt)
   fits horizontal velocity from 400–800 ms of current and past positions.
   It needs at least three samples, 15 cm of progress, two forward steps
   and forward progress on the latest step. It rejects a turn or pan when
   the view and travel axes disagree by more than 20° or the path deviates
   by more than 8 cm. A gap of 250 ms or more, missing support, invalid
   pose or a pose jump resets the relevant history.
2. The [longer lane](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveDepthLane.kt)
   uses a separate depth pass over the same sample. Both camera and travel
   lanes must contain the patch centre. A pair needs the same type and
   world positions within 20 cm. Chairs additionally need one camera
   detection with a depth-supported centre. The extended range cannot
   replace positive evidence already inside the ordinary lane.
3. For a stationary point the time estimate is distance along travel
   divided by the fitted speed. It assumes an unchanged path and speed.
   The trial also estimates when the point will be 1.5 m away by
   subtracting 1.5 m before division. There were 1,768 usable speed
   estimates in 3,543 samples, 234 paired time estimates and 38 eligible
   samples beyond 2 m. All 38 were low patches. The original depth
   lane was unavailable on 166 samples. Missing estimates leave the
   original warning logic active.
4. The [final replay](../tool/app_replay/replay_approach_speed.py) requires
   three consecutive eligible low-patch estimates spanning at least 200 ms
   with a predicted time to the 1.5 m mark of at most 2 s. The first
   eligible estimate already requires two measured samples. It advances
   at most one request per recording and leaves the detector clock intact.
5. The original first warning is treated as already requested only if
   the low patch remains continuously measured within 20 cm of the early
   position, the elapsed time is under 2 s, the ordinary lane confirms a
   low obstacle and the current range exceeds 1.15 m. A missing patch,
   stale sample or broken match preserves the ordinary request. The
   experiment cannot establish object identity. All subsequent requests
   retain their original times.

## Alternatives and regressions

The first comparisons started the entire Kotlin warning sequence earlier.
The speech experiment varied warning lengths from 1 to 2 seconds and
follow-up lengths from 1 to 2.5 seconds in 0.5 s steps. The middle two
columns refer to 1.5 s per phrase. The last column accumulates repeated
tests of the same recordings.

| Policy | Earlier in range | Warnings | Neutral cutoffs across 12 settings |
| --- | ---: | ---: | ---: |
| Original sequence | 0 | 37 | 0 |
| Extend the lane with no time threshold | 6 | 39 | 19 |
| Time to the point ≤ 2.5, 3 or 3.5 s | 0 | 37 | 0 |
| Time to 1.5 m ≤ 1 s | 0 | 37 | 0 |
| Time to 1.5 m ≤ 1.5 s | 4 | 38 | 17 |
| Time to 1.5 m ≤ 2 s | 4 | 38 | 12 |
| Advance first only, on the first eligible low pair | 4 | 39 | 0 |
| Advance first only, three eligible estimates | 5 | 37 | 0 |
| Same three estimates without the time threshold | 5 | 37 | 0 |

Moving the whole sequence with the 2 s rule also produced one later
in-range warning in each of four settings with a 2 s warning. Moving
only the first request on the first eligible pair caused a duplicate
on the 20 cm box. The patch disappeared at frame 174 between the early
request at 162 and the ordinary warning at 216. The two warnings would
have overlapped in all 12 settings. With three confirmations, the
early request followed the gap at frame 198.

The final rule was checked against the earlier 176 speech-duration pairs
in 100 ms steps. In each comparison five in-range requests moved earlier,
none moved later and none was lost. Reminder frames were unchanged. No
warning overlap, neutral cutoff or cancellation was observed. These are
the same development recordings throughout. The rule was refined on them.

## How much time does a half metre buy?

A separate idealized calculation starts with speed already known, a
straight approach and perfect patch observations. It varies the first
sample after passing 2.5 m in 1 ms steps. With samples every 100 ms,
one measured pair and two more confirmations take at least 300 ms.

| Speed | Sample phases triggering before 2 m | Time remaining to 2 m when triggered |
| --- | ---: | ---: |
| 0.5 m/s | 100/100 | 601–700 ms |
| 1.0 m/s | 100/100 | 101–200 ms |
| 1.5 m/s | 34/100 | 0.3–33.3 ms |
| 2.0 m/s | 0/100 | — |

At 200 ms between samples even 1 m/s gave no advance before 2 m. The
largest fitted speed with a paired time estimate in the actual recordings
was 0.71 m/s. The next offline comparison should vary the sample rate
on the same scenes and test the loss of depth between two nearby objects.
Faster measured approaches, independent distance marks, physical speech
timing and multi-obstacle sessions remain unverified.

## Verification

The [reproduction steps](../tool/app_replay/README.md#approach-speed-and-time-to-contact)
reconstruct the earlier speech controls before scoring. The Android
Research suite passed 96 tests and the replay suite passed 142 Python
tests. The final sweep and idealized calculation reproduced identical
output hashes on two runs.

- `frames.csv` SHA-256 `36bbdf25b0d29f0e81d75abb4e71f1246e9688572a0dfe07473d60487d60de6e`
- `walks.csv` SHA-256 `debc940cfd47d176c11bd0e96bacf6df4b25001e8d45f659b11e0517c12029ea`
- `stable-sweep.csv` SHA-256 `d362040c75e8e0449b9f2315e62c971491e4a8a98067bb9aa45846cf3f6c8193`

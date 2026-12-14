# Turn timing and movement direction

**14 December 2026 · Android Research replay · 41 development recordings**

Five of the six obstacle approaches involving a turn received an earlier
warning request. Three improved during movement. A separate stationary
chair check improved two more. The sixth stayed unchanged. Across all
20 obstacle recordings, the count at or beyond 1.5 m rose from 17 to 18.
The combined experiment also requested four extra messages saying the
side could not be determined. Keep these experiments offline.
The [15 December follow-up hold](research-followup-hold-2026-12-15.md)
examines those requests.

## Paired results

The control is `first_low` from the [delay investigation](research-warning-delays-2026-12-14.md).
Each stream starts with the same evidence and uses its own Kotlin warning
sequence with simulated 1.5 s utterances. Distances are horizontal estimates
to the saved position at the first request within 2.5 m. The 1.5 m mark is
a comparison point. Actual speech onset and time to respond are unknown.

| Rule | In range | At ≥1.5 m | Median distance | Empty / 12 | Beside / 8 | Railing | Warnings | Side unknown |
| --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| Previous experiment | 20/20 | 17/20 | 1.85 m | 0 | 0 | Yes | 37 | 25 |
| Add confirmed movement | 20/20 | 18/20 | 1.88 m | 0 | 0 | Yes | 37 | 27 |
| Also check chairs after a pause | 20/20 | 18/20 | 1.92 m | 0 | 0 | Yes | 37 | 29 |

### Six approaches after a turn

Frames and distances show the control followed by the combined experiment.
The final column is the time from the new request to the first recorded
sample below 1.5 m. It includes any time the operator stood still.

| Recording | Frames | Distance (m) | Earlier by | Evidence | Until <1.5 m |
| --- | ---: | ---: | ---: | --- | ---: |
| corridor_03/90turn_box_ahead_in_2m | 360 → 342 | 1.55 → 1.65 | 0.30 s | Movement, low patch | 0.50 s |
| corridor_03/90turn_box_ahead_in_3m | 408 → 408 | 1.93 → 1.93 | 0.00 s | Existing low check | 0.70 s |
| corridor_04/90turn_box_ahead_in_2m | 324 → 288 | 1.49 → 1.79 | 0.60 s | Movement, low patch | 0.60 s |
| corridor_05/90turn_chair_ahead(2) | 414 → 354 | 1.59 → 1.92 | 1.00 s | Paused view, chair | 1.20 s |
| corridor_05/90turn_chair_ahead | 408 → 360 | 1.70 → 1.93 | 0.80 s | Paused view, chair | 1.10 s |
| corridor_06/turn_chair | 354 → 306 | 1.52 → 1.84 | 0.80 s | Movement, chair | 0.90 s |

The box or chair was visible in each newly triggered frame and its
preceding image. The original Research rule sometimes reacted to a wall
before the turn. Relative to that original rule, 12 first in-range
requests still came later. These results compare the same saved targets
as the earlier reports. They do not independently establish which object
caused every request.

The two remaining first requests below 1.5 m are the angled 11 cm box
(1.19 m) and a chair already close at recording start (0.92 m).
Both disputed requests beyond 2.5 m remain. The five earlier starts
also moved four subsequent warnings earlier. No stream selected a side.
On the two corridor 05 chair recordings and the corridor 06 chair recording
the earlier start gave the sequence time to request additional side-unknown
messages. In corridor 06 the first such request at frame 396 was followed
by another warning at 414, only 300 ms later. Check interruptions before
changing live speech behavior.

## How the experiment works

The [estimator](../tool/app_replay/turn_heading.py) uses only the current and
past phone poses. It supplements the existing rule at the beginning of an
episode. The original detector and reminder rules remain in force.

1. **Recognize a turn.** Require a view change over 25° within two seconds.
   Stop the outgoing segment at the last crossing into that 25° sector.
   Exclude samples over 45° away and older than 1.25 s. The last 400 ms
   must stay within 10° of the current view. Reset on unavailable input,
   non-increasing times, gaps over 250 ms or abrupt pose changes.
2. **Estimate travel.** Use up to 850 ms of outgoing positions. Require
   15 cm projected progress, at least 5 cm in the latest 400 ms, and two
   steps of the phone position over 1 cm forward. Travel must agree with
   the camera within 20° and the measured path must stay within 8 cm of
   the fitted line. A direction estimate alone cannot start a warning.
3. **Confirm an obstacle.** Both consecutive low patches must be inside
   the 80 cm camera and travel lanes. Require fresh depth, floor support,
   the existing world-position pair and native confirmation. For chairs
   recompute the centre from the original camera boxes and depth using
   the new lane. Use the [existing Dart pair check](../tool/app_replay/stage3_policy.dart)
   with optical alignment. A current positive native observation is required.
4. **Test a pause separately.** If the phone positions span at most 5 cm
   over 400 ms, return no movement direction. The optional stationary
   branch requires at least 10 cm of preceding displacement on the exit
   segment within 30° of the view. It requires two fresh chair observations
   while paused. A moving sample cannot complete a stationary pair.

These choices were developed on the same recordings used to score them.
The initial 1.25 s rotation history expired during the corridor 03 turn.
Increasing the rotation history to two seconds kept the shorter position
window intact. A person rotating a phone while moving their arm can still
produce translation without changing their route.

## Does the estimated direction predict the next movement?

The [scorer](../tool/app_replay/replay_turns.py) measures the angle to the
subsequent horizontal phone displacement over 0.80–0.95 s. It skips gaps,
unavailable samples and displacements below 15 cm. Future positions are
read only after every warning sequence has run.

Out of 3,543 samples, the turn estimator produced 78 movement estimates.
69 could be scored across ten recordings. Stage 3 also supplied a movement
direction at 64 of them. The table uses only those 64 paired samples.

| Estimate | Median absolute error | 90th percentile | Maximum |
| --- | ---: | ---: | ---: |
| Earlier Stage 3 travel estimate | 11.09° | 22.07° | 26.54° |
| Outgoing movement estimate | 11.01° | 19.52° | 25.95° |
| Midpoint of movement and camera axes | 7.33° | 13.13° | 16.86° |
| Camera axis alone | 3.57° | 7.15° | 9.93° |

The main timing gain came from obtaining usable evidence during turn
recovery. The median movement error changed little on the shared samples.
The midpoint and camera-only rows are diagnostic comparisons. The warning
experiment still checks the two lanes separately. The sample favors
settled, aligned cameras by design. Consecutive samples overlap, and
subsequent phone motion is an imperfect proxy for the person's path.

## Verification and next experiment

Two runs reproduced all four local outputs byte for byte. Every previous
`first_low` cue matched the frozen replay. The Python suite passed 118
tests, including mirrored turns, panning in place, sideways motion,
reversals, tracking gaps and short future windows. The Dart chair and
depth suites passed 28 tests. The new Dart driver passed analysis.
See the [reproduction commands](../tool/app_replay/README.md#turn-timing-and-movement-direction).

- `frames.csv` SHA-256 `cea2d927ef543dff3f161521662971dea5d3c5c87452bad8d2c9267d0b7b4846`
- `directions.csv` SHA-256 `30f24eebb99f3dd77ec2e73e81b5cafa875a1fb01c61570894ac1f30ec42a241`

Next, test a camera panning toward a side chair while the intended route
stays straight, a pause before and after a turn, and mirrored turns with
independent distance and route marks. Compare the extra side-unknown
requests against the next warning and measure real audio separately.
The 12 empty controls cover only 1.69 minutes. No held-out locations,
live ARKit or ARCore sessions, actual speech or walking trials were used.
Core, the live Research worker and walking guidance remain unchanged.

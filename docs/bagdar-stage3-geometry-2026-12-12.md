# Stage 3 replay of chair warnings, turns and reminders

**12 December 2026 · 41 development recordings · Core revision `62f5ffe`**

The [follow-up comparison](bagdar-stage3-followup-2026-12-12.md) preserves
the four original streams and adds two reminder policies. This report and
its hashes describe the first run. The selected policy has changed.

**Decision.** Keep the chair check in development replay. It recovered the
missed stationary chair and brought five first warnings forward, including
all three approaches after a turn. Keep the reminder rule experimental.
It removed three simulated speech starts but delayed one reminder. The
recordings leave substantial gaps in head-height and moving-person coverage.
Stage 3 remains open. Core and walking guidance are unchanged.

## Results on the original target positions

The [Stage 2 control](bagdar-lidar-replay-2026-12-12.md) combines Core with
low obstacles in the travel lane. Each row below used a separate copy of the
same alert and simulated delivery code on the same recordings.

| Variant | Warned within 2.5 m | First in range at ≥1.5 m | Median first distance | Empty warnings | Side walks warned | Speech starts | Starts after first per walk |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Stage 2 (`path_low`) | 19/20 | 11/20 | 1.55 m | 0 | 0/8 | 40 | 20 |
| Add chairs in the travel lane | 20/20 | 16/20 | 1.74 m | 0 | 1/8 | 48 | 26 |
| Also require camera alignment | 20/20 | 16/20 | 1.74 m | 0 | 0/8 | 47 | 26 |
| Also filter repeated requests (`stage3`) | 20/20 | 16/20 | 1.74 m | 0 | 0/8 | 44 | 23 |

The [evaluator](../tool/app_replay/evaluate.py) counts a dispatch while the
phone is within 2.5 m of the saved target. The median covers walks with
such a dispatch. The distance test alone cannot identify which object
caused it. These are repeated development examples with sensor-derived
positions. The 1.5 m measure gives no estimate of reaction time or safe
stopping distance.

All variants retained the real railing warning. The 12 empty walks cover
only 1.69 minutes. All variants had three dispatches beyond 2.5 m on ahead
walks. Two involve the disputed boxes below. The other is a Core curb alert
at 1.20 s on `second-test/chair_ahead.zip` with the chair about 3.02 m away.
The recording does not establish that the curb alert was justified.

## Where the first warning changed

Each entry gives elapsed seconds and estimated target distance at the
first in-range dispatch. On the six chair recordings, the new request
reached simulated speech in the same tick. A review of 55 distinct request
and upper-return frames showed a visible chair at each of the six new
chair requests. The measured centres were 0.06–0.21 m from the saved
chair positions.

| Recording | Stage 2 | Stage 3 | Earlier by |
| --- | ---: | ---: | ---: |
| `first-test/scene_with_chair.zip` | Miss | 0.60 s at 0.92 m | Already close at start |
| `corridor_05/90turn_chair_ahead.zip` | 7.87 s at 1.08 m | 6.87 s at 1.70 m | 1.00 s |
| `corridor_05/90turn_chair_ahead(2).zip` | 8.22 s at 1.01 m | 6.92 s at 1.59 m | 1.30 s |
| `corridor_06/turn_chair.zip` | 7.25 s at 0.91 m | 5.95 s at 1.52 m | 1.30 s |
| `second-test/chair_ahead.zip` | 7.60 s at 1.10 m | 5.40 s at 1.78 m | 2.20 s |
| `third-test/chair_ahead.zip` | 8.40 s at 1.13 m | 7.30 s at 1.61 m | 1.10 s |

The other 14 ahead walks retained their first in-range warning. Eleven
reached 1.5 m. Three fell short, the centred laptop (1.09 m), the 11 cm box
with the camera angled right (1.19 m) and the 2 m box after the turn in
`corridor_04` (1.49 m). Both 12 cm backpack results were preserved.

## How chair confirmation works

1. Keep the original 1,783 depth ticks for Core and the Stage 2 low-obstacle
   rule. Use the existing faster comparison at all 3,543 camera ticks for
   chair support. In the missed recording this reduces spacing from about
   400 to 200 ms while keeping the confirmation limit at 250 ms.
2. [Project high-confidence depth](../tool/app_replay/stage3_features.py)
   into the upright image using pose and intrinsics. Check the existing
   floor estimate against at least eight overlapping 2 × 2 cells within
   5 cm of the floor. One otherwise available tick failed this extra check.
   A sloped floor or drop-off needs separate validation.
3. Use the inner half of each YOLO chair box with score ≥0.50. Require
   measured points 0.15–1.30 m above the estimated floor, with at least
   half the selected pixels and eight cells within 20 cm of the median
   horizontal position. Measure the centre before testing lane membership.
4. Estimate travel from the last 0.4–0.8 s of poses. Require ≥15 cm net
   movement, at least 90% of the travelled distance, and agreement within
   25° of the camera. For ≤5 cm movement from the current position throughout
   the window use the camera axis. Reject uncertain direction and reset the
   history after a gap over 250 ms. There were 1,980 travel, 616 stationary,
   653 insufficient-motion or short-history, 128 turn and 166 unavailable ticks.
5. Require one qualifying chair 0.75–2 m ahead, within 40 cm of both
   centre lines and within 40 cm of the ordinary depth estimate. The
   [Dart check](../tool/app_replay/stage3_policy.dart) requires consecutive
   estimates within 20 cm in world coordinates and a matching confirmed
   depth pair. Only add a generic obstacle warning when the primary stream
   has no cue on that tick.

**Rejected variant.** At 6.00 s in `second-test/chair_on_right.zip` the
estimated travel line passed 0.23 m from the chair centre, while the camera
line was 0.66 m away. Requiring both removed that side warning. This choice
was made after inspecting the development error. It could miss real hazards
when a user points the phone away from the travel direction.

## Reminders and delivery

The [runner](../tool/app_replay/stage3_replay_test.dart) remembers the
measured point only after the corresponding simulated speech starts on the
request tick. It filters matching key, priority and direction with continuous
support within 20 cm of that point. A low cue must be alone and in the
travel lane to be filtered. A missing measurement, a gap over 250 ms or
a different point breaks continuity. Crossing into the 1 m zone permits
a reminder. Windows expire 4 s after critical speech or 6 s after ordinary
speech. Filtered requests cannot extend them. These experimental values
have no user acceptance evidence.

- The rule filtered 157 frame requests before arbitration. The existing
  arbiter already rejects many repeats. Comparing actual simulated outputs
  shows **47 to 44** speech starts. The second stationary chair cue at
  3.60 s disappeared. Both slow box walks went from three starts to two.
- On `corridor_02/11cm_box_ahead_stop_2m_before.zip` the first warning
  stayed at 4.20 s. The reminder moved from 6.60 to 7.40 s, about 1.47 to
  1.04 m. This delay needs review. A nearby second object could also be
  mistaken for the first.
- Compared with Stage 2, six new chair cues and two fewer low cues gave
  **four additional speech starts**. The five moving chair approaches still
  trigger later Core low-obstacle alerts. A changed priority passes through.
  Counting every later alert as a redundant warning would overstate repeats.
- Stage 3 issued 44 simulated speech, 44 haptic and 44 earcon starts.
  On `third-test/20_cm_box.zip` a Core repeat requested at 7.002 s reached
  simulated speech at 8.103 s in all four streams. Inspect queue expiry and
  freshness before live work. Physical audio and vibration onset are unknown.

## Check of the two box positions

For evaluation only, the [scorer](../tool/app_replay/stage3_results.py)
triangulates the visible bottom-edge midpoint marked in six camera frames
of the 20 cm box and four of the 30 cm box. The marks are recorded in
`MARKS`. Projection uses the camera intrinsics and recorded poses without
depth pixels. The shared odometry and manual choice of edges limit accuracy.

| Box | Distance from camera estimate to saved point | To low patch at frame 228 | Largest ray residual |
| --- | ---: | ---: | ---: |
| 20 cm | 0.639 m | 0.007 m | 0.011 m |
| 30 cm | 0.659 m | 0.020 m | 0.018 m |

Both camera estimates place the box closer than the saved point. Replacing
only those positions in a temporary scoring copy retains 20/20 and 16/20,
with one dispatch beyond 2.5 m. Excluding both walks gives 18/18 and 14/18.
The main table uses the original labels. Independent distance marks or a
calibrated side view are still needed.

## What remains open in Stage 3

- **Head height.** Test points at 1.60 m above the estimated floor span three
  lateral offsets (−0.4, 0, 0.4 m) and three forward distances (0.75, 1.25,
  2 m). No tick included all nine. On 1,137 ticks none projected into the
  image, 2,240 had partial coverage and 166 were unavailable. Points inside
  the image can still be occluded or lack usable depth. Of the 3,377 usable
  projections, 3,163 lacked enough upper returns, 210 also showed a body-height
  surface and four showed only upper returns. Those four frames show a turn
  or background clutter. No labelled overhead hazard was available.
- **Moving people.** A short single-person track separates estimated world
  speed from speed relative to the camera. It produced 131 estimates across
  five clips with incidental people. Projecting a track to the camera plane
  cannot establish collision time. The recordings lack labelled crossing or
  approaching trials. Neither this calculation nor upper returns trigger cues.
- **Next development recordings.** Use a stationary camera and a soft target
  on a stand at measured heights and distances. Include walls and empty
  views at several phone tilts. Separately record a consenting person moving
  across, toward and away from a stationary camera, plus a stationary person
  with a moving camera on a rig. Mark distances and times independently.
  Test two nearby obstacles, interruptions and loss of support before
  accepting reminder suppression. Keep all trials silent and separate from
  the [held-out protocol](bagdar-lidar-reliability-plan-2026-12-12.md).

## Reproduction

See the [replay commands](../tool/app_replay/README.md#stage-3-geometry-and-reminders).
The saved Core log passed its baseline check. The Stage 2 control reproduced
every dispatch and output. Repeating the export, replay and scoring produced
identical hashes for all six output files. The summary records input and
tool hashes. The working tree contains local replay tooling beyond `62f5ffe`.

- Features SHA-256 `edfdb19b221883814c9370173c661f68e065caa87fc013ba6876f39a2fd9c70e`
- Replay SHA-256 `b230ffa9e63c42e202a4cab6a33d3d575b51fafed548a8d98a0141ab7ff8bafe`
- 92 Python tests and 52 Flutter tests passed, including the full Stage 3
  replay. Targeted Dart analysis found no issues.

Stray Scanner lacks an independent depth timestamp, per-frame tracking
status and a reprojection flag. Pairing uses indexed odometry. Live ARKit,
ARCore, device latency, accessibility and walking safety remain untested.
No unseen location was used.

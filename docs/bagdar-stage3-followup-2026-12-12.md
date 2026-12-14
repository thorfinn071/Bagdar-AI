# Stage 3 follow-up on reminders, head height and motion

**12 December 2026 · Offline replay and synthetic checks · Core revision `62f5ffe`**

**Decision.** Keep `chair_only` for further development. This version adds
the [aligned chair check](bagdar-stage3-geometry-2026-12-12.md) to Stage 2
and filters only repeated ordinary chair cues. It restores the reminder after
a pause and preserves all 39 critical deliveries from the unfiltered comparison.
There are two more simulated speech starts than in the first Stage 3 trial.
Keep the overhead and motion calculations silent. Real recordings with
independent labels are still missing for both.

## What changed on 41 development walks

| Replay version | Speech starts | Critical starts | Exact matches to 39 critical deliveries | Second warning after a pause |
| --- | ---: | ---: | ---: | ---: |
| Aligned chairs, no extra filtering | 47 | 39 | 39 | 6.60 s |
| First Stage 3 rule | 44 | 37 | 34 | 7.40 s |
| Reset on loss of lane support | 45 | 38 | 37 | 6.60 s |
| Filter only ordinary chair repeats | 46 | 39 | 39 | 6.60 s |

The [scorer](../tool/app_replay/stage3_results.py) matches walk, warning key,
direction, request time, dispatch time and all three simulated channel times.
It fails on any critical delivery difference between `chair_only` and
`aligned_chair`. The app's original arbitration still runs on each stream.
An exact match establishes that the extra filter preserved the control's
behaviour. The control can itself produce a late or incorrect warning.

All four versions had a dispatch within 2.5 m of the estimated target on
20/20 ahead walks. The first in-range dispatch was at least 1.5 m away on
16/20 with a median of 1.74 m. All retained the railing warning and had zero
interruptions on 12 empty walks (1.69 min) and zero on eight side-object walks.
These are distance-based development scores. They cannot establish that each
warning matched its intended object or that it reached a listener in time.
Three dispatches were beyond 2.5 m, including the two [disputed box
positions](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions).
Excluding those walks gives 18/18 in range and 14/18 at least 1.5 m away.

### Why the reminder was late

- On `corridor_02/11cm_box_ahead_stop_2m_before.zip` the first warning
  started at 4.20 s. Depth kept returning the same patch while travel
  support was missing for 11 scheduled samples from 4.40 through 6.40 s.
  The initial filter reused that history at 6.60 s and blocked the
  reminder until 7.40 s. The estimated target distance changed from
  1.47 to 1.04 m over that interval.
- Resetting on lane loss fixed that case. It still removed the 8.20 s
  reminder and moved the 10.20 s cue to 10.00 s on
  `corridor_03/box_ahead_slow_walk.zip`. The chosen policy delegates every
  critical request to the existing arbiter. The only removed speech start
  relative to the unfiltered candidate was the second chair warning at
  3.60 s on `first-test/scene_with_chair.zip`. The first remained at 0.60 s.
  Sixty-three filtered requests therefore account for one fewer announcement.
- The chosen version has 46 starts compared with 40 in Stage 2. The additional
  six are early chair cues. The ordinary reminder window is six seconds and
  requires a matching response, a measured position within 20 cm and fresh
  observations. Loss of support, a changed cue or entry into the near zone
  permits another request. Close objects can share the same apparent position.

### Queue and wording review

On `third-test/20_cm_box.zip` the stop at 6.602 s was directed left.
An ahead stop at 7.002 s queued behind it and reached simulated speech
at 8.103 s, a **1.100 s wait** under the replay's 1.5 s speech duration.
The latest matching ahead request was 100 ms old at dispatch. The new
queue audit requires matching source, key, priority and pan at each
intervening scheduled tick with gaps no longer than 250 ms. It excludes
input on the promotion tick because the replay advances speech first.
This checks response continuity only. It cannot establish object identity
or remove the delay. Live queue cancellation and latency remain untested.

The five moving chair approaches produced eight later critical Core low
obstacle alerts. All eight had a confirmed camera low-obstacle signal,
including three where the current camera frame alone had no hit. Five had
a measured chair point at the same time. On two in `second-test/chair_ahead.zip`
the LiDAR floor was unresolved. The other had an ordinary depth return
without a qualifying chair point. These inputs cannot distinguish chair
legs from a separate low hazard. Keep the stop. Compare a generic stop
description against the current wording on a chair with and without a
separate object in front before changing app speech.

## Head-height coverage

Across 3,543 recorded ticks the nine 1.60 m probes give 31,887 positions.
Of these, 1,494 belonged to unavailable ticks and 21,476 were outside
the image. No frame included all nine. For the 8,917 in view the
[measurement](../tool/app_replay/stage3_features.py) compares the nearest
sampled high-confidence depth with the expected camera-axis depth.

| Result | In-view probes |
| --- | ---: |
| No usable high-confidence sample | 5,589 |
| Surface more than 10 cm nearer, possible occlusion | 181 |
| Surface within 10 cm | 93 |
| Surface more than 10 cm farther | 3,054 |

The new overhang check requires measured rays going at least 20 cm farther
and passing below a coherent upper patch. None of the four recorded
upper-only frames had sufficient support underneath. A missing return
cannot establish clearance.

In 57 rendered frames across 33 project-generated scenes, semantic masks
showed overhead geometry in 16 frames. Nine were outside the tested band.
The other seven came from three overhead scenes and had at least eight
labelled 2 × 2 cells 0.75–2 m ahead, within 0.4 m of centre and 1.30–1.90 m
above the floor. The check flagged **7/7 in band and 0/50 others**. Labels
were read after prediction. Frames within the same scene are related.
The renders supply ideal range and known camera height. They cannot
reproduce sparse phone confidence or establish detection of real overhangs.

## Motion

The 41 walks contained 131 incidental track estimates on five recordings
without independent velocity labels. A separate [fixture check](../tool/app_replay/stage3_fixtures.py)
uses the seven validation layouts in `camera-metric-motion-v1`. It reads
the visible radial depth, validity, pose and calibration. A synthetic
adapter isolates a single vertical component and feeds its position to the
same velocity calculation as the recorded replay. It uses moving blocks
and bypasses the person detector. The fixture velocity labels enter only
after estimation.

| Rendered sequence | Velocity estimates / frames | Maximum horizontal velocity error |
| --- | ---: | ---: |
| Stationary object and camera | 5/7 | <0.001 m/s |
| Approaching | 5/7 | 0.012 m/s |
| Receding | 5/7 | 0.004 m/s |
| Crossing | 3/7 | 0.024 m/s |
| Camera turning, fixed object | 5/7 | 0.014 m/s |
| Camera translating, fixed object | 5/7 | 0.001 m/s |
| Wide opening without object | 0/13 | No estimate |

The initial adapter mixed background returns above the crossing block
with its surface. It localized only one frame and produced no velocity.
Keeping the dominant front surface within 10 cm localized five frames.
The first two were cropped. The first estimate arrived at 0.80 s after
three measurements. This change was developed on the same scenes.
The original fixture labels mark observation sufficiency false for all
28 scored estimates. Velocity error measures the fit to the scripted
motion only. It gives no evidence of usable warning time or readiness for
pedestrians. The metric-motion test layouts were excluded.

## Next development recordings

Use a new private folder `%USERPROFILE%\Desktop\BagdarCaptures\stage3-dev`.
Keep the existing ZIPs, manifest, baseline and frozen pilot unchanged.
Use stationary recording with no guidance or participant reliance on the
app. Record camera height, tilt and floor distances independently. Use a
fixed side camera with visible floor marks and a shared visible start
signal. Save the original scanner ZIP and `<name>_side.mp4` for each take.

| Suggested file stem | Setup |
| --- | --- |
| `upper_center`, `upper_side`, `upper_wall`, `upper_empty` | Camera on a stand. Place a soft target on an unoccupied rig with its lower edge at 1.50 m, 1.50 m ahead. Repeat 0.80 m to one side, then with a wall and with an empty view. Nobody passes beneath it. |
| `person_cross`, `person_approach`, `person_away`, `person_still` | Fixed phone, one consenting adult, clear marked area. Cross at 2 m, approach to a marked stopping point, move away, then stand still. Capture both crossing directions. |
| `chair_only`, `chair_plus_box`, `two_boxes` | Record the same chair alone and with a separate low box in front. Then use two low objects. Include a pause and a small camera turn from a stationary position. |

Append the tilt and take number, for example `upper_center_level_01.zip`.
For overhead and empty views repeat at the normal downward phone angle.
Keep a `measurements.csv` with `name,camera_height_m,tilt_deg,object_height_m,forward_m,lateral_m,notes`.
For moving scenes also record independent side-video timestamps at the
marked positions. Keep unknown measurements blank. Review coverage,
identity loss, missed and extra warnings and queue delay before any new
location comparison. These recordings have not yet been made available.

## Verification

See [replay commands](../tool/app_replay/README.md#stage-3-geometry-and-reminders).
All 3,329 original events after the run header matched the first run after
excluding the two new streams and additional request metadata. The saved
Core baseline check passed. All 96 Python tests and 54 Flutter tests passed.
Targeted Dart analysis found no issues. Outputs remain private and separate
from the original development manifest.

- Feature SHA-256 `e0fc858d66c3b3904d0a60bd66439ff83de49d73e5c8135bcd3b26f440d6818f`
- Replay SHA-256 `92287cd23aea9c25c4bca10a97d131edff64fab75c2cf304176fdcd1c93fb89d`
- Fixture results SHA-256 `5bd4b7f2149c4dd63a5093c2a7ee3d6543e8d6ca3bb27b686433303888890c70`

No live ARKit, ARCore, phone output, accessibility or walking tests ran.
Core and the held-out pilot remain unchanged.

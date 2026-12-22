# Earlier low-obstacle warnings when the phone points to one side

**19 December 2026 · Development replay · Source `5c2ac1a`**

One of 41 recordings changed. On the 11 cm box ahead with the phone angled
right, the first warning request moved from 6.002 s to 3.601 s. At those
times the phone was an estimated 1.19 m and 2.35 m from the saved target.
The original warning stayed in place. This buys 2.401 s in the simulation
at the cost of one extra warning on that approach.

Keep the change in replay. The gain comes from a single recording used
during development. The 12 empty and eight beside-object recordings were
already quiet. The selected rule preserved that result. **There is no
demonstrated reduction in false warnings relative to the current baseline.**

## Comparison

The primary control is the [December 18 Research priority replay](research-depth-priority-2026-12-18.md).
It runs the ordinary 2 m detector with the earlier preview silent. The
[Core camera replay](../tool/app_replay/baseline.json) is a separate reference.
Core counts feedback dispatches, Research counts warning requests. Only
the paired Research comparison isolates the effect of this change.

| Original timing, no injected faults | Core | Research baseline | Candidate | Wider trial |
|---|---:|---:|---:|---:|
| Approaches with a warning within 2.5 m | 18/20 | 20/20 | 20/20 | 20/20 |
| First in-range warning at least 1.5 m away | 2/20 | 18/20 | 19/20 | 19/20 |
| Median distance at first in-range warning | 1.20 m | 1.92 m | 1.93 m | 1.93 m |
| Empty recordings with a warning | 0/12 | 0/12 | 0/12 | 0/12 |
| Beside-object recordings with a warning | 0/8 | 0/8 | 0/8 | 1/8 |
| Railing warned | Yes | Yes | Yes | Yes |
| Requests or dispatches beyond 2.5 m on approaches | 1 | 2 | 2 | 2 |
| Total warning requests or dispatches | 29 | 37 | 38 | 39 |

## What changed

The [trajectory estimator](../tool/app_replay/TrajectoryLane.java) fits a line
to horizontal phone positions over the preceding 0.8–1.6 s. It needs
at least 30 cm of travel and recent forward progress. It rejects large
pose changes, sharp turns and inconsistent trajectories. It rotates the
depth search toward travel **before** extracting low surfaces. Rotating
a box already found in the camera lane would miss objects outside that lane.

The [warning rule](../tool/app_replay/trajectory_warning.py) adds at most
one initial request per recording. Ordinary cues always pass through.
A usable camera-axis depth check must have neither a normal obstacle nor
a low patch. The rotated check needs measured floor support and a low
surface more than 40 cm from the camera axis, within 20 cm of the travel
axis and 1.5–2.5 m ahead. At least three observations spanning 200 ms
must agree within 10 cm of the first world position and close by at least
5 cm. An invalid measurement or a gap of 250 ms breaks confirmation.

On the changed approach, frames 204, 210 and 216 met these conditions.
At frame 216 the patch was 49 cm from the camera axis and 7 cm from the
travel axis. Its centre was 3.3 cm from the saved target. Both estimates
use the recording's pose and depth. The matching side-box and empty
recordings with the phone angled right remained quiet.

**Rejected alternatives.** A 40 cm half-width produced an extra warning
at 4.602 s on `corridor_03/box_on_right_slow_walk`. In an exploratory
clean replay, half-widths of 30 and 35 cm also triggered on that side box.
At 20 and 25 cm the ahead warning started at frame 216. At 15 cm it
started at frame 258, and at 10 cm the gain disappeared. These choices
were explored on the same recordings. A broader early-warning prototype
also caused overlapping requests, so this rule only supplements the
off-axis case and never suppresses a later warning.

## Per-recording results

For obstacles ahead each cell shows **seconds from recording start / estimated
metres** at the first warning within 2.5 m. The railing has no scored target
position, so its cell shows the first warning time. Counts include reminders
and out-of-range warnings in Core / Research baseline / candidate order.
The change column compares the candidate with Research. Names omit `.zip`.

| Recording | Scene | Core | Research | Candidate | Counts | Change or remaining issue |
|---|---|---:|---:|---:|---:|---|
| `corridor_01/dev01_empty_01` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_01/dev01_laptop25_center_01` | Ahead | 5.802 / 1.09 | 4.101 / 1.94 | 4.101 / 1.94 | 2 / 2 / 2 | Unchanged |
| `corridor_01/dev01_laptop25_right_01` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_02/11cm_box_ahead` | Ahead | 4.802 / 1.24 | 3.601 / 1.91 | 3.601 / 1.91 | 1 / 2 / 2 | Unchanged |
| `corridor_02/11cm_box_ahead_camera_to_right` | Ahead | Miss | 6.002 / 1.19 | 3.601 / 2.35 | 0 / 1 / 2 | 2.401 s earlier, +1 request |
| `corridor_02/11cm_box_ahead_slow_walk` | Ahead | 9.203 / 1.36 | 6.402 / 1.99 | 6.402 / 1.99 | 1 / 2 / 2 | Unchanged |
| `corridor_02/11cm_box_ahead_stop_2m_before` | Ahead | 7.002 / 1.23 | 4.001 / 2.05 | 4.001 / 2.05 | 1 / 2 / 2 | Unchanged |
| `corridor_02/11cm_box_on_right` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_02/11cm_box_on_right_camera_to_right` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_02/empty_corridor` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_02/empty_corridor_camera_to_right` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_03/90_turn_no_box_ahead` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_03/90turn_box_ahead_in_2m` | Ahead | 6.802 / 1.15 | 5.702 / 1.65 | 5.702 / 1.65 | 2 / 2 / 2 | Unchanged |
| `corridor_03/90turn_box_ahead_in_3m` | Ahead | 8.403 / 0.87 | 6.802 / 1.93 | 6.802 / 1.93 | 1 / 1 / 1 | Unchanged |
| `corridor_03/90turn_no_box_but_railing` | Railing | 7.803 s | 8.103 s | 8.103 s | 1 / 1 / 1 | Unchanged, 5 stress misses |
| `corridor_03/box_ahead_slow_walk` | Ahead | 8.603 / 1.41 | 6.002 / 1.98 | 6.002 / 1.98 | 2 / 2 / 2 | Unchanged |
| `corridor_03/box_on_right_slow_walk` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged, wide trial warned |
| `corridor_04/90turn_box_ahead_in_2m` | Ahead | 6.085 / 1.18 | 4.885 / 1.79 | 4.885 / 1.79 | 1 / 2 / 2 | Unchanged |
| `corridor_04/90turn_no_box_ahead` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_05/90turn_chair_ahead(2)` | Ahead | 8.219 / 1.01 | 5.919 / 1.92 | 5.919 / 1.92 | 1 / 2 / 2 | Unchanged |
| `corridor_05/90turn_chair_ahead` | Ahead | 7.869 / 1.08 | 6.069 / 1.93 | 6.069 / 1.93 | 1 / 2 / 2 | Unchanged |
| `corridor_05/90turn_empty_corridor` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_06/turn_chair` | Ahead | 7.252 / 0.91 | 5.152 / 1.84 | 5.152 / 1.84 | 1 / 2 / 2 | Unchanged |
| `corridor_06/turn_empty` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_07/ahead_1_12cm` | Ahead | 6.402 / 1.21 | 5.002 / 1.94 | 5.002 / 1.94 | 2 / 2 / 2 | Unchanged |
| `corridor_07/ahead_2_12cm` | Ahead | 6.202 / 1.24 | 4.601 / 2.01 | 4.601 / 2.01 | 1 / 2 / 2 | Unchanged |
| `corridor_07/empty_1` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_07/empty_2` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_07/right_1_12cm` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `corridor_07/right_2_12cm` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `first-test/empty_scene` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `first-test/scene_with_chair` | Ahead | Miss | 0.600 / 0.92 | 0.600 / 0.92 | 0 / 1 / 1 | Unchanged, already close |
| `second-test/chair_ahead` | Ahead | 7.602 / 1.10 | 5.402 / 1.78 | 5.402 / 1.78 | 3 / 1 / 1 | Unchanged |
| `second-test/chair_on_right` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `second-test/empty_corridor_01` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `second-test/no_chair` | Empty | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |
| `third-test/12_cm_box_ahead` | Ahead | 7.919 / 1.42 | 6.119 / 2.08 | 6.119 / 2.08 | 1 / 2 / 2 | Unchanged |
| `third-test/20_cm_box` | Ahead | 6.602 / 2.00 | 6.602 / 2.00 | 6.602 / 2.00 | 2 / 2 / 2 | Unchanged, disputed reference |
| `third-test/30_cm_box` | Ahead | 6.002 / 1.80 | 6.002 / 1.80 | 6.002 / 1.80 | 2 / 2 / 2 | Unchanged, 4 in-range misses |
| `third-test/chair_ahead` | Ahead | 8.403 / 1.13 | 7.302 / 1.61 | 7.302 / 1.61 | 3 / 2 / 2 | Unchanged |
| `third-test/chair_on_right_60_cm` | Beside | Quiet | Quiet | Quiet | 0 / 0 / 0 | Unchanged |

## Regressions and outstanding failures

Across 47 schedules, including the original timing, the same 41 recordings
produced 1,927 paired runs. All 47 changed runs came from the angled box.
In 46 the first in-range request advanced by 1.801–2.801 s. In
`gap_600` phase 0 the candidate recovered the baseline miss. The other
1,880 pairs had identical warning requests.

| Repeated observations | Baseline | Candidate | Wider trial |
|---|---:|---:|---:|
| In-range misses | 5/940 | 4/940 | 4/940 |
| First in-range warning at least 1.5 m away | 836/940 | 883/940 | 883/940 |
| Empty or beside-object runs interrupted | 0/940 | 0/940 | 41/940 |
| Railing warned | 42/47 | 42/47 | 42/47 |
| Warning pairs less than 1.5 s apart | 0 | 0 | 0 |
| Total warning requests | 1,723 | 1,770 | 1,811 |

- **Extra speech.** The candidate added 47 requests, including 46 runs
  that already had a warning. The additional cue might feel repetitive.
  No previous cue was removed or delayed. The replay does not feed the
  added cue back into a physical speech queue or measure its intelligibility.
- **30 cm box.** Four in-range misses remain in phase 3 of `gap_300`,
  `gap_600`, `silent_300` and `stall`. Each had an earlier warning beyond
  2.5 m. Both this box and the 20 cm box have [disputed reference positions](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions).
  The original scores stand.
- **Railing.** Five missed runs remain in phase 0 of `gap_300`, `gap_600`,
  `silent_300`, `stall` and `combined`. In the clean replay both Research
  streams requested a warning 0.300 s later than Core dispatched one.
  The new rule leaves this difference unchanged.
- **Stationary chair.** The only clean approach still below 1.5 m at
  first warning began with the chair already close, around 0.92 m.

## Evidence limits and reproduction

Each schedule reuses the same iPhone development recordings. Positions
come from prior LiDAR analysis. The distance criterion can count a warning
about a different object. The 1.5 m comparison point does not measure
stopping time. Empty controls span only 1.69 minutes. The simulation
assumes a continuous pose stream and applies the baseline depth schedule
and processing delays to the additional geometry. Its extra computational
cost is unmeasured. There was no independent location test, physical ARCore
or ARKit run, audio test or mobility evaluation. Core and walking guidance
are unchanged.

The [runner and reproduction steps](../tool/app_replay/README.md#trajectory-warnings-with-an-off-axis-phone)
check the committed Core baseline, the original camera dispatches and all
three pinned Research CSVs. The 197 replay tests passed. The local
`output/trajectory/summary.json` records source, input and output hashes.

| Artifact | SHA-256 |
|---|---|
| Development manifest | `66554896b640d44501a7776e16a1a3e7c9f0fc3f7d70c23a4c072db7d2ad67f2` |
| Core baseline | `1fac422c6d9546f18e2a106bcbb8e62cfa896b008203719f16524b31ba16ab5f` |
| Reproduced Research requests | `4854de924527c546f7ca1586d0c6fc582c26dc7e0239ea137693b29899e27822` |
| Clean cases | `8286440429b1a5d070c9796f0f8933e74e433917794f188c2d76f6ba879d6fb1` |
| Paired schedules | `3bdfba5e514e6e17dfbc32da0fe34f6387d476bb5971d2b817c814ec79525d02` |
| Cue trace | `cf1314a58f3fae0eb170fd30106875797bca3e9d064c28d80addf3d2c926b27a` |

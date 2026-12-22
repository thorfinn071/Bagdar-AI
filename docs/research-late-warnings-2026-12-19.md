# The remaining late warnings during simulated failures

**19 December 2026 · Offline development experiment**

The [recovery replay](research-warning-recovery-2026-12-19.md) left 53
first in-range warnings below the 1.5 m comparison point. **47 come from a
recording that starts 0.92 m from a chair and stays there**, so no rule
could warn from 1.5 m. Of the other six, one now passes. A replay-only
change lets the forward check keep its heading history through an injected
depth fault, and the laptop run moved from 1.473 m to 1.648 m. Four could
move earlier only by using depth that the fault removed. In the last one,
depth returns when the chair is already 1.481 m away.

Across all 1,927 pairs the change moved 15 first warnings earlier. It lost,
delayed or added no warning, and the controls stayed quiet. Two uncertainty
messages gained an interruption and two lost one.

The investigation also found an older limit of the replay. Its support
labels ignore the injected faults. In 22 scored first warnings, a `chair`
label rests on a depth frame that the schedule marked unavailable. The fault
results for both versions may therefore be optimistic. A
[follow-up](research-fault-labels-2026-12-19.md) rebuilt the labels for each
schedule. The recovery version then scores 810 of 940 at 1.5 m instead of
887, and the pose-history change still moves 12 first warnings earlier.

## How the 53 divide

| Cause | Runs | What limits the first warning |
|---|---:|---|
| Inside 1.5 m from the start | 47 | `first-test/scene_with_chair` stays 0.92 m from the chair |
| Support label inside the fault | 4 | The next label whose depth survived the fault came too late |
| Depth-only check reset by the fault | 1 | The heading history was cleared and took 400 ms to rebuild |
| No admitted depth before 1.5 m | 1 | Depth returned at 1.481 m |

The [runner](../tool/app_replay/replay_late_warnings.py) assigns each cause
after both policies have finished. It uses the saved target distance, the
schedule cost of each tick and the label on the tick where the clean run
first warned in range.

## The six runs

Frames are camera frame numbers. Ordinary depth ticks are six frames
apart: 100 ms, or 200 ms on the 30 fps `first-test` and `second-test`
recordings. Distances use the saved target point, as in the earlier
reports.

| Recording | Schedule and phase | Clean first warning | Recovery first warning | First admitted tick after the clean one | Cause | With pose history |
|---|---|---|---|---|---|---|
| `corridor_01/dev01_laptop25_center_01` | gap_600 0 | 246 / 1.935 m | 300 / 1.473 m | 276 / 1.705 m | Depth-only reset | **282 / 1.648 m** |
| `corridor_03/90turn_box_ahead_in_2m` | gap_600 3 | 342 / 1.654 m | 372 / 1.478 m | 366 / 1.514 m | Label inside fault | Unchanged |
| `corridor_03/90turn_box_ahead_in_2m` | combined 3 | 342 / 1.654 m | 372 / 1.478 m | 348 / 1.615 m | Label inside fault | Unchanged |
| `second-test/chair_ahead` | single 1 | 162 / 1.779 m | 192 / 1.444 m | 168 / 1.714 m | Label inside fault | Unchanged |
| `second-test/chair_ahead` | gap_600 2 | 162 / 1.779 m | 192 / 1.444 m | 168 / 1.714 m | Label inside fault | Unchanged |
| `third-test/chair_ahead` | gap_600 2 | 438 / 1.610 m | 468 / 1.399 m | 456 / 1.481 m | No admitted depth | Unchanged |

### Support labels inside the fault

The ordinary path needs a support label on the same tick as its own depth
evidence. The labels `chair`, `first_chair`, `low` and `first_low` come from
the Stage 2 and Stage 3 LiDAR replay and need LiDAR pairs from the unfaulted
recording. [`ChairPair`](../tool/app_replay/stage3_policy.dart), for example,
needs two adjacent chair observations localized with LiDAR. Only `core` and
`centre_stop` come from the camera alone.

- **Chair, single 1 and gap_600 2.** The clean run warned on the pair from
  frames 156 and 162. Both schedules removed frame 162. YOLO found no chair
  at frames 168 to 180, so the next pair with surviving depth is 186 and 192.
- **Box, gap_600 3 and combined 3.** The labels at 342, 348 and 360 fell
  inside the fault or depended on a removed frame. The next label with both
  depth frames admitted is at 372.

Carrying a label forward to the next admitted tick would warn at frame 168
for the chair and at 348 or 366 for the box. That reuses depth that the
fault had removed, so it was not tested as a candidate. Accepting a single
chair observation or a depth-only warning would also change clean runs.
None of the 20 control recordings has a support label to test that against.

### Depth-only check reset

On the laptop recording, the clean first warning at frame 246 came from the
forward check's raised-patch rule, which needs no label. The 600 ms fault
from 4.0 to 4.6 s marked those ticks unavailable. The
[forward check](../android/app/src/research/kotlin/com/example/bagdar/capture/ForwardWarningTrial.kt)
clears its pose history whenever the lane is unavailable. It then needs
400 ms of new poses before it classifies the heading again, so it warned at
frame 300.

### No admitted depth before 1.5 m

In `third-test/chair_ahead` gap_600 phase 2, the fault from 7.0 to 7.6 s
covers the three chair labels at frames 438 to 450. The first admitted tick
after them is frame 456 at 1.481 m. A warning during the fault would have
to come from the outage alone, which the replay forbids.

## The change

[`DepthStress.java`](../tool/app_replay/DepthStress.java) has a new
replay-only system property, `bagdar.poseAcrossGaps`. When it is set, a
tick whose depth result is invalid or older than 250 ms passes its pose to
the unchanged forward check. The lane on that tick has no range, patch or
support. It cannot raise a patch, and the driver throws if it does. The
raised-patch rule also needs a current ordinary pair, so the first tick
after a fault still cannot warn.

- The property is off by default. With it off, the runner reproduced the
  frozen priority, trajectory and recovery hashes before the comparison.
- Kotlin classes, live Core, the research app and walking guidance are
  unchanged.
- **Assumption.** An injected depth fault leaves the pose stream intact, as
  the [trajectory replay](research-trajectory-warnings-2026-12-19.md)
  already assumes. A tracking loss in ARCore would also remove poses. The
  replay does not model that case.
- A tick with no worker result supplies no pose. Silent gaps and busy skips
  still reset the heading.
- No threshold was added or tuned.

## Paired replay

The runner rebuilt the recovery result and checked its four SHA-256 hashes.
It then reran the ordinary worker with the property set, and passed the new
requests through the unchanged trajectory and recovery layers. Each pair
shares recording, schedule, phase, end time and labels.

| Measure | Recovery | With pose history |
|---|---:|---:|
| Approaches warned within 2.5 m | 940/940 | 940/940 |
| First in-range warning at least 1.5 m away | 887/940 | 888/940 |
| First in-range warning below 1.5 m | 53 | 52 |
| Railing runs warned | 47/47 | 47/47 |
| Empty runs with a warning | 0/564 | 0/564 |
| Beside-object runs with a warning | 0/376 | 0/376 |
| Warning starts | 1,779 | 1,779 |
| Warnings beyond 2.5 m | 94 | 94 |
| Warning pairs less than 1.5 s apart | 0 | 0 |
| Final warning extends past clip end | 228 | 228 |
| Uncertainty message starts | 1,030 | 1,029 |
| Uncertainty message interrupted within 1.5 s | 254 | 254 |
| Final uncertainty message extends past clip end | 268 | 268 |

**No first warning was lost, delayed or moved below 1.5 m.** Every pair kept
its warning count. 15 pairs changed and **1,912 had identical cue streams**.
All 15 are single, gap or combined schedules. Clean input, fixed delay,
jitter, stall and silent schedules did not change. The runner rejects any
ordinary change in a schedule without an invalid or stale tick.

### Earlier first warnings

Twelve laptop runs now warn 196 to 307 ms earlier. Five of them now warn on
frame 246, like the clean run.

| Laptop schedule | Phase | Recovery | With pose history | Gain |
|---|---:|---:|---:|---:|
| single | 0 | 4.501 s / 1.756 m | 4.201 s / 1.890 m | 300 ms |
| single | 1 | 4.301 s / 1.845 m | 4.101 s / 1.935 m | 200 ms |
| single | 3 | 4.601 s / 1.705 m | 4.301 s / 1.845 m | 300 ms |
| single | 4 | 4.301 s / 1.845 m | 4.101 s / 1.935 m | 200 ms |
| single | 7 | 4.401 s / 1.802 m | 4.101 s / 1.935 m | 300 ms |
| gap_100 | 0 | 4.501 s / 1.756 m | 4.201 s / 1.890 m | 300 ms |
| gap_300 | 0 | 4.702 s / 1.648 m | 4.401 s / 1.802 m | 300 ms |
| gap_300 | 3 | 4.301 s / 1.845 m | 4.101 s / 1.935 m | 200 ms |
| gap_600 | 0 | 5.002 s / 1.473 m | 4.702 s / 1.648 m | 300 ms |
| gap_600 | 3 | 4.501 s / 1.756 m | 4.201 s / 1.890 m | 300 ms |
| combined | 0 | 4.717 s / 1.648 m | 4.409 s / 1.802 m | 307 ms |
| combined | 3 | 4.309 s / 1.845 m | 4.113 s / 1.935 m | 196 ms |

Three 30 cm box runs warn 100 to 300 ms earlier, still beyond 2.5 m of the
saved point. Their in-range warnings did not change. Using the
[camera marks](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions)
for the box position, all three first warnings fall about 2.0 m away.

| 30 cm box, phase 3 | Recovery | With pose history | Camera-mark distance |
|---|---:|---:|---:|
| gap_300 | 4.201 s / 2.649 m | 4.101 s / 2.655 m | 1.990 → 1.996 m |
| gap_600 | 4.501 s / 2.620 m | 4.201 s / 2.649 m | 1.961 → 1.990 m |
| combined | 4.276 s / 2.649 m | 4.113 s / 2.655 m | 1.990 → 1.996 m |

In the gap_600 run, the 6.202 s warning is now an ordinary 2 s renewal
instead of the recovery reminder. Its time is unchanged.

### Uncertainty messages

- **Laptop gap_300 phase 0.** A new uncertainty message starts at 6.002 s,
  during the fault. The 6.402 s warning interrupts it after 400 ms.
- **30 cm box gap_300 phase 3.** The message moves from 7.502 s to 5.602 s,
  and the 6.002 s reminder interrupts it after 400 ms. The recovery rule
  holds a message only once a gap reaches 250 ms, and this one started
  200 ms into the fault.
- **Laptop gap_600 phase 0 and combined phase 3.** The earlier first warning
  removes a message that a warning had interrupted after 100 ms and 435 ms.

The interruption count stays at 254. Whether the moved messages help or
distract listeners is unresolved.

## Support labels ignore the faults

This limit predates the experiment and affects both columns equally. The
fault schedules change what the depth worker sees, but the Stage 2 and
Stage 3 labels still come from the unfaulted recording. A `chair` label on
one tick needs LiDAR from the previous tick. The ordinary `chair` rule
checks only the current tick, so it can accept a label whose partner frame
the schedule removed. The `low` rules need their own two-frame confirmation.

| Previous tick | Ordinary warnings | Scored first warnings | Of which at least 1.5 m |
|---|---:|---:|---:|
| Marked unavailable or stale | 33 | 22 | 16 |
| No worker result (busy or silent) | 35 | 25 | 24 |

All 33 in the first row use `chair` or `first_chair`. A busy worker does not
mean the sensor lacked the frame, so the second row depends on how the label
pipeline would share depth. Recomputing the labels under each schedule
would settle both rows. It would also be needed before carrying labels
across a fault.

The [fault-label report](research-fault-labels-2026-12-19.md) rebuilds them
from the depth each schedule admitted. With rebuilt labels, 193 first
warnings come later and 77 fall below 1.5 m. Most lost labels follow a
heading reset rather than a missing pair.

## Evidence limits and reproduction

The fix rests on one development recording. Twelve of the 15 changes are on
that recording and three on a box whose position is disputed. The empty
clips cover 1.69 minutes, and no control recording contains a support label. The pose assumption has
not been checked against live ARCore tracking. There was no independent
validation, phone test, live ARCore or ARKit run, or mobility evaluation.
The 1.5 m threshold is a comparison point, not a stopping distance. Live
Core, walking guidance, reference targets and the reserved test set were
untouched.

[Reproduction instructions](../tool/app_replay/README.md#late-warnings-after-simulated-failures)
use the same inputs as the recovery replay. The Python replay suite passed
217 tests. Local outputs are in `output/late-warnings/`: `schedules.csv`
pairs all 1,927 runs, `changes.csv` lists the 15 changed pairs, `late.csv`
classifies the 53 late runs and `events.csv` holds the new cue trace.
`summary.json` records every count and hash.

| File | SHA-256 |
|---|---|
| Recovery schedules (verified) | `26d5a3de33e7216ae782cb8c080d05b01998cc1a1b3c18c1e1a0b1cf7d10aef6` |
| Recovery cue trace (verified) | `9c12b38f61487066d20dae12548dc3356e58bc9d117aff6a1fb84db34c2e51a4` |
| Worker output with pose history | `ad1d82dce98fe305e521e12ebcb41367cdd069b2e7aa3cd47885bbdfa8c38166` |
| Paired schedules | `f5b50f8313e024beba7b1da95812add08a16e024d76c6da7de10a1864f7db146` |
| Changed pairs | `41766055832b4f75e6a52056a022f33b363328285fb9667f24565360588f8fb2` |
| Late runs | `38ce02207f1f2c07c97273379748907f57691d527585c44307b4914c5f212090` |
| Cue trace | `bfb8a9444ef368cadec44b6b9ef89aedb3b16e7e7c1831acf04ad87ea8070883` |

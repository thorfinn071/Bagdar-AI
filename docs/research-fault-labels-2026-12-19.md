# Support labels rebuilt for each simulated failure

**19 December 2026 · Offline development experiment**

The [late-warning report](research-late-warnings-2026-12-19.md) found an old
limit of the fault replay. The Stage 2 and Stage 3 support labels came from
the unfaulted recording, so a schedule that removed depth still received
labels built from it. This experiment rebuilds every label from the depth
each schedule admitted, then reruns all 1,927 pairs.

**The earlier fault results were optimistic.** With rebuilt labels, 810 of
940 approaches get a first in-range warning at least 1.5 m away, down from
887. 193 first warnings come later, by a median of 600 ms. One run loses
its only warning. 13 runs warn one tick earlier. The controls stay quiet,
and all 47 railing runs still warn. The starting baseline and the
trajectory version lose the same 77 runs, so the gains between versions
hold.

Where labels matter, most of the loss does not come from missing depth. On
ticks the worker admitted, 1,166 of 1,820 lost labels kept the same Stage 2
gate decisions. They disappeared because an earlier fault reset or thinned
the pose history behind the Stage 3 and post-turn checks.

The pose-history change from the late-warning report holds on rebuilt
labels. It moves 12 first warnings earlier, changes no warning count and
delays nothing.

## What was rebuilt

The [runner](../tool/app_replay/replay_fault_labels.py) reruns the label
code itself, not a copy of its rules:

- [`fault_gates.dart`](../tool/app_replay/fault_gates.dart) runs both
  Stage 2 LiDAR gates from
  [`lidar_gate.dart`](../tool/app_replay/lidar_gate.dart).
- [`fault_labels.py`](../tool/app_replay/fault_labels.py) rebuilds the
  Stage 3 heading and chair localization, and the post-turn estimate. It
  reuses `stage3_features.heading`, `object_support` and `TurnHeading`.
- [`turn_pairs.dart`](../tool/app_replay/turn_pairs.dart) applies
  `ChairPair` from [`stage3_policy.dart`](../tool/app_replay/stage3_policy.dart).

| Label | LiDAR it needs |
|---|---|
| `chair` | A chair localized on this tick and the previous one, a fast-gate ordinary pair, and a Stage 3 heading built from at least 400 ms of pose history |
| `low` | A slow-gate low pair with the depth tick 200 ms earlier, and the patch inside the travel lane |
| `first_low` | A fast-gate low pair while the slow gate waits, a slow pair while stationary, or a low pair after a turn |
| `first_chair` | A chair pair along the post-turn travel direction or a paused view, which also needs 400 ms of history |
| `core`, `centre_stop` | None. Camera cues are kept |

Each schedule acts on the label code as it acts on the ordinary worker:

- **Skipped tick** (busy worker or silent gap). No gate or estimator sees
  it. A gate can still pair across it within 250 ms.
- **Invalid or expired tick.** The gates reject it and clear their pair
  partner. The heading histories reset, as they do for unavailable LiDAR.
- **Delayed tick.** The gate decides when the result returns. On
  `first-test` and `second-test`, recorded at 30 fps, ordinary ticks are
  200 ms apart, so a delay over 50 ms misses the 250 ms pair window.

The ordinary worker reads the new labels only with
`-Dbagdar.faultLabels=true`. The property is off by default, and the other
runners keep their outputs.

## Checks

- On the clean schedule, the rebuild matched the Stage 2 decision log
  exactly: all 3,543 fast-gate and 1,783 slow-gate decisions. It also
  matched the Stage 3 heading, floor cells and chair position on all 3,543
  ticks, and all 378 shared labels.
- The runner rebuilt the recovery comparison first and checked its four
  hashes.
- A schedule whose observed labels did not change must keep identical
  ordinary cues. All 1,927 did.
- The pose-history flag changed ordinary cues only in schedules with an
  invalid or stale tick.
- Repeated complete runs produced identical result hashes.

## How the labels changed

Counts are label ticks the worker observed, summed over all 1,927 runs.

| Label | Shared | Rebuilt |
|---|---:|---:|
| `chair` | 4,343 | 2,844 |
| `low` | 3,211 | 2,430 |
| `first_low` | 1,296 | 1,146 |
| `first_chair` | 178 | 79 |
| `centre_stop` | 7,746 | 7,746 |
| `core` | 181 | 181 |

Lost LiDAR labels by the tick they were on. The worker never reads a label
on a skipped tick, so those are left out.

| Label lost | Invalid or expired tick | Admitted, gate decision changed | Admitted, gate decision unchanged |
|---|---:|---:|---:|
| `chair` | 372 | 423 | 767 |
| `first_chair` | 17 | 14 | 58 |
| `low` | 278 | 71 | 0 |
| `first_low` | 107 | 146 | 341 |
| Total | 774 | 654 | 1,166 |

A changed gate decision means the fast or slow Stage 2 gate lost its pair
partner, or the result came too late to pair. An unchanged decision means
the label was lost because an earlier fault reset or thinned the pose
history behind the Stage 3 and post-turn checks.

432 `low` labels became `first_low`. The slow gate lost its partner 200 ms
back, but the fast gate kept its pair 100 ms back. `first_low` can start a
first warning but cannot sustain one.

65 labels were added, 52 of them `chair`. In most, a history reset after a
turn covered only the straight part, so the Stage 3 heading read travel or
stationary where the full history still saw the turn. In others, a skipped
tick let a gate pair across a tick on which the chair was not localized.

## Paired replay

Both columns use the same recovery policy, recordings, schedules and end
times. Only the labels differ.

| Measure | Shared labels | Rebuilt labels |
|---|---:|---:|
| Approaches warned within 2.5 m | 940/940 | 939/940 |
| First in-range warning at least 1.5 m away | 887/940 | 810/940 |
| First in-range warning below 1.5 m | 53 | 129 |
| Railing runs warned | 47/47 | 47/47 |
| Empty runs with a warning | 0/564 | 0/564 |
| Beside-object runs with a warning | 0/376 | 0/376 |
| Warning starts | 1,779 | 1,772 |
| Warnings beyond 2.5 m | 94 | 94 |
| Warning pairs less than 1.5 s apart | 0 | 0 |
| Final warning extends past clip end | 228 | 259 |
| Uncertainty message starts | 1,030 | 957 |
| Uncertainty message interrupted within 1.5 s | 254 | 218 |
| Final uncertainty message extends past clip end | 268 | 243 |

226 pairs changed, all on approach recordings. 193 first in-range warnings
come later, by a median of 600 ms and at most 1.9 s. The median lost
distance is 23 cm. 77 fall below 1.5 m. Later warnings near the clip end
add 31 final warnings that run past it. Fewer labels also mean fewer
uncertainty messages.

| Schedule | Runs | At least 1.5 m, shared | Rebuilt | Later or lost |
|---|---:|---:|---:|---:|
| clean | 20 | 19 | 19 | 0 |
| fixed_20 | 20 | 19 | 19 | 0 |
| single | 200 | 189 | 155 | 62 |
| gap_100 | 80 | 76 | 72 | 15 |
| gap_300 | 80 | 76 | 70 | 18 |
| gap_600 | 80 | 72 | 62 | 22 |
| silent_300 | 80 | 76 | 70 | 18 |
| jitter | 220 | 209 | 205 | 22 |
| stall | 80 | 76 | 71 | 16 |
| combined | 80 | 75 | 67 | 21 |

Runs count approach recordings only. The single schedule, about one
invalid ordinary tick per second, costs the most. Each invalid tick clears
the heading history, and chair labels need 400 ms of new history.

The 77 runs that fell below 1.5 m are on eight recordings: the
`corridor_04` box after a turn (23), `second-test/chair_ahead` (17),
`third-test/chair_ahead` (11), the `corridor_03` box after a turn (7),
`corridor_06/turn_chair` (7), the two `corridor_05` chair turns (6 and 4),
and `third-test/12_cm_box_ahead` (2).

### The lost warning

`second-test/chair_ahead`, combined phase 0, warned at 1.779 m with shared
labels and not at all with rebuilt ones. The recording runs at 30 fps. The
depth result at frame 162 arrived 105 ms late, outside the pair window.
The label at 192 followed an invalid tick, and the one at 198 followed a
heading reset. The camera's `centre_stop` labels from 1.10 m produced no
warning in either version.

### The earlier warnings

All 13 earlier warnings gain one ordinary tick. They are on
`corridor_05/90turn_chair_ahead(2)` (6), `corridor_06/turn_chair` (5) and
`third-test/chair_ahead` (2), each from an added `chair` label. The objects
are real chairs.

## The three research versions on rebuilt labels

The runner also passed the rebuilt requests through the starting research
baseline and the trajectory version. With shared labels it reproduces the
[session recap](bagdar-session-recap-2026-12-19.md#5-compared-all-three-research-versions)
table exactly.

| Measure | Baseline, shared | Baseline, rebuilt | Trajectory, shared | Trajectory, rebuilt | Recovery, shared | Recovery, rebuilt |
|---|---:|---:|---:|---:|---:|---:|
| Approaches warned within 2.5 m | 935/940 | 934/940 | 936/940 | 935/940 | 940/940 | 939/940 |
| First in-range warning at least 1.5 m away | 836/940 | 759/940 | 883/940 | 806/940 | 887/940 | 810/940 |
| Railing runs warned | 42/47 | 42/47 | 42/47 | 42/47 | 47/47 | 47/47 |
| Empty or beside-object runs with a warning | 0/940 | 0/940 | 0/940 | 0/940 | 0/940 | 0/940 |
| Warning starts | 1,723 | 1,716 | 1,770 | 1,763 | 1,779 | 1,772 |
| Warning pairs less than 1.5 s apart | 0 | 0 | 0 | 0 | 0 | 0 |

All three versions lose 77 runs at 1.5 m. The trajectory version still
adds 47 over the baseline and recovery adds four more, as with shared
labels. Rebuilding lowers every version's level but leaves the gaps
between them unchanged.

## Late warnings on rebuilt labels

| Cause | Runs |
|---|---:|
| Inside 1.5 m from the start | 47 |
| The clean run's label needed depth or history that the fault removed | 80 |
| Depth-only check reset by the fault | 1 |
| No admitted depth before 1.5 m | 1 |

All 53 runs from the late-warning report are still late. The four earlier
"support label inside the fault" runs now fall in the second row: with
rebuilt labels, the label is gone rather than resting on removed depth.
Five of the six keep their distances. `third-test/chair_ahead` gap_600
phase 2 drops from 1.399 m to 1.248 m.

## The pose-history change on rebuilt labels

| Measure | Rebuilt labels | With pose history |
|---|---:|---:|
| First in-range warning at least 1.5 m away | 810/940 | 811/940 |
| Warning starts | 1,772 | 1,772 |
| Uncertainty message starts | 957 | 956 |
| Uncertainty message interrupted within 1.5 s | 218 | 218 |

The same 15 pairs changed as with shared labels, with the same gains: 12
laptop runs warn 196 to 307 ms earlier, and three 30 cm box runs warn
earlier only beyond 2.5 m. No warning was lost or delayed, and the controls
stayed quiet. As before, two uncertainty messages gained an interruption
and the total stayed at 218. The laptop gap_600 run again moves from
1.473 m to 1.648 m. The laptop's labels are all camera labels, so rebuilding
did not touch it.

## What this means

- Use the rebuilt-label numbers for fault results from now on. The shared
  labels overstated the recovery version by 77 runs at 1.5 m.
- The label pipeline is fragile in the same way the forward check was. Its
  heading histories reset on one unavailable tick. Keeping pose history
  through depth faults in the Stage 3 and post-turn estimators is the
  obvious next test. It rests on the same untested assumption: the pose
  stream survives a depth fault.
- On 30 fps recordings, jitter alone breaks LiDAR pairs.

## Evidence limits and reproduction

Development recordings only, with simulated faults and simulated speech.
The pose stream is assumed to be unaffected by depth faults, as in the
trajectory replay. The `first_low` rules still use the side-check
inspection from the unfaulted run as a precondition. The worker re-checks
its own inspection on the faulted stream, so a label there helps only if
both are present. The rebuild cannot create an inspection the clean run
lacked. The 1.5 m threshold is a comparison point, not a stopping
distance. There was no phone test, live ARCore or ARKit run, or mobility
evaluation. Live Core, walking guidance, reference targets and the
reserved test set were untouched.

[Reproduction instructions](../tool/app_replay/README.md#support-labels-rebuilt-for-each-fault-schedule)
use the same inputs as the recovery replay, plus the Dart SDK. The Python
replay suite passed 231 tests. Local outputs are in
`output/fault-labels/`. `summary.json` records every count and hash.

| File | SHA-256 |
|---|---|
| Recovery schedules (verified) | `26d5a3de33e7216ae782cb8c080d05b01998cc1a1b3c18c1e1a0b1cf7d10aef6` |
| Recovery cue trace (verified) | `9c12b38f61487066d20dae12548dc3356e58bc9d117aff6a1fb84db34c2e51a4` |
| Worker output, rebuilt labels | `13986acd91e2328e7dd89ecd5a81f222a33ae9577fd021e1806ec4e514f49616` |
| Worker output, rebuilt labels with pose history | `4996cfe05c0ae0d50cc2fa4dea4dff36f794388bd38ea3bb5bbd241f9a1d9c14` |
| Changed labels | `fb8de975634c0b2cb543fbaa377ba930afbf966b1486c620ce32d087cc1b02f5` |
| Shared against rebuilt labels | `2739a208646e0a92b7a56a70806e24075cbfbd32cd53b7015b0e56f97bea3a86` |
| Pose history on rebuilt labels | `f37c2c4cc211502204d4be1516dd636e358cf077f765ccf7e488d5520e5953d1` |
| Late runs | `87a459bf1f84b051e1f8b3b598a12ce6507456b4553f99779ef1567da371d643` |
| Cue trace, rebuilt labels | `39a8770b3fa018d76a2cc2278c976fe0067c8da4ebc19293fb916e250f564b29` |
| Cue trace, with pose history | `d3b18ef2266f04013a515f19f8424e17b3257763965e7e3b9060a594ffad7e96` |

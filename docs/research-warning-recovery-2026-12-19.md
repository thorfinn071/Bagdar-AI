# Box and railing warnings during simulated failures

**19 December 2026 · Offline development experiment**

The [trajectory comparison](research-trajectory-warnings-2026-12-19.md) left
nine misses under simulated faults. All nine now meet the original scoring
rules. **Five runs gained a first warning. Four gained a reminder.** They
come from just two recordings. The four reminders may be redundant given
the uncertainty in the saved box position.

## Paired replay

The [runner](../tool/app_replay/replay_warning_recovery.py) rebuilt the
20 cm trajectory candidate and checked the clean, schedule and event CSVs
against their original SHA-256 hashes. Each comparison uses the same
recording, worker schedule, phase, end time and labels. The policy sees
current and past admitted inputs and the reference cue for the current tick.
It receives no filenames, schedule identifiers, scoring targets or future
poses.

The 41 development clips each have 47 schedules including clean input.
Times refer to simulated requests at worker completion. Distances refer to
the recorded pose at the source frame. A box or chair counts on the first
warning within 2.5 m of the saved position. The railing has no target point
and counts on its first warning anywhere in the clip.

| Measure | Trajectory | With recovery |
|---|---:|---:|
| Approaches warned within 2.5 m | 936/940 | 940/940 |
| First in-range warning at least 1.5 m away | 883/940 | 887/940 |
| First in-range warning below 1.5 m | 53 | 53 |
| Railing runs warned | 42/47 | 47/47 |
| Empty runs with a warning | 0/564 | 0/564 |
| Beside-object runs with a warning | 0/376 | 0/376 |
| Warning starts | 1,770 | 1,779 |
| Warnings beyond 2.5 m | 94 | 94 |
| Warning pairs less than 1.5 s apart | 0 | 0 |
| Final warning extends past clip end | 257 | 228 |
| Uncertainty message starts | 1,042 | 1,030 |
| Uncertainty message interrupted within 1.5 s | 266 | 254 |
| Final uncertainty message extends past clip end | 268 | 268 |

**No existing first warning or first in-range warning was lost or delayed.**
All 53 below-threshold results persisted. The chair already close at the
start of `first-test/scene_with_chair` accounts for 47. The other six are
two each on `corridor_03/90turn_box_ahead_in_2m` and `second-test/chair_ahead`,
and one each on `corridor_01/dev01_laptop25_center_01` and
`third-test/chair_ahead`. The 1.5 m threshold is a comparison point only.

On clean input, 40 of 41 clips had identical cues. Only the railing changed,
from 8.103 s to 7.803 s. Both versions warned in 20/20 approaches, 19/20 at
least 1.5 m away, and stayed quiet on all 20 empty and beside controls.

## The nine misses

Times in seconds include simulated delay. Box distances in this table use
the original saved point. All four original box warnings remain at exactly
their original times. The railing rows have no distance score.

| Clip | Failure | Phase | Original first warning | Additional warning | Change |
|---|---|---:|---:|---:|---|
| 30 cm box | gap_300 | 3 | 4.201 s / 2.649 m | 6.002 s / 1.799 m | Reminder |
| 30 cm box | gap_600 | 3 | 4.501 s / 2.620 m | 6.202 s / 1.721 m | Reminder |
| 30 cm box | silent_300 | 3 | 4.201 s / 2.649 m | 6.002 s / 1.799 m | Reminder |
| 30 cm box | stall | 3 | 4.213 s / 2.649 m | 6.014 s / 1.799 m | Reminder |
| Railing | gap_300 | 0 | None | 7.803 s | First warning |
| Railing | gap_600 | 0 | None | 7.803 s | First warning |
| Railing | silent_300 | 0 | None | 7.803 s | First warning |
| Railing | stall | 0 | None | 7.815 s | First warning |
| Railing | combined | 0 | None | 7.817 s | First warning |

### Why the box reminder was absent

In `third-test/30_cm_box.zip`, the first fault around frame 210 delayed
the initial warning to frame 252 or 270. A second outage around frame 330
interrupted the approach. When the supported centre observation returned
at frame 360 or 372, the gap since the warning was only 1.80 or 1.70 s.
The [existing sequence](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckSequence.kt)
requires a 2 s break in supporting evidence or a sufficiently near return
at 1.0 m or less. The lane returned 1.148 or 1.074 m. Further support kept
resetting the renewal clock.

The [offline policy](../tool/app_replay/warning_recovery.py) permits one
reminder 1.5 to under 2 s after a measured warning if the range has fallen
by at least 0.50 m to at most 1.15 m. After a gap of at least 250 ms it
requires two fresh, consistent positive returns within the first 250 ms
of recovery. Each needs at least eight cells and 50% coverage. The view and
floor must be stable, the range must be steady or decreasing, and a current
camera low-obstacle hit and confirmed critical centre alert must agree. Outages
alone can never trigger a warning.

**Position uncertainty matters.** The [prior camera marks](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions)
put this box 0.659 m closer than the saved point. For the three frame 252
cases the original warning and reminder then occur at about 1.990 and
1.140 m. For the frame 270 case they occur at 1.961 and 1.062 m. Under
that interpretation all four initial warnings already passed both distance
thresholds. The marks share odometry with the replay. Neither estimate
establishes which surface caused the warning.

Rescoring all approaches with the existing camera marks for both the 20 cm
and 30 cm boxes gives **940/940 in range and 887/940 at least 1.5 m away
for both policies**. This sensitivity check leaves the primary labels intact.

### Why the railing warning disappeared

In `corridor_03/90turn_no_box_but_railing.zip`, the replayed camera
low-obstacle detector had hits at frames 456 and 468. At 468 the accepted
floor plane, current hit, confirmed critical centre alert and recorded
Core emergency dispatch agreed. The LiDAR lane was sparse, with only
0.64% coverage. The ordinary research rule waited for positive returns
with recent centre support. The outage beginning around frame 480
removed the opportunity at 486 and the centre evidence at 492 needed
for a later opportunity at 498.

The candidate can use the existing camera stop before any warning when
the LiDAR lane reports sparse depth. It requires both camera hits to be
admitted, less than 250 ms old at completion, and consistent in viewpoint.
Sparse depth supplies no positive evidence, distance or direction. The
policy cannot predict which runs will lose depth after that decision.

In 29 other railing runs the same rule moved the first warning earlier.
When a confirming ordinary warning arrives less than 600 ms into the
same generic stop, the candidate keeps the first start and logs the
second request as `already_speaking`. This requires a more recent
confirmed centre observation under 250 ms old and a compatible view
(within 40 cm and about 10 degrees per axis). It may merge different
hazards in a similar view. The original request remains in the trace.

## Every other changed run

Of 1,927 pairs, 38 changed warning starts, 12 changed only uncertainty
messages and **1,877 had identical cue streams**. All 29 earlier starts
were on the same railing clip and retained one warning per run. The 13
railing schedules omitted below and from the nine-miss table were unchanged.

| Railing schedule | Phases with an earlier warning | Gain in ms, in phase order |
|---|---|---|
| clean | 0 | 300 |
| fixed_20 | 0 | 300 |
| single | 0, 2, 3, 5, 6, 7, 9 | 500, 300, 500, 300, 300, 300, 300 |
| gap_100 | 0, 1, 2, 3 | 500, 300, 300, 300 |
| gap_300 | 1, 2 | 300, 300 |
| gap_600 | 1, 2 | 300, 300 |
| silent_300 | 1, 2 | 300, 300 |
| jitter | 0, 2, 3, 6, 7, 8, 9 | 306, 302, 375, 540, 350, 307, 492 |
| stall | 1, 2 | 300, 300 |
| combined | 2 | 302 |

**Tradeoff in uncertainty messages.** When a previously measured approach
is closing and a gap reaches 250 ms during the rearm window, the policy
can defer the neutral message that the side cannot be determined.
A warning takes priority. After the reminder, the neutral message can
resume on a timely tick, even if the tick explicitly reports unavailable
depth. This never authorizes a hazard or a direction. A silent gap supplies
no tick. The original 1.5 s phrase duration is a simulation assumption.

| 30 cm box phase 3 | Original uncertainty start | New uncertainty start |
|---|---:|---:|
| gap_300 | 5.702 s | 7.502 s |
| gap_600 | 6.002 s | 7.702 s |
| silent_300 | 6.302 s | 7.802 s |
| stall | 5.777 s | 7.814 s |

All four delayed messages have room to finish in the simulation. In
12 other runs a subsequent ordinary warning superseded one held message.
It would have interrupted that message 137–637 ms after its start. This
removes 12 uncertainty starts and 12 interruptions. How users experience
the delay or omission is unresolved.

| Recording with only a neutral message change | Schedule and phase |
|---|---|
| `corridor_01/dev01_laptop25_center_01` | gap_300 0, gap_600 3, stall 0 |
| `corridor_05/90turn_chair_ahead(2)` | stall 3 |
| `corridor_05/90turn_chair_ahead` | gap_600 0, stall 3, combined 3 |
| `corridor_06/turn_chair` | gap_600 2, stall 1, combined 1 |
| `third-test/chair_ahead` | gap_600 1, stall 2 |

## Evidence limits and reproduction

The thresholds were developed on these same clips. Repeated phases share
scene content. Empty clips cover only 1.69 minutes. Control counts cannot
exclude wrong-object warnings on positive clips or new errors elsewhere.
Camera features and dispatches come from the existing Core replay. Faults
affect worker admission, availability and delay. The experiment does not
rerun the upstream camera model under failure or measure its latency, new
processing costs, audio delivery or stopping time. There was no independent
validation, phone test, live ARCore or ARKit run, or mobility evaluation.
Live Core, walking guidance, reference targets and the reserved test set
were untouched.

[Reproduction instructions and CSV fields](../tool/app_replay/README.md#box-and-railing-recovery-during-simulated-failures)
cover the existing offline inputs. The Python replay suite passed 211 tests.
Local `output/trajectory-recovery/schedules.csv` contains all 1,927 pairs.
`changes.csv` contains the 50 changed pairs. `events.csv` retains cue times,
reason, input availability and both box position estimates.
`summary.json` records the remaining hashes.

| File | SHA-256 |
|---|---|
| Reference schedules | `3bdfba5e514e6e17dfbc32da0fe34f6387d476bb5971d2b817c814ec79525d02` |
| Paired schedules | `26d5a3de33e7216ae782cb8c080d05b01998cc1a1b3c18c1e1a0b1cf7d10aef6` |
| Changed pairs | `0c366db25504f3d41f3c98c4917b98dbcf287647653d823fcc27656255bb14a3` |
| Cue trace | `9c12b38f61487066d20dae12548dc3356e58bc9d117aff6a1fb84db34c2e51a4` |

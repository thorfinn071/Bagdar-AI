# Movement history during simulated depth failures

**19 December 2026 · Offline development replay**

**Keeping both movement estimates recovered the missed chair warning
and moved 162 first warnings earlier.** Adding the existing forward
check brought that count to 174 across 12 recordings. Neither version
delayed or lost a first warning. The combined version reached the 1.5 m
comparison point in **877 of 940 approaches**, up from 810. Its main
tradeoff was 38 more interruptions of simulated uncertainty messages.

## Results

Each column covers the same 1,927 recording and schedule pairs. The
reference uses the corrected, per-schedule labels. The last column is
the preferred candidate for further research.

| Measure | Reference | Longer history alone | Both histories | Both plus forward check |
|---|---:|---:|---:|---:|
| Approaches warned within 2.5 m | 939/940 | 940/940 | 940/940 | 940/940 |
| First in-range warning at least 1.5 m away | 810 | 876 | 876 | 877 |
| First in-range warning closer than 1.5 m | 129 | 64 | 64 | 63 |
| First warnings earlier than reference | — | 162 | 162 | 174 |
| First warnings later than reference | — | 16 | 0 | 0 |
| Railing runs warned | 47/47 | 47/47 | 47/47 | 47/47 |
| Empty or beside-object runs with a warning | 0/940 | 0/940 | 0/940 | 0/940 |
| Warning starts | 1,772 | 1,778 | 1,778 | 1,778 |
| Warning pairs under 1.5 s apart | 0 | 0 | 0 | 0 |
| Final warning extends past recording end | 259 | 233 | 235 | 235 |
| Uncertainty messages started | 957 | 1,017 | 1,018 | 1,017 |
| Uncertainty messages interrupted within 1.5 s | 218 | 252 | 256 | 256 |

In the combined version, the 174 earlier requests gained a median
**500 ms** and a maximum of 1.901 s. The median increase in estimated
distance was 21 cm. Of the 67 runs that crossed the 1.5 m mark, 23 came
from the box after a turn in `corridor_04`. The forward check contributed
12 earlier requests on the laptop recording, one of which crossed 1.5 m.
Three further runs moved a warning beyond 2.5 m earlier while keeping
the same first in-range request. One also moved an uncertainty message.
All 41 original, unmodified runs kept identical cues.

The recovered warning was on `second-test/chair_ahead`, combined phase
0. Frame 198 produced a request at 6.610 s, an estimated **1.357 m**
away. This still falls below 1.5 m. Of the 63 remaining requests below
that mark, 47 come from a single chair recording that stays about 0.92 m
away throughout. The other 16 include 11 runs of `second-test/chair_ahead`.

### Effects on speech

The six extra warnings consist of one recovery and five follow-ups on
three recordings. Earlier starts allowed the existing policy to warn
again at shorter range. The usefulness of those follow-ups is unknown.
One pair newly ended before the simulated warning could finish. On
`corridor_05/90turn_chair_ahead`, single phase 8, the earlier first
warning at 6.069 s allowed a second at 8.069 s. The recording ended at
8.770 s. Across all runs, 24 fewer final warnings extended past the end.

No warning was interrupted within 1.5 s. Every counted interruption was
an uncertainty message followed by a warning. The combined version
increased these interruptions in 48 runs. The total rose by 38 after
decreases elsewhere. Final uncertainty messages extending past the
recording rose from 243 to 262. These are simulated phrase windows.
Whether a listener hears and understands them remains untested.

## How 41 recordings produce 1,927 scenarios

Each recording has one unmodified replay and 46 variations in processing
delay, missing depth, or the point at which a failure starts. Each method
gets the same 41 × 47 scenarios. Repetitions of one walk share its route,
objects, camera images and phone motion.

| Schedule family | Variations per recording |
|---|---:|
| Original timing | 1 |
| Fixed 20 ms delay | 1 |
| One invalid sample at different positions in a cycle | 10 |
| Explicit gaps of 100, 300 or 600 ms, four offsets each | 12 |
| Silent 300 ms gaps | 4 |
| Irregular processing delays | 11 |
| Worker stalls | 4 |
| Gaps with irregular delays | 4 |
| **Total** | **47** |

Twenty recordings have a scored obstacle ahead (940 runs). Twelve are
empty and eight pass beside an object (564 + 376 control runs). A railing
on the remaining recording is a real hazard and is scored separately
(47 runs). The comparison uses the first warning request within 2.5 m
of the saved target. Distance is estimated at the source frame. Timing
is measured when the worker requests the cue. The 1.5 m mark is a
comparison point only. The experiment did not measure stopping distance.

| Schedule | Approaches | At least 1.5 m before | Both plus forward check | Earlier requests |
|---|---:|---:|---:|---:|
| Original timing | 20 | 19 | 19 | 0 |
| Fixed 20 ms | 20 | 19 | 19 | 0 |
| Single invalid sample | 200 | 155 | 187 | 63 |
| 100 ms gap | 80 | 72 | 76 | 14 |
| 300 ms gap | 80 | 70 | 75 | 19 |
| 600 ms gap | 80 | 62 | 73 | 22 |
| Silent 300 ms gap | 80 | 70 | 75 | 17 |
| Irregular delays | 220 | 205 | 206 | 6 |
| Stall | 80 | 71 | 75 | 15 |
| Combined | 80 | 67 | 72 | 18 |

## What changed

The [reference](research-fault-labels-2026-12-19.md) rebuilds obstacle
support from the depth available in each schedule. It drops the heading
history on an invalid or expired reading. A skipped reading leaves a gap
in that history. Estimating travel again can take at least 400 ms.

The [motion trial](../tool/app_replay/fault_labels.py) lets the ordinary
and post-turn heading estimators see the recorded phone pose at a skipped,
invalid or expired depth sample. It discards any direction estimate on
that sample. Only subsequent usable depth can support a new detection.
Both LiDAR gates and the chair-pair check keep their existing timing and
geometry requirements. Camera labels remain unchanged.

The trial resets on reported tracking loss, invalid pose data, non-increasing
time, a pose gap over 250 ms, a horizontal jump over 50 cm or a heading
jump over 45 degrees between adjacent poses. An ordinary observation that
reports unavailable depth still resets the history. The added motion
stream models injected outages only.

**Why keep two estimates?** Replacing the original estimates brought 162
first warnings forward and recovered one miss. It also delayed 16 first
warnings by 100–106 ms. In both affected chair recordings the shorter
history could already localize the chair on the outgoing leg while the
longer history still included the turn. For example, in
`corridor_06/turn_chair`, 300 ms gap, phase 2, the first request moved
from frame 348 (1.566 m) to frame 354 (1.516 m).

The second trial runs the two estimates independently. It keeps each
original label. Where that label is absent, a confirmed chair or low
obstacle from the longer history can start a warning episode. These
additional labels cannot sustain or renew an episode. The code never
pairs a depth observation from one estimate with a partner from the
other. A separate comparison enables the
[existing forward check](research-late-warnings-2026-12-19.md) with
pose history as well. Enabling that check with the longer history alone
also reached 877/940, with the same 16 delays.

## Reproduction and checks

Follow the [replay instructions](../tool/app_replay/README.md#movement-history-during-depth-failures).
The [runner](../tool/app_replay/replay_motion_history.py) checks the
recordings, admission schedule, previous worker output and final reference
cue trace. The six CSVs from the previous fault-label experiment were also
independently regenerated and matched their saved hashes. The Python
replay suite passed 242 tests, including
[11 new checks](../tool/app_replay/test_motion_history.py).

All four comparisons matched the prior reference scores on every
scenario. The independently repeated longer-history comparisons matched
their original CSV hashes. The local `output/motion-history/summary.json`
contains source and result hashes. The combined comparison uses these
SHA-256 values.

| File | SHA-256 |
|---|---|
| `reference.csv` | `39a8770b3fa018d76a2cc2278c976fe0067c8da4ebc19293fb916e250f564b29` |
| `supplement_forward.csv` | `249ee2421e30e9ec0b4e9325868036860fb36dc907afae3acf3349cd9486f964` |
| `supplement_forward_events.csv` | `dbe8262f114be645b8b68dc8fee29eeb47339348678729285deefc80b4b7ba43` |

A separate Flutter replay on `5c2ac1a92ff31365b058f7941c761e2c3d97129f`
matched the committed app baseline on all 41 recordings. The fresh log
matched the input used for this experiment byte for byte. Core warned
within 2.5 m on 18 of 20 original approaches. The research reference
warned on 20 of 20. The fault schedules apply to the research comparison.

```powershell
flutter test --no-pub --dart-define=BAGDAR_APP_REPLAY_OUTPUT=output/motion-history/core.jsonl tool/app_replay/app_replay_test.dart
if ($LASTEXITCODE -ne 0) { throw 'Core replay failed' }
python -B tool/app_replay/evaluate.py --log output/motion-history/core.jsonl --output output/motion-history/core-evaluation --check
```

## Evidence limits

The recordings supply camera poses without live tracking status. This
trial assumes poses remain available when simulated depth processing
fails. A live device could lose both. The existing side-check recording
still limits which low obstacles can receive a first-warning label.
The saved box positions include the [two disputed
estimates](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions).
The second trial was designed after inspecting development results.

No reserved recordings, physical phone, live ARKit or ARCore, audible
speech or supervised mobility evaluation were used. Core and walking
guidance are unchanged.

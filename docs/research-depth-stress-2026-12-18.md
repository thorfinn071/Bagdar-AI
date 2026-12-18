# Missing depth, processing delays and consecutive obstacles

**18 December 2026 · Offline Research tests · 41 development recordings**

Keep the [every-second-frame preview](research-depth-cadence-2026-12-18.md)
offline. In the irregular-delay simulation, sharing one worker between
ordinary checks and the preview lost the railing warning in **7 of 11
runs** and missed the angled box twice. Removing preview jobs from the
worker restored those warnings under the same injected delays. A separate
synthetic test showed how a second object can be mistaken for the first.

## What the recordings showed

The clean run reproduced all 10,547 selected depth samples, 3,543 ordinary
ticks and the previous candidate's per-recording warning counts and first
frames. It retained all 20 in-range approaches, seven early requests,
37 warnings and 17 neutral follow-ups. The fixed 20 ms control shifted
the first in-range request by exactly 20 ms on every approach.

Each schedule reuses all 41 recordings. The 940 approach trials below
come from just 20 distinct approaches. The railing is scored separately.
The same 12 empty and eight beside-object recordings produced no warnings
in any of the 47 schedules. No side direction was requested.

| Input schedule | Runs | Missed in range / approaches | Railing warned / runs | More than 250 ms later | Warning overlaps | Neutral follow-ups interrupted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Clean | 1 | 0/20 | 1/1 | 0 | 0 | 0 |
| Fixed 20 ms | 1 | 0/20 | 1/1 | 0 | 0 | 0 |
| Every tenth sample unavailable | 10 | 0/200 | 10/10 | 77 | 0 | 95 |
| 100 ms unavailable | 4 | 0/80 | 4/4 | 9 | 15 | 23 |
| 300 ms unavailable | 4 | 1/80 | 3/4 | 19 | 16 | 28 |
| 600 ms unavailable | 4 | 2/80 | 3/4 | 28 | 12 | 37 |
| 300 ms without any update | 4 | 1/80 | 3/4 | 19 | 16 | 19 |
| Irregular processing, 8–105 ms | 11 | 2/220 | 4/11 | 95 | 3 | 71 |
| 275 ms stalls | 4 | 1/80 | 3/4 | 20 | 16 | 29 |
| Irregular processing plus 300 ms unavailable | 4 | 3/80 | 1/4 | 42 | 7 | 31 |
| **Total** | **47** | **10/940** | **33/47** | **309** | **85** | **333** |

An in-range request uses a source frame within 2.5 m of the saved target.
Delay compares the first such request at simulated processing completion
with the clean candidate. Misses are excluded from the delay counts. The
largest observed delay was **3.342 s** on `third-test/12_cm_box_ahead.zip`,
where the request moved from frame 280 to 480. These measurements end at
a software request. No voice, speaker or human response was measured.

### Where the ten misses occurred

| Recording | Misses | What changed |
| --- | ---: | --- |
| `corridor_02/11cm_box_ahead_camera_to_right.zip` | 5 | No warning in one 600 ms gap, two irregular runs and two combined runs. The clean request was at frame 360, 1.19 m. |
| `second-test/chair_ahead.zip` | 1 | No warning in combined phase 1. The worker skipped frame 162, the clean request at 1.78 m. |
| `third-test/30_cm_box.zip` | 4 | A warning at frame 252 or 270 remained, 2.62–2.65 m away. The later in-range request was lost in phase 3 of both 300 ms gap tests, the 600 ms gap and the stall test. |

All ten were also missing from the ordinary sequence on the **same
admitted inputs**. The preview did not delete those requests. The set
of inputs reaching that sequence matters. In irregular phase 2 the worker
skipped frame 360 on the angled box. In phase 8 it processed frame 360,
but the sequence still did not issue a warning.

### How much did the extra work matter?

The comparison below repeats the same delay assignments on the original
sample indices. The ordinary-only worker leaves every intermediate job
out of its schedule. It has the same processing cost on each ordinary
tick that reaches it. This isolates competition for the worker in the
simulation. It does not estimate actual phone processing costs.

| Irregular delays across 11 runs | Shared worker | Ordinary checks only |
| --- | ---: | ---: |
| Ordinary ticks skipped | 19,664/38,973 | 3,150/38,973 |
| In-range warnings | 218/220 | 220/220 |
| First in-range request at least 1.5 m away | 174/220 | 198/220 |
| Railing warnings | 4/11 | 11/11 |
| Neutral follow-ups interrupted | 71 | 9 |

With delays and missing depth together, ordinary checks alone recovered
all three in-range misses and two of three lost railing warnings. Under
275 ms stalls, both schedules still missed the 30 cm box once and the
railing once. Removing the preview also gives up its seven earlier clean
requests.

### Why gaps caused interruptions

- The preview needs at least 400 ms of pose history before pairing and
  another 200 ms of stable evidence. An unavailable observation resets
  that history. With every tenth sample unavailable, the seven clean
  early warnings disappeared in all ten offsets.
- A break after an early request can also break the match to the ordinary
  request. The ordinary warning is then kept. Across all 47 schedules
  the candidate issued 111 additional warnings relative to the ordinary
  sequence on the same worker. In 85 instances a warning started within
  1.5 s of the preceding warning. These are potential audio overlaps.
- Of 1,087 neutral follow-ups, 333 were replaced by a warning, 486 had
  enough time to finish and 268 ran into the end of the recording. Of
  the 333 replacements, 192 follow-ups began on an unavailable tick.
  The [speech sequence](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckSequence.kt)
  releases the hold when the range disappears. Reporting missing depth
  for 300 ms gave 28 interruptions. Sending no update for the same
  intervals gave 19.
- None of the 793 expired results in the four shared-worker stall runs
  supplied a warning. A boundary test accepted a confirmed result aged
  249.999 ms and rejected it at 250 ms and 250.001 ms. Missing or stale
  input never establishes that the path is clear.

## Two consecutive obstacles

The development manifest provides one scored target per approach.
**71 synthetic sequences** exercise confirmation and speech at 100 ms
intervals. They supply scripted low patches directly to the Kotlin
classes. They bypass pixel extraction. Only the scorer knows the target
change time. A distinct second warning means a request while the second
patch is presented. It says nothing about whether a person recognized
a new obstacle.

### One patch replaces another during the preview

The preview warned at 0.8 s. The selected patch moved laterally at
1.2 s. Ordinary confirmation produced a request at 1.6 s. The test
varied centre separation and removed one sample just before the switch.

| Centre shift | Continuous | One explicit missing sample | One skipped sample |
| --- | --- | --- | --- |
| 0 cm, same-object control | Combined | Repeated | Combined |
| 15 or 19 cm, distinct labels | Suppressed | Preserved | Suppressed |
| 21 or 30 cm, distinct labels | Preserved | Preserved | Preserved |

An explicit missing sample breaks the match. One skipped tick leaves a
200 ms interval, within the 250 ms continuity limit. All preserved second
requests here started before the simulated first phrase would finish.

Nine further scripts included a pause. For a 15 cm shift the second
request disappeared at 1,999,999 µs after the preview and was retained at
2,000,000 and 2,000,001 µs. The same-object control behaved identically.
A 21 cm shift kept the request at all three times. Extending the duplicate
timer alone would also suppress more distinct-object cases.

### Two objects after the first ordinary warning

In 44 stationary scripts the first low object was at 1.65 m. A second
patch remained visible for 26 samples. The ordinary sequence and candidate
agreed throughout.

- At **1.30 m** only 8 of 22 scripts produced a separate second request.
  With no gap between objects the existing warning remained active.
  Eleven samples of observed absence span 1 s and allowed the sequence
  to reset. Eleven missing samples or skipped ticks did not. The latter
  cases needed a 2 s interval between confirmed observations.
- At **0.95 m** all 22 persistent second patches received a warning.
  With immediate replacement, the second patch appeared at 0.6 s and the
  request waited until 1.6 s, when the simulated first warning ended.
- Three brief 0.95 m patches tested that wait. The four- and eight-sample
  cases disappeared before another request. The twelve-sample case
  received one at 1.6 s.

## How to reproduce and interpret the tests

Follow the [desktop instructions](../tool/app_replay/README.md#missing-depth-processing-delays-and-consecutive-obstacles).
The [driver](../tool/app_replay/DepthStress.java) recomputes depth from
the development archives. Each schedule has independent confirmation,
motion, speech and reminder state. The camera and fusion cues are frozen
at their original source timestamps. A skipped ordinary tick loses its
cue. The experiment does not rerun the entire camera pipeline under load.

The [scheduler](../tool/app_replay/stress_depth.py) uses the recorded
timestamps. One worker starts immediately when free, drops arrivals while
busy and never queues old samples. No separate Android polling interval
is added. The preview checks every second source frame and the ordinary
sequence every sixth. Source time governs matching and duplicate expiry.
Speech durations are 1.5 s. Requests after the common clip end are excluded.

- All ten offsets of a single unavailable sample per ten were tested.
- Repeating gaps start every 2 s at offsets of 0, 0.5, 1 or 1.5 s.
  Explicit errors reach the detector. Silent gaps have no update.
- Irregular processing cycles through 8, 20, 55, 14, 105, 12, 30, 18,
  75, 15 and 25 ms on source indices. All eleven rotations were tested.
  The combined experiment pairs the four gap offsets with rotations 0–3.
- A stall costs 275 ms for an admitted sample in the first 100 ms of each
  two-second period. Other samples cost 12 ms. The ordinary-only comparison
  has 20 schedules covering clean, irregular, stall and combined conditions.

## Next checks

1. Reserve processing time for ordinary warnings. Test whether a preview
   can run opportunistically without losing an ordinary detection.
2. Keep a second object's evidence separate from a reminder. Include
   a brief nearer object while the first warning is still speaking.
3. Test whether delaying a neutral follow-up during depth loss reduces
   interruptions, and count the useful follow-ups that would be lost.

Keep the live defaults unchanged. Independent two-object recordings,
actual ARCore processing delays and audible speech timings are still
needed before drawing conclusions about device behaviour.

The replay test suite passed 162 tests, including the JVM cases. Two
runs reproduced the same recorded worker trace and request CSV. The local
summary includes source and result hashes.

- `requests.csv` SHA-256 `2ebf6efa1b94b5658fa98ed781a16c440de148cb5cdc4794058b24b577620d64`
- `pairs.csv` SHA-256 `2610cae19db16d545355ade9577940afb24be9d84160501b05c9b35dc3ffae4e`

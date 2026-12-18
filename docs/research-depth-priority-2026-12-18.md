# Giving ordinary obstacle detection priority

**18 December 2026 · Offline Android Research replay · 41 development recordings**

The 2 m detector kept exactly the same inputs and request times as it
had when running alone. The separate 2.5 m preview could be busy, stale
or superseded without blocking an ordinary request. This held across
166,521 scheduled ordinary ticks in 47 simulated schedules.

Under irregular processing delays, ordinary detection recovered both
missed approaches and all seven lost railing warnings. **Keep the preview
silent.** It can still suggest earlier warnings, but letting it change
speech would reintroduce overlapping warnings and the risk of merging
distinct objects. The live app continues to use its existing settings.

## What changed

The [admission policy](../android/app/src/research/kotlin/com/example/bagdar/capture/DepthWorkPriority.kt)
keeps one job slot for ordinary work and one for optional work. A single
owner handles arrivals and completions. No backlog accumulates.

- Ordinary admission depends on its own slot and source clock. It never
  checks the preview slot. A new ordinary job invalidates any older preview.
- A preview can use the same source sample as an admitted ordinary job.
  A different sample cannot start a preview while ordinary work is busy.
- A superseded preview still occupies its slot until completion. Its
  result is discarded. A callback cannot free a newer job's slot.
  Results aged 250 ms or more cannot publish evidence.
- Ordinary confirmation and speech run before extended geometry in the
  [desktop driver](../tool/app_replay/DepthStress.java). Only ordinary
  requests feed the primary output. The proposed preview and duplicate
  filter run separately so they cannot delay or delete an ordinary cue.

The [clock simulation](../tool/app_replay/DepthPrioritySchedule.java)
submits work as each source timestamp arrives. A job that finishes
exactly at an arrival completes first. The scheduler does not inspect
future frame times or target labels. Each worker pays the original
simulated cost for the same source index. In particular, a discarded
preview does not free its slot early.

## Recorded results

The [earlier stress study](research-depth-stress-2026-12-18.md) used
a single worker for both checks. The tables compare that candidate,
including its experimental early speech, with the priority run's
ordinary output. The same 20 target approaches, 12 empty scenes, eight
beside-object scenes and one railing were repeated in every schedule.
The counts below do not represent independent walks.

| Measure across 47 schedules | Shared worker | Ordinary priority |
| --- | ---: | ---: |
| Skipped ordinary ticks, including silent gaps | 29,471 / 166,521 | 7,552 / 166,521 |
| Missed requests within 2.5 m | 10 / 940 | 5 / 940 |
| First in-range request at 1.5 m or farther | 803 / 940 | 836 / 940 |
| Railing warned | 33 / 47 | 42 / 47 |
| Empty or beside-object scenes with a warning | 0 / 940 | 0 / 940 |
| Neutral follow-ups cut off by another warning | 333 | 266 |
| Warning requests less than 1.5 s apart | 85 | 0 |
| More than 250 ms later than the clean early-warning candidate | 309 | 382 |

The last row uses the previous **clean preview** reference. It counts
only trials that still had an in-range warning. Keeping the preview
silent costs time on some approaches. The comparison below separates
this effect from scheduling.

### Isolating scheduling from speech

For the 930 approach trials with an in-range warning in both runs,
compare the priority result with the earlier worker's **ordinary**
request before any preview changes. Priority moved 189 earlier and
left 741 unchanged. None moved later. Five additional in-range requests
were recovered. No previously warned approach lost its in-range request.

Against the earlier worker's **merged** warning output on those same
930 trials, priority moved 138 requests earlier, 192 later and left
600 unchanged. On clean input, the optional check still proposed all
seven earlier requests, by 0.70 to 1.97 s. These proposals were recorded
separately. The ordinary detector still issued its original warnings.

### Irregular processing delays

The 11 rotations of the 8–105 ms processing pattern caused the greatest
competition for the worker. A busy preview no longer displaced the next
ordinary tick. The remaining 3,150 skipped ordinary ticks occurred even
with the ordinary detector running alone.

| Measure | Shared worker | Ordinary priority |
| --- | ---: | ---: |
| Skipped ordinary ticks | 19,664 / 38,973 | 3,150 / 38,973 |
| Approaches warned within 2.5 m | 218 / 220 | 220 / 220 |
| First in-range request at least 1.5 m away | 174 / 220 | 198 / 220 |
| Railing warned | 4 / 11 | 11 / 11 |
| Interrupted neutral follow-ups | 71 | 9 |

The irregular schedule superseded 16,514 preview jobs before they
finished. No early proposal survived the confirmation requirements
under this pattern. With irregular delays and 300 ms gaps together,
priority recovered all three missed approaches and two lost railing
warnings. One railing warning was still missing in that combined test.

## Remaining failures

- The angled 11 cm box lost its in-range warning once during a 600 ms
  outage. The 30 cm box lost its in-range warning four times during
  gaps and stalls. It still had an earlier request outside the scoring
  range. The five remaining railing misses also involved gaps or stalls.
- The ordinary sequence still had 266 interrupted neutral follow-ups.
  Of those, 198 began on an unavailable observation. Delaying the
  neutral message during missing depth is worth testing separately.
- The diagnostic preview proposed 121 early requests. Applying the
  previous merge rule would have added 89 warnings and caused 75
  potential warning overlaps. The previous two-object cases remain
  relevant. This change does not identify whether a nearby patch is a
  second obstacle.

## Verification and limits

The [replay](../tool/app_replay/replay_depth_priority.py) compares
independent ordinary-only and priority admissions for every source
tick. It checks the complete ordinary detector output and all speech
events in each of 1,927 recording and schedule combinations. For 20
schedules it also checks exact ordinary request frames and completion
times against the saved independent runs. A fresh run reproduced all
four previous stress CSV hashes, including the 71 scripted cases.

A JVM test held the preview worker on a latch while nine ordinary jobs
finished, then rejected the late preview. Additional tests cover
simultaneous completion, a one-microsecond overrun, stale results,
duplicate callbacks and randomized arrival times. The Android Research
suite passed 102 tests and the Python replay suite passed 170 tests.

The measurements are simulated decision times. They do not include
phone CPU or memory contention, copying actual sensor buffers, battery
use, thermal throttling or audible speech. The live camera worker has
no extended preview. Before any live integration, measure ordinary
latency and missed frames on hardware with the optional work disabled
and enabled in silent mode. Keep ARCore camera ownership on one worker.

Follow the [reproduction steps](../tool/app_replay/README.md#ordinary-depth-priority).
The local summary records source hashes and these result hashes.

- `runs.csv` SHA-256 `ed1683a0f7949c1f11e9c776eea7b6f58e8fa2d5582435fcd88cced64c704309`
- `walks.csv` SHA-256 `fb55200e555667b1afff9a959c56dfb6d4da94a40d7ea2da9f3c7edb21f11ae9`
- `requests.csv` SHA-256 `4854de924527c546f7ca1586d0c6fc582c26dc7e0239ea137693b29899e27822`

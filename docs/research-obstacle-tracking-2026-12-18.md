# Recognizing a second low obstacle

**18 December 2026 · Offline Research replay · 41 development recordings**

The tracker recognized **53 of 65 scripted changes** and **all six
scripted repeats**. It left 12 changes unresolved after long gaps.
Ordinary warnings were unchanged, including the 12 after those gaps.
The tracker runs silently in the desktop replay. The live app, Core
and speech policy are unchanged.

## Why identity matters

In the [consecutive obstacle tests](research-depth-stress-2026-12-18.md#two-consecutive-obstacles),
the previous preview experiment treated centres within 20 cm as a
possible repeat. It would have hidden five ordinary warnings about a
different scripted object. The new tracker identified all five changes.
The ordinary detector already has priority and still delivers those
requests independently.

| Script | Different objects | Recognized change | Unresolved | Repeats recognized |
| --- | ---: | ---: | ---: | ---: |
| Lateral switch after a preview | 12 | 12 | 0 | 3/3 |
| Two-second preview expiry boundary | 6 | 6 | 0 | 3/3 |
| Second sustained low obstacle | 44 | 32 | 12 | — |
| Brief second obstacle | 3 | 3 | 0 | — |
| Total | 65 | 53 | 12 | 6/6 |

Each recognized switch took two observations, 100 ms apart in these
scripts. After 18 or 20 gap ticks, the previous track expired by the
time the second surface was confirmed. A fresh number after expiry
cannot establish that the object changed. No change was classified as
a repeat. None of the 71 scripts produced an extra switch.

These scripts provide a selected centre and a camera pose. They omit
physical widths and pixel noise. The 15 and 19 cm results apply to
separated points. They do not establish a minimum distance at which
the camera can distinguish two real objects. A separate Kotlin test
projects two box faces into synthetic depth frames, moves the camera
past the nearer face and back, and checks the sequence of IDs 1, 2, 1.

## How the tracker works

[LiveDepthLane](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveDepthLane.kt)
can report the horizontal bounds of the measured cells in its selected
low component. This keeps a shift of the visible centre on a broad
surface from automatically creating another ID. The
[tracker](../android/app/src/research/kotlin/com/example/bagdar/capture/ObstacleTracker.kt)
uses world coordinates and retains up to eight recent tracks per replay.
It covers the selected low surface only. Taller returns continue through
ordinary detection without receiving these IDs.

- A match must be unique, within 5 cm of the original bounds and less
  than 10 cm from the most recent bounds. Overlap gives a gap of zero.
  A patch spanning multiple matches or falling between the thresholds
  is ambiguous.
- A new object requires at least 10 cm of separation from both bounds
  of every recent track. A first observation, switch or reacquisition
  needs consistent evidence spanning at least 50 ms and under 250 ms.
- Skipped samples supply no evidence. Missing or stale depth breaks
  confirmation. A 250 ms source gap requires fresh confirmation.
  Two seconds without a match retires the ID. Unknown identity says
  nothing about whether the path is clear.
- The [driver](../tool/app_replay/DepthStress.java) finishes ordinary
  work before extracting tracking data. It takes at most one measurement
  per source time and uses an extended observation only when admitted.
  The tracker never receives the recording name, target or switch label.

The thresholds are development choices. Overlapping bounds can conceal
a switch. A different face of one object can also appear disjoint.
There is no persistent map or simultaneous tracking of every object.

## What the recordings establish

The [replay](../tool/app_replay/replay_obstacle_tracking.py) repeated
47 timing schedules on the same 41 recordings. The detector trace after
removing tracking fields matched the [previous run](research-depth-priority-2026-12-18.md)
byte for byte. All three priority report hashes matched across 166,521
scheduled ordinary ticks and 1,927 recording and schedule pairs.

- The seven clean preview proposals and all 121 proposals across the
  schedules matched the subsequent ordinary warning's ID. There were
  no confirmed switches on the recorded inputs. The manifest has no
  independent labels for two successive targets, so this cannot measure
  recognition accuracy on real switches.
- The ordinary stream made 1,723 warning requests. Of 1,022 with
  low-obstacle support, 117 had pending identity and ten had ambiguous
  identity. All went through. The other 701 requests had no tracked
  low support. Requiring a confirmed ID would put warnings at risk.
- Of 57 ambiguous clean samples, 50 came from
  `third-test/12_cm_box_ahead.zip`. Review the changing visible face
  there against independent object outlines before adjusting thresholds.

## The remaining speech problem

In 14 sustained and two brief cases, the tracker recognized a separate
obstacle and the ordinary detector had supporting evidence, but there
was no second ordinary warning while the object was present. In the
brief cases the second object was confirmed at 0.7 s. The first phrase
was scheduled to finish at 1.6 s. Across all 53 recognized switches,
29 had ordinary support during the simulated first 1.5 s phrase.

Next, compare interruption and waiting with a freshness check at the
moment speech can start. Count missed brief objects and unnecessary
interruptions separately. Obtain independent two-object and single-object
recordings, including partial occlusion and returns to the first object.
Actual phone processing, audible timing and walking safety remain untested.

[Reproduction instructions](../tool/app_replay/README.md#low-obstacle-tracking)
cover the inputs and outputs. The Android Research suite passed 111 tests
and the Python replay suite passed 176. Two runs produced the same
tracking trace SHA-256
`29c9a7aa1bc69d19efa75a97611d2a8994e051a59e02c26004a459a28452f01e`.

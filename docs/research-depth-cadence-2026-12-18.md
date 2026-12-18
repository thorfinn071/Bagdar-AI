# Depth sampling rates and warning timing

**18 December 2026 · Offline Research replay · 41 development recordings**

Checking every second depth frame is worth testing further. When the
check started at frame zero, seven of 20 approaches had an earlier first
in-range warning than in the [December 17 preview](research-approach-speed-2026-12-17.md).
The other 13 were unchanged. Two slow approaches gained **1.23 and 1.97 s**.
The other five gains were **33 to 133 ms**. Shifting the start by one frame
gave five earlier requests and two about 17 ms later.

This result combines three changes. The detector checked depth more often,
adjusted its minimum movement for elapsed time and omitted the predicted
time threshold. Increasing the frequency alone had a smaller effect.
Keep the changes offline. The live app still uses its existing settings.

## What changed when only frequency increased

The ordinary warning, side check and reminder logic continued to run at
the original times. Only the separate low-obstacle check out to 2.5 m
received more depth frames. The table uses the original motion rule,
the two-second threshold for reaching 1.5 m and a start at frame zero.

| Depth frames used | Typical rate in 35 / 6 recordings | Samples | Earlier than ordinary 2 m detector | Earlier / later than previous preview |
| --- | ---: | ---: | ---: | ---: |
| Every sixth, previous preview | 10 / 5 Hz | 3,543 | 5/20 | 0 / 0 |
| Every third | 20 / 10 Hz | 7,045 | 5/20 | 1 / 2 |
| Every second | 30 / 15 Hz | 10,547 | 5/20 | 3 / 0 |
| Every frame | 60 / 30 Hz | 21,053 | 1/20 | 0 / 5 |

The original estimator requires more than 1 cm of forward movement on
the latest step. At 0.5 m/s a phone moves about 8 mm in 16.7 ms. In the
every-frame replay this check and the other progress conditions rejected
8,623 samples. Only 2,622 samples produced a usable speed estimate.

The optional [elapsed-time adjustment](../android/app/src/research/kotlin/com/example/bagdar/capture/ApproachSpeedTrial.kt)
requires movement above 0.1 m/s times the sample interval, capped at
1 cm. The 15 cm total progress requirement, turn checks, fresh depth,
matched patch and minimum 200 ms confirmation span remain in force.
Progress rejections fell to 703 and usable speed estimates rose to
10,542 on the same every-frame data. The adjustment can admit smaller
pose changes. Its behaviour under real phone jitter remains unverified.

## Separating movement checks and the time threshold

Each cell counts approaches warned earlier than the ordinary 2 m detector.
All comparisons use the same 20 approaches. Removing the time threshold
still requires valid forward movement, depth and repeated confirmation.

| Depth frames | Original step, timed | Original step, no time limit | Adjusted step, timed | Adjusted step, no time limit |
| --- | ---: | ---: | ---: | ---: |
| Every sixth | 5 | 5 | 5 | 5 |
| Every third | 5 | 7 | 5 | 7 |
| Every second | 5 | 5 | 5 | 7 |
| Every frame | 1 | 1 | 5 | 7, one extra warning |

At every third frame, dropping the time threshold alone helped two slow
approaches. At every second frame, those gains required the adjusted
movement check as well. The time threshold made no difference on the
original frame-zero schedule. That finding does not extend to denser
schedules.

## Warnings, reminders and speech

All 16 combinations of sampling rate, step rule and time threshold
were checked at 176 simulated speech-duration pairs starting at frame
zero. The 2,816 comparisons reuse the same recordings. A separate check
at 1.5 s per phrase covered all possible starting offsets, giving 48
combinations including the original starts.

- All 20 approaches retained an in-range warning. The 12 empty recordings
  and eight beside-object recordings had no warnings. The railing still
  triggered a warning. The controls cover only 101.30 s and 77.72 s.
- The every-second-frame candidate preserved all reminder frames and
  the previous 37 or 38 warning requests per speech setting. No warning
  overlap, follow-up replacement or cancellation occurred. With 1.5 s
  per phrase, 11 follow-ups had time to finish and six recordings ended
  too soon to tell.
- The every-frame version with adjusted movement and no time threshold
  added one warning in all 176 comparisons. The other 15 combinations
  preserved the previous counts.

### Every second frame with adjusted movement and no time threshold

The table compares the first warning within 2.5 m of the saved position
with the previous preview. Times come from the recording clock. Frame
numbers refer to the original archive.

| Recording | Old → new frame | Earlier by | Old → new distance |
| --- | ---: | ---: | ---: |
| `corridor_02/11cm_box_ahead.zip` | 174 → 166 | 133 ms | 2.31 → 2.38 m |
| `corridor_02/11cm_box_ahead_slow_walk.zip` | 384 → 266 | 1,967 ms | 1.99 → 2.38 m |
| `corridor_02/11cm_box_ahead_stop_2m_before.zip` | 174 → 170 | 67 ms | 2.32 → 2.35 m |
| `corridor_03/box_ahead_slow_walk.zip` | 360 → 286 | 1,234 ms | 1.98 → 2.28 m |
| `corridor_07/ahead_1_12cm.zip` | 258 → 256 | 33 ms | 2.28 → 2.30 m |
| `corridor_07/ahead_2_12cm.zip` | 240 → 234 | 100 ms | 2.32 → 2.38 m |
| `third-test/12_cm_box_ahead.zip` | 282 → 280 | 33 ms | 2.22 → 2.23 m |

The two slow approaches had fitted speeds of 0.25 and 0.22 m/s at the
new request. A large time gain there corresponds to 39 and 29 cm of
additional distance. The median first distance across all 20 remained
1.93 m. The count at or beyond 1.5 m stayed at 18/20. The angled 11 cm
box and stationary chair still received their first in-range requests
at 1.19 m and 0.92 m. Nine of 20 had at least 1.5 s until the first
recorded sample below 1.5 m on both schedules. That interval includes
pauses.

One **raw first warning moved later**. In `third-test/20_cm_box.zip` the
preview at frame 198 lost support when intervening samples were included.
For example, the low patch was missing at frames 187, 188, 191 and 195.
The first warning reverted to frame 216, 300 ms later. Both requests
were outside 2.5 m of the [disputed saved point](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions).
The first in-range warning stayed at frame 396. An independent measurement
could change that assessment.

## Duplicate warning on the slow 11 cm approach

Using every frame with adjusted movement and no time threshold gave an
additional warning on `corridor_02/11cm_box_ahead_slow_walk.zip`. The
original warning was at frame 384. The duplicate rule only combines
requests separated by **less than two seconds** when the measured low
patch stays within 20 cm of the early position and the ordinary range
exceeds 1.15 m.

| Sampling | Preview frame | Interval until frame 384 | Ordinary request |
| --- | ---: | ---: | --- |
| Every third, start at 0 | 267 | 1,950.618 ms | Combined |
| Every second, start at 0 | 266 | 1,967.290 ms | Combined |
| Every second, start at 1 | 265 | 1,983.962 ms | Combined |
| Every frame | 264 | 2,000.634 ms | Repeated |

The full-rate patch stayed within 7.9 cm across all 121 samples from
264 to 384. The ordinary range was 1.94 m. The time limit expired by
0.634 ms. The every-second-frame margin was only 32.71 ms or 16.038 ms
depending on the starting frame. Keep the time limit unchanged until a
nearby second obstacle and loss of depth have been tested. Continuous
position agreement alone cannot establish identity.

## How much time is available at higher speeds?

The fastest fitted speed with paired low measurements on the adjusted
every-second-frame schedule was 0.71 m/s. For a separate calculation,
assume a straight approach at known constant speed and a perfect depth
return on every selected frame. Vary entry into the extra half metre
once per millisecond on each recorded clock, excluding the last second.
The second sample forms the first pair. Two more eligible samples and
at least 200 ms after that first pair are required.

| Schedule | Entries triggering before 2 m at 1.5 m/s | Median lead among those entries | Entries triggering before 2 m at 2 m/s |
| --- | ---: | ---: | ---: |
| Every sixth | 92,763 / 342,341 | 17 ms | 0 |
| Every third | 302,764 / 342,341 | 56 ms | 0 |
| Every second | 342,190 / 342,341 | 80 ms | 138,786 |
| Every frame | 342,308 / 342,341 | 106 ms | 312,561 |

The denominator counts hypothetical entry times on the same recordings.
These leads end at the 2 m boundary. Processing and audible speech would
take additional time. This calculation cannot establish warning performance
at faster walking speeds.

## Reproduction and scope

The [replay instructions](../tool/app_replay/README.md#recorded-depth-sampling-rates)
describe the inputs and local CSV files. The [depth driver](../tool/app_replay/DepthCadence.java)
reads 21,151 indexed samples from 41 development recordings. It maintains
independent histories for every starting offset. No extra camera detections
are invented between existing frames. The [scorer](../tool/app_replay/replay_depth_cadence.py)
ends each recording at its last original sample, excluding 98 trailing
frames from the comparisons. Saved target positions enter scoring only.
The ordinary and extended checks use the same pose and depth sources.
No independent holdout, device throughput, battery, thermal or audible
speech measurements were collected.

The original 3,543 sampled frames matched the saved depth states, ranges,
low-patch positions, fitted speeds and preview eligibility. All four
every-sixth-frame runs reproduced the original requests at the nominal
speech timing and the saved metrics across the 176 duration pairs.
The Android Research suite passed 98 tests and the replay suite passed
151 Python tests. The local summary records all hashes.

- `measurements.csv` SHA-256 `7ffc6f724538967b42f86596192eca77d06f2788d26089b7c827ee5716b4a9d5`
- `walks.csv` SHA-256 `c2b700813fccdb4f8f7c132844f8a42d432a1aeb0fc16f4da4c7d682ddf453bb`
- `sweep.csv` SHA-256 `8c35b71c1d82427a394ddae392b3bbab3e9c0a951a35a738a50eb31c0aa7260b`

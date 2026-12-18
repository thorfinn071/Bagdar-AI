# Why four box recordings interrupted the side message

**17 December 2026 · Offline Android Research replay · 41 development recordings**

The [previous timing study](research-speech-timing-2026-12-15.md) found
no interrupted phrases when the warning and follow-up each lasted 1.5 s.
Other durations exposed a problem. The system started “I can't tell which
side to check” when a repeat warning could arrive before the phrase ended.

An experimental wait prevented all **15 simulated cutoffs** in the original
12 timing combinations. It also withheld **five phrases that had time to
finish**. The rule stays off in live Research. Core is unchanged.

## What triggered the next warning

These results use the combined movement and pause experiment with the
previous selective hold and completion on reset. The same four recordings
appear in the two comparison streams. The counts below include only the
combined stream. Each row identifies a single recording reused at several
speech durations. Distances are measurements from the detector.

| Recording | Neutral request frame | Warning frame | Gap between requests | Warning trigger | Cutoffs across 12 combinations |
| --- | ---: | ---: | ---: | --- | ---: |
| `corridor_02/11cm_box_ahead_stop_2m_before.zip` | 300 | 396 | 1.601 s | Confirmation returned after 2.401 s at 1.39 m | 2 |
| `third-test/12_cm_box_ahead.zip` | 420 | 492 | 1.200 s | Range reached 0.93 m | 3 |
| `third-test/20_cm_box.zip` | 282, 306 or 336 | 396 | 1.901, 1.500 or 1.000 s | Confirmation returned after 2.401 s at 1.36 m | 7 |
| `third-test/30_cm_box.zip` | 276 | 360 | 1.400 s | Confirmation returned after 2.201 s at 1.15 m | 3 |

**Twelve cutoffs came from the two-second renewal rule.** A range was
still visible, but the warning sequence had stopped receiving confirmed
obstacle observations. Some evidence is allowed only to start an episode.
It cannot refresh the confirmation timer during that episode. When the
next accepted observation arrived after two seconds, it triggered another
warning even though the range was above one metre.

The previous hold watched for more than 5 cm of approach in a 400 ms
window. In these three recordings the maximum range in that window was
only 0.7–2.7 cm above the range at the neutral request. The hold let the
phrase begin. The previous check for enough speech time applied only when
that approach threshold had already been crossed.

**Three cutoffs came from the one-metre rule.** In the 12 cm recording,
frames 408 and 414 had no usable range. At frame 420 only one range was
available in the new history. A trend could not be estimated. Confirmation
resumed before the warning at frame 492, when the obstacle was close.

**The 20 cm result is sensitive to rounding.** At 1.5 s per phrase, the
interval from frame 306 to 396 was 1,500,487 microseconds. The previous
phrase fit by just 0.487 ms. The replay scores unrounded timestamps.
A later neutral request at frame 486 still had room to finish in both runs.

## What changed in the experiment

The new [sequence option](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckSequence.kt)
looks only at information available at the current tick. It waits before
starting a neutral message when all four conditions hold.

1. The original warning started beyond 1.15 m, so a nearer warning remains possible.
2. The current reading has a fresh, finite range.
3. The last confirmation accepted by the sequence is at least 250 ms old.
4. Adding the expected phrase length to that gap reaches or exceeds two seconds.

The sequence checks again on subsequent ticks. Returning confirmation can
release the wait. A new warning always takes priority and gets its own
follow-up. The existing five-second expiry still applies. The option
does not hold a supported left or right check.

If range disappears, the old uncertainty response still applies. A
[synthetic test](../android/app/src/testResearch/kotlin/com/example/bagdar/capture/SideCheckSequenceTest.kt)
shows that a warning can still cut off a neutral phrase if confirmation
returns after that loss of range. Missing sensing gives no assurance
about the path.

## Costs and coverage

The replay paired each neutral message with its originating warning,
checked warning and side requests at every tick and counted recordings
that ended too early separately. The range of speech durations is
simulated. Each comparison reuses the same 3,543 samples.

| Combined stream | Previous rule | Experimental wait |
| --- | ---: | ---: |
| Cutoffs in the original 12 combinations | 15 | 0 |
| Full phrase interval available | 111 | 106 |
| Clip ended before the interval finished | 89 | 89 |
| Cancelled without a replacement | 0 | 0 |
| Neutral messages withheld by the new wait | 0 | 20 |

No warning or directional request moved. There were 37 or 38 warnings
per duration combination, depending on warning length. There were no
directional requests in these recordings. Supported side behavior was
checked separately in a unit test.

All 20 withheld requests were followed by a warning. The five that
could have finished had just **0.324–400.617 ms** to spare. In four of
those five cases the next warning had its own neutral follow-up with time
to finish. The 11 cm recording lost that opportunity at a 1 s warning
and 1.5 s follow-up. At 1.5 s for both phrases the wait reduced the
number of full intervals from 12 to 11, with no cutoff in either run.

### Wider timing check

We also varied the warning from 1 to 2 s and the follow-up from 1 to
2.5 s in 100 ms steps. The 176 combinations **include** the original
12. They reuse the same four problem recordings and the other 37
development recordings. They give no independent estimate of real-world
frequency.

| Combined stream across 176 combinations | Previous rule | Experimental wait |
| --- | ---: | ---: |
| Combinations with at least one cutoff | 144 | 0 |
| Cutoffs | 210 | 0 |
| Full phrase interval available | 1,587 | 1,518 |
| Clip ended early | 1,279 | 1,279 |

Of the 69 full intervals withheld in this wider comparison, 48 had under
250 ms to spare. Every retained request stayed on the same tick.

### What if playback takes longer than expected?

The sequence uses the simulated duration as its estimate. For a separate
check we held all request times fixed. Among the 157 retained follow-ups
with a later warning in the recording, the smallest remaining interval
was 300.448 ms. If every follow-up ran 250 ms longer, none would overlap
a later warning. An extra 500 ms would overlap eight warnings across the
176 settings. Two were in the 30 cm recording and six were in the slow
approaches in corridors 02 and 03. Recordings ending without another
warning cannot answer this question.

This measures spare time on the existing schedule. The next check is to
use [measured phone timings](physical-speech-timing-2026-12-15.md)
and vary actual playback time independently of the estimate during replay.
Preserve warning priority and check the feedback lost in the 11 cm case
before considering any live change.

## Verification

The [reproduction steps](../tool/app_replay/README.md#four-interrupted-box-recordings)
run the Research sequence and reconstruct the frozen December 15 controls.
Two runs produced identical comparison and event files. Android Research
passed 89 unit tests. The replay suite passed 131 Python tests.

- `comparison.csv` SHA-256 `4b78ccde38fa79edc982fff3a605dbcb639a9390ff581a38af806e8e3c10bef3`
- `followups.csv` SHA-256 `1a9d35ed4c70f6163c2b5d36a6b4d8be78b39771d57adb82bd8a83223d40435c`
- `sweep.csv` SHA-256 `d228942dbfe6227c4720d96a28eab40c1c8d53e3a0335d5971a2b14b4de4bd86`
- `sweep-followups.csv` SHA-256 `8b975450ffeeb4450d2434d618077299d0b9d68199f626f40e7e58742c278f5e`

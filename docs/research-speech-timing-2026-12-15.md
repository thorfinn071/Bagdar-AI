# Side-check speech timing and interrupted messages

**15 December 2026 · Android Research replay · 41 development recordings**

Three of the four extra messages after turns were interrupted by a
nearer obstacle warning. The fourth followed that warning. The
[existing hold](research-followup-hold-2026-12-15.md) already avoided
the first three. This experiment checks whether the hold can preserve
other useful feedback and whether a detector reset needs to cut off an
ongoing message. All changes remain off in the live voice test.

## What happened on the turns

The [turn experiment](research-turn-heading-2026-12-14.md) combined
movement estimates with a separate check for chairs during pauses.
At 1.5 seconds per simulated phrase, the new replay produced these
results for the four extra requests.

| Recording | Original follow-up frame | Next warning | Result |
| --- | ---: | --- | --- |
| corridor_05/90turn_chair_ahead(2) | 444 | Frame 504, 1.00 s later | Withheld |
| corridor_05/90turn_chair_ahead | 450 | Frame 480, 0.50 s later | Withheld |
| corridor_06/turn_chair | 396 | Frame 414, 0.30 s later | Withheld |
| corridor_06/turn_chair | 504 | None observed | Kept after the warning at 414 |

Frame 504 in corridor 06 was the only remaining opportunity to say
“I can't tell which side to check.” The recording ended 0.30 s later,
so completion is unknown. Neither silence nor this phrase indicates
that either side is clear.

## Paired replay at 1.5 seconds

The comparison uses the same 3,543 samples, support decisions and
Kotlin warning sequence. A replacement starts a new request while
the neutral follow-up is active. A cancellation stops it without
another request. The [earlier comparison](research-followup-hold-2026-12-15.md)
only counted replacements. The final two columns distinguish a full
simulated speech interval from a recording that ends early.

| Combined turn rule | Warnings | Neutral requests | Replaced | Cancelled | Time available | Clip ended early |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Immediate follow-up | 37 | 29 | 11 | 4 | 10 | 4 |
| Existing hold | 37 | 16 | 0 | 4 | 8 | 4 |
| Selective hold | 37 | 18 | 0 | 4 | 10 | 4 |
| Selective hold and finish on reset | 37 | 18 | 0 | 0 | 12 | 6 |

Every warning stayed on its original frame. The two restored requests
occurred on the slow approaches in corridor 02 at frame 474 and corridor
03 at frame 450. The next warning came 2.30 and 2.40 s later, respectively.
The four cancellations in this table are separate from the four extra
turn messages. Allowing an active phrase to finish left enough recorded
time in two cases. The other two recordings ended first.

## Decisions under test

- **Selective hold.** On the first follow-up tick, the
  [sequence](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckSequence.kt)
  checks whether an approaching obstacle leaves enough time for a
  phrase plus 250 ms. It requires at least three non-increasing ranges
  spanning 250–400 ms. Projecting the recent range change over that
  interval must leave the range above 1 m, and the existing two-second
  renewal timer must also leave enough time. If either test fails the
  original hold applies. Range changes can come from different objects.
- **Finish on reset.** After a second of observed absence, detection
  immediately rearms. Only a neutral message already in progress may
  continue. A new obstacle warning still interrupts it immediately.
  A directional cue still stops as soon as support is lost.

## Sensitivity to speech duration

The [timing replay](../tool/app_replay/replay_speech_timing.py) compared
four policies on three evidence streams with 12 warning and follow-up
duration pairs. Every policy reproduced the same warning and side request
ticks as its immediate comparison at the same durations. The number of
warnings can change when the warning duration itself changes.

The table counts neutral messages replaced by another request across
all 41 recordings for the combined turn rule with both options enabled.
There were no separate cancellations in these runs.

| Warning length | 1.0 s follow-up | 1.5 s | 2.0 s | 2.5 s |
| --- | ---: | ---: | ---: | ---: |
| 1.0 s | 0 | 2 | 4 | 4 |
| 1.5 s | 0 | 0 | 1 | 1 |
| 2.0 s | 0 | 1 | 1 | 1 |

None of the observed replacements involved the three chair turns.
Some other approaches still triggered a warning during the phrase.
The [17 December investigation](research-interruptions-2026-12-17.md)
traces those cutoffs to four box recordings and tests waiting during
gaps in confirmation.
These durations are test inputs. The replay cannot measure actual
speech, language-specific timing, user response or accessibility.
Keep the options offline. Use the [stationary Android speech test](physical-speech-timing-2026-12-15.md)
to measure the start, completion and interruption callbacks for the
existing phrases in English, Russian and Kazakh. The standalone APK
and report analyzer are ready. Physical testing remains pending.

## Verification

The Android Research suite passed 84 tests and the Python suite passed
126. The replay checks every nominal immediate and held request against
the frozen follow-up trace. See the [reproduction steps](../tool/app_replay/README.md#follow-up-speech-timing).

- `nominal.csv` SHA-256 `7c62b218e06c849aefbf3643f23283edae3e9d7efcb11c0843702aa53721de81`
- `counts.csv` SHA-256 `dcb93bcfa11d71ab4ff54c19a40557857ed3bf21fb1b209970b01732852f8a31`

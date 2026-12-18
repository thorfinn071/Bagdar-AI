# Holding the side-unknown follow-up while a nearer warning is armed

**15 December 2026 · Android Research replay · 41 development recordings**

The [turn experiment](research-turn-heading-2026-12-14.md) added four
requests for "I can't tell which side to check." A nearer "Stop. Obstacle
ahead." replaced three of them 0.3–1.0 s after they started. The fourth
was the ordinary follow-up after that nearer warning. The same cut-off
pattern already affected 8 of the 25 side-unknown requests in the
`first_low` control. A replay-only hold removed all 11 cut-off requests
from the experiment and all 8 from the control. Every warning request
stayed on the same tick. Keep the hold offline.

The [speech timing follow-up](research-speech-timing-2026-12-15.md)
also counts cancellations without replacement and clips that end before
the simulated phrase can finish. It tests 12 pairs of phrase durations.

## Paired results

Each row runs its own Kotlin Research sequence with simulated 1.5 s
utterances. A request is **cut off** when another request arrives before
its utterance ends. Distances are horizontal estimates to the saved
position at the first request within 2.5 m.

| Rule | In range | At ≥1.5 m | Median distance | Empty / 12 | Beside / 8 | Railing | Warnings | Side unknown | Cut off |
| --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |
| `first_low` control | 20/20 | 17/20 | 1.85 m | 0 | 0 | Yes | 37 | 25 | 8 |
| Control with hold | 20/20 | 17/20 | 1.85 m | 0 | 0 | Yes | 37 | 15 | 0 |
| Add confirmed movement | 20/20 | 18/20 | 1.88 m | 0 | 0 | Yes | 37 | 27 | 9 |
| Movement with hold | 20/20 | 18/20 | 1.88 m | 0 | 0 | Yes | 37 | 16 | 0 |
| Also check chairs after a pause | 20/20 | 18/20 | 1.92 m | 0 | 0 | Yes | 37 | 29 | 11 |
| Both with hold | 20/20 | 18/20 | 1.92 m | 0 | 0 | Yes | 37 | 16 | 0 |

### The four extra requests

| Recording | Side-unknown request | Replaced by | After | With the hold |
| --- | --- | --- | ---: | --- |
| corridor_05/90turn_chair_ahead(2) | frame 444, 1.35 m | Nearer warning, frame 504 | 1.00 s | Not requested |
| corridor_05/90turn_chair_ahead | frame 450, 1.27 m | Nearer warning, frame 480 | 0.50 s | Not requested |
| corridor_06/turn_chair | frame 396, 1.16 m | Nearer warning, frame 414 | 0.30 s | Not requested |
| corridor_06/turn_chair | frame 504, 0.85 m | Nothing | — | Unchanged |

The fourth request was not an interruption. After the nearer warning at
frame 414 the phone stayed within the side check's continuity limits
for 1.1 s, and the follow-up started when that warning ended. The
control's nearer warning came at frame 444. Its follow-up would have been
due at frame 534, after the recording ends at frame 522.

On corridor 06 the listener previously heard "Stop. Obstacle ahead,"
0.3 s of the side-unknown phrase, the warning again and then the
side-unknown phrase. With the hold the partial phrase is gone.

## How the hold works

[`SideCheckSequence`](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckSequence.kt)
has a new `holdUnknownWhileClosing` option. It is off by default. The
live voice test in `SideCheckVoice` uses the default and is unchanged.

When a warning finishes, the sequence normally requests its follow-up at
once. With the option on, a side-unknown follow-up waits while both of
these are true:

1. The warning started beyond 1.15 m. The existing rule then warns again
   at 1 m or closer.
2. The measured lane range fell by more than 5 cm within the last 400 ms.
   These values match the side check's 5 cm camera limit and 400 ms
   stability window.

The follow-up is requested on the first tick that fails either test.
Missing or stale depth, or a gap of 250 ms or more, clears the range
history, so it ends a hold instead of extending it. A new warning replaces
the pending follow-up and gets its own. The original five-second window
still applies. Left and right checks are never held, since they already
require a still camera.

The hold cannot move a warning. Every warning rule already preempts a
follow-up, and none reads the pending state.
The [replay](../tool/app_replay/replay_followups.py) checks this on every
tick of every stream and stops on any difference.

## What happened to the removed requests

A later warning arrived first in all 13 removed requests in the
experiment and all 10 in the control. None was only delayed or dropped.
In the experiment, 11 of those warnings were the nearer warning at a
native range of 0.93–1.00 m. The renewal or re-arm rules started the
other two, at 1.15 m (third-test/30_cm_box) and 1.39 m
(corridor_02/11cm_box_ahead_stop_2m_before).

Eleven removed requests had been cut off. The other two were on the slow
walks in corridors 02 and 03, where the nearer warning came 2.3 and 2.4 s
later and the phone was still approaching. Both recordings still request
a side-unknown follow-up after the nearer warning.

On four recordings the cut-off request had been the only side-unknown
request: both corridor 05 chair approaches, corridor_02/11cm_box_ahead
and corridor_07/ahead_2_12cm. With the hold none remains. Three of them
end 0.7–1.2 s after the nearer warning. On the fourth, neither stream
requested a follow-up after that warning.

## Limitations

- The 5 cm and 400 ms values were chosen on the recordings used to score
  them. In a preliminary check, 10 cm over 500 ms left four requests cut
  off. Some approaches closed by only 5–10 cm in 500 ms.
- People made these recordings without hearing any speech, so they did
  not stop after "Stop." The replay cannot show how quickly users stop,
  or how long they then wait for the follow-up.
- The lane range is the nearest return in the lane, not a tracked object.
  A nearer object entering the lane also counts as closing.
- Utterances are simulated at 1.5 s. Russian and Kazakh phrases are
  longer, and real speech timing is unmeasured. The cut-off counts depend
  on that duration.
- A follow-up cancelled with no new request is not counted as cut off.
- No physical device, audio, TalkBack or walking trial was used.

## Verification

- The Research Gradle unit suite passed 74 tests. Seven new sequence tests
  cover the hold until the nearer warning, release once the range settles,
  missing and stale depth, five-second expiry, a warning from 1.15 m or
  closer, and the unchanged default.
- The app-replay Python suite passed 122 tests, four of them new.
- With the new classes and driver, the sampled audit reproduced the frozen
  `sampled-control.csv` (`b18fdcfb…`) and `sampled-frames.csv`
  (`5be17c0a…`). The turn replay reproduced its `frames.csv`
  (`cea2d927…`), `directions.csv` (`30f24eeb…`) and `walks.csv`
  (`a3d35e7a…`).
- The follow-up replay checks each unchanged stream against the saved
  turn `frames.csv`. Two runs produced identical outputs. `frames.csv`
  SHA-256 `60bb15c72fc17e6726c9895afde15163b9578e4b9ff6a0aa4c1d62195e55498d`,
  `summary.json` SHA-256 `912c32a2b757c647bb52d84cc7145449c9ed78671f24431a531cc346598b2549`.
- The Dart chair and depth tests were not rerun. No Dart code changed.
  The turn replay ran the Dart pairing driver successfully.

See the [reproduction steps](../tool/app_replay/README.md#side-unknown-follow-up-hold).

## Next

Measure on a phone how quickly people stop after "Stop. Obstacle ahead."
and how long each phrase lasts in each language. Only then consider the
option for the stationary voice test. Core, the live Research worker and
walking guidance remain unchanged.

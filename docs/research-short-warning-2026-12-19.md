# Short warnings for consecutive obstacles

**19 December 2026 · Desktop replay and synthetic speech**

The best candidate for a listening test is the opening stop command
alone on a confirmed switch, with the original timing for follow-ups.
In the 500 ms simulation this removed five repeat requests caused by
shortening alone. It also let six of 12 third warnings start earlier.
The first warning, uncertain identities and ordinary near reminders
retain the full phrase. Live speech, Core and the phone timing app are
unchanged.

## What the samples sound like

The [renderer](../tool/app_replay/render_short_warning.py) used eSpeak NG
1.52.0 at 175 words per minute. The [listening page generator](../tool/app_replay/listen_short_warning.py)
pairs each language's two isolated clips with two three-warning sequences.
Open `output/side-check/short-warning/listen.html` locally after the
[reproduction steps](../tool/app_replay/README.md#short-warnings-for-consecutive-obstacles).
Listen while seated. These are artificial examples.

| Language | Full phrase | Full duration | Short command | Short duration |
| --- | --- | ---: | --- | ---: |
| English | Stop. Obstacle ahead. | 1,722 ms | Stop. | 441 ms |
| Russian | Стоп. Впереди препятствие. | 1,808 ms | Стоп. | 271 ms |
| Kazakh | Тоқтаңыз. Алда кедергі бар. | 1,977 ms | Тоқтаңыз. | 612 ms |

The durations include all PCM samples rounded up to whole milliseconds.
The sequence examples replace speech at 0.1, 0.7 and 1.7 seconds from
the beginning of the clip. The first phrase is interrupted in both
versions. The full second warning gets one second to play. All three
short commands fit in that interval. These files omit device startup
latency and acoustic output delays. The command alone gives no explicit
explanation of what changed.

## Why the follow-up clock matters

The [previous comparison](research-tracked-speech-2026-12-18.md) used
a 1.5 s warning, interrupted for a confirmed new low obstacle within
1 m. Farther switches waited for the current warning to finish. The
[trial](../android/app/src/research/kotlin/com/example/bagdar/capture/TrackedWarningTrial.kt)
still needs fresh ordinary support when a waiting cue starts.

For example, a second warning begins at 0.7 s. A 500 ms command ends
at 1.2 s. Starting a neutral follow-up then lets the original 1.6 s
request for the same nearby obstacle interrupt it. Keeping the original
follow-up time of 2.2 s avoids that restart on a continuous near match.
A different confirmed obstacle can use the silence. A loss of support,
ambiguous ID or newly reached near threshold still preserves the
ordinary warning.

| 47 original two-obstacle scripts | Second requests in time | Extra requests in second window | First warnings interrupted | Neutral interruptions |
| --- | ---: | ---: | ---: | ---: |
| Full warning | 47 | 0 | 10 | 8 |
| Shorten to 500 ms and advance follow-ups | 47 | 5 | 10 | 13 |
| Shorten to 500 ms and keep follow-up timing | 47 | 0 | 10 | 8 |

Only 35 switches had a sufficiently recent previous ID for a short
command. The other 12 received full warnings. Using each language's
rendered durations instead, shortening alone introduced seven extra
requests in English, ten in Russian and seven in Kazakh. Keeping the
follow-up timing removed those extra requests in each comparison.

## Interruptions after the second warning

In 12 additional scripts the second obstacle is 0.95 m away. The
third appears at a different lateral position, either 0.95 or 1.30 m
away. Confirmation follows the second by 0.4–1.4 s. The table keeps
the first phrase at 1.5 s and the original follow-up timing.

| Second duration | Second warnings interrupted by third out of 12 | Second warnings interrupted by near reminder out of five approaches |
| --- | ---: | ---: |
| Full 1,500 ms | 6 | 4 |
| 1,000 ms | 3 | 3 |
| 750 ms | 2 | 3 |
| 500 ms | 1 | 2 |
| 300 ms | 0 | 1 |

With the 500 ms cue the six farther third requests moved earlier by
100–1,000 ms. The six nearer ones retained their original request times.
The five approach scripts preserved every near reminder. A reminder
100 ms after the second warning still clips it, even with the 300 ms
cue. The 300 ms assumption is shorter than the English and Kazakh
desktop samples.

## What remains open

- In the fixed 1.5 s comparison, 26 of 60 switches around the 1 m
  threshold still went unannounced. Shortening the second phrase
  cannot help if the first never yields. All 15 repeated-object
  controls avoided an extra warning.
- The fixed 500 ms trial reproduced the full previous recording trace
  across 41 development recordings and 47 timing schedules, including
  1,723 warnings and 1,042 neutral requests. No independently labelled
  consecutive objects are available there. The switch results are
  synthetic.
- The Android Research suite passed 129 tests and the Python replay
  suite passed 188. The listening page's 12 players started in a muted
  browser test. No human comprehension or physical playback test was run.

Next, test recognition of the shortened command after an interrupted
first phrase on a stationary phone, including the 100 ms conflict.
The [short warning phone test](physical-short-warning-2026-12-19.md)
now includes that comparison and the three-warning listening example.
Collect independent labels for multiple objects and repeat views
before considering live use.

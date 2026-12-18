# Speech for a second obstacle

**18 December 2026 · Offline Research replay**

A confirmed second obstacle can trigger a new request while the first
warning is playing. Allowing that interruption within 1 m recovered all
16 missing requests from the [tracking study](research-obstacle-tracking-2026-12-18.md).
But this rule missed 26 of 60 switches in a separate test around 1 m.
**Keep the live app unchanged.** Neither distance alone nor interrupting
every time has enough evidence for live use.

## What happened to the 16 missing requests

The original 71 scripts include 44 sustained second obstacles and three
brief ones with an ordinary first warning. The other 24 test an optional
preview before ordinary detection. That preview stays silent here.

At 1.5 seconds per phrase the 47 two-obstacle scripts produced these
results. A second request counts only while the second object is present.

| Policy | Second warnings requested | First warnings cut short | Neutral follow-ups cut short |
| --- | ---: | ---: | ---: |
| Original sequence | 31/47 | 0 | 6 |
| Wait for the first warning to finish | 45/47 | 0 | 8 |
| Interrupt at or within 1 m, wait otherwise | 47/47 | 10 | 8 |
| Interrupt for any confirmed switch | 47/47 | 17 | 8 |

Waiting recovered the 14 sustained cases at 1.30 m. The two short
0.95 m obstacles disappeared before the first phrase ended. Both
interrupting policies requested their warnings at 0.7 s, when the
first phrase had played for 0.6 s. The 1 m policy also moved eight
existing near warnings earlier. No second window received two requests
and no warning started after that window in these 47 scripts.

The two additional neutral interruptions occurred after 11 or 17
explicitly missing depth ticks before a 1.30 m object. A neutral
follow-up began while depth was absent. A confirmed new obstacle then
took priority. The experiment preserves that priority.

With a 1.0 s warning the original sequence missed 15 of 47, waiting
missed one, and both interrupting policies missed zero. The 1 m policy
cut seven warnings short and immediate interruption cut 11. At 2.0 s,
the corresponding misses were 18, three, zero and zero. The interruption
counts rose to 16 and 29. Follow-ups lasted 1.5 s in every run.

## Where the one-metre rule breaks down

The distance test holds the first warning at 1.5 s. It combines four
second ranges (0.95, 1.00, 1.01 and 1.30 m), three visibility windows
(0.4, 0.8 and 1.2 s) and five delivery patterns. The latter include
regular inputs, uneven processing, missing depth, skipped frames and a
250 ms stale result. Losses are placed around the end of the first phrase.

| Policy | Second requests out of 60 | First warnings cut short |
| --- | ---: | ---: |
| Original | 4 | 0 |
| Wait | 8 | 0 |
| Interrupt within 1 m | 34 | 30 |
| Interrupt on every switch | 60 | 60 |

The 1 m rule covered all 30 cases up to the threshold and only four of
30 beyond it. A one-centimetre difference could change the decision.
None of the 15 additional single-object controls restarted the warning.
The scripts overlap with some original conditions. Their counts should
be kept separate.

Moving the second onset across the end of speech produced 28 more
comparisons. The 1 m policy missed three brief 1.30 m objects that
disappeared by 1.6 s. Waiting missed six, immediate interruption missed
none. Five separate simulated approaches tested a second object first
seen at 1.30 m and then approached to 1 m. The trial preserves the
original near reminder in all five. In one case the second warning
started at 1.6 s and the reminder at 1.7 s. A 100 ms gap between requests
could make the first words hard to hear.

## What is protected

The [Kotlin trial](../android/app/src/research/kotlin/com/example/bagdar/capture/TrackedWarningTrial.kt)
receives the ordinary worker's current reading and a track built solely
from ordinary measurements. It has no access to script labels or future
frames. A switch needs a confirmed new ID, a recent previously warned
ID, and ordinary low-obstacle support. Returning to an old ID or starting
over after expiry does not authorize a switch.

A waiting trial remembers only the ID and checks fresh, matching support
again before speaking. Ambiguous, stale, unsupported or discontinuous
evidence cancels the pending request. A result aged 250 ms is already
stale. A new warning starts its own episode. An ordinary warning can be
covered by an earlier request only while that same near warning is still
playing with continuous support. A new near escalation takes priority.

On 41 development recordings across 47 schedules, all three alternatives
matched the existing speech events on 158,969 processed ordinary ticks.
There were 1,723 warning and 1,042 neutral requests within clip bounds.
The reconstructed detector and tracker trace matched its prior SHA-256.
These recordings do not supply independent labels for consecutive
objects. They check for regressions, and the scripted switches test the
new behavior.

The [reproduction instructions](../tool/app_replay/README.md#speech-for-a-second-obstacle)
include the reports. All 122 Android Research and 182 Python replay tests
passed. The full replay trace SHA-256 was
`d860c11f3de71119eda735e899e1b60b8857984df8c2f631f13a50d50c619c37`.

## Next experiment

Compare a shorter second cue with restarting the full warning. Include
the 100 ms reminder conflict and the brief 1.01 m and 1.30 m cases.
Measure actual speech and clipping in English, Russian and Kazakh on
a stationary device. Obtain independent labels for switches, repeat
views and partial occlusion. Simulated request timing cannot establish
which words a listener heard or whether a walking warning was timely.

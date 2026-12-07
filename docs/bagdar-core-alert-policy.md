# Alert arbitration policy

Date: 2026-09-12  
Owner: `AlertManager` + `AlertFilter`. Detectors must not call TTS.

Everything Bagdar says apart from obstacle alerts (status, prompts, system
messages, scene description, SOS) follows `bagdar-speech-policy.md`.

## Lanes (high to low)

1. Emergency countdown / SOS instruction
2. Imminent collision or drop
3. System unavailable / degraded
4. Ordinary obstacle or navigation turn
5. Informational / on-demand speech

Fall countdown speech is not permanently evicted by repeating stairs
warnings. A new critical track is not hidden by another track’s cooldown.

Critical same-category opposite pans may both speak
(`alert_filter_same_category_critical_test.dart`).

Haptic floor applies to STOP, SOS, an urgent PROBLEM and any call with
`isCritical: true`. Relative depth never speaks metres.

Concurrency software tests: alert filter same-category, fall countdown
preemption, TTS stall haptic fallback. Device call-interruption and
blindfold distinction: **blocked**.

## Cue vocabulary

Updated 2026-12-07. Source: `lib/safety/alerts/alert_cues.dart`.

Every vibration and earcon in the app is one of six cues. Users tell
vibrations apart by rhythm (how many pulses, how long), not by strength,
so each cue has its own pulse count. The rule we teach: count the pulses.
Three means stop, two means careful, one long buzz means Bagdar has a
problem.

| Cue | Vibration | Sound | Used for |
|---|---|---|---|
| STOP | 3 × 200 ms, full strength | 3 fast beeps, 988 Hz | Imminent collision or drop |
| CAUTION | 2 × 70 ms | 2 beeps, 740 Hz | Obstacle or vehicle near, a speech warning follows |
| PROBLEM | 1 × 450 ms | falling glide 660→392 Hz | Camera, speech or a command failed; app in background |
| DONE | 1 × 50 ms | rising glide 660→990 Hz | Command done, system recovered |
| TICK | 1 × 40 ms | soft click | Distance beacon; faster means closer |
| SOS | 2 × 300 ms, full strength | none (speech says it) | Fall detected, SOS sending and result |

Rules:

- STOP and SOS are protected: a non-critical vibration cannot cut them
  short. A PROBLEM that means "Bagdar cannot see" is protected too.
- Haptic strength in Settings changes pulse strength or length, never the
  gaps, so the rhythm survives every setting. No pulse is made shorter
  than 40 ms.
- When the 10 s vibration budget is used up, STOP still plays as three
  short pulses (3 × 90 ms) so it keeps its meaning.
- A STOP sound is never held back by an earlier CAUTION. A CAUTION right
  after a STOP is.
- If speech fails, a hazard command falls back to its own cue: STOP for
  an emergency, CAUTION for other hazards, PROBLEM for system messages.
- Silence does not mean the path is clear. Bagdar does not announce that
  an object has left.

- Two sounds sit outside the six cues on purpose: the "still running"
  heartbeat and the beep before the microphone opens. Both are described
  in `bagdar-speech-policy.md`.

Users can play each cue from Settings → Bagdar's signals.

## Spoken phrases

Source: `lib/camera/alert_phrases.dart`.

- Order: action, side, what. "Stop. Person on the left." Users hear the
  part they act on first.
- Only person, bicycle, motorcycle, vehicle (car, bus and truck share one
  word) and dog are named, and only after 3 frames at average confidence
  0.6 or higher. A wrong name is worse than "obstacle".
- An object moving toward the user is said to be approaching.
- Minimal verbosity keeps only the action and side: "Stop, left."
- Group alerts keep their count: "Group ahead: 5 people".
- Phrases use the alert language, which can differ from the UI language
  when the UI language has no voice installed. With no Kazakh voice the
  alert language is Russian, so the Russian voice reads Russian text.
- The settings test alerts say "Test." and then exactly the phrase a real
  side warning or STOP would say at the current verbosity.

Engineering defaults that need field data: the naming thresholds, the
cue timings, and whether 2 × 70 ms is felt through a winter coat. Kazakh
phrases need review by a native speaker.

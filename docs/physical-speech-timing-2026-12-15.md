# Testing speech timing on an Android phone

**15 December 2026 · Stationary Research test · Physical measurements pending**

In version 1.1 select **Original speech timing** for this 19-request
test. The new default is a separate [short warning comparison](physical-short-warning-2026-12-19.md).

Use **Bagdar Speech Timing** on an Android 11 or newer phone. Stay seated
and ignore every spoken direction. The app plays a script. There is no
obstacle detection, walking exercise or need for a LiDAR sensor. The test
does not use a camera or microphone.

## First run

1. Copy `output/speech-timing/Bagdar-Speech-Timing.apk` to the phone and
   open it to install. This debug app has its own package
   (`com.example.bagdar.speechtiming`). Existing Bagdar installations stay
   in place. The [build steps](#rebuild-and-check) recreate the APK.
2. In Android's text-to-speech settings, check the current engine for
   installed offline voices for English, Russian and Kazakh. Install any
   available language data you want to test before starting. If a voice
   is unavailable, keep its box checked so the report captures the gap.
   The test never substitutes another language. It leaves the system
   speech rate and volume alone.
3. Sit in a quiet place. Note the phone model, engine version, speech
   rate, media volume, speaker or headset, network state and whether
   TalkBack is active. Use the speaker for the first run if practical.
   Use the phone offline if convenient. Keep settings stable across the
   three languages. Keep any accessibility support you need enabled.
4. Open **Bagdar Speech Timing**. Leave **English**, **Русский** and
   **Қазақша** selected. Confirm you are seated and press **Start selected
   languages**. Keep the app open, avoid rotating the phone and let it
   finish. The last three warnings in each language deliberately try to
   cut off the previous message. Note any silence, wrong language,
   overlap, clipped first word or missing warning.
5. Tap **Save latest results as JSON**, choose local **Downloads** and keep
   the suggested `speech-<session-id>.json` name. Export before another
   test. The button only exports the latest report. Copy the file to
   `output/speech-timing/device/` on the computer. Keep the reports local.
   They include a random session ID, UTC start time, phone model, Android
   API level, voice information and timing events. No audio is recorded.
6. If a voice was missing or timed out, save the original report. After
   checking the engine, select only the affected language for a retry.
   Save each run separately. Treat changes in engine, voice, output
   device, rate or TalkBack state as different test conditions.

The interface follows the phone language. These are the three main controls.

| English | Русский | Қазақша |
| --- | --- | --- |
| Start selected languages | Начать тест на выбранных языках | Таңдалған тілдерде бастау |
| Stop test | Остановить тест | Сынақты тоқтату |
| Save latest results as JSON | Сохранить последний тест в JSON | Соңғы нәтижені JSON форматында сақтау |

**To stop**, press **Stop test** or leave the screen. A pause ends the
batch and saves partial results. For a separate check after exporting
the main run, start one language and stop mid-phrase. Check that speech
ceases and stays silent. Repeat using Home, then reopen the app. Export
each partial report and record whether anything remained audible.
A forced process termination may prevent saving.

## Script and timing

The test and Android Research share [the same phrases](../android/app/src/research/kotlin/com/example/bagdar/capture/speech/InspectionSpeech.kt).

| Cue | English | Русский | Қазақша |
| --- | --- | --- | --- |
| Warning | Stop. Obstacle ahead. | Стоп. Впереди препятствие. | Тоқтаңыз. Алда кедергі бар. |
| Unknown side | I can't tell which side to check. | Не удалось определить сторону. | Қай жақты тексеру керегін анықтай алмадым. |
| Left | Stay still. Check the left side with your cane. | Не сходя с места, проверьте тростью слева. | Орныңыздан қозғалмай, сол жақты таяқпен тексеріңіз. |
| Right | Stay still. Check the right side with your cane. | Не сходя с места, проверьте тростью справа. | Орныңыздан қозғалмай, оң жақты таяқпен тексеріңіз. |

Each selected language uses a fresh speech client. A full run has
**19 requests per language**, or 57 across all three.

| Requests | What to listen for |
| --- | --- |
| 1 | First warning after initialization. The engine service may already be warm. |
| 2–13 | Three rounds of warning, unknown side, left and right. Each should finish. |
| 14–15 | Unknown side followed by a warning after 300 ms. |
| 16–17 | Same pair after 500 ms. |
| 18–19 | Same pair after 1,000 ms. |

The [three gaps from the turn recordings](research-speech-timing-2026-12-15.md#what-happened-on-the-turns)
run from the first request in a pair. The app uses Android's
[QUEUE_FLUSH](https://developer.android.com/reference/android/speech/tts/TextToSpeech#QUEUE_FLUSH)
for the replacement warning. The actual interval is measured. The next
isolated phrase or pair waits 650 ms after the preceding completion.
Initialization times out after 10 seconds. An isolated phrase or
replacement without a terminal callback times out after 12 seconds.
These timeouts belong to this test only.

## Analyze the exported reports

From the repository root in PowerShell, put only phone exports into
`output/speech-timing/device/`. Keep emulator and synthetic reports separate.

```powershell
$reports = @(Get-ChildItem output/speech-timing/device -Filter 'speech-*.json' -File |
    Select-Object -ExpandProperty FullName)
python -B tool/research_capture/analyze_speech_timing.py @reports --out output/speech-timing/device-summary.json
```

The [analyzer](../tool/research_capture/analyze_speech_timing.py) keeps
each session and language separate. Check the voice and locale, and
compare what you heard with the report before using any values.

- `complete_callbacks` must be true for isolated timing statistics.
  A sequence can end even when a particular callback is missing.
  `no_offline_voice`, `timeout` and `aborted` have no timing averages.
  `not_run` lists languages that never started.
- `init_ms` measures speech client initialization. `first` is reported
  separately. For each isolated cue, `start_ms` is request to start,
  `speech_ms` is start to completion, and `request_to_end_ms` covers both.
  Use the last measure for the next [replay comparison](research-speech-timing-2026-12-15.md#sensitivity-to-speech-duration).
  The median and maximum each cover only three repetitions.
- For each pair compare `planned_ms` and `actual_ms`, then check
  `replacement_start_ms` and whether the warning finished. In
  [Android's callback terminology](https://developer.android.com/reference/android/speech/tts/UtteranceProgressListener),
  `stopped` records an interrupted utterance and `flushed` a queued
  utterance removed before synthesis. `done` means it finished.
  `prior_end_from_replacement_ms` is negative when the earlier callback
  came before the new warning request. Missing callbacks stay unknown.

**Audible timing needs a separate check.** These timestamps come from
software callbacks. For an optional acoustic check, use a second device
to film just the test screen and loudspeaker in a private room. Compare
the visible request counter change with the first audible word and note
any clipped or overlapping speech. Screen updates add uncertainty.
Keep this estimate separate from request timestamps. The test cannot
establish warning timing under camera load, comprehension or walking safety.

## Device notes

Keep a copy of this table with each session's settings and report name.
Use a separate row per language and repeat for each configuration.

| Language | Phone run | Voice and locale | All isolated phrases heard correctly? | Warning audible after 300 / 500 / 1,000 ms probes? | Clipping or overlap |
| --- | --- | --- | --- | --- | --- |
| English | not_run | — | — | — | — |
| Русский | not_run | — | — | — | — |
| Қазақша | not_run | — | — | — | — |

## Rebuild and check

Use the project's Android SDK and Gradle JDK. Run from the repository root.

```powershell
Push-Location android
try {
    .\gradlew.bat :speechTiming:assembleDebug :speechTiming:testDebugUnitTest :speechTiming:lintDebug
    if ($LASTEXITCODE -ne 0) { throw 'Speech test build failed' }
} finally {
    Pop-Location
}
New-Item -ItemType Directory -Force output/speech-timing/device | Out-Null
Copy-Item build/speechTiming/outputs/apk/debug/speechTiming-debug.apk output/speech-timing/Bagdar-Speech-Timing.apk
python -B -m unittest discover -s tool/research_capture -p 'test_speech_timing_report.py'
```

The emulator checks covered opening the app, missing voices, a callback
timeout, Stop, Home and JSON export. No language produced a complete
emulator timing run. Successful timing calculations were checked with
synthetic data. Physical speech, audio interruption and TalkBack behavior
remain unverified. The live Research and Core warning rules are unchanged.

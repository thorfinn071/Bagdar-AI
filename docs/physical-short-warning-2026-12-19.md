# Bagdar short warning comparison

**19 December 2026 · Android 11 or newer · Stationary listening test**

Stay seated. Ignore the spoken commands. The app plays a script and
uses no camera, microphone or LiDAR. It records software timing, device
and voice details. It does not record audio.

## Start here

1. Copy `Bagdar-Short-Warnings.apk` to the phone and install it. Open
   **Bagdar Speech Timing**. This debug build updates the separate
   timing app to version 1.1. It leaves the main Bagdar app alone.
   If you have a previous report, export it before the next test.
2. Check for installed offline voices in the phone's text-to-speech
   settings. Keep the voice, speech rate, volume and output device
   fixed for the comparison. Note the model, engine version, speaker
   or headset, network state and whether TalkBack is running.
3. Open `short-warning-listener.html` on a computer or print it.
   Use a fresh sheet per phone session. A helper can record answers.
   Keep the test app in front. Switching apps ends the session.
4. Select **Short warning comparison**. The original 19-request test
   is still available separately. English, Russian and Kazakh start
   selected. Use one language at a time for listening notes if easier.
   A missing voice is reported without substituting another language.
5. Confirm that you are seated and press **Start selected languages**.
   After seven single phrases, the screen shows a group number.
   Listen for the middle warning in each of nine groups of three.
   Allow a few seconds after the last warning for the result to appear.
6. Record whether you heard the full middle warning, only the stop
   command, a cut-off phrase, silence or something unclear. Mark the
   final warning separately. Leave unobserved answers blank. A correctly
   recognized stop word does not establish that the listener understood
   a different obstacle had appeared.
7. Press **Save latest results as JSON**, select Downloads and keep the
   suggested `speech-short-…json` filename. Scroll down if necessary.
   Export before starting again. Use **Save CSV** on the listener page
   before reloading or closing it. Switching its language preserves
   entries in the same tab. Keep the matching files together.
8. To interrupt a test, press **Stop test** or leave the app. Export the
   partial report too. Note any speech heard after stopping. For a
   separate check, start another run and press Home during a group.

| English | Русский | Қазақша |
| --- | --- | --- |
| Short warning comparison | Сравнение коротких предупреждений | Қысқа ескертулерді салыстыру |
| Start selected languages | Начать тест на выбранных языках | Таңдалған тілдерде бастау |
| Stop test | Остановить тест | Сынақты тоқтату |
| Save latest results as JSON | Сохранить последний тест в JSON | Соңғы нәтижені JSON форматында сақтау |

**Русский.** Оставайтесь сидеть и не выполняйте команды. После семи
отдельных фраз прослушайте девять групп по три предупреждения.
Отметьте, что вы услышали во второй и третьей фразах. Не сворачивайте
приложение. Сохраните JSON на телефоне и CSV на компьютере.

**Қазақша.** Отырып тыңдаңыз. Айтылған нұсқауларды орындамаңыз. Жеті
жеке сөйлемнен кейін үш ескертуден тұратын тоғыз топты тыңдаңыз.
Екінші және үшінші ескертулерден не естігеніңізді белгілеңіз.
Қолданбаны жаппаңыз. JSON файлын телефонға, CSV файлын компьютерге сақтаңыз.

## Check the script after listening

| Language | Full | Short |
| --- | --- | --- |
| English | Stop. Obstacle ahead. | Stop. |
| Русский | Стоп. Впереди препятствие. | Стоп. |
| Қазақша | Тоқтаңыз. Алда кедергі бар. | Тоқтаңыз. |

Each language has 34 requests. The initial full warning is timed
separately. Three isolated samples per form follow in alternating
order. Each group starts with a full warning. The middle request is
scheduled 600 ms later. The last request uses the gap below, measured
from the middle request. A new request flushes pending speech.
The app waits three seconds after the final completion before advancing.

| Group | Middle | Gap to last | Last |
| --- | --- | ---: | --- |
| 1 | Full | 100 ms | Full |
| 2 | Short | 100 ms | Full |
| 3 | Short | 300 ms | Full |
| 4 | Full | 300 ms | Full |
| 5 | Full | 600 ms | Full |
| 6 | Short | 600 ms | Full |
| 7 | Short | 1,000 ms | Full |
| 8 | Full | 1,000 ms | Full |
| 9 | Short | 1,000 ms | Short |

Groups 1 and 2 reproduce the closest reminder conflict. Group 9 uses
the same relative starts as the three-warning desktop example.
Each group is one observation. Repeat with fresh reports before
comparing listening results across configurations.

## Analyze the reports locally

Keep the files on your computer. The worksheet only records the language
and group, so check that you pair it with the same session. Open PowerShell
in the extracted kit. Replace the example filenames with the actual ones.

```powershell
python -B analyze_speech_timing.py speech-short-EXAMPLE.json --listener bagdar-listening-EXAMPLE.csv --out summary.json
```

Without a listener sheet, omit `--listener` and its filename. Multiple
JSON reports may be passed together without a sheet. In the repository,
the analyzer is in `tool/research_capture/` and device files can go in
`output/speech-timing/device/`.

- `complete_callbacks` requires all expected events, including an
  interruption or queue flush where allowed. A missing offline voice,
  timeout or incomplete run has no isolated timing averages.
- `shorter_by_ms` compares median request-to-done times for the three
  isolated samples per form. Positive means the short command finished
  sooner. Compare only within the same engine, voice and settings.
- `comparison_groups` includes the planned and measured intervals, the
  middle and final outcomes and whether the middle completion arrived
  by the last request. A positive `middle_end_relative_to_third_ms`
  places its terminal callback after the last request. A flushed
  request may have no start at all.
- `listener` keeps the observed words and clarity separate. A heard
  stop word can be the start of a clipped full phrase. Neither a timing
  callback nor a correct form match proves comprehension or walking safety.

## Verification status

A temporary Android emulator completed all nine English groups. It
reported no offline Russian or Kazakh voice. Saving via Downloads
produced the same bytes as the internal report. Stop and Home saved
partial sessions. Emulator sound was disabled. Physical playback,
clipping, intelligibility and TalkBack remain untested in all three
languages. Keep any physical results separate from emulator files.

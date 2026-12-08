# What the app says when the camera or depth fails, 2026-12-08

Step 5 of the false-warning plan. The live warnings come from the camera image and relative
depth. If either one stops, the app can't warn about anything. This note checks that the app then
tells the user, instead of going quiet. It also records two bugs found on the way and what is
still open.

The evidence is unit tests and two emulator runs of the real app on a recorded dev walk with
injected faults. No phone was used. Step 6, phone acceptance, has to repeat the checks on a phone.

## How a failure reaches the user

1. `FrameQualityGuard` rejects unusable frames with a reason, for example `camera_blocked` (very
   dark for 30 frames in a row) or `exposure_transition`.
2. `ObservationFreshness` tracks each source (camera image, objects, relative depth, geometry)
   as ready, degraded or unavailable. A source that stops arriving becomes unavailable. For the
   camera image this takes 2 s.
3. `InspectionObservationWarnings` turns a source that is not ready into a message key. It waits
   0.75 s for the state to settle. A message about a later source is suppressed while the camera
   image itself is not ready, so only the root cause is said.
4. The message goes through the arbiter at priority P2 (system degraded), with the `degraded`
   earcon and the `sensingDegraded` vibration. A hazard alert outranks it.

None of these messages says or implies that the way is clear.

## What was wrong before this step

- **Every failure message was said once.** A user who missed it, or who covered the lens again
  later within 30 s, heard nothing more while the app could not warn at all. The speech policy
  already said "Camera blocked or failed: every 15 s until fixed", but the code did not do it.
- **A dark or covered lens had no message that said what to do.** The user heard "I can't use the
  camera image" or "It's hard to assess your surroundings from the camera image".

## Changes

| Change | Where |
| --- | --- |
| While the camera image or relative depth is lost, the message repeats every 15 s until it comes back. This covers `observation_camera_unavailable`, `observation_camera_image_unavailable`, `observation_camera_dark` and `observation_depth_unavailable`. The repeat is sent even while speech is unavailable, so its earcon and vibration can still play. Other messages are still said once, with one retry after audio recovers. | `lib/camera/inspection_observation_warnings.dart` |
| New message for a very dark image: "Check the lens. The camera image is too dark." Its Kazakh text needs a native speaker's review, as listed in the speech policy. | `lib/models/strings.dart`, `docs/bagdar-speech-policy.md` |
| **Bug fix (found on the emulator):** the dark-frame counter kept counting for as long as the lens was covered, and each good frame took off only 2. After 1,800 dark frames (3 minutes at the emulator's 10 frames a second), 900 good frames were rejected after the lens was uncovered, and the app said "check the lens" when it was already clear. The counter now stops at the 30-frame streak, so clearing takes about 15 good frames however long the cover lasted. | `lib/camera/frame_quality_guard.dart` |
| **Bug fix (found on the emulator):** a dark room was mostly labelled `exposure_transition`, so the user heard "I can't use the camera image" instead of the dark-image message. A confirmed dark image now takes precedence. | `lib/camera_screen.dart` |
| Simulation builds record every command the arbiter admits (`feedback_dispatch`) and every source state change (`observation_transition`), so an emulator run shows what the user would hear. Other builds only pass the state change to `FieldLogger`. | `lib/camera_screen.dart` |

## Software results

These tests ran on the uncommitted step-5 changes on 2026-12-08:

- `flutter analyze --no-pub`: no issues.
- `dart run tool/run_tests.dart`: 2,827 passed, 19 skipped (`scratch/quick-loop-step5.txt`).
- `python -m unittest discover -s tool/simulation -p "test_*.py"`: 43 passed.

The new and changed tests:

- `test/observation_freshness_test.dart`, group "while the app cannot warn at all". It checks
  that a dark lens is said every 15 s and stops when the image returns, and that the repeat plays
  when speech is unavailable. It also checks that lost depth repeats while the one-off objects
  message does not, and that a lens covered again soon is said within 15 s.
- `test/frame_quality_guard_test.dart`: a long cover clears as fast as a short one. This test
  fails on the old code.
- `test/safety_feedback_runtime_test.dart`: through the real arbiter, a lost-camera message that
  had no output is said after audio recovers, and then every 15 s. It used to expect a single
  message.

**Depth stopping on its own was not injected on the emulator,** where the real NCNN model ran
throughout. Only the unit tests above cover that path.

## Emulator results

The fault clip uses a dev walk, `corridor_01__dev01_empty_01`. The phone is held still at the
walk's median pitch, 68°. The clip plays at 320 × 240 and 10 frames a second, and the faults are
injected into the pixels and the frame delivery:

| Segment | Clip time (s) | What it is | Mean luma |
| --- | --- | --- | --- |
| normal | 0–10 | the recorded frames | 130 |
| covered | 10–30 | almost black with a little noise, like a finger on the lens | 5.5 |
| normal | 30–40 | | |
| dim | 40–55 | frames at 35% brightness with added noise | 44.5 |
| dark | 55–70 | frames at 12% brightness with added noise | 15.2 |
| normal | 70–80 | | |
| stall | 80–100 | no frames delivered at all | — |
| normal | 100–110 | | |

The app ran on the `Bagdar_Simulation` AVD, simulation flavor, with live YOLO and NCNN depth on
the CPU. The emulator had no audio, so "said" below means the arbiter admitted the message for
output, not that it was heard. Times are seconds after the segment's first frame reached the app.

| Segment | Run 1: before the two bug fixes | Run 2: all changes |
| --- | --- | --- |
| covered | "too dark" at 2.8 s, once | "hard to assess" at 1.0 s, "too dark" at 4.0 s and 19.0 s |
| normal after covered | "can't use the camera image" at 1.0 s, then **"too dark" at 3.0 s with the lens clear**; 84 good frames rejected | 14 good frames rejected (1.4 s), then normal |
| dim | "can't recognize objects" at 0.8 s, **"There may be a drop of water on the lens" at 5.7 s** (false) | **the same false drop message at 2.9 s** |
| dark | "can't use the camera image" at 0.5 s and 15.5 s, "too dark" only at 9.1 s | "hard to assess" at 2.7 s, "too dark" at 3.7 s |
| normal after dark | 74 good frames rejected | 14 good frames rejected |
| stall | "Camera unavailable" at 2.9 s, once | "Camera unavailable" at 3.0 s and 18.3 s |

Every message in both runs came from camera health; no hazard warning was admitted. Run 1
already had the new message and the 15 s repeat. Run 1 ran up to 6.5 s behind the clip, so its
covered segment lasted only 17 s on the app and its stall 14 s, too short for a repeat.

Run 2's normal segments also produced "I may get it wrong when judging what's nearer or farther"
and "I may misjudge surfaces or obstacles", one or two per segment. These come from slow depth
on the emulator's CPU. Run 1 also said "can't use the camera image" and "can't recognize
objects" in normal segments, from the same lag. Neither run shows how often a phone would say
these.

Both runs share the run ID in the lab's control file. Run 2's report is a new run, with a
different hash and 69 state changes against run 1's 36.

## Still open

- **False drop message in dim light.** At mean luma 44.5, just above the 30 that counts as dark,
  the droplet check fires. Its per-cell variance threshold is fixed, and a dimmer image has less
  variance everywhere. This was not changed: the clip only scales recorded frames, which is not
  how a real sensor behaves in a dim room. It needs dim-light recordings from a phone first.
- **A dim room has no message of its own.** Between "too dark" and normal light, the user hears
  the wrong cause (the drop message) or nothing.
- **A real covered lens may not look dark.** Phone auto-exposure raises the gain under a finger,
  and the image can turn bright red rather than black. Step 6 has to check that the dark-image
  check still fires.
- **Depth stopping** was covered only by unit tests (see above).
- **Timing on a phone.** The 30-frame streak took 3 s at the emulator's 10 frames a second. On a
  phone it depends on the frame rate the guard sees. Spoken length and overlap with other speech
  were not tested.

## Reproducing

```powershell
python -B tool/simulation/build_fault_corpus.py
./tool/simulation/lab.ps1 -Action run -Corpus output/simulation-lab/fault-v1 -Sequence all -StartEmulator
./tool/simulation/lab.ps1 -Action collect -Corpus output/simulation-lab/fault-v1
python -B tool/simulation/summarize_faults.py output/simulation-lab/fault-v1
```

The clip is built from the app replay's exported inputs (`output/app-replay/inputs`, see
`tool/app_replay/README.md`), which stay local. The summary refuses a report for a different clip,
or one where the app did not play the whole clip.

Two problems came up on this machine:

- `lab.ps1 -StartEmulator` failed under Windows PowerShell 5.1, because an `adb` "device not
  found" error stopped the script. Starting the emulator by hand first worked.
- The default `process_batch.py` timeout (90 s) is shorter than the 110 s clip. Running
  `python -B tool/simulation/process_batch.py ... --timeout 300` worked.

The run 2 summary is `output/simulation-lab/fault-v1/summary.md`. Run 1's report and summary are
in `output/simulation-lab/fault-v1/run1-before-fix/`.

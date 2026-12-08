# Phone pitch: what the app advises and what was tested, 2026-12-08

Step 4 of the false-warning plan. The live depth warnings were tuned on recordings held more
steeply than the app told users to hold the phone. This note shows how far that matters, sets out
the decision and records the outcome, option C. It is synthetic geometry and recorded-walk
analysis, not a phone test.

Pitch is the app's accelerometer pitch (`OrientationService`):

- **90°** is the phone upright, with the camera looking straight ahead.
- **60°** points the camera 30° below horizontal.
- **30°** points it 60° below horizontal.

## What the app asked for before the change

This section describes the app before option C below was applied.

- **Onboarding** coaches the user to 30–60°. `OnboardingAlignmentProbe` says "Hold the phone a
  little flatter" at 60° or more, and "a little more upright" at 30° or less.
- **During a scan** the app says "Tilt phone downwards to scan the floor" above 75°, and "Tilt
  phone slightly up" below 15°. A user who stands still hears nothing about the angle from 15° to
  75°.
- **While the user walks**, `MisalignmentWatchdog` treats anything outside 30–60° as misaligned.
  After 10 s with nothing detected it vibrates. It can then say "Raise the phone — I can't see the
  road" or "Hold the phone upright". At 60–75° the phone is already more upright than onboarding
  asks, so this contradicts the onboarding advice.
- **The depth crop** (`cropTopFracForPitch`) removes the top 20% of the picture at 30° or less and
  the top 55% at 60° or more, changing linearly between them. MiDaS, the floor analyser and the
  low-obstacle check see only what is left.

## What the recordings cover

The 41 dev walks were replayed through the app (`tool/app_replay`). The app's smoothed pitch on
all 1,783 depth frames:

| Pitch band | Depth frames |
| --- | --- |
| below 30° | 0 |
| 30–60° (what onboarding asks for) | **0** |
| 60–75° | 1,415 (79%) |
| above 75° (the app says "tilt down") | 368 (21%) |

Pitch ranged from 61° to 89°, with a median of 71°. The low-obstacle check, the muting of noisy
hazards and the replay baseline were all measured in this range only.

## What each angle can see

The table below uses exact geometry: a camera 1.35 m above a flat floor, with the app's focal
length and its crop for each pitch. Reproduce it with
`flutter test --no-pub tool/app_replay/pitch_sweep_test.dart`, which writes
`output/app-replay/pitch-sweep.json`.

| Pitch | Floor visible ahead | Floor analyser's zone | Low-obstacle lane rows | 30 cm box found when 1 m ahead |
| --- | --- | --- | --- | --- |
| 30° | 0–1.76 m | 0–0.54 m | 93 | yes |
| 45° | 0.25–1.91 m | 0.25–0.79 m | 118 | yes |
| 60° | 0.64–2.00 m | 0.64–1.09 m | 181 | yes |
| 70° | 0.95–3.03 m | 0.95–1.55 m | 160 | yes |
| 80° | 1.36–5.40 m | 1.36–2.25 m | 77 | yes |
| 89° | 1.88–15.3 m | 1.88–3.35 m | 0 (no decision) | no |

Three findings follow.

1. **At 30–60° the depth view ends 1.8–2.0 m ahead.** Nothing farther away can cause a depth
   warning. The floor analyser checks for curbs, steps and drops in the bottom half of the view.
   At 30–60° that is the floor up to only 0.5–1.1 m ahead, so those warnings would come at most
   about one step before the hazard. At the recordings' 70° the analyser's zone reaches 1.55 m and
   the view reaches 3 m.
2. **The low-obstacle check fits 30–60° geometrically.** Its 0.8–1.8 m lane is fully in view, and
   an empty floor gives no hit at any pitch. A 30 cm box is found at 0.8–1.2 m at every pitch up
   to 75°, but not at 1.5 m or farther, even with perfect depth. At 89° the lane is below the
   picture, which is why the first-test chair walk is missed.
3. **A 12 cm object is never found with exact geometry, at any pitch.** The check needs the
   object to rise 10% above the fitted floor (`kResidual`). A 12 cm top rises only
   12 / 135 ≈ 9%. The dev walks' 11–12 cm boxes were found because MiDaS exaggerates small
   objects, and that behaviour was measured only at 61–89°.

`test/low_obstacle_detector_test.dart` now pins findings 2 and 3 for 30–85°.

The floor analyser's synthetic results are not used here. On an exact synthetic floor it
reports "stairs down" at several pitches, including 70°, but real walks at 70° do not show this.
Exact inverse depth is not what MiDaS produces.

## Not known

- **Real MiDaS at 30–60°.** How MiDaS renders a floor seen steeply from above, and whether small
  objects are still exaggerated, is unknown. False warnings and catches at 30–60° are unmeasured.
- **Comfort.** It is not known which angle blind users can hold comfortably and steadily while
  inspecting.

## The decision

- **A. Keep 30–60° and record it.** Record a few new dev walks held at 30–60°: empty, beside, and
  ahead with an 11–12 cm box, a 30 cm box and a chair. Then replay them and retune if needed. The
  limit from finding 1 remains: nothing beyond about 2 m can be seen, and curbs and steps are seen
  within about 1 m.
- **B. Move the advice to the tested range, about 60–75°.** Change the onboarding probe, the
  "optimal" band (which also moves the walking watchdog) and the prompts so that users hold the
  phone where every recording and threshold was measured. The view then reaches 2–4 m. The cost:
  the floor nearer than about 0.6–1.1 m is out of view. That costs little for obstacles, which
  were already seen while farther away. Comfort needs checking with users.
- **C. Do B now and A later.** Make the advice match what was measured. Record 30–60° walks only if
  users find the steeper hold hard.

Corridor_08 and the other `test` walks stay unused for any of these.

## Outcome: option C

The advice now matches the range the warnings were tuned in. Walks held at 30–60° will be recorded
only if users find the steeper hold hard.

| Part | Before | Now |
| --- | --- | --- |
| Advised band (`OrientationService`, `DevicePitch.optimal`) | 30–60° | 60–75° (`kAdvisedPitchMin`, `kAdvisedPitchMax`) |
| Onboarding coaching (`OnboardingAlignmentProbe`) | "more upright" at 30° or less, "flatter" at 60° or more | "more upright" at 60° or less, "flatter" above 75° |
| Walking watchdog, phone above 75° | "Raise the phone" or "Hold the phone upright" | "Tilt phone downwards to scan the floor" (`pitch_too_high`) |
| Walking watchdog, 60–75° | starts an episode | silent |
| Inspection screen and spoken status | "Adjust the phone position for inspection" outside 30–60° | the same, outside 60–75° |
| "I may misjudge surfaces or obstacles." (`observation_geometry_limited`) | said outside 30–60° | said outside 60–75° |
| Spatial-safety shadow runtime, `orientationValid` | 30–60° | 60–75° (shadow only, no output) |

These stay the same:

- **The depth crop.** It is 0.55 across the whole band, as on every recorded walk, so the app
  replay inputs stay valid.
- **The scan's own angle prompts.** "Tilt phone downwards" still comes above 75°, and "Tilt phone
  slightly up" below 15°. A user who stands still at 15–60° is not told to tilt the phone up; the
  screen and the status say to adjust it.

`test/orientation_service_test.dart` pins the band. `test/onboarding_alignment_probe_test.dart`
checks that onboarding and the scan agree at every tenth of a degree.
`test/misalignment_watchdog_test.dart` checks the direction of the walking prompts.

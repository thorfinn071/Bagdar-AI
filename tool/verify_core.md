# Core software verification

Research payloads must be present at their pinned paths. Use the
[dataset guide](datasets/README.md) to verify or restore them from the private
GitHub research release. Authentication uses your existing Git credentials or
a contents-read token in the environment. Required fixture checks are unchanged.

Ordinary developer suite (NCNN reference corpus may skip):

```text
powershell -File tool/verify_core.ps1
```

Release-candidate mode: missing required Core fixtures **fail**, they do not skip.

```text
powershell -File tool/verify_core.ps1 -Rc
```

`-Rc` passes `--dart-define=BAGDAR_RC=true` so
`test/ncnn_reference_correlation_test.dart` executes and fails if
`test/fixtures/ncnn_contract/reference_outputs.json` is absent.

A green ordinary run is not a Core Safety RC. Hardware, TalkBack, walking,
and corpus gates remain separate.

The verifier runs the v1, temporal v2, and contextual v3 Blender frame timelines explicitly.
The canonical procedural manifest alone checks external manifest hashes; it
does not execute their frames. The detector diagnostics have separate Python
environment requirements and are reported in
`docs/blender-temporal-evaluation-2026-09-22.md`. A passing Core software RC
does not promote a detector: v2 has zero central hazard-mask overlaps on its 12
obstacle frames, while contextual v3 has zero class-compatible overlaps on its
six COCO-scorable frames.

The verifier also reproduces the v2 and v3 offline Blender oracle-depth shadow
runtime reports from `test/blender_temporal_shadow_replay_test.dart`. This test uses
precomputed desktop RGB predictions and Blender raycast depth, then exercises
the actual generic geometry detector, tracker, scene adapter, planner, and
shadow arbiter. Its green gate checks conservative safety behavior and report
integrity; the report separately exposes false stops on traversable scenes.
Accordingly, the aggregate JSON reports `modelCorrectnessRc=not_established`;
model correctness requires the separate scene, downstream, and device gates.
The contextual v3 doorway classification fix and its remaining conservative
stops are recorded in `docs/blender-context-evaluation-2026-09-23.md`.

The verifier also pins desktop NCNN MiDaS depth maps derived from the same
contextual RGB frames, runs a separate relative-depth shadow replay, and checks
the oracle-versus-NCNN comparison report. This isolates a model-depth/geometry
regression; it does not emulate Android YUV capture, provider health or audio.

The 2026-10-01 forward-ground and component-uncertainty regressions reduce
contextual desktop NCNN traversable stops from 6/6 through 4/6 to 3/6,
while retaining 12/12 hazard stops and zero
hazard continues. `test/generic_obstacle_free_space_regression_test.dart`
also gates fully observed procedural passages, per-band depth dropouts and
blocked/degraded cases through the shadow runtime.
`test/generic_geometry_uncertainty_regression_test.dart` separates low component
confidence from sector observability while preserving close/approaching threats,
coverage loss and degraded sensing stops. See
`docs/false-stop-reduction-2026-10-01.md` for the before/after evidence and
the remaining doorway and oracle-depth limitations. This is a desktop software result.

The 2026-10-02 opening diagnostics are opt-in and do not change decision inputs
or the ordinary detector's fit budget. The shadow reports expose separate
aperture/ground-disagreement reasons and opening-local depth/surface support.
`test/generic_obstacle_opening_diagnostics_test.dart` checks missing support,
blocked openings, crop coordinates and diagnostic isolation across frames.
See `docs/doorway-evidence-diagnostics-2026-10-02.md`; NCNN false stops remain 3/6.

The metric passage contract has a required standalone reproducibility gate:

```text
dart run tool/model_benchmark/evaluate_passage_clearance_contract.dart --check docs/_baseline_logs/passage_clearance_contract.json
```

Its 44 synthetic cases check declared conservative width, headroom, floor,
coverage, identity, calibration and timestamps; nine additional Flutter tests
check boundary conditions and result reuse. Relative depth never supplies metres.
No calibrated producer or runtime integration is included, and a green contract
gate establishes neither model accuracy nor physical device calibration.
See `docs/passage-clearance-contract-2026-10-02.md`.

The opt-in synthetic passage experiment has a separate required replay gate:

```text
flutter test --no-pub --concurrency=1 --dart-define=BAGDAR_CHECK_PASSAGE_REPORT=true test/synthetic_passage_shadow_replay_test.dart
```

On the same 18 contextual frames, NCNN control retains 3/6 traversable stops;
adding the complete Blender geometry oracle gives 0/6 while both runs retain
12/12 hazard stops and zero hazard continues. This is additional omniscient
geometry, including camera-hidden surfaces, not camera-only model improvement.
The runtime option is absent by default and always uses shadow delivery.
42 safety regressions cover mesh contrasts, input faults, threats and expiry.
See `docs/synthetic-passage-shadow-2026-10-02.md`.

# Paired Blender scenes (2026-10-04)

Five additional required gates check the separate 12-scene/132-frame corpus,
admission negatives and write-once source/report closure, actual pinned YOLO
and NCNN reproduction, two fixed-clock shadow runtime replays, and a separate
quality assertion. Hash parity is insufficient: the quality gate requires
zero `continueForward` on labelled hazard frames, no missed/late stops within
the declared 300 ms onset window, and no imminent-hazard rule on physically
passable moving frames. Ordinary conservative unknown-space stops are reported
separately and are never relaxed to meet a test.

The first baseline failed that quality gate; its source snapshots and all
first reports remain immutable. The correction gate now evaluates a separate
versioned report, with the same zero limits, and both legacy and corrected
replays run. The original live source hashes remain unchanged and their
verifier still runs. `verify_paired_scene_correction.py --baseline-only`
also checks archived bytes, while the correction receipt pins the separate
module and camera wiring. A corrected camera shadow policy keeps unresolved
components blocking and does not turn percentile proximity into confidence.
See `docs/blender-paired-scenes-evaluation-2026-10-04.md`. New scenes were used
for evaluation initially; the separately declared correction uses this known
regression corpus. Model weights and quality thresholds were not tuned.
See `docs/blender-paired-correction-evaluation-2026-10-04.md` for both
the corrected critical outcomes and the remaining 55/55 moving false stops.
After this first evaluation the corpus is a known regression, so future
generalisation claims require another unseen set. Timings are serial desktop
stages; no Android/camera/audio/thermal evidence is added.

# Visible body observability (2026-10-04)

Two further gates check the separate first-return whole-pixel optical packets
against the same 132 original poses, preserve both older source/output freezes,
and reproduce the single-frame MiDaS comparison plus static-scan diagnostics.
The body volume remains 0.9m wide, 1.85m high, and 0.2–3.5m forward. Unknown
body space never becomes free because a floor component is localized outside.
The 12 frozen-state scans are geometry diagnostics with a separate 3s policy;
the strict 100ms policy must reject every 2s scan. They cannot establish
dynamic safety or hide capture-to-decision latency. Positive full-volume and
floor-bounds/depth-hole/nonmetric contrasts also run in the Flutter suite.
The original camera shadow wiring is unchanged; this metric provider is only
an explicit synthetic benchmark input. See
`docs/blender-visible-body-evaluation-2026-10-04.md` and its protocol.

# App replay of the dev walks (2026-12-08)

The verifier also runs `tool/app_replay/check.ps1`. It replays the 41 dev
Stray Scanner walks through the app's own depth and feedback code, and compares
every live warning with `tool/app_replay/baseline.json`. It fails on a
regression, such as a new false warning, a missed object or a later first
warning. It also fails on any other change to the live warnings, and on inputs
whose hashes differ from the baseline's. When an app change alters the warnings
on purpose, the baseline is updated in the same commit
(`check.ps1 -UpdateBaseline`).

The exported inputs (about 1.5 GB) are local and not in the research data
release. An ordinary run without them records the stage as `missing_inputs`,
and a `-Rc` run fails it. This is a software replay of iPhone recordings, not
device evidence. See `tool/app_replay/README.md`.

# Retired camera-only research gates (2026-12-08)

The camera-only walking research below was removed from the Flutter suite and
from `verify_core.ps1` on 2026-12-08. Its own reports rejected the candidate,
missed the stated goal, or produced a synthetic result that was never adopted,
and the current research plan uses recorded RGB-D instead:

- camera-visible passage, passage recovery, camera track association and
  temporal stability;
- camera metric motion, scale motion and processing age;
- independent fast motion, concurrent load, packed transport, callback stream
  and strict SIMD;
- single-camera observability, fresh and minimal scans, scalar, typed and
  indexed scan processing, complete static scan coverage and the synchronized
  synthetic rig;
- the Depth Anything bake-off, volume-authority history and path-clear stop
  diagnosis.

Their evaluation reports, receipts in `docs/_baseline_logs/`, fixtures and
`lib/` code are unchanged. The deleted tests, harness files and tools are the
ones `git log --diff-filter=D --name-only -- test tool` shows for that change.
To reproduce one of these results, restore its files from commit `7752862`
with `git checkout 7752862 -- <path>`. Older experiment scripts under
`tool/model_benchmark/` that also ran these tests, such as
`check_motion_origin.ps1`, need the same restore.

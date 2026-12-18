# Dart port of the LiDAR low-obstacle branch, 2026-12-11

**Scope.** Software replay of the 41 development (`dev`) iPhone walks in
[`walks.json`](../tool/app_replay/walks.json). It checks that the Dart code gives the
same answers as the frozen Java/Kotlin code on the same inputs. It is not a phone test
and not a held-out result, and nothing in the app calls the Dart code yet.

## Why

The LiDAR results so far come from Kotlin and Java code that only runs on a desktop JVM
(the Android research classes plus a Java driver). A live app on an iPhone or an
Android phone needs the detector in code that both platforms share. Dart runs on both and
can be tested on Windows. The port has to give the same answers as the frozen code, so
that the held-out results computed with the frozen code also describe the app.

## What was ported

The frozen method `flat_plus_continued_low` in
[`frozen.json`](../tool/research_capture/corridor_08/frozen.json) has two branches. This
port covers the **low-obstacle branch**. That branch is the Kotlin lane check plus the Java
driver run in the frozen mode `heading_fitted_low_warnings_independent_fits_continue_low`.

| Dart, `lib/safety/perception/depth_sensor/` | Frozen source |
| --- | --- |
| `depth_lane.dart`: `DepthLane`, `LowObstacleConfirmation` | `LiveDepthLane.kt`, `LowObstacleConfirmation.kt` |
| `depth_lane.dart`: `FloorContinuity` | `LiveFloorContinuity.kt` (not part of the frozen method; ported with its test) |
| `walking_heading.dart`: `WalkingHeading` | `HeadingComparison` in `StrayLowObstacleBenchmark.java`: the fitted 2 s heading and the short heading from two independent fits |
| `low_obstacle_pipeline.dart`: `LowWarningStudy`, `LowWarningContinuity`, `LowObstacleWarningPipeline` | `LowWarningStudy`, `LowWarningContinuity`, `HeadingComparison.report` and the per-frame flow in `run` |

Not ported yet:

- **The ordinary-obstacle branch and the YOLO fusion.** In the frozen method these are
  Python: `lidar_decision` in
  [`replay_stray_warnings.py`](../tool/research_capture/replay_stray_warnings.py), the
  fusion in [`replay_stray_fusion.py`](../tool/research_capture/replay_stray_fusion.py),
  and the flat-floor filter in `compare_quality.py` and `measure_depth.py` (kept in the
  pilot folder `BagdarCaptures/obstacle-warning-pilot/source-quality-2026-11-24`, outside
  the repository).
- The turn, recheck and exit-lane experiments of the Java driver. The frozen mode does not
  use them.
- `LiveDepthOrder` and `LiveDepthReading`, which belong to the Android live session.

## How it gives the same answers

Kotlin and Java compute most of these steps in single precision (`Float`). Dart computes
in double precision. The port rounds the result of each single-precision operation to
single precision (`f32` in `float32.dart`). Rounding the double result of one `+`, `-`,
`*` or `/` on two single-precision values gives exactly the single-precision result,
because a double has more than twice as many significand bits. Steps that Java computes
in double precision, such as the least-squares heading fit, stay in double precision.
Constants are rounded the same way, for example `0.45f` becomes `f32(0.45)`.

Inputs use the conventions of the frozen code. A live adapter must produce the same:

- depth in millimetres, at most 161 × 121 (the Stray Scanner replay takes every other
  pixel of the 256 × 192 map, giving 128 × 96);
- confidence on a 0–255 scale, usable from 200. ARKit's low, medium and high map to
  0, 127 and 255, so only high counts;
- the pose as a column-major 4 × 4 matrix with OpenGL camera axes (x right, y up, looking
  along −z) and a gravity-aligned world;
- the RGB pixel position of each depth pixel, with the RGB intrinsics.

## Result

`tool/lidar_port/compare_java_dart.py` writes the inputs of every walk once, runs them
through the frozen Java driver and the hash-checked Kotlin classes, runs the same files
through `tool/lidar_port/replay_bin.dart` (compiled with `dart compile exe`), and compares
the two CSV logs cell by cell. States, reasons, cell counts and flags must be the same
text. Ranges, world positions and floor heights must be the same single-precision value.

| | Result |
| --- | --- |
| Walks | 41 (all `dev`) |
| Frames | 21,151 |
| Frames with any difference in a decision, range, position or floor value | **0** |
| Frames where the logged heading angle is not bit-identical | 2,538, largest difference 1.4 × 10⁻¹⁴ degrees |
| Frames with a low-obstacle warning (confirmed or continued) | 2,141 in Java, 2,141 in Dart, on 14 walks |
| Time for all frames on the Windows desktop | Java 35.4 s, Dart (compiled) 78.4 s |

The heading angle is a diagnostic column. Java's and Dart's `atan2` differ in the last
bits of a double; no warning decision reads it.

The 2,141 warning frames include false ones. This check only shows that both versions
warn on the same frames. The [demo video report](lidar-demo-video-2026-12-09.md) describes
what the frozen method gets right and wrong on these walks.

Dart is about 2.2 times slower than the Java JIT here, about 3.7 ms per frame with two
lane checks per frame. The rounding helper has not been optimized yet.

Receipt: `output/lidar-port-check-2026-12-11/` (ignored folder) holds `report.json` with
per-walk counts, the SHA-256 of the frozen classes, sources, Kotlin runtime and Dart
files, and both CSV logs compressed.

Unit tests: `test/depth_sensor_lane_test.dart` has 18 tests. Ten are ports of
`LiveDepthLaneTest.kt` (its test of the Android-only `LiveDepthOrder` is not). The other
eight are new:
- one for malformed input;
- four for the walking heading;
- three for the whole pipeline: a still phone gives no low warning, walking towards a
  12 cm box warns between 2.0 and 1.5 m, and an empty walk gives none. `tool/lidar_port/test_compare_java_dart.py`
has 9 tests of the comparison itself.

## Rerun

```powershell
$env:JAVA_HOME = 'C:/Program Files/Android/Android Studio/jbr'
$frozen = "$env:TEMP/bagdar-frozen-fc6c3cd"  # frozen copy, built as described below
python -B tool/lidar_port/compare_java_dart.py --output output/lidar-port-check-NEW `
    --kotlin-classes "$frozen/build/app/tmp/kotlin-classes/researchDebug"
python -m unittest discover -s tool/lidar_port -p "test_*.py" -v
flutter test --no-pub test/depth_sensor_lane_test.dart
```

The script checks the SHA-256 of the compiled research classes, the Kotlin runtime and
the frozen sources against `frozen.json` before it runs. Since 15 December (`27c94ac`)
`main` adds a field to `LiveDepthReading`, so classes compiled from `main` fail the
check on `LiveDepthOrder` and `LiveDepthReading`. Compile them in a detached copy at
`fc6c3cd`, as in the [corridor_08 instructions](../tool/research_capture/corridor_08/README.md#замороженная-копия),
and pass that copy's class folder with `--kotlin-classes`. The script, the Dart files and
the walks still come from this checkout. The Kotlin and Java sources it hashes are
unchanged since `fc6c3cd`. On 16 December this ran on the first three walks with
0 mismatched frames. The archives must match the SHA-256 in `walks.json`, and only `dev`
walks are accepted.

## What this does and does not show

- **Same answers, same weaknesses.** The port inherits the frozen branch's behaviour,
  including its false alarms on development walks (for example the window railing) and
  the lane's limits: 0.75–2.0 m ahead, 0.8 m wide, nothing above 1.30 m.
- **Only the low-obstacle branch.** An app that runs the full `flat_plus_continued_low`
  method also needs the ordinary branch and the fusion, which are still Python.
- **Windows, not a phone.** The timings are a Windows desktop running a compiled Dart
  executable. Phone timing, heat and battery are unmeasured.
- **Not in the app.** Nothing calls this code yet. Any use in the app goes through the
  arbiter in shadow mode first, following the Core alert policy.

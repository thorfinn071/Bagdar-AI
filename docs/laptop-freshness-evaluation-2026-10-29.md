# Laptop replay freshness evaluation

Date: 2026-10-29. Android emulator and software evidence only.

Replay notification and diagnostic changes are implemented and verified. Both
completed emulator runs delivered all inputs and cleaned up correctly, but both
**failed the existing input-completion-lag and short-pause-duration limits**. This is not a fresh
perception or phone-performance pass.

## Changes and scope

The replay session now notifies the screen when a new preview arrives and when
input ends, instead of requesting a rebuild for every model input. All model
frames, per-read SHA-256 verification, source clocks, three-frame lookahead and
the 8 MiB replay-byte cap remain. Other application state can independently
request UI updates; this is not a whole-screen rendering-rate bound.

Stream diagnostics separately count model/preview verified-read attempts,
completed reads, total wall time and maximum wall time. Delivered frames carry
model-read, preview-read and buffer-residence timings. Session counters measure
synchronous callback invocation until it returns its Future, not inference
completion. No per-asset event or duration-proportional pixel cache was added.

`tool/simulation/diagnose_replay.py` verifies sealed files and episode identities,
then writes a separate report without replacing a run or changing its verdict.
It separates delivery ages before the first playback pause from subsequent
pause/recovery-inclusive ages. Missing older instrumentation stays unavailable.
Output cannot overwrite an existing file or be placed inside the sealed run.

Only two application files changed during this work, both under `lib/simulation/`.
All **268 other application files** recorded at task start were preserved,
including the already-dirty camera code. Of 2,388 recorded existing source/test/
documentation/tool files, 2,382 were unchanged; six changed and none disappeared.
Production blur admission, freshness limits, safety authority, model selection,
SOS behavior and the rejected observer v2 are unchanged.

## Protocol and identity

The [predeclared plan](laptop-freshness-plan-2026-10-29.md) uses a 90-second stream
at 15 fps, preview every fifth frame, Home/resume at source elapsed 20 seconds
for 2 seconds and 50 seconds for 10 seconds, then five 5-second reopens. Inputs
repeat existing rendered clips and ideal IMU samples; they are not independent
physical scenes. Controller deadline: 300 seconds. Input-completion-lag limit:
15 seconds. No criterion was relaxed after execution.

Both completed runs used manifest SHA-256
`8cf499b346c8e80b53e7c1274d276e20ffcf804648be3436317e8dc58c31a2bd`.
Each build/installed APK check verified all 270 declared application source hashes.
The emulator uses Android 16/API 36 x86_64, CPU models, a 480x800 display,
headless software graphics and 2 GiB guest memory. Host load was uncontrolled.

| Identity | Unchanged baseline repeat | Revised |
|---|---|---|
| Run ID | `16f5fccb-912d-408c-852b-4bcb12170655` | `6bbfcef5-ed9a-45b1-bb04-d63ff2685218` |
| APK SHA-256 | `0083a34f08a3714e70772197b8c8a8a05a5e9466a50f6b6ac276a6ea8a755670` | `bbdebddf200ce5cb5dc51c7888fc8c7dc7eec993afd13df2da71f6f91cdf3561` |

The baseline repeat verifies the historical APK against a complete saved source
root: all 270 source files matched its original build receipt. Modified working
files were not reverted. Original frozen versions supplied the two changed
simulation files; all other copied application files matched their original
hashes. The current source/build/installed identity governs the revised run.

## Measured results

| Observation | Baseline repeat | Revised |
|---|---:|---:|
| Delivered model identities, exactly once/in order per episode | 1,731/1,731 | 1,731/1,731 |
| Verified model reads / preview reads | 1,731 / 351 | 1,731 / 351 |
| Route/host disposal acknowledgements | 6/6 | 6/6 |
| Long-stream completion lag | **60.385 s: fail** | **41.405 s: fail** |
| Actual short `paused` interval, required at least 1.6 s | **1.250 s: fail** | **0.663 s: fail** |
| Long-stream delivery-age p95, including recovery | 58.674 s | 40.212 s |
| Delivery-age p95 before first playback pause | 13.955 s | 7.310 s |
| Replay preview notification requests | 1,731, derived from frozen code | **351, measured** |
| Overall declared protocol | **Fail** | **Fail** |

The notification reduction is 79.7%, excluding six separate input-completion
notifications in each run and independent UI updates. Baseline notification
count is derived from its every-delivered-frame loop and complete input receipt;
the older APK has no explicit notification counter. The 20-frame software control
independently verifies exactly four preview notifications plus input completion.
Observed latency differences do not isolate the notification change's causal
effect: host load, warm-up, allocations and inference scheduling were uncontrolled.

All five short reopens passed their declared checks in both runs. Both actual
Home/resume transitions and post-resume delivery were observed, but the first
recorded `paused` interval failed the existing 80%-of-requested-duration screen
in each run. The longer intervals were 10.182 s and 10.301 s and met their
8-second minimum. Controller command intervals and dispatched app lifecycle
intervals are distinct measurements; neither failed short interval is upgraded
to a pass. At each disposal, active callbacks, pending
asset reads and replay-buffer bytes were zero. Peak replay bytes remained
1,018,338 (0.971 MiB), with at most three buffered frames. No omitted events,
recorded framework/callback/asset/progress errors, transport errors or observed
ANRs occurred in either completed run. No recorded scheduler acceptance check
violated its existing age criterion; this does not establish useful inference
coverage or freshness at later spatial stages.

## Bottleneck and memory observations

The revised long episode records:

- 1,351 verified model reads: **103.068 s total**, median **70.436 ms**,
  p95 **116.457 ms**;
- 271 verified preview reads: **16.973 s total**, median **60.503 ms**;
- synchronous callback invocation: **1.370 s total**;
- buffer residence: median **4.257 ms**, p95 **20.715 ms**. Its 11.629-second
  maximum includes assets prepared before the source clock started.

Median model-read wall time alone exceeds the 66.667 ms interval between 15 fps
inputs in this measured configuration. The serial verified-read path is the next
profiling target. These durations include file operations, SHA-256 verification
and event-loop scheduling; they do not isolate physical disk time or hash CPU
cost. Read-ahead/startup measurements overlap the source clock and cannot simply
be added to decompose frame age. Callback invocation excludes its asynchronous
Future and is not a native-inference timing measurement.

Revised post-disposal RSS across long/reopen episodes was 446.56, 604.51, 583.86,
588.66, 601.50 and 600.43 MiB; baseline values were 438.64, 597.22, 591.05, 573.61,
602.57 and 575.97 MiB. Revised long-episode peak RSS was 685.25 MiB. These variable
samples establish neither memory improvement nor a leak diagnosis. Shared model
contexts intentionally survive reopens; native internal queues remain unmeasured.

## Verification and preserved failure

- 17 focused normal-build Flutter checks passed.
- 23 focused simulation-build Flutter checks passed. A final eight-case stream
  rerun also passed after strengthening the corruption/timing assertions.
- 39 simulation Python checks passed. The four diagnostic checks were rerun after
  the final validation refinement and passed. Counts overlap across these runs.
- Whole-project `flutter analyze --no-pub`: no issues found.
- Simulation x86_64 debug APK built and installed; source/build/installed identity
  was verified before the revised emulator run.
- Final native callback/read/preview-timing counts match all declared inputs.

The first `baseline/` attempt overlapped installation and never reached matching
playback. Its 300-second controller timeout, empty episode result and exit code 2
remain sealed separately; the precise startup cause was not isolated. It is not
converted into successful evidence by either subsequent run. Baseline repeat
and revised runs also retain exit code 2 for their genuine timing and short-pause
duration failures.

Artifacts are in `output/simulation-lab/laptop-freshness-2026-10-29/`, including
separate run seals, source snapshots, build receipts, test/analysis/build logs,
diagnostic reports and preservation hashes. The
[compact receipt](_baseline_logs/laptop_freshness_2026-10-29.json) binds these
identities. Generated payloads remain local ignored files.

Full Flutter suite, real camera, audible output, real TalkBack, phone latency/
thermals and controlled walking were not run. No obstacle accuracy or clear-path
claim. `promotionAllowed=false`; geometry stays shadow-only and walking guidance
stays disabled.

The next bounded laptop experiment should separate path-resolution, file-read
and SHA-256 work, and make the controller's background wait observe the app's
actual paused state before counting the required interval. Then optimize the demonstrated bottleneck while retaining
per-read integrity, original clocks, buffer limits and explicit failed receipts.

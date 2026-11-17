# Five-minute streamed continuity v2 evaluation

Date: 2026-10-29. Emulator/software scope. **Final declared software checks pass**
in `continuity-v2-run3`; physical-device and perception usefulness gates remain open.

## Implemented changes

- Explicit streaming mode; existing short/preloaded sequence limits stay intact.
  Streaming accepts at most 5,000 frame identities and 310 seconds of source time.
- Three-frame lookahead, one serial verified-read pipeline and an unchanged
  **8 MiB replay-buffer cap**. No duration-proportional pixel preload.
- Original capture timestamps through disk waits and real background/resume;
  late frames cannot regain freshness by resetting the playback clock.
- All **15 fps model input frames** are read and hash-verified. Diagnostic PNG
  preview refresh is every fifth frame (**3 fps**); every displayed PNG is also
  hash-verified. Counts are validated separately. Preview workload differs from
  the original 15 fps preview experiment and is not an equivalent UI comparison.
- Lightweight identity-bound progress, resource/event-retention metrics and
  bounded read/callback drain. Route deadlines include duration plus startup/drain
  slack; failures now export partial app events before disposal reporting.
- Read-only scheduler acceptance and Dart depth-owner queue telemetry. No image
  admission, freshness threshold, safety authority, model selection or SOS change.

The replay-buffer cap excludes model buffers, Flutter's image cache, manifest
metadata and retained event records. It is not an 8 MiB whole-process memory claim.
Native model contexts are intentionally shared across screen reopens; a disposed
screen does not mean that those shared contexts were destroyed.

## Final declared protocol

One 300-second source episode at 15 fps (**4,501 frames**) followed by five
5-second reopen episodes (**76 frames each**): **4,881 model frame identities**
and **981 selected preview reads**. Actual Home/resume requests occur at source
elapsed 30 seconds for 2 seconds and 120 seconds for 10 seconds.

The long-route deadline remains 420 seconds; controller deadline remains 600
seconds. Before the revised data, a stricter producer criterion was declared:
input must finish within 15 seconds of its final capture offset. This producer
lag screen is separate from unchanged perception freshness gates. The exact
protocol is [versioned JSON](../tool/simulation/continuity_protocol_v2.json), with
the [implementation plan](continuity-v2-plan-2026-10-28.md).

## Final measured run

Run ID: `8ef722e0-2761-4de0-a01e-a3a82ae5f21a`.
Installed/built APK SHA-256:
`0083a34f08a3714e70772197b8c8a8a05a5e9466a50f6b6ac276a6ea8a755670`.
All **270** declared Dart source hashes matched. Input manifest SHA-256:
`9c9cce91d2ab6c3f5282fcfeae0b7cff047727c663e0d4ab5b9275e224fe8ded`.
The Android 16/API 36 x86_64 emulator used CPU YOLO/NCNN, a 480x800 display,
headless software graphics and the same 2 GiB guest-memory setting.

| Episode | Exact delivered IDs | Completion lag | YOLO results / depth samples | RSS after disposal, MiB |
|---|---:|---:|---:|---:|
| Long, low-light courtyard | 4,501/4,501 | **0.737 s** | 429 / 196 | 599.56 |
| Reopen 1, clean hallway | 76/76 | 0.007 s | 1 / 1 | 527.69 |
| Reopen 2, low-light courtyard | 76/76 | 1.679 s | 22 / 6 | 547.50 |
| Reopen 3, clean hallway | 76/76 | 0.006 s | 1 / 1 | 537.15 |
| Reopen 4, low-light courtyard | 76/76 | 1.493 s | 22 / 7 | 563.82 |
| Reopen 5, clean hallway | 76/76 | 0.004 s | 1 / 1 | 540.41 |

All **4,881** identities were delivered once in order within each episode. All
**4,881 model reads + 981 preview reads** matched expected counts. Depth samples
include attempts rejected before provider execution; they are not all native calls.

Six input receipts and six route/host disposal acknowledgements completed.
After every disposal: **zero active callbacks, zero pending asset reads and zero
replay-buffer bytes**. Maximum buffered frames: **3**; peak replay bytes:
**1,018,338 bytes (0.971 MiB)**, below the fixed 8 MiB cap. No omitted events,
framework/callback/asset/progress errors, recorded transport errors or observed
ANRs in the final run. The independent host controller exited with code zero.

Both requested Home/resume cycles have matching actual lifecycle events and
post-resume frame delivery. Controller Home-to-resume intervals were 3.344 s and
10.359 s, including ADB overhead. Recorded Dart `paused`-to-`resumed` intervals
were **1.730 s and 9.352 s**, respectively; lifecycle-event dispatch and controller
command timing are different observations. Both met the declared 80% minimum
duration check. Every sampled Android PID was **3831**, across all six episodes.

The scheduler recorded **1,462 acceptance checks**: 967 accepted, **493 stale-result
rejections** and two session/ownership rejections. No recorded accepted check
began outside its existing age bound. These are checks at multiple boundaries,
not counts of unique inferences or proof of spatial freshness at every later stage.
Sampled active model lanes peaked at two, queued camera frames at zero, and Dart
depth-owner inputs at one. Native internal queues remain uninstrumented.

## Remaining latency and memory concerns

The final long episode recovered its backlog before ending, but intermediate
frames were often late: delivery-age median **2.062 s**, p95 **10.194 s**, maximum
**12.678 s**, including intentional background catch-up. Passing the completion-lag
screen does NOT establish continuous fresh perception. The unchanged quality
filter also skipped **74/76** frames in each clean hallway reopen. Useful detection
and camera admission are separate unfinished gates.

The long episode had 285 RSS samples: 596.38 MiB initially, a **641.89 MiB** maximum,
and 601.68 MiB in the last sample. Reopen pre-input RSS baselines rose from
**464.06 to 494.09 MiB**; post-disposal values varied as shown above. This upward
baseline trend needs longer/repeated retention investigation. It is not evidence
of leak freedom, and a bounded replay buffer is not bounded whole-process RSS.
Host load was not controlled; comparisons between attempts do not isolate the
causal effect of preview cadence. The failed 60-second lag screen remains relevant
even though the longer recovery window passed in this run.

## Evidence and reproduction

The [compact receipt](_baseline_logs/continuity_v2_2026-10-29.json) binds source,
protocol, model, build, installed APK, result, verification-log and failed-attempt
identities. Final local artifacts are under `output/simulation-lab/continuity-v2-run3/`.
Its no-overwrite seal binds **195 files**, with SHA-256:
`3b04760e14de061629be89f4523eb369abab7b2b0000d6940a0f603cc4983c4a`.
Failed attempts retain separate seals. Generated payloads are local ignored files
and have not been uploaded to the private research release. Use the
[simulation guide](../tool/simulation/README.md) with a new directory to reproduce.

## Preserved failures and intermediate evidence

- `continuity-v2-smoke2`: collector error when asynchronous Android launch
  preceded PID visibility. No native episode completion was inferred. Startup
  handling was corrected; the original failure and frozen source remain sealed.
- `continuity-v2-smoke4`: the subsequent short run completed 212 frames and both
  disposals with the original preview cadence. This is not final-protocol evidence.
- `continuity-v2-run1`: original full-preview producer fell behind. Last saved
  progress had **4,239 finished callbacks at 414.028528 seconds**; the 420-second
  route timed out. The original timeout path had no full input receipt. Genuine
  partial progress, disposal, controller and terminal evidence were retained;
  exact full delivery and event history were not reconstructed.
- `continuity-v2-preview-smoke`: 60-second input plus one short reopen delivered
  all **932 frames** and completed lifecycle/cleanup/read checks, but **15.178367
  seconds** completion lag exceeded the declared 15-second limit. It stays failed.
  Its protocol's scope prose retained a generic five-reopen phrase; the exact
  `reopenCycles=1`, manifest and two actual episode receipts govern that smoke.
- `continuity-v2-run2`: host controller session and emulator disappeared before
  final collection. Only partial matching saved state could be recovered after
  restart. The interruption remains a failed run; its external cause is unknown.
- `smoke1` and `smoke3` directories are unused packaging snapshots, not native runs.

No failed receipt was overwritten or converted to success. Retrying uses new
directories and run identities. The final controller also runs independently of
the tool command session and writes an explicit host exit record.

## Verification and limits

Final sources passed **40** normal-build Flutter checks, **22** simulation-build
checks and **35** simulation Python checks. These are executions across two
Flutter configurations with overlapping cases, not 62 disjoint tests.
Whole-project `flutter analyze --no-pub` found no issues. Simulation x86_64 debug
APK built; exact build/live-source/installed identity is checked before each run.

Inputs repeat existing two-second rendered clips and ideal IMU samples. They are
not naturally continuous or independently captured physical scenes. No detection
accuracy, useful navigation, positive free-space coverage or phone latency claim.
Dart-owned active/pending work and callback concurrency do not measure native
internal queue depth. Emulator thermal-service readings and RSS samples do not
establish phone thermal behavior or leak freedom.

Full Flutter suite, physical camera, audible output, TalkBack and controlled
walking were not run for this work. `promotionAllowed=false`, geometry remains
shadow-only and walking guidance remains disabled. The rejected quality observer
v2 and its frozen source/results are preserved without integration.

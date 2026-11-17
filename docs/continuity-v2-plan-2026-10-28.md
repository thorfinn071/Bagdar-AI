# Five-minute simulation continuity: v2 plan

Recorded 2026-10-28 before implementation. Scope is simulation/emulator software
continuity, not real-camera, audio, TalkBack, thermal-phone or walking acceptance.
Preserve the dirty observer-v2 work and every prior receipt. Do not change image
admission, safety authority, freshness limits, model selection or SOS behavior.

## Implementation sequence

1. Add explicit `streamAssets` sequence mode. Keep existing short/preloaded
   limits; allow at most 5,000 frames and 310 seconds only in streaming mode.
   Use a three-frame ordered lookahead with an 8 MiB byte ceiling and one serial
   hash-verified read pipeline. No duration-proportional pixel preload, raised
   preload cap or replacement pixels. Preserve original capture clocks through
   late IO and background catch-up. Read failures yield incomplete input.
2. Instrument buffer/read counts, resource samples, progress and event retention.
   Detect omitted events instead of silently claiming completeness. Record owned
   depth-worker inputs using the existing Dart getter; explicitly distinguish
   that ownership from uninstrumented native internal queues. Record perception
   acceptance/rejection evidence without changing any acceptance decision.
3. Derive route deadline from input duration plus bounded startup/drain slack.
   Dispose frame buffers, wait boundedly for pending reads/callbacks, and bind
   disposal acknowledgements to run/manifest/episode identity. Shared model
   owners may remain alive across screen reopens; do not call that a leak or
   claim native context disposal when it has not occurred.
4. Add a separate v2 protocol/packager/controller/evaluator. Package one 300-second
   episode at 15 fps plus five 5-second reopen episodes, alternating existing
   rendered sources. Repeat existing source pixels/ideal IMU on a continuous
   clock; this does not create naturally continuous or independent scenes.
5. Actual Home/resume at 30 seconds for 2 seconds and at 120 seconds for 10 seconds
   during the long episode. Bind actions to matching current progress. Collect
   only bounded lightweight progress during playback; full receipts on episode
   completion. Capture RSS trends, ADB thermal-service snapshots and emulator
   properties; unavailable/emulated thermal readings are not phone evidence.
6. Test ordering, buffering, tampering, late reads, disposal, deadlines, malformed
   protocols, identity rejection and missing lifecycle evidence. Run relevant
   serial Flutter tests, Python tests and analysis. Build/install/verify exact
   source/APK identity. Execute a short smoke, then the full emulator protocol.
   Preserve any failed smoke/run and collect partial receipts before fixes.

## Completion evidence

Exact expected frame identities delivered once, six completed input receipts,
six route/host disposals (initial long session plus five reopen cycles), both
actual pause/resume cycles with post-resume delivery, no framework/callback/asset
errors or omitted events. Active callbacks/pending reads/buffer bytes are zero
after bounded disposal. Buffer maxima stay within the fixed cap. Acceptance
telemetry must contain no accepted result with a violated existing age gate;
report absence of acceptance coverage explicitly. Native queue depth remains
unmeasured unless independently instrumented. Memory before/after each episode
and resource trends are observations, not proof of leak freedom. Missing
receipts, transport timeouts or ANR remain failures, never fabricated success.

Freeze protocol and source/build/input hashes, record controller actions and
limitations, and seal final evidence. Physical-device work stays `not_run`.

## Measured implementation adjustment, 2026-10-29

The first full emulator attempt exposed a producer IO bottleneck: at elapsed
136.7 seconds it had delivered 1,220 of the frames due on a 15 fps capture clock,
with empty lookahead and a pending asset read. At 250.6 seconds the count was
2,470; freshness checks were not relaxed. The original attempt and source/APK
identities are preserved. The revised protocol refreshes the diagnostic PNG
preview every five frames (3 fps) while retaining ALL 15 fps model input frames,
their exact pixels, hash verification, timestamps, deadlines and buffer limit.
This changes display workload; it is not an equivalent UI/performance comparison.
Future timeout paths also export partial app events before disposal reporting.
Before the revised run, declare a 15-second maximum input-completion lag relative
to the last capture offset. The existing 420-second long-route deadline and
600-second controller deadline stay unchanged; completing all IDs minutes late
must not be presented as timely 15 fps delivery. This stricter IO criterion was
not part of the original run's screening and is not retroactively applied to it.

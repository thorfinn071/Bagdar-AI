# Laptop freshness diagnostics and replay notification work

Recorded 2026-10-29 before source changes or the new paired emulator runs.
The available laptop can exercise Android through the emulator. Physical camera,
audible output, TalkBack, phone cost/thermals and walking remain untested.

## Bounded change

The replay session currently notifies its screen on every model frame, including
frames with no new preview. The screen listener rebuilds the camera screen.
Notify on preview updates and input completion instead. Keep every model input,
verified read, pixel, capture timestamp, callback and existing safety gate intact.
This removes redundant replay-triggered notifications; it does not suppress other
application state updates or establish a whole-screen rendering-rate bound.

Add compact read timing totals/maxima separately for model pixels and previews,
per-frame verified-read and buffer-residence timings, and aggregate synchronous
callback-invocation time. Read durations include asynchronous file operations,
hashing and event-loop scheduling; they do not isolate storage or hash CPU cost.
Callback invocation ends when the callback returns its Future, not when inference
finishes. Keep diagnostics bounded; do not add an event per asset read.

## Validation protocol

Use the existing exact-identity continuity v2 controller with a new protocol:
90 seconds at 15 fps, preview every fifth frame, actual Home/resume at 20 seconds
for 2 seconds and 50 seconds for 10 seconds, followed by five 5-second reopens.
There are 1,731 model inputs and 351 preview reads. Retain the 8 MiB replay cap,
three-frame lookahead, 15-second input-completion-lag limit and a 300-second
controller deadline. Preserve failed attempts under distinct names.

Run the unchanged installed/built APK first, then the revised source/APK with the
same input protocol. Bind sources, inputs, installed APK and results. Host load
is uncontrolled: differences in latency or RSS do not isolate causality or prove
phone performance. Report delivery-age distributions before the first pause
separately from pause/recovery-inclusive distributions. Do not redefine existing
acceptance limits or claim complete attribution from aggregate timings.

Meaningful regressions cover notification cadence without losing/re-dating model
inputs, independent preview/model timing counts, failures and disposal during IO.
Run focused normal and simulation Flutter checks, simulation Python checks,
whole-project analysis, the simulation APK build and the declared emulator run.
Record observed failures and remaining retention/freshness questions in a dated
evaluation. Existing frozen observer/continuity evidence stays immutable.

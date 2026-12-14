# Obstacle warning and stationary side check

**13 December 2026 · Android Research only**

The [14 December replay audit](research-warning-audit-2026-12-14.md)
compares additional warning rules and measures which side checks fail
on every indexed frame. These trials do not control the live voice test.

[Run the test](research-capture-guide-2026-10-11.md#голосовой-тест-на-месте)
in **Bagdar Research Capture**. This opt-in test compares two places to
inspect from a stationary position. Core's Flutter camera, warning policy
and walking-guidance restrictions are unchanged.

## What the listener hears

The first phrase is “Stop. Obstacle ahead.” It does not require either side
to qualify. An ordinary obstacle uses the existing positive depth returns.
A low obstacle requires two nearby observations in world coordinates.
When Android reports the warning finished, the app checks its latest
observation again. The second phrase can be “Stay still. Check the left
side with your cane,” the equivalent on the right, or “I can't tell which
side to check.” There is no command to walk. The user may hear just the
warning if the observation ends or the test stops.

The [speech adapter](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckVoice.kt)
uses installed offline voices in English, Russian or Kazakh. The test has
its own speech engine in the separate capture process. Stopping or leaving
the screen releases that engine. The test does not record images.
The [sequence](../android/app/src/research/kotlin/com/example/bagdar/capture/SideCheckSequence.kt)
cancels a side cue when support disappears. It can warn again after a
second of observed absence, a two-second gap in positive observations
or a change from beyond 1.15 m to 1 m or closer. These are experimental
thresholds. Crossing that last boundary can produce another warning for
the same object.

## What the camera measures

The [live camera](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveRgbdInspection.kt)
uses the existing RGB, raw depth, confidence and pose checks.
[ARCore raw depth](https://developers.google.com/ar/develop/java/depth/raw-depth)
can have missing pixels and reproject earlier readings. Reused samples
never advance confirmation. Results expire 250 ms after local receipt.
The sensor clock and wall-clock latency of audible speech remain unverified.

- [Floor comparison](../android/app/src/research/kotlin/com/example/bagdar/capture/FloorSideCheck.kt)
  uses the current floor estimate and camera axis. For a forward return
  1.15–2.00 m away, each patch spans 0.32–1.12 m to one side and extends
  0.40 m before and after that return. Every 20 cm square needs at least
  two depth points within 3.5 cm of the floor. Each column needs rays
  reaching past the patch in three height bands around 0.55, 1.10 and
  1.65 m. Depth confidence must be at least 200 out of 255.
- A measured obstruction vetoes that side. At least eight such points
  on the opposite side are needed to choose between the two. A possible
  drop, two qualifying patches, two obstructed patches or an unknown
  alternative yields no preference. Missing data never establishes clearance.
- [Continuity checks](../android/app/src/research/kotlin/com/example/bagdar/capture/SideInspection.kt)
  require at least three fresh observations spanning 400 ms, with gaps
  below 250 ms. The camera must stay within 5 cm and about 4° of its
  initial pose. Changes of over 10 cm in obstacle range or 5 cm in floor
  estimate break continuity. The same side must be supported from the
  warning through the follow-up. The check cannot identify a person moving
  through the scene, guarantee obstacle identity, verify the area at the
  user's feet or measure a continuous route around an object.

## Development checks

The Android Research unit suite passed 58 tests, including 19 for the
side check. Synthetic depth frames produced the requested left and right
checks in mirrored scenes. Other cases cover gaps, drops, low and raised
obstructions, camera rotation, loss of tracking and speech ordering.
The unchanged Core replay matched the saved baseline on all 41 recordings.

On a temporary Android 16 emulator the Research APK exposed both launchers,
with the ordinary Flutter activity first. The stationary test rejected an
unchecked start, requested camera permission after confirmation and required
another press after permission. ARCore setup then opened Google Play.
No live depth, speech, TalkBack or physical device run was completed.
The package check compared the new Research APK with the pre-existing
Core APK. Research APK SHA-256 was
`c21196c48f844acb5b4c7a1b2d61dd5a1df1ef9db9a85b7fd2b9c131f7480b78`.

The following results use the **separate Research detector** on 3,543
indexed samples from the same 41 development recordings. The simulation
uses odometry time for receipt, zero processing delay, and a speech
completion callback at the first sample at least 1.5 seconds after each
request. There is no Android audio or real ARCore tracking in this replay.

| Recording group | Recordings with a warning | Warning requests | Unknown-side requests | Left or right requests |
| --- | ---: | ---: | ---: | ---: |
| Obstacle placed ahead | 20/20 | 38 | 29 | 0 |
| Object beside the route | 4/8 | 6 | 5 | 0 |
| Empty controls | 6/12 | 7 | 7 | 0 |
| Real railing | 1/1 | 1 | 0 | 0 |

A warning anywhere on a recording need not refer to the placed object.
For example, the first warnings on the two corridor 05 chair approaches
show the wall before the turn. The camera also faces furniture or a wall
in several control recordings. The camera axis can diverge from the
intended route. The counts measure interruptions, not target recall.

Seventeen samples had a one-frame side preference. None sustained it
through the stationary checks. The recordings lack independent labels
for either side. **There is no measured real-scene side accuracy.**
Keep this feature in the stationary test. Before considering further use,
collect independent measurements in mirrored stationary scenes, validate
camera alignment, and test speech, interruptions and TalkBack on hardware.

## Reproduce from the repository root

The replay needs the existing development ZIPs and exported app inputs
described in the [replay guide](../tool/app_replay/README.md). It uses the
Stage 2 export helper and excludes the reserved corridor 08.

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
Push-Location android
.\gradlew.bat :app:testResearchDebugUnitTest
Pop-Location
python -B tool/app_replay/replay_side_check.py
powershell -File tool/app_replay/check.ps1
```

The [replay script](../tool/app_replay/replay_side_check.py) writes
`output/side-check/frames.csv`. The [JVM adapter](../tool/app_replay/SideCheckReplay.java)
runs the compiled Kotlin decision code. Scene labels only group the results.
Two runs produced the same CSV SHA-256
`b18fdcfbf623a727bd30793a89e756fceff586435f7de026fdd461622fe9c9cc`.

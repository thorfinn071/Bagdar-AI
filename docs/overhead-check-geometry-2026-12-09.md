# The overhead check cannot see chest height at the app's crop, 2026-12-09

The app replay of the 41 dev walks had one false emergency stop left on an empty walk: "Obstacle at
chest height. Stop." on `second-test/empty_corridor_01.zip` at 10.0 s. It came from a single depth
frame. The camera frame shows an empty corridor. This note explains why the check fired and what
changed. It is a software replay result, not a phone result.

## Why it fired

`GroundPlaneAnalyzer` looks for an overhead obstacle in rows 50–120 of the 256-row MiDaS map: a wide,
thin band at the same depth as the nearest floor. The check was written for rows near chest height
(its test is called "narrow horizontal band at chest level is flagged overhead").

Since the depth crop follows pitch, the map is no longer the whole frame. From 60° pitch the app
drops the top 55% of the frame (`OrientationService.cropTopFracForPitch`), so the map starts below the
image centre. With the app's camera model (focal 0.72 of the long side, camera 1.35 m above the
floor), rows 50–120 look here:

| Pitch | Below the horizon | Floor seen there |
| --- | --- | --- |
| 60° | 41–50° | 1.1–1.6 m ahead |
| 68° | 33–42° | 1.5–2.1 m ahead |
| 75° | 26–35° | 1.9–2.8 m ahead |
| 89° | 12–21° | 3.5–6.4 m ahead |

Every ray there points down, so nothing at or above the camera's height can appear in those rows.
At 60–75° the only thing at the nearest floor's depth in those rows is a horizontal edge about
0.55–0.8 m high and 0.6–1.1 m ahead, like a table edge. The edge-based fallback in the same check
fires on strong horizontal luma edges, such as the floor and wall lines of a corridor. The rows
first reach the horizon at a pitch of about 101°, with the phone tilted back past upright.

## What changed

`GroundPlaneAnalyzer.overheadRowsReachHorizon(pitchDeg, cropTopFraction)` says whether the highest row
the check reads looks at or above the horizon. `DepthPipelineController` passes an overhead hazard
on only when it does. An unknown pitch or crop keeps the old behaviour.

At the advised 60–75° pitch the overhead check is therefore never spoken. The app has no working
camera check for obstacles at chest or head height, and it should not claim one. The cane does not
find them either, so this stays a known gap.

## Evidence

- `test/live_depth_hazard_fix_test.dart`: the geometry at each pitch and crop, and the controller at
  70° (not spoken) and 105° (spoken).
- Full replay (`tool/app_replay/check.ps1`, all 41 dev walks through the arbiter): the only change is
  that `second-test/empty_corridor_01.zip` no longer warns. Empty walks now get no live warnings
  (before: 1 in 1.69 minutes). Everything else is unchanged: 18 of 20 ahead walks warned, median
  first warning at 1.2 m, 0 of 8 beside walks, railing still warned. Overhead fired on no other
  walk, so no real overhead obstacle was lost, but none was recorded either.
  `tool/app_replay/baseline.json` holds these results.

## What would fix it properly

The check needs rows that look above the horizon, and a recording with a real obstacle at chest or
head height to tune and test it. None of the 41 dev walks has one. Such a walk needs the iPhone
(Stray Scanner, with LiDAR as the reference). A depth view above the horizon also means changing the
crop, which changes the MiDaS inputs every replay and threshold in this repository was measured on.

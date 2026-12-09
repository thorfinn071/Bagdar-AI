# Demo video: the LiDAR method and camera only on recorded walks, 2026-12-09

**Scope.** Software replay of 41 development (`dev`) iPhone walks. Not a phone test, and not a
held-out result.

## What the video shows

`tool/app_replay/demo_video.py` plays a recorded walk next to what two frozen research methods
(`tool/research_capture/corridor_08/frozen.json`) decided on every frame:

- **Depth sensor (LiDAR) + camera**, `flat_plus_continued_low`. LiDAR depth fused with the YOLO
  boxes, plus the low-obstacle rule. This is the depth-sensor column of the
  [research plan](bagdar-research-plan-v2-2026-12-06.md).
- **Camera only (YOLO + MiDaS)**, `camera_only`. The plan's camera column, like the Bagdar app
  today.

The tool recomputes nothing. It reads the per-frame rows of the 2026-12-08 camera-gap replay of
the frozen methods, the same input `derive_targets.py` uses. The video shows the following:

- The camera frame, with YOLO boxes. The box behind a camera warning is red.
- The 0.8 m lane, 0.75–2 m ahead, that both methods watch. It is drawn with the LiDAR floor
  height.
- Pink marks for what LiDAR found: a circle for a low obstacle, and a line across the lane at the
  range of anything else.
- The distance to the object. It comes from ARKit's phone position and the object's position in
  `walks.json`.
- A timeline of the whole walk.
- A beep each time a method starts a warning: high for LiDAR, low for camera only.

**On the object.** A warning counts as "on the object" when the place it points at is within
0.6 m of the object's position and the object is within 3 m:
- for the low-obstacle branch, the world point it reports;
- for the LiDAR branches, the phone position plus the heading times the LiDAR range;
- for a camera box, its ground anchor.

Other warnings, such as walls at a corridor turn, are orange.

## The reel

`output/demo-video/reel.mp4`, 86 s. None of these walks shows a person (see the
[privacy check](dataset-privacy-check-2026-12-09.md)).

| Walk | Why it is in the reel | LiDAR method | Camera only |
| --- | --- | --- | --- |
| `corridor_07/ahead_1_12cm.zip`, 12 cm backpack | A low object, hard for a camera | 2.05 m | 1.29 m; LiDAR 1.4 s earlier |
| `third-test/chair_ahead.zip`, chair | YOLO knows chairs, so the camera does well. A second chair stands by the desk. | 2.12 m, plus 1 other warning | 2.01 m, plus 4 others |
| `corridor_04/90turn_box_ahead_in_2m.zip`, 11 cm box after a turn | The wall at the turn also makes warnings | 1.55 m, after 1 other warning (the wall at the turn) | 1.25 m |
| `third-test/chair_on_right_60_cm.zip`, chair beside the path | Every warning is a false alarm | 2 warnings | 4 warnings |

Distances are from the phone to the object at the first warning on the object.

## Both methods on all 41 walks

`demo_video.py --all --no-video` writes the same numbers for every walk to `summary.json`.

**Objects ahead (20 walks):**

| | LiDAR method | Camera only |
| --- | --- | --- |
| Warned about the object | 20 of 20 | 16 of 20 |
| Median distance at the first warning on it | 2.01 m | 1.55 m |
| First warning at 1.5 m or more | 19 of 20 | 9 of 20 |
| Warned first, on the 16 walks where both warned | 16 (median 1.6 s earlier) | 0 |
| Warnings about something else | 13 | 19 |

The camera missed:
- the closed laptop;
- the 11 cm box with the phone turned right;
- the chair 0.9 m away at the start;
- the 30 cm box.

With a tolerance of 0.4 m or 0.8 m instead of 0.6 m, the LiDAR method stays at 20 of 20 (median
2.01–2.02 m, 19 at 1.5 m or more). The camera gets 15 of 20 (median 1.50 m) or 16 of 20 (median
1.55 m).

**Nothing in the path:**

| | LiDAR method | Camera only |
| --- | --- | --- |
| 13 empty walks (1.9 min) | 10 warnings, on 7 walks | 5 warnings, on 3 walks |
| 8 walks with the object beside the path (1.3 min) | 7 warnings, on 4 walks | 8 warnings, on 4 walks |

The LiDAR method's 10 warnings on empty walks are all on walks whose notes say LiDAR sees
something ahead:
- 6 on four corridor-turn walks with walls ahead;
- 2 on the walk that ends at a real window railing;
- 1 with the phone turned towards a side wall;
- 1 in a room with furniture at the far end.

Camera only warned 3 times in that room, where YOLO labels the rug a "bed". It also warned once
at the railing and once at a turn.

## What this does and does not show

- **The LiDAR method warned earlier and more reliably about objects ahead.** It also warned more
  often when nothing was placed in the path. Whether that is acceptable depends on the false-alarm
  limit M from the interviews.
- **The lane ends 2.0 m ahead.** The LiDAR method's first warnings cluster near 2 m because of
  this. Warning earlier would need a longer lane, which may add false alarms.
- **Development data.** The methods were tuned on these walks. The numbers that count come from
  held-out walks (corridor_08 and the locations in the plan), scored with tape-mark annotations.
- **The answer key is not independent.** `derive_targets.py` placed each object with the LiDAR
  method's own warning frames. The position is precise (spread 0.2–11 cm across the 20 walks), but the
  "on the object" check is not fully independent of the LiDAR method. Held-out walks use measured
  tape marks instead.
- **Offline replay.** It has no phone latency and no audio delay. Nothing here ran on a phone.

## Before sharing the video

The walks with people are left out. Posters, signs and room numbers can still identify the school
(step 3 of the privacy check). Look through the reel before posting it publicly.

```powershell
python -B tool/app_replay/demo_video.py --replay output/camera-gap-2026-12-08/replay
python -B tool/app_replay/demo_video.py --all --no-video --replay output/camera-gap-2026-12-08/replay --output output/demo-video/all
```

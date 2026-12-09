# Simulated YOLO object warnings: where the objects are on the floor, 2026-12-09

YOLO object warnings are switched off in Core. The app replay still runs them as a simulated stream
(`object_sim`) on the 41 dev walks, and it shows why they are off: 13 warnings on empty walks in
under 2 minutes, and warnings on 5 of 8 walks where the object was beside the path. This note
checks what those warnings were about. It is a software replay of iPhone recordings, not a phone
result, and it is exploratory: nothing here was held out.

## What the warnings were about

`tool/app_replay/review_page.py` shows each warning's camera frame with its YOLO boxes. On the empty
and beside walks the boxes are real furniture: chairs at desks, couches and plants along the
corridor walls. YOLO is right that a chair is there. The warning is wrong because the chair is not
in the walking path. The app decides "ahead", "left" or "right" from where the box is in the image,
so a couch against the wall 9 m away counts as "ahead".

## Where the objects stand

`tool/app_replay/object_ground.py` puts the bottom centre of each warned box on the floor with the
app's camera model (the one `LowObstacleDetector` uses: camera 1.35 m high, the recorded pitch). On
the chair walks this matches the LiDAR distance to the chair well: for example 1.39 m against 1.17 m,
1.03 m against 0.93 m and 1.21 m against 1.25 m.

A gate that keeps a warning only when that point is within 0.4 m of the lane axis (the
low-obstacle lane's half-width) and within 2.5 m (the replay's catch distance) gives:

| Walks | Warnings | Kept by the gate | Walks warned, before → with the gate |
| --- | --- | --- | --- |
| Empty | 13 | 0 | 7 → 0 |
| Beside | 13 | 0 | 5 → 0 |
| Ahead, box, laptop or backpack | 16 | 0 | 9 → 0 |
| Ahead, chair | 22 | 15 | 6 → 6 |

- YOLO has no class for boxes or backpacks, so the 16 warnings on those walks were about furniture
  at the side. Dropping them loses nothing.
- Every chair-ahead walk is still warned, first at 1.39–2.35 m from the chair.
- The closest beside object was placed 0.6 m from the lane axis and measured at 0.59–0.78 m, so
  the margin to the 0.4 m gate is about 0.2 m.

## Limits

- Exploratory. The two limits come from the app and the evaluator, not from these results, but the
  gate was only scored on the walks it is described with: one walker, indoor corridors, pitch
  61–89°. corridor_08 and the other test walks were not used.
- The floor point assumes the bottom of the box touches the floor. That fails for things that
  overhang (a table top, an open door), hang, or are cut off by the bottom of the frame.
- Only 6 walks have an object YOLO can name ahead. People, bicycles and dogs, the classes alerts
  may name, are not in the dev walks as obstacles.
- This is not in the app. The object warnings stay off in Core; a gate like this would be the next
  thing to try in the object path, measured on the replay and then on new recordings.

## Reproducing

```powershell
python -B tool/app_replay/object_ground.py   # about 5 s; writes output/app-replay/object-ground/report.md
```

It reads the replay log and exported inputs (`tool/app_replay/README.md`).

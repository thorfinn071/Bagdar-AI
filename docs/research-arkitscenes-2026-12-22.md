# The LiDAR obstacle rule in 12 homes it had never seen

**22 December 2026 · Offline replay of public recordings · Working copy on `5c2ac1a`**

**The main weakness is finding the floor.** In furnished rooms the rule could
not find it in 63% of readings, against 3.4% on our own corridor walks. In
another 4% it took a bed, table or wall for the floor. When it found the real
floor, depth and floor height matched a laser scan to within a few centimetres.

These are room scans made with a tablet. Nobody walks towards an obstacle, so
this test says nothing about how early a warning comes or how many false
warnings a walker would hear. Core and walking guidance are unchanged.

## What was tested

[ARKitScenes](https://github.com/apple/ARKitScenes) is Apple's public set of
indoor iPad LiDAR recordings. Some also have depth from a laser scanner.
[select_recordings.py](../tool/arkitscenes/select_recordings.py) chose 20
portrait recordings from 20 homes by a fixed hash order, before any was opened.

- **12 for development:** 20.5 minutes, 12,325 readings at 10 a second.
- **8 set aside:** not opened for this report. They were used later that day for
  one [final check of a new floor finder](research-floor-finder-2026-12-22.md). Their list is in [recordings.json](../tool/arkitscenes/recordings.json).

The compiled `LiveDepthLane`, the two-reading gate, the travel-direction check
and the early trajectory warning ran unchanged. Rules that need YOLO or MiDaS
were left out. The laser could judge 2,756 readings in the 12 recordings.

"Phone-like" below means the tablet was 0.85–1.60 m above the floor and tilted
0–35° down. Our iPhone walks were at 0.87–1.26 m and 1–28°.

## Results

| Measure | All readings | Phone-like | Our 41 walks |
|---|---:|---:|---:|
| Readings | 12,325 | 4,146 | 3,543 |
| Floor not found, so no answer | 7,751 (63%) | 2,235 (54%) | 120 (3.4%) |
| Floor found | 4,270 | 1,911 | — |
| Of those, more than 25 cm off | 523 (12%) | 101 (5%) | — |
| Floor height error when right, median | +1.8 cm | +2.1 cm | — |
| Depth error against the laser, median | −1.5 cm | −1.7 cm | — |

**Floor not found.** The share ranged from 38% to 84% between homes. The
[floor finder](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveDepthLane.kt)
needs one level to hold at least 30% of the points it searches. Furniture and
walls often hold more. In 3,022 of the 7,751 failures at least 200 pixels of
real floor were in the search area. In 3,883 almost no floor was in view, and
no floor finder could have helped.

**Wrong floor.** In the 18 examples checked by eye, the rule had settled on
beds, seats, tables or walls. In 201 of the 523 cases the tablet pointed up.
With the tablet held like a phone, the rule reported no obstacle in 21 of the
101 cases. One was a bed 0.5 m high, 1.1–1.3 m ahead.

**Against the laser.** The table leaves out 325 readings with something only
on the edge of the lane and 12 with an unclear floor level.

| The laser shows | Rule reports an obstacle | Rule reports nothing | Rule gives no answer |
|---|---:|---:|---:|
| An object clearly in the lane | 755 agree | 7 | 1,557 |
| Nothing in or near the lane | 8 | 15 | 77 |

- **Seven misses.** In six the rule had taken the object itself for the floor.
- **Eight reports with nothing in the laser scan.** They come from four events.
  Photos show a real object in three: a thin lamp beside a glass cube, a door
  edge and a furniture corner. One is bare tiled floor and looks truly false.
- **Too few clear readings.** Only 23 answered readings had a clear lane, so
  this cannot give a false-alarm rate.

**Low obstacles.** The rule confirmed low obstacles at 10 places. Five were
real low things such as a hearth or a door edge. The other five were on beds, a
sofa arm or a table that it had taken for the floor. Only one reading met the
walking conditions for a warning, and the early trajectory warning never fired.

## Limits

- Apple removed laser frames that disagreed strongly with the iPad depth, so
  the depth errors here are optimistic.
- Laser frames fall up to 50 ms from an iPad reading. Camera positions between
  readings are interpolated.
- The real floor is the lowest large level surface in each recording's laser
  points. Two homes have a second level 11–13 cm higher. The first run called
  errors over 10 cm wrong. After seeing this, the limit became 25 cm and 12
  readings in between are not judged.
- The phone-like height limit was widened from 1.30 to 1.60 m after a trial on
  two recordings, because tablets are held higher.
- Readings from one recording are alike. Twelve homes are the real sample size.

## What to do next

1. **Improve the floor finder in replay, then test it once on the 8 set-aside
   homes.** Done the same day: see the
   [floor finder report](research-floor-finder-2026-12-22.md).
2. **Record our own walks in furnished rooms.** ARKitScenes cannot replace
   `corridor_08`, whose frozen methods stay as they are.

## Reproducing

```powershell
python tool/arkitscenes/select_recordings.py
python -I tool/arkitscenes/fetch_recordings.py   # 2.85 GB from Apple, resumes if stopped
python -I tool/arkitscenes/replay_lane.py        # about 1 minute
python -I tool/arkitscenes/review_frames.py      # photos for checking by eye
python tool/arkitscenes/explain_floor.py         # why no floor was found
python -m unittest discover -s tool/arkitscenes -p "test_*.py" -v
```

The first command needs Apple's `raw/metadata.csv` in `output/arkitscenes/lists`.
Results are in `output/arkitscenes/dev/`, with class and source hashes in
`summary.json`. Apple's [licence](https://github.com/apple/ARKitScenes/blob/main/LICENSE)
allows non-commercial use. The review photos show the inside of real homes: keep
them out of the repository and out of anything we publish.

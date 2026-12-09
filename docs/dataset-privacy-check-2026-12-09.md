# Privacy check of the dev walks before sharing, 2026-12-09

The research plan puts the recorded walks on Zenodo in January so that others can rerun the replay.
This is a first check of the 41 dev walks (`tool/app_replay/walks.json`) before that. It is not a
clearance: it finds what has to be looked at and fixed.

## What was found

`tool/app_replay/privacy_scan.py` ran YOLO's `person` detections over the exported frames (every
6th frame) and read the video containers.

- **People.** 6 walks show a person:
  - In 5 walks in corridor_05 and corridor_06, a person sits at a desk by the wall or stands next
    to the chair, for 3–5 seconds. The face is visible in profile in several frames.
  - In `second-test/empty_corridor_01.zip` a person is far down the corridor, small and not
    recognisable at this size.
- **Audio.** No video has an audio track.
- **Metadata.** No video carries a location, device or date tag.
- **Other files.** The archives also hold `camera_matrix.csv`, `imu.csv`, `odometry.csv` and the
  depth and confidence frames. None of them names a place or a person.

The scan cannot see everything:

- YOLO misses small, distant and partly hidden people.
- Only every 6th frame was checked.
- Posters, screens and reflections can also show faces or names.

## Before the walks are shared

1. Look at every walk by eye, not only these 6, at full frame rate around the times listed in the
   scan's report (`output/app-replay/privacy/report.md`, with a contact sheet `people.jpg`).
2. For the walks with a person, either blur the person in `rgb.mp4` or get their written consent
   to publish. Blurring changes the frames, so the replay must be rerun on the blurred videos and
   the published results must come from them.
3. Check the school's and the corridors' signs, room numbers and posters. They identify the
   building, which identifies the school.
4. Write in the Zenodo record that the walks are indoor corridors with no audio and no location,
   and how people were removed.

The review page (`tool/app_replay/review_page.py`) shows the same frames, so `output/` must not be
shared either.

## Reproducing

```powershell
python -B tool/app_replay/privacy_scan.py   # about 1 minute; reads the exported inputs and the archives
```

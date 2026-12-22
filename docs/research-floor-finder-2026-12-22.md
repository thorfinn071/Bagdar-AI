# A better floor finder for the LiDAR obstacle rule

**22 December 2026 · Offline replay only · Working copy on `5c2ac1a`**

**In 8 homes kept unopened until the rule was frozen, the right floor was found
in 70% of readings, up from 32%.** Wrong floors fell from 5.4% to 1.1%. On our
41 walks no warning was lost or delayed.

**One of the five pass rules failed as written.** The scoring had taken the
ceiling for the floor in one home. The figures above use a corrected reference
for that home. Both versions are below.

The app and the live research screen do not use the new floor finder. Walking
guidance stays disabled.

## What changed

The old rule looks at one reading at a time. In a furnished room it often finds
no floor, or takes a bed for the floor and reports nothing in the way
([first test](research-arkitscenes-2026-12-22.md)).

[LiveFloorFinder](../android/app/src/research/kotlin/com/example/bagdar/capture/LiveFloorFinder.kt)
adds a short memory:

- **Starting a memory.** The old rule must find the same floor twice within
  0.25 s, at least 0.8 m below the phone.
- **Furniture.** A surface more than 10 cm above the remembered floor is not
  the floor, unless the phone rose with it, as on a step.
- **Small patches of floor.** While a memory exists, a smaller level patch is
  enough to see the floor again.
- **Forgetting.** A memory ends after 5 seconds or 1.5 m of movement.
- **Caution.** A floor that is only remembered can support an obstacle report.
  It never supports "nothing found" or a low-obstacle report.

`LiveDepthLane` gained one optional input for this. Without it, the lane gives
the same results as before.

## Results in the homes

Shares are of all readings. "Wrong" means more than 25 cm off.

| | 12 development homes | 8 unopened homes, as first scored | 8 unopened homes, corrected |
|---|---:|---:|---:|
| Readings | 12,325 | 6,350 | 6,350 |
| Right floor | 30% → 72% | 26% → 58% | 32% → 70% |
| Wrong floor | 4.2% → 1.2% | 11.8% → 13.6% | 5.4% → 1.1% |
| No floor | 65% → 26% | 61% → 27% | 61% → 27% |

With the tablet held like a phone, the unopened homes went from 40% to 73%
right and from 4.0% to 0.6% wrong. The home with the bad reference is not in
that group, so those figures needed no correction.

### The final check

The files and the pass rules were locked in
[frozen_floor.json](../tool/arkitscenes/frozen_floor.json) before the 8 homes
were opened. They were run once and nothing was tuned afterwards.

| Rule set in advance | Result |
|---|---|
| Right floor in at least 15 points more readings | Pass, +32 points |
| At least 6 of 8 homes gain, none loses more than 2 points | Pass, 7 gain and 1 is unchanged |
| Wrong floors no larger a share than before | **Fail**, 748 → 864 readings |
| At most 2% of laser-checked reports have nothing there | Pass, 10 of 925 |
| No report that had the right floor is lost | Pass, 0 lost |

**Why the third rule failed.** All of the rise is in home `47204506`. Its 27
laser frames show the ceiling, so the "real floor" was placed 0.5 m above the
camera. A second reference, made from all the iPad depth in each home, agrees
with the laser within 4 cm in the other 19 homes and differs by 2.2 m here.
Without this home, wrong floors fall from 271 to 67. All 10 reports with
nothing there are also from this home. This check was made after seeing the
result.

### Against the laser

In the other 7 unopened homes, clear misses went from 7 to 0 and reports with
nothing there from 4 to 0. Reports that agree with the laser went from 373 to
911. In the development homes, misses went from 7 to 3 and agreeing reports
from 755 to 1,848. Reports with nothing there stayed at 8.

Fewer low obstacles are confirmed in the development homes, 17 readings instead
of 53. All 36 that dropped out were on furniture that had been taken for the
floor. They are now reported as ordinary obstacles.

## Results on our 41 walks

- **Floor not found:** 120 of 3,543 readings before, none now.
- **Main warning streams:** every LiDAR, combined and low-obstacle warning is
  identical, and so is the early trajectory warning.
- **Faster diagnostic stream:** three walks get five more repeats of a warning
  they already had. In `no_chair`, labelled empty, the extra repeat comes as the
  person walks from 1.6 m to 0.75 m from a real surface.

The control run repeated all recorded samples and warning events exactly.

## Limits

- These homes were scanned with a tablet. Nobody walks towards an obstacle, so
  this does not measure how early a walker is warned.
- Our 41 walks were used throughout development. They show that nothing broke,
  not that the change works in new places.
- A step up is covered only by a synthetic unit test. Stairs, kerbs and ramps
  have not been recorded.
- The memory trusts the phone's position tracking. A tracking jump of a few
  centimetres in height would move the remembered floor.
- Speed and battery use on a phone have not been measured.
- The floor is still not found in about a quarter of readings. In the
  development homes, almost none was in view in 1,767 of the 2,839 readings
  where the search failed.
- The minimum height of 0.8 m was added after one development home got worse.
- The 8 homes are now used. Another floor rule needs new recordings.

## Reproducing

Build the Research classes first (`:app:testResearchDebugUnitTest`, with
`JAVA_HOME` set to Android Studio's `jbr`).

```powershell
python tool/arkitscenes/replay_walks.py                  # 41 walks, about 35 s
python -I tool/arkitscenes/replay_lane.py                # 12 homes, old rule
python -I tool/arkitscenes/replay_lane.py --floor finder # 12 homes, new rule
python tool/arkitscenes/compare_floor.py
python tool/arkitscenes/check_reference.py               # laser and iPad references
python -m unittest discover -s tool/arkitscenes -p "test_*.py" -v
```

`replay_lane.py --final-check` refuses to run again while its results exist.
Those are in `output/arkitscenes/final-check/`, and the walk results are in
`output/app-lidar-floor/`.

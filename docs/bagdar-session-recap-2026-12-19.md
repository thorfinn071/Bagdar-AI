# Bagdar AI session recap

**19 December 2026 · Project review and offline obstacle-warning research**

The clearest gains were a warning **2.401 seconds earlier** on an approach
with the phone angled right and **five recovered first warnings** on a
railing recording under simulated failures. Four other runs gained box
reminders whose usefulness depends on a disputed distance estimate.
All changes stayed in the research tools and documentation. Live Core and
walking guidance were unchanged.

## 1. Reviewed the project and its current limits

[Bagdar AI](../README.md) is an Android prototype for blind and low-vision
people. It uses on-device camera observations, speech, vibration and short
audio cues. The current workflow supports guided training and stationary
scene inspection. Walking assistance remains a research goal.

We reviewed how Flutter and Dart manage the interface and feedback, how
Kotlin connects Android services, and how native C++ and NCNN run YOLO
object detection and MiDaS relative-depth estimation. The feedback system
checks priority, repetition and freshness before issuing a warning. We
also reviewed accessible controls, text reading and emergency features.

## 2. Reviewed the LiDAR and ARCore findings

- **iPhone LiDAR and ARKit.** Existing Stray Scanner recordings combine
  images, measured depth and camera poses. They let us compare where the
  phone points with where it is moving and inspect failures frame by frame.
  Sparse depth can leave an actual obstacle without a usable distance.
- **Android ARCore.** The research inspector provides a separate way to
  study depth on supported Android devices. Depth can be sparse or reused
  across camera frames. The open questions include confidence, timestamps,
  tracking and alignment with the camera image used by Core.
- **Shared limit.** Missing depth leaves the scene uncertain. It cannot
  justify telling someone the path is clear. The iPhone recordings cannot
  establish how live ARCore will perform.

The [reliability plan](bagdar-lidar-reliability-plan-2026-12-12.md) separates
offline development, unseen locations, physical devices and supervised use.

## 3. Added a warning along the direction of travel

The first experiment used recent phone positions to estimate travel
direction. It searched the depth data along that line for a low obstacle
that the camera-facing search missed. The selected rule required at least
three consistent observations and a surface within 20 cm of the travel axis.

On the 11 cm box approach with the phone pointing right, the clean replay
requested a warning at **3.601 s instead of 6.002 s**. The estimated
distance increased from 1.19 m to 2.35 m. The original warning stayed in
place. Across the 47 schedules for that recording, 46 first warnings moved
earlier and one miss was recovered. The other 1,880 pairs were unchanged.

We rejected a 40 cm half-width because it warned on a box beside the route
in 41 runs. The selected rule kept all controls quiet and added 47 warning
requests. The [trajectory report](research-trajectory-warnings-2026-12-19.md)
lists the results for each recording.

## 4. Investigated the remaining nine misses

The second experiment used the selected trajectory rule as its baseline.
The runner regenerated the baseline and verified all three saved CSV hashes.

| Recording | Cause | Outcome |
|---|---|---|
| 30 cm box, four phase 3 failures | An early warning fell outside the saved 2.5 m scoring range. The repeat rule blocked a closer warning after depth returned. | Two fresh, consistent returns and a confirmed camera alert allowed a reminder at 6.002–6.202 s. |
| Railing, five phase 0 failures | The camera had confirmed a critical obstacle before the outage removed the chance for LiDAR confirmation. | The candidate accepted the existing camera stop at 7.803–7.817 s. Another 29 railing warnings moved 300–540 ms earlier. |

The [existing camera annotations](bagdar-stage3-geometry-2026-12-12.md#check-of-the-two-box-positions)
place the 30 cm box about 66 cm closer than the saved point. Using the
alternate positions for both disputed boxes, the trajectory and recovery
versions each score **940/940** approaches in range. The four reminders
may therefore repeat warnings that were already timely.

## 5. Compared all three research versions

Each experiment paired the **same 41 development recordings across 47
schedules**, including clean timing, gaps, stalls and irregular delays.
That gives 1,927 pairs per comparison. The table uses the original saved
targets. Times measure simulated warning requests. We used 1.5 m as a
comparison point. We did not measure stopping distance.

| Measure | Starting research baseline | Trajectory | Trajectory + recovery |
|---|---:|---:|---:|
| Approaches warned within 2.5 m | 935/940 | 936/940 | 940/940 |
| First in-range warning at least 1.5 m away | 836/940 | 883/940 | 887/940 |
| Railing runs warned | 42/47 | 42/47 | 47/47 |
| Empty or beside-object runs with a warning | 0/940 | 0/940 | 0/940 |
| Warning starts | 1,723 | 1,770 | 1,779 |
| Warning pairs less than 1.5 s apart | 0 | 0 | 0 |

The recovery change lost or delayed no existing first warnings. It left
53 first in-range warnings below 1.5 m, including 47 runs of a chair that
was already close when recording began. False alarms on the controls were
already zero, so this session demonstrated no reduction in that count.

**Update, later the same day.** These fault results used support labels
built from the unfaulted recordings. A
[follow-up](research-fault-labels-2026-12-19.md) rebuilt them for each
schedule. First in-range warnings at least 1.5 m away then fall to 759, 806
and 810 of 940 for the three versions. The gaps between versions stay the
same, and the controls stay quiet.

Recovery changed warning starts in 38 pairs and only uncertainty messages
in 12 more. The other 1,877 cue sequences were identical. Four uncertainty
messages moved later and 12 were superseded by warnings. Simulated
interruptions of those messages fell from 266 to 254. Whether the extra
reminders, delayed messages or combined warnings help listeners remains open.

## 6. Verification and next steps

The final Python replay suite passed **211 tests**. No phone, new recordings
or reserved test clips were used. All nine scored recoveries came from two
development recordings. Independent validation remains pending.

1. Check the disputed box positions and warning-to-object matches against
   independent measurements.
2. Freeze the candidate before testing unseen locations. Include nearby
   distinct hazards to check whether combining warnings hides a second one.
3. Evaluate live ARKit and ARCore separately, including sensor alignment,
   sustained performance, audible warning onset and vibration. Supervised
   mobility evaluation remains a separate step.

### Files from the session

- [Trajectory estimator](../tool/app_replay/TrajectoryLane.java), [warning rule](../tool/app_replay/trajectory_warning.py) and [replay runner](../tool/app_replay/replay_trajectory.py)
- [Recovery rule](../tool/app_replay/warning_recovery.py), [paired runner](../tool/app_replay/replay_warning_recovery.py) and [detailed recovery report](research-warning-recovery-2026-12-19.md)
- [Trajectory tests](../tool/app_replay/test_trajectory.py), [recovery tests](../tool/app_replay/test_warning_recovery.py) and [reproduction instructions](../tool/app_replay/README.md#trajectory-warnings-with-an-off-axis-phone)
- Local replay exports include [all 1,927 recovery pairs](../output/trajectory-recovery/schedules.csv), [50 changed pairs](../output/trajectory-recovery/changes.csv) and the [cue trace](../output/trajectory-recovery/events.csv). These generated files stay outside version control.

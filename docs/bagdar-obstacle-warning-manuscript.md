# When Should a Smartphone Obstacle-Warning System Abstain? An Offline Evaluation with Bagdar

*Working manuscript. The study design is prospective. Section 4 reports the completed development checks.*

## Abstract

A smartphone may correctly estimate the distance to a box and still generate a false warning if the box lies outside the walking path. Withholding decisions during poor observations can suppress some false warnings and can also leave a low obstacle unreported during the approach. This study asks whether a check on observation quality can reduce false warning episodes while limiting any loss in timely detection to a prespecified margin. We plan a paired offline comparison on indoor approaches recorded with a LiDAR-equipped iPhone. Both versions of the warning algorithm will combine RGB and scene depth. The experimental version will abstain when the observations fail a quality check. A shared evaluator will score each variant against independent annotations of the marked route. The outcomes are false warning episodes per minute, the proportion of obstacle approaches with a correct warning by the marked point, and the fraction of time each variant provides a decision. Development checks on two LiDAR log excerpts and synthetic timelines have verified parts of the scoring procedure. The main comparison will use recordings from rooms held out during development and validation.

## 1. Introduction

Obstacle warnings can supplement the information available to people who are blind or have low vision during travel. In a randomized home-use trial, Pundlik et al. observed a lower rate of obstacle contacts when a wearable device delivered vibrotactile warnings than when it ran in silent mode. This study uses Bagdar to examine when a smartphone algorithm should produce a warning as an obstacle is approached. [Pundlik et al. (2021)][pundlik-2021]

A warning has to refer to the right object at a useful point in the approach. A wall or a piece of furniture may be close to the camera and lie outside a person’s route. A low box in the route may provide few usable depth samples or fall below a detector’s minimum height. The direction of the camera can also change while the operator continues along the same path. These cases motivate comparing warnings against an independently measured route and object position. They also motivate testing whether the available sensor data can tell us when a decision should be withheld.

We study **abstention**, an explicit output indicating that the available observations are insufficient for a decision. A system that abstains frequently may issue fewer false warnings simply because it covers less of the approach. We therefore ask whether abstention based on observation quality reduces false warning episodes per minute while preserving the fraction of obstacles warned about by a marked point on the route. To isolate the effect of the quality check, we will compare two versions of the same warning algorithm on the same recordings. The study also compares a camera-only baseline with a scene-depth baseline and tests how two estimates of forward direction affect warnings when the physical route stays fixed.

## 2. Related Work

Hamilton-Fletcher et al. compared five smartphone distance-estimation approaches and found that measurement error increased toward the image periphery. Pundlik et al. tested a wearable camera-based warning system against known lateral obstacle offsets in an indoor course. These studies motivate two different reference measurements in our experiment. We record physical distance to define the warning deadline and measure lateral placement to establish whether the object lies in the path. [Hamilton-Fletcher et al. (2024)][hamilton-fletcher] · [Pundlik et al. (2018)][pundlik-2018]

Research on uncertainty-aware perception and walking assistance has evaluated individual frames, generated reminders, and alerts delivered during obstacle courses. Each outcome answers a different question about whether an observation becomes a useful warning.

| Study | Inputs and physical reference | Evaluation unit and outcomes | Decision policy examined |
| --- | --- | --- | --- |
| [Hamilton-Fletcher et al. (2024)][hamilton-fletcher] | Smartphone distance estimates against a hallway target at known ranges. | Distance errors at the center and periphery, alongside device resource use and field of view. | Comparison of ranging approaches. |
| [Dimas et al. (2020)][dimas] | Wearable RGB-D recordings from outdoor walks and controlled approaches, with distance-based labels for obstacle risk. | Frame-level sensitivity, specificity, and accuracy. | Fuzzy modeling of obstacle risk and location, with ground and height filtering. |
| [See et al. (2022)][see] | Smartphone depth maps and an outdoor course with natural and placed obstacles. | Course completion time and numbers of obstacles detected and avoided or missed. | Distance threshold at sampled points in several directions and height bands. |
| [WalkVLM (Yuan et al., 2025)][walkvlm] | Walking video clips with annotated reminders, questions, and risk levels. | Reminder text and a temporal redundancy measure for streaming output. | Risk-dependent reminder triggering. |
| [GlanceAR (Zhou et al., 2026, preprint)][glancear] | Smartphone obstacle courses with two reflector-based configurations (RGB and LiDAR, or LiDAR alone) and an attachment-free ultra-wide camera baseline. | Obstacle detections, alert counts, and participant responses, including look-up behavior. | Sensing configurations and cue designs for people looking at their phones while walking. |

The risk–coverage framework in selective classification formalizes the trade-off between errors among accepted decisions and the fraction of cases on which a model decides. In obstacle warning, withholding several consecutive decisions can remove the only timely warning in an approach, even when the error rate among the remaining decisions improves. We measure the effect at the scale of a recorded approach using a physical deadline, counts of warning episodes, and a comparison with randomly placed abstention intervals at similar coverage. [Geifman and El-Yaniv (2017)][geifman]

## 3. Methods

### 3.1 Recording design and reference annotations

The unit of evaluation is one separately recorded approach, or *pass*, along a marked indoor route. The capture protocol uses a LiDAR-equipped iPhone and Stray Scanner to record RGB video, scene-depth maps, depth confidence maps, camera poses and intrinsics, and inertial measurements. Frame indices and timestamps in the odometry file link the recorded views and provide the replay time axis. Import checks cover archive integrity, frame correspondence, timing, orientation, and projection. We will record the phone model and capture software version for each session, and the camera height, orientation, lighting, and any deviations for each pass. [Stray Scanner data specification][stray-format] · [Bagdar capture protocol](bagdar-obstacle-warning-test-scenarios.md)

The planned pilot uses a level route with a straight strip 0.80 m wide. The operator follows its centerline while looking at the route and stops at a marked endpoint before the obstacle position. Each set uses an empty strip, a soft box approximately 12 cm tall centered in the strip, and the same box moved entirely beyond a lateral boundary at the same longitudinal position. The side placement is a control with a visible object and an empty path. Its clearance from the strip is measured. The main collection adds a 20–30 cm box in the strip to examine performance at a second height.

Distances are measured along the strip from the reference plane at the near face of the centered box. The empty and side conditions use the same plane. The initial pilot places the start of the scoring window 2.0 m before that plane and the experimental deadline 1.5 m before it. The endpoint lies after the deadline and before the reference plane. The expanded pilot will record each scene with the camera facing forward and with a controlled turn at a marked location while the operator follows the same route. We will record the turn angle and vary the condition order within a session while keeping the capture setup and walking pace comparable.

We will annotate the route, obstacle placement, target regions, and the times of the physical crossings before inspecting detector outputs. Crossing time is tied to the phone’s position along the route. When the phone video cannot establish a crossing, a side view with shared visible synchronization events will supply the reference. Timing uncertainty will be recorded, and a warning close to the deadline will be rescored across plausible crossing times. After the reference labels are recorded, the image region or depth points that support a warning will be checked against the target. This step distinguishes a warning about the box from one about a nearby wall at a similar range. If a second reviewer is available, they will check a subset of the annotations.

The first recording pair checks the workflow from capture through scoring. The working pilot design calls for two repeats of each combination of corridor (two), scene (three), and camera orientation (two), for 24 passes including eight with an obstacle in the strip. Existing recordings and the new pilot belong to development. Separate validation sessions will inform tuning and the final sample size. The held-out evaluation will reserve at least two additional rooms in their entirety, with control and obstacle passes in each. Repeated passes within a route and session retain their grouping, and all reprocessings of a pass stay with its original recording.

### 3.2 Warning methods

Every method will process the same source recording on a common replay schedule. Its state is reset at the start of each pass. Each decision uses observations available by the time recorded for that decision on the replay timeline, which also serves as the time axis for the annotated crossings.

- **RGB baseline (H1).** YOLO proposes objects, and MiDaS supplies relative proximity within the RGB frame. A ground-plane projection based on camera calibration and measured mounting geometry estimates whether a proposal lies in the candidate path. The RGB-only run will exclude recorded depth and ARKit odometry. An implementation that uses recorded pose will be reported as RGB plus pose. [Ranftl et al. (2022)][ranftl]
- **Scene-depth baseline (H1).** The geometric method tests whether sufficiently supported depth returns rise above the floor within the estimated path. The final configuration will specify the use of pose, depth confidence, and any low-obstacle logic.
- **Baseline RGB–depth fusion (H3).** The planned decision rule allows either input to change the warning state. Development tests will establish how the method links observations of the same object, resolves disagreement, and handles a missing input. The current development mode called `lidar_yolo` attaches a class label to a depth decision. [Development replay implementation](../tool/research_capture/replay_stray_warnings.py#L195)
- **Fusion with a quality check (H3).** The experimental version retains the same fusion rule, estimated path, and warning policy. When the fused decision is available but the quality check fails, the method emits an unavailable state. The initial quality measure is the fraction of samples in a predefined image region around the estimated path with valid depth and sufficient depth confidence. We will select the region, confidence rule, and quality threshold using development and validation data. With the quality check set to accept every eligible decision, the experimental version must reproduce the baseline outputs.

In the direction comparison (H2), the same depth detector will align its candidate strip either with the ground-plane projection of the camera’s forward axis or with the direction of recent phone displacement. Displacement uses poses from the current frame and its history. If the phone has moved too little to establish a direction under this rule, the motion-based variant records an unavailable decision. The marked physical strip supplies the same reference for both estimates.

### 3.3 Evaluator and outcomes

Each method supplies a time-ordered decision log. Each entry records a warning, an available decision without a warning, or an unavailable decision. The evaluator reads the log together with a manifest of expected methods and passes and separately supplied reference annotations. Each state applies until the next entry or a specified time limit, whichever comes first. Any uncovered time is counted as unavailable. Warning states are grouped into episodes by their reviewed source. A brief interruption can be merged when the source remains the same, and a change of source starts a new episode. The evaluation window includes its start and excludes its endpoint. A warning already active at the start is counted from that boundary. [Evaluator implementation](../tool/research_capture/evaluate_obstacle_warnings.py)

| Outcome | Definition |
| --- | --- |
| False warning episodes per minute | Number of warning episodes on empty and side-placement control passes divided by their full observation time in minutes, including periods of unavailability. Warnings about the wrong object on positive passes are reported separately. |
| Timely detection proportion | Fraction of eligible in-path obstacle passes with a warning attributed to the target within the scoring window and at or before the deadline. Passes with no timely warning remain in the denominator, including those with unavailable decisions, late signals, or warnings of unverified origin. |
| Warning lead time | Deadline timestamp minus the first confirmed warning timestamp within the window. Positive values indicate earlier warnings and negative values indicate late warnings. Passes without a confirmed warning are reported as misses. |
| Decision coverage | Time with an available decision divided by the full scoring duration. We report unavailability alongside the warning outcomes and flag missing journal rows. |

Eligibility is established from capture and reference annotation criteria. A corrupt archive, a departure from the marked route, or an unresolvable deadline can make a pass unusable for the intended comparison. On otherwise eligible passes, real sensor dropouts and absent decisions contribute to the observed performance. The evaluation will report exclusions, missing log data, and uncertainty in source attribution alongside the denominators. A separate risk–coverage analysis will use fixed time samples with reference labels and report the fraction of errors among decisions that remain available.

### 3.4 Analysis on held-out recordings

For H3, we will select the quality threshold on validation data by minimizing false warning episodes subject to the allowed loss in timely detections. The final sample size will account for the number of positive passes, minutes of control observation, discordant paired outcomes, and independent recording groups. The threshold, tolerance for loss in timely detection, scoring rules, and analysis procedure will be fixed before examining held-out outputs.

The primary effects are the changes in false warning rate and timely detection proportion after adding the quality check. We will report each method’s absolute rates, the differences on paired recordings, and how often either method alone warned in time. Both differences are defined as the result with the quality check minus the baseline result. The planned inferential criterion requires the upper one-sided 95% confidence bound for the false warning rate difference to lie below zero and the lower one-sided 95% bound for the timely detection difference to lie above the negative of the prespecified margin. The uncertainty analysis will retain the pairing and account for shared recording conditions. With too few independent groups for stable estimates, we will report descriptive paired results by room.

A random abstention control will apply intervals of comparable length and coverage to the baseline decision stream. Their placement will use time and availability, independent of target identity and warning correctness. Coverage will be checked over the full scoring window and, where the mark is defined, before the deadline. This comparison will test whether the quality measure withholds decisions at more informative moments than a control withholding a comparable amount of time. Controlled replays with missing depth or delayed updates will examine failure mechanisms separately. Multiple corruptions of one recording remain linked to that pass. The primary comparison uses the original captured data.

To make the comparison reproducible, we will record the versions of the replay methods, model weights, annotation files, evaluator, and settings used for the held-out run. The pass manifest will retain recording hashes and split assignments. The publication package is intended to include the scoring code, a runnable example, and data or derived outputs that can be shared.

## 4. Development Checks

The current evaluator was hand-checked on two selected excerpts from earlier LiDAR replays. In the empty-corridor excerpt, eight consecutive warning frames formed one false warning episode. The supporting points in the reviewed onset frame came from the left wall. Approximately 100 ms of the excerpt was scored as unavailable. In the positive excerpt, four consecutive frames formed one episode attributed to a 20 cm box, with the first warning at 4.251 s from the start of the recording. The original recording lacked an independently timed crossing of the 1.5 m line, so the check established source attribution and warning onset.

Tests with known timing verified lead-time calculation and the inclusion of a target warning exactly at the deadline. The tests also covered late warnings, wrong targets, expired states, and a declared comparison method with no journal entries. The same report was reproduced from the archived log and the selected rows using provisional parameters of 50 ms for state validity and 250 ms for merging episode gaps. The next verification will compare manual and automated scoring on a newly marked empty pass and an in-path low-box pass. [Development check and reproduction command](../tool/research_capture/obstacle_warning_example/README.md)

## 5. Scope

The study concerns offline warning decisions for static obstacles in controlled indoor approaches recorded on one phone. The boxes, route geometry, and camera turns probe specific failure cases. Generalization to different devices, uneven ground, stairs, and moving pedestrians requires additional studies. User response, audible and haptic delivery time, and the effect of warnings on mobility belong to separate evaluations. [Bagdar research scope](../README.md#current-scope)

## References

- Dimas, G., Diamantis, D. E., Kalozoumis, P., & Iakovidis, D. K. (2020). Uncertainty-Aware Visual Perception System for Outdoor Navigation of the Visually Challenged. *Sensors, 20*(8), 2385. [Publisher][dimas]
- Geifman, Y., & El-Yaniv, R. (2017). Selective Classification for Deep Neural Networks. *Advances in Neural Information Processing Systems, 30*. [Proceedings][geifman]
- Hamilton-Fletcher, G., Liu, M., Sheng, D., Feng, C., Hudson, T. E., Rizzo, J.-R., & Chan, K. C. (2024). Accuracy and Usability of Smartphone-Based Distance Estimation Approaches for Visual Assistive Technology Development. *IEEE Open Journal of Engineering in Medicine and Biology, 5*, 54–58. [Publisher][hamilton-fletcher]
- Pundlik, S., Tomasi, M., Moharrer, M., Bowers, A. R., & Luo, G. (2018). Preliminary Evaluation of a Wearable Camera-based Collision Warning Device for Blind Individuals. *Optometry and Vision Science, 95*(9), 747–756. [Publisher][pundlik-2018]
- Pundlik, S., Baliutaviciute, V., Moharrer, M., Bowers, A. R., & Luo, G. (2021). Home-Use Evaluation of a Wearable Collision Warning Device for Individuals With Severe Vision Impairments: A Randomized Clinical Trial. *JAMA Ophthalmology, 139*(9), 998–1005. [Publisher][pundlik-2021]
- Ranftl, R., Lasinger, K., Hafner, D., Schindler, K., & Koltun, V. (2022). Towards Robust Monocular Depth Estimation: Mixing Datasets for Zero-Shot Cross-Dataset Transfer. *IEEE Transactions on Pattern Analysis and Machine Intelligence, 44*(3), 1623–1637. [Publisher][ranftl]
- See, A. R., Sasing, B. G., & Advincula, W. D. (2022). A Smartphone-Based Mobility Assistant Using Depth Imaging for Visually Impaired and Blind. *Applied Sciences, 12*(6), 2802. [Publisher][see]
- Stray Robots. *Stray Scanner Data Specification*. [Project documentation][stray-format]
- Yuan, Z., Zhang, T., Zhu, Y., Zhang, J., Deng, Y., Jia, Z., Luo, P., Duan, X., Zhou, J., & Zhang, J. (2025). WalkVLM: Aid Visually Impaired People Walking by Vision Language Model. *Proceedings of the IEEE/CVF International Conference on Computer Vision*, 9845–9854. [Proceedings][walkvlm]
- Zhou, B., Hao, X., Kim, M., Lee, J., & Froehlich, J. E. (2026). GlanceAR: Repurposing Phone Sensors via Low-Cost Reflectors for Always-On Obstacle Awareness. *arXiv:2610.33142*. [Preprint][glancear]

[dimas]: https://www.mdpi.com/1424-8220/20/8/2385
[geifman]: https://proceedings.neurips.cc/paper/2017/hash/4a8423d5e91fda00bb7e46540e2b0cf1-Abstract.html
[glancear]: https://arxiv.org/abs/2610.33142v1
[hamilton-fletcher]: https://doi.org/10.1109/OJEMB.2024.3358562
[pundlik-2018]: https://doi.org/10.1097/OPX.0000000000001264
[pundlik-2021]: https://jamanetwork.com/journals/jamaophthalmology/fullarticle/2782065
[ranftl]: https://doi.org/10.1109/TPAMI.2020.3019967
[see]: https://www.mdpi.com/2076-3417/12/6/2802
[stray-format]: https://github.com/strayrobots/scanner/blob/main/docs/format.md
[walkvlm]: https://openaccess.thecvf.com/content/ICCV2025/html/Yuan_WalkVLM_Aid_Visually_Impaired_People_Walking_by_Vision_Language_Model_ICCV_2025_paper.html

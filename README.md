# Bagdar

**On-device vision, speech and touch for more accessible surroundings.**

Bagdar is a student-led assistive technology project for people who are blind or
have low vision. It explores how a smartphone can turn camera observations into
spoken information and vibration, while making the limits of those observations
clear to the person using it.

Created by **Nurmukhamed Sabit**, the project brings together mobile development,
computer vision, accessible interaction and experimental research. Its long-term
goal is to warn blind and low-vision people about obstacles while walking. The
current Android prototype focuses on guided training and **stationary scene inspection**.

## Why this project matters

A useful assistive system has to do more than recognize objects. It must deliver
information at the right time, remain understandable without relying on a screen,
and explain when its camera or models cannot provide a reliable observation.

Bagdar approaches that problem through three priorities:

- **Access through an everyday device.** Camera inference runs on the phone,
  without sending frames to a remote inference service.
- **Language and interaction choices.** The interface includes Kazakh, Russian
  and English, with speech, vibration, voice commands and screen-reader semantics.
- **Trust through explicit uncertainty.** Missing detections, poor images and
  delayed model results must remain visible limitations. They cannot establish
  that a route is safe.

These are design goals under evaluation. Improved mobility, fewer collisions and
benefit to users have not yet been established through user studies.

## The prototype experience

A four-step introduction explains stationary scanning, alerts, limits and camera
access. Home offers **Start scanning**, Settings and Help. Starting a scan opens
the existing guided practice and device checks, with a shorter session check
once training is complete. This is the app’s single camera workflow. It shows
possible-obstacle observations and provides Pause, Resume and Stop.

| Area | Implemented work |
| --- | --- |
| Scene understanding | On-device YOLOv8n INT8 object detection, tracking and MiDaS Small relative-depth estimation through NCNN. |
| Feedback | Spoken messages, vibration and short audio cues, with shared priority and expiry rules for warnings. |
| Accessible interaction | Guided practice, configurable feedback, voice commands and interface text in three languages. Speech availability depends on installed services and voices; the experimental Kazakh speech stack is incomplete. |
| System transparency | Separate status for usable camera images, object detection, depth and feedback delivery; stale or failed sources lose their ready status. |
| Supporting tools | Text-reading workflows, manual SOS with location handling, and a countdown after a suspected fall. Emergency delivery requires separate verification. |

## Engineering beyond object detection

Bagdar uses **Flutter and Dart** for the application, **Kotlin** for Android
integration, **C/C++ and NCNN** for native processing, and **Python** for research
tools and evaluation. Established vision models provide the perception building
blocks; the project work connects them to accessible feedback, runtime controls
and an evidence-based evaluation process.

Several engineering problems shape the system:

**A running camera does not mean every model is working.** The app tracks image
usability, object detection and depth separately. Readiness depends on a fresh,
usable result. Late responses from an earlier session or camera orientation are
rejected. Native timeouts release application scheduling capacity while retaining
ownership of unfinished model work, preventing overlapping access to that model.

**Warnings compete for attention.** A shared feedback layer checks priority,
repetition and expiry. Obstacle warnings take precedence over routine status
messages, and queued status speech is checked again before delivery so that a
recovered failure does not produce an obsolete warning.

**Phone resources change during a session.** Scheduling accounts for battery,
thermal state, memory pressure, motion and inference cost. Reduced sampling or a
paused model is reflected in the reported status. Sustained performance on
physical phones remains a separate measurement task.

**Experiments need clear boundaries.** The default application, research features
and simulation entry point are separated. Experimental spatial decisions run in
*shadow mode*: they can be evaluated without giving the user permission to move.

The [observation-readiness report](docs/bagdar-p0-3-observation-readiness-2026-11-17.md)
documents the latest changes and regression evidence.

## Research and measured results

The research process uses predefined criteria, development and held-out inputs,
versioned protocols, and source and data hashes. Failed candidates and failed
runs are preserved alongside successful results. The examples below are dated
experiments on their recorded source versions, rather than performance claims
for every subsequent version of the app.

| Investigation | Recorded result | What it established |
| --- | --- | --- |
| [Five-minute streamed continuity](docs/continuity-v2-evaluation-2026-10-29.md) | An Android emulator delivered **4,881/4,881** frame identities across a long episode and five reopens. Every disposal ended with zero active callbacks, pending reads and replay-buffer bytes. | The declared software continuity checks passed. Intermediate frames could still arrive late; detection usefulness and physical-phone performance remained open. |
| [Replay freshness diagnosis](docs/laptop-freshness-evaluation-2026-10-29.md) | A later, separate comparison recorded long-stream completion lag of **60.385 s** for the baseline and **41.405 s** for the revised run. Both failed the existing limits. | The lower lag did not establish fresh perception or a repeatable performance gain; host load was uncontrolled. The failure criteria were retained. |
| [Image-quality observer v2](docs/quality-observer-v2-evaluation-2026-10-28.md) | **1,360 generated images**, including a 480-image holdout. Sharp-structure coverage was **16/24**, below the predefined 75% requirement. | The candidate was rejected and kept out of production. Improvements on one noise condition did not resolve directional-blur failures. These images are optical variants, not independent physical scenes. |
| [Independent spatial holdout](docs/volume-holdout-evaluation-2026-10-10.md) | On **84 synthetic frames**, the evaluated runtime stopped on **50/50 hazardous frames**, but also on **34/34 passable frames**. | The usefulness gate failed. Avoiding hazardous continuation alone did not demonstrate a usable guidance system; insufficient observed space remained a blocker. |

The next study examines **when an obstacle-warning system should abstain from a
decision**. Its planned offline comparison uses recorded RGB and metric depth,
independent route annotations, and rooms held out from development. It measures
false warning episodes, timely obstacle warnings and the proportion of time the
system can make a decision. The [research plan](docs/bagdar-obstacle-warning-research-plan.md),
[test scenarios](docs/bagdar-obstacle-warning-test-scenarios.md) and
[working manuscript](docs/bagdar-obstacle-warning-manuscript.md) document that
design. Development checks are recorded; the main study results are pending.

## Current scope

**Bagdar is a development prototype for stationary inspection. Walking guidance
is disabled.** Experimental spatial decisions remain in shadow mode. “No
obstacles reported” does not establish a clear walking path, and MiDaS relative
depth does not provide distance in metres. The ordinary Flutter camera flow
does not supply aligned metric RGB-D evidence for walking clearance.

Automated tests, synthetic scene replays and emulator experiments support the
software work. Physical-camera acceptance, audible and haptic delivery,
TalkBack use, sustained phone performance and controlled user evaluation remain
unfinished. Bagdar does not replace a white cane, guide dog or mobility training.

The next milestones are stationary acceptance on named Android phones, independent
physical-scene measurements of missed obstacles and false warnings, and sustained
latency, memory and thermal evaluation. The [RGB-D roadmap](docs/bagdar-rgbd-roadmap-2026-11-10.md)
sets out the research path and evidence required for further progress.

## Explore the project

- [Onboarding design](docs/bagdar-onboarding-wireflow.md) — the first-use experience and guided training.
- [Inspection status](docs/inspection-evidence-status-2026-10-19.md) — communicating observations and uncertainty.
- [Reliability and safety audit](docs/bagdar-logic-reliability-safety-audit-2026-11-12.md) — failure analysis and priorities.
- [Documentation index](docs/README.md) — research protocols, evaluations and design decisions.

## License and acknowledgments

Project code is available under the [MIT License](LICENSE). Bagdar builds on
Flutter, YOLOv8, MiDaS, NCNN and other open-source work; the pretrained models
are third-party foundations. Model assets, bundled fonts and dependencies retain
their respective licenses and terms.

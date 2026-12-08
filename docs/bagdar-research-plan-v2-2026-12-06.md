# Bagdar research plan v2: what a phone's depth sensor can warn about

**Draft, 6 December 2026. Part B and the dev/test rule were added on 7 December.** This replaces [plan v1](bagdar-obstacle-warning-research-plan.md) as the working plan. v1 stays for history, and the corridor_08 instructions still link to it for recording details.

Working title: *What Can a Smartphone Depth Sensor Warn Blind Pedestrians About, and How Early? A Held-Out Test of Low-Obstacle Warnings and a Hazard Map*

The study has two parts and an interview study that feeds both:

- **Part A (confirmatory):** the low-obstacle rule, tested on routes never used for tuning. Pre-registered, with a rule for success fixed in advance.
- **Part B (descriptive):** a hazard map. For six hazard types, how often LiDAR and the camera-only pipeline warn in time, and how far away. Numbers and examples, no hypothesis tests.
- **Interviews:** set the success thresholds for Part A and rank the hazards for Part B.

## 1. What changed from v1 and why

| v1 | v2 | Reason |
| --- | --- | --- |
| Main question: does a data-quality gate ("not enough data") cut false alarms? | Main question (Part A): does the low-obstacle rule warn in time without too many extra false alarms? | On development recordings, quality gates removed real warnings. A 0.70 confidence gate removed every warning in the four 11–12 cm box passes. The low-obstacle rule is the strongest result: the normal detector flagged 0 of 698 frames on a 12 cm box, and in corridor_07 the first warning moved from about 0.5–0.7 s *after* the 1.50 m mark to 0.9–1.1 s *before* it. |
| Low obstacles only | Part B adds a hazard map: thin poles, head-height obstacles, closed glass doors and steps down, next to Part A's low and ordinary obstacles | Canes usually find low objects. The hazards canes miss were absent, and the detector's check stops at 1.30 m, below head height. |
| LiDAR vs RGB, plus an Android arm | LiDAR vs Bagdar's camera-only pipeline (YOLO + MiDaS) on the same iPhone recordings, for every hazard | No Android phone is available. Bagdar's normal camera mode is camera-only, so this comparison shows what the app misses today. |
| 2 held-out rooms × 24 passes | 5–6 held-out locations × about 9 passes | Passes in one place are alike. The number of places decides how far results generalize. |
| 1.5 s lead time and false-alarm tolerance assumed | Set from interviews with blind and low-vision people | These numbers decide what counts as success, so they should come from users. |
| H2 (lane heading), quality gate, random-abstention control, synthetic dropouts | Appendix or a later paper | Widen the situations users care about, not the internal technical variants. |

Changing the plan now is legitimate because no held-out data exists yet: the `corridor_08` capture folder was still empty on 7 December 2026. Every change is recorded in the [decision log](#11-decision-log) before any held-out recording.

## 2. Research questions

- **RQ1 (Part A, primary).** On routes never used for tuning, does adding the low-obstacle rule to Bagdar's LiDAR detector give timely warnings about 10–15 cm obstacles, and how many extra false alarms per minute does it cost?
- **RQ2 (Part B, descriptive).** For each hazard type, how often do LiDAR (`flat_plus_continued_low`) and Bagdar's camera-only pipeline warn in time, and at what distance? This includes the low and ordinary obstacles from Part A's walks.
- **RQ3 (interviews).** What do blind and low-vision people need from obstacle warnings: which hazards matter most, how early a warning must come, how many false alarms they tolerate, and which phone they use?

RQ3 runs first, because its answers set Part A's thresholds and Part B's priorities.

## 3. Methods compared

All methods run offline on the same recordings, with the same frame schedule, and reset their state at the start of each pass.

| Method | What it is | Role |
| --- | --- | --- |
| `camera_only` | YOLO + MiDaS, as in the app today (`yolo_midas` in `replay_stray_warnings.py`) | Camera column of the hazard map. **New arm:** must be added to the runner and `frozen.json` before recording corridor_08. |
| `base` | RGB + LiDAR fusion | Reference |
| `flat_causal` | `base` + flat-floor filter | **RQ1 baseline** |
| `flat_plus_confirmed_low` | + confirmed low obstacles | Ablation |
| `flat_plus_continued_low` | + continuation of low warnings on fresh depth | **RQ1 candidate**; LiDAR column of the hazard map |

- **Part A:** `flat_plus_continued_low` vs `flat_causal`.
- **Part B:** `camera_only` and `flat_plus_continued_low` on every hazard walk.

Part B runs the methods frozen for the final test. No method is changed to suit a hazard before Part B is recorded. If the hazard map later motivates a new detector feature, for example for head height, testing it needs new recordings.

## 4. Outcomes and how they are judged

The existing [evaluator](../tool/research_capture/evaluate_obstacle_warnings.py) already computes the Part A outcomes. Part B needs an annotation extension for hazard targets (see the timeline).

| Outcome | Definition |
| --- | --- |
| **Timely warning** | First warning confirmed on the target with time-to-contact ≥ **T** at the pass's own pace. |
| **Distance at first warning** | Reported next to timeliness, because it depends less on walking pace. |
| **False alarms per minute** | Warning episodes (merged across gaps ≤ 250 ms) on long free-walk controls, divided by walking minutes. |
| **Side-object false alarms** | Warnings on passes where the obstacle is beside the lane. |
| **Coverage** | Share of the evaluation window with a decision rather than "not enough data". |

**Part B outcomes.** For each hazard and method:
- timely warnings out of walks;
- distance at first warning (median and range);
- warnings on the matched control walks.

Each hazard's target is annotated: the near face of the pole or object, the lower edge of the head-height board, the glass pane, or the edge of the step. Intervals are Wilson 95%, and there is no rule for success. With 6 walks per hazard the intervals are wide, so the map shows clear catches and clear misses, not small differences.

**Thresholds.** corridor_08 keeps its frozen T = 1.5 s. For the final test, T and the false-alarm tolerance **M** are set from the interviews (section 6) and frozen before any new location is recorded. Results at T = 1.0, 1.5 and 2.0 s are always reported as a sensitivity check.

**Statistics, kept simple.**
- Paired table per pass: timely for both methods, only baseline, only candidate, or neither.
- Wilson 95% intervals for proportions and exact Poisson intervals for false alarms per minute.
- Results per location. Pool across locations, with a location-level bootstrap, only if there are at least 5 locations.
- **RQ1 is supported** if the candidate is timely on more low-obstacle passes than the baseline *and* its added false alarms stay within M. If timeliness improves but false alarms exceed M, report the trade-off. If the candidate fails on held-out data, report that too.

## 5. Data

### Dev or test: decided before recording

Every recording gets `split: dev` or `split: test` in the manifest **before** it is recorded. The label is never changed afterwards to suit the results.

- **`dev`** recordings may be used for tuning and exploring. They never count in final numbers.
- **`test`** recordings are run only with frozen methods. Nobody looks at their detector output before the freeze.
- If anyone tunes on a `test` recording, it becomes `dev` and a new test place is needed. Record that in the decision log.

### Development data already collected (`dev`)

41 Stray Scanner recordings (21,151 frames) in `BagdarCaptures`: first-, second- and third-test plus `corridor_01–07`. All tuning so far happened on these.

### Exploratory development scenes (`dev`)

These are 1–2 sessions after corridor_08 and before the final freeze, to find failures early. Try:
- carpet vs plain floor;
- dim light;
- clutter at the lane edges;
- dark matte and shiny objects;
- a mirror.

Change one factor at a time, so a failure can be traced to its cause. Use the same tape marks and scene card as test walks, so failures can be measured. Any detector change prompted by these scenes must be made before the final freeze. corridor_08 results stay reported for the version it tested.

### Part A, held-out location 1: corridor_08 (`test`)

Record as described in the [corridor_08 instructions](../tool/research_capture/corridor_08/README.md): `ahead_1–2`, `right_1–2`, `empty_1–2` and `long_1–3`. Walk at a normal pace of 0.8–1.0 m/s, with side video for the 2.00 / 1.50 / 1.00 m marks.

### Part A, held-out locations 2–6 (`test`)

Each must be a place never recorded before, with permission and nobody in frame.

| Pass | Count | Setup |
| --- | ---: | --- |
| `low_ahead` | 3 | The same ~12 cm backpack, near face on the 0.00 m line, centred on the lane |
| `tall_ahead` | 1 | Chair or ~25 cm box, same position |
| `low_side` | 2 | Backpack with its nearest edge 60 cm from the lane axis |
| `empty` | 1 | Same route, nothing placed |
| `long` | 2 | 20–30 m free walk |

That is 9 passes per location, about 40 minutes including setup. Write the recording order on the scene card before starting, and shuffle it at each location.

**Keep fixed:** iPhone, lens height 1.20 m, 15° downward tilt, 80 cm lane, tape marks at 3.00 / 2.00 / 1.50 / 1.00 / 0.00 m.

**Vary across locations:** at least 2 carpet and 2 hard floors, one dim location, and a second walker in at least 2 locations.

**Scene card:** location ID, split, date, floor, light, object sizes, lateral offsets, walker, anything that went wrong. Recording procedure and annotation follow the [test scenarios](bagdar-obstacle-warning-test-scenarios.md).

### Part B, hazard walks (`test`)

Low and ordinary obstacles come from Part A's `low_ahead` and `tall_ahead` walks. Four hazards are new:

| Hazard | Setup | Safety |
| --- | --- | --- |
| Thin pole | Upright stand 3–5 cm wide (microphone stand, broom on a base) on the lane axis. Measure its width. | Normal walk; stop at the 1.00 m mark. |
| Head-height obstacle | Soft foam or cardboard board on a stand, lower edge at 1.50–1.70 m, measured | Stop at the 1.00 m mark. Nobody walks under it. |
| Closed glass door | A clean, closed glass door across the route | Stop at the 1.00 m mark. Put distance marks on the floor and nothing on the glass: tape would make the glass visible to the sensor. |
| Step down or top of stairs | A measured step down, or the top of a staircase | The phone moves on a tripod or a slowly pushed cart. Place a physical stop block at least 1 m before the edge, and have a second person present. Nobody walks toward the edge. Skip this hazard if there is no safe setup. |

**Per hazard:** 2 places × (3 hazard walks + 1 matched control).
- The control is the same route with the pole or board removed.
- For glass and stairs, use the nearest open flat stretch, at the same pace.

That is 32 walks, about 3–4 sessions. Record at Part A locations when they have the hazard. If time is short, record hazards in the order the interviews rank them.

## 6. Interviews (RQ3)

- **Who:** 5–8 blind or low-vision adults (18+) and 1–2 orientation and mobility instructors or teachers. Ask a local society of the blind or a school for visually impaired children, through your supervising teacher.
- **Format:** 30–40 minutes, in person or by phone, in the participant's language. No walking tests and no app use.
- **Ethics:** a Scientific Review Committee (SRC) or IRB approves the interviews before any participant is contacted. JEI requires this, and the supervising teacher can't be on the committee. Consent is written. Read the consent form aloud or send it as a screen-reader-friendly file. The letter, consent form, questions and committee summary are in the [interview kit](interview-kit-2026-12-09.md). Participation is voluntary and can stop at any time. Notes use IDs (P1, P2…), not names. Audio is recorded only with permission and stored privately.

**Questions**
1. How do you get around indoors and outdoors: cane, guide dog, other?
2. Which obstacles cause you the most trouble? Rank these: low objects on the floor, furniture, thin poles, head-height obstacles, glass doors, steps down. Which ones does your cane miss?
3. Tell me about a recent collision or near miss.
4. If a phone warns about an obstacle ahead, how many steps or seconds before it do you need the warning?
5. In ten minutes of walking, how many wrong warnings would make you stop trusting the app or turn it off?
6. When the app is unsure, do you prefer silence or a short "not sure" message?
7. Sound, voice or vibration? Which language?
8. Which phone and screen reader do you use?
9. Where would you use such an app?
10. Anything else we should know?

**Turning answers into thresholds (fixed now):**
- **T** is the median answer to Q4 in seconds, rounded up to the next 0.5 s.
- **M** is the median answer to Q5, converted to per minute.
- **Hazard priority** is the average rank from Q2. It sets the Part B recording order and decides which hazards to drop if time runs out.

All three are reported with the full range of answers.

## 7. Timeline

| When | What | Who | Done when |
| --- | --- | --- | --- |
| 7–13 Dec | Add `camera_only` to the runner and `frozen.json`, with a dated amendment. Add a `split` field to the manifest template. Dry run on development recordings. Contact organizations for interviews and prepare the consent form. | Claude codes, you approve and contact | Dry run produces all five methods; first replies from organizations |
| 14–20 Dec | Record corridor_08 (9 passes + side video) and annotate | You | Archives hashed, annotation file complete |
| 21–31 Dec | Run the frozen corridor_08 analysis and check warning sources. Start interviews. | Claude runs, you check sources | First held-out result |
| Late Dec – mid Jan | 1–2 exploratory `dev` sessions | You record, Claude replays | Failure list with examples |
| 1–10 Jan | Technical report v0. Dataset v1 on Zenodo (development + corridor_08) after a privacy check of the frames. **Go/no-go for the CHI 2027 poster by 5 Jan.** | You write, Claude helps | Report draft, DOI |
| 21 Jan | *Optional:* CHI 2027 poster deadline | You | Submitted |
| Jan–Feb | Finish interviews. Extend the annotation template and evaluator for hazard targets. Freeze the final protocol (T, M, methods, hazard list and order, analysis) with hashes. | You decide, Claude codes | Frozen before any new `test` recording |
| Feb–Mar | Record Part A locations 2–6 and the Part B hazard walks: about 8–9 sessions. Combine both parts at the same place when possible. Annotate each within a week. | You | All `test` walks recorded |
| April | Final run, analysis, figures | Claude runs, you check | Final tables and hazard map |
| Apr–May | Write the paper. Submit to the Journal of Emerging Investigators while you are still a high-school student. | You | Submitted |
| Jun–Jul | ACM ASSETS 2027 Posters & Demos, if its dates and prior-publication rules allow | You | Submitted |

**Pick the main venue by January.** A CHI or ASSETS poster is published in the ACM Digital Library. Check whether that conflicts with JEI's rules before submitting to both.

## 8. Roles

- **You:** decisions, recordings, interviews, checking warning sources and annotation, and writing the paper in your own words. You must be able to explain every choice, such as why 250 ms, why T, and why held-out locations.
- **Claude:** code changes, replays, evaluator runs, figures, and checking drafts.
- **Disclosure:** state AI assistance in the paper. Most venues require it.

## 9. Paper outline

1. Introduction: which hazards matter to blind pedestrians, and what a phone's depth sensor can catch.
2. Related work: Hamilton-Fletcher et al.; Dimas et al.; WalkVLM; GlanceAR; Apple Magnifier's LiDAR detection features.
3. Interviews: needs and hazard ranking (RQ3).
4. System: Bagdar's pipeline and the low-obstacle rule.
5. Evaluation protocol: dev vs test, freezing, annotation, metrics, and the safety setup for hazards.
6. Results: Part A (RQ1), then the hazard map (RQ2).
7. Limitations: iPhone Pro LiDAR only, indoor, static objects, a sighted walker, some hazard walks on a cart, offline replay, no measured audio latency.
8. Conclusion, data and code availability, AI disclosure.

## 10. Risks and fallbacks

| Risk | Fallback |
| --- | --- |
| Few interviewees | Keep T = 1.5 s, show the sensitivity check, and use the hazard order in section 5. State it as a limitation. |
| Fewer than 5 locations | Report per location and call it a multi-site case study |
| Candidate fails on held-out data | Publish the negative result; the protocol makes it credible |
| High false-alarm rates (development control walks showed 9–15 non-target episodes per minute in the LiDAR branch, some on real railings) | Report honestly. Compare against M from the interviews. |
| No safe setup for stairs or a step down | Skip that hazard and say why |
| Too many sessions | Record hazards in interview rank order and drop the lowest-ranked |
| Exams and time | **Minimum viable paper:** corridor_08 + 2 locations + 5 interviews + the top 2 hazards from the interviews |

## 11. Decision log

| Date | Decision | Reason |
| --- | --- | --- |
| 2026-12-06 | v2 replaces v1 as the working plan. Primary question moves to the low-obstacle rule. `camera_only` arm added. Android arm dropped. Interviews set T and M for the final test. | See section 1. No held-out data had been recorded. |
| 2026-12-07 | Part B hazard map added: thin pole, head-height obstacle, closed glass door and step down, next to Part A's objects. It is reported descriptively with the same frozen methods. Every recording is labelled `dev` or `test` before recording. Exploratory `dev` sessions are allowed before the final freeze. | Low objects alone are a narrow target that canes usually handle, and the hazards canes miss were absent. Variety must not leak into the final test. No held-out data had been recorded. |
| 2026-12-08 | `camera_only` added to the runner and `frozen.json` as the first method. It reads the `yolo_midas_measured_height` decision that the frozen replay already computes (lens height 1.20 m), so no model or LiDAR method changed. Annotation files must set `split` (`dev` or `test`), and the runner copies it into the manifest. | Required before corridor_08 by section 3. Reusing the frozen replay's decision keeps the camera arm on exactly the same frames and models as the LiDAR arms. No held-out data had been recorded. |

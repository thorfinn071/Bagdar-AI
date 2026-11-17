# Quality observer v2: bounded implementation and evaluation

Date: 2026-10-28. Plan recorded before v2 implementation or corpus generation.

## Goal and boundaries

Test whether a conservative pixel-only diagnostic reduces structured evidence on
blurred/noisy charts while retaining useful sharp sparse evidence. Preserve v1,
its evaluated holdout and its failed result. Add separate v2 files. Production
BlurDetector, admission, freshness, SOS and movement authority are unchanged.
No app integration, Android build, device, audio, TalkBack or walking claims.

## Candidate hypothesis

Measure mixed residual separately from spatial differences at distances 1, 2, 4
and 8 in non-overlapping tiles. A low tile percentile describes variation present
even outside the strongest edges. Diffuse variation may be texture or correlated
noise: return unknown rather than infer that small residual means no blur.
Measure local edge-profile concentration in horizontal and vertical directions
separately after light smoothing. Retain broad and concentrated evidence counts;
conflicting directions/profiles remain unknown. Thin curved structures use local
absolute gradient energy rather than the difference of two distant endpoints.
Constants are engineering hypotheses, not calibrated noise/blur thresholds.

Background: [Colom and Buades](https://www.ipol.im/pub/art/2013/90/)
explain the geometry/noise confound; [Chen and Bovik](https://live.ece.utexas.edu/publications/2009/mc_qomex09.pdf)
motivate examining multiple resolutions and limitations of edge-only scores.
This is an original diagnostic, not an implementation of either estimator.

## Sequence

1. Implement self-contained pure Dart v2 and targeted input/padding/uncertainty,
   curved-line, directional-conflict and nonfinite-output checks.
2. Add a versioned generator, scorer and validator/reporter. Freeze exact bytes
   of protocol, candidate, comparator and tools before generating/scoring inputs.
   Use new family names AND geometry algorithms, and seeds disjoint from both
   existing quality protocols. Seed variation must actually change pixels.
3. Generate development only first. Candidate changes are allowed only before
   final freeze and holdout generation; preserve every evaluated development run.
4. Freeze candidate and evaluate holdout once. Report v1 and unchanged production
   comparator on the SAME new images; do not compare percentages across corpora.
5. Validate receipts, run relevant Flutter/Python tests and analysis, seal hashes,
   and write a dated evaluation. Preserve a rejected candidate without tuning it.

## Inputs and metrics

New sparse cubic curves, rotated shapes and nonperiodic edge layouts, two sizes
(160x240, 320x480), two contrasts and two seeds per split. Paired sharp/defocus,
horizontal/vertical/diagonal motion, white/shot and correlated noise at several
spatial scales, including blur-plus-noise. Separately labelled diagnostic controls
include every 0..7 x/y phase for cells 7, 8 and 11, plus flat/noise/clipping.
The exact matrix and hypotheses live in quality_observer_protocol_v2.json.
Evaluator labels/parameters are never passed to an observer.

Report all five states, reasons, per-family/per-condition counts and runtime by
condition AND size; paired masking, sharp losses and v1/v2 transitions; directional
conflicts; all diagnostic controls. Unknown/noise/insufficient evidence is not
successful blur recognition. No pooled accuracy or perception success metric.

## Preregistered verdict

Software completion requires deterministic checked inputs, matching frozen
identities, finite outputs, no overwrite, and completed verification.
A promising research result requires zero structured results in EACH severe
blur-plus-noise holdout condition, fewer structured results than v1 in at least
one correlated-noise condition, at least 75% structured on sharp holdout overall
AND sharp sparse curves, no structured flat/noise controls, and desktop p95 below
25 ms at 320x480. Count coverage losses and unknowns explicitly. These are
screening criteria only: even a pass cannot authorize integration or movement.
Any failed criterion yields a rejected/incomplete research candidate with a
specific next hypothesis. Physical-camera performance remains not established.

## Implementation refinement before corpus freeze

The thin-curve unit check exposed cancellation/pooling across opposite edges of
a narrow stroke. V2 now measures same-sign gradient-lobe energy around each local
peak, excluding the opposite lobe. This change was made before either actual
development or holdout corpus was generated. Dedicated broad-edge, curved-stroke
and conflicting-direction checks pass. Synthetic integration fixtures use their
own 1993/1994 seeds and reduced sizes; they are not the reserved holdout.

The initial 480-image development run is preserved under
`output/simulation-lab/quality-observer-v2/development/`. It exposed excessive
profile work on already noise-dominated images. Before final freeze, early exits
were added without changing evidence precedence or thresholds; skipped scans
are explicitly marked `profilesMeasured=false`. A fresh `development-final/`
run checks state equivalence. The initial run is not overwritten or represented
as final-candidate timing. Two analyzer brace lints were also fixed before freeze.

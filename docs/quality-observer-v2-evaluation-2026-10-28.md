# Quality observer v2 evaluation

Date: 2026-10-28. Desktop software experiment. **Rejected research candidate**:
the fixed candidate improves one correlated-noise failure and sparse curved
structure, but misses the preregistered sharp-coverage requirement and retains
directional-blur failures. No production integration or movement promotion.

## What was implemented

- Separate self-contained pixel-only `ImageQualityObserverV2`; v1 stays intact.
- Mixed residual plus low-percentile tile variation at distances 1/2/4/8.
  Diffuse variation remains texture/noise ambiguity, not a calibrated noise level.
- Horizontal/vertical local same-sign gradient-lobe concentration, retaining
  broad/concentrated conflicts. Opposite sides of thin strokes are not pooled.
- Early exits preserve evidence precedence and mark skipped profiles unmeasured.
- Separate versioned generator, three-way scorer, full-matrix validator/reporter,
  first-attempt/partial-result preservation and no-overwrite evidence seals.
  Labels and transform parameters never enter an observer API.

See the [prerecorded plan and criteria](quality-observer-v2-protocol-2026-10-28.md)
and [exact protocol](../tool/simulation/quality_observer_protocol_v2.json).

## Frozen experiment

Final candidate SHA-256:
`02b036f98b6ac2289054b487cb0f7aac05abfb8c621ef1951b68efe4e748c4a8`.
Protocol SHA-256:
`4c33d090e891942f26c8c20452fb1da5940a1a2589d224a559a265e352f89a62`.

Final-candidate inputs: **1,360 images**: 480 development, 480 holdout and
400 diagnostic controls (384 phase variants, 16 flat/noise/clipping controls).
Each experimental split has six seeded drawings, each at two sizes and two
contrasts: 24 base variants with 20 transforms each. These are dependent optical
variants, not 1,360 independent real-world scenes. Development and holdout use
different geometry algorithms/families and seeds, disjoint from both v1 protocols.

The first 480-image development run exposed unnecessary profile work on noisy
images and is preserved separately. Before holdout generation, an early-exit
optimization and two brace lint fixes produced the final source. All **480/480**
development evidence states AND reasons were unchanged; no thresholds changed.
The optimization does not promise equivalence on arbitrary unseen pixels.

The holdout generator required a complete matching development result. Candidate,
v1, production filter, scorer, generator, reporter and historical split protocols
were frozen by hash. The real holdout was generated after final development and
scored once. No source, thresholds or screening criteria changed afterward.

## Same-pixel holdout comparison

Each row contains 24 images unless noted. `Structured` means local optical
structure, never absence of blur everywhere, useful perception, or admission.

| Condition | Production admits | V1 evidence | V2 evidence |
|---|---:|---|---|
| Sharp | 11/24 | 14 structured; 10 insufficient | 16 structured; 8 unknown |
| Defocus 3 | 0/24 | 16 unknown; 8 blur suspected | 24 unknown |
| Defocus 6 | 0/24 | 12 insufficient; 12 blur suspected | 20 unknown; 2 insufficient; 2 blur suspected |
| Defocus 6 + white noise | 24/24 | 24 noise dominated | 24 noise dominated |
| Defocus 6 + shot noise | 24/24 | 24 noise dominated | 24 noise dominated |
| Defocus 6 + correlated noise, scale 1 | 24/24 | **24 structured** | **24 unknown** |
| Defocus 6 + correlated noise, scale 3 | 0/24 | 24 unknown | 24 unknown |
| Defocus 6 + correlated noise, scale 7 | 0/24 | 24 blur suspected | 24 unknown |
| Horizontal motion 17 | 0/24 | 10 structured | **4 structured**, 20 unknown |
| Vertical motion 17 | 0/24 | 5 structured | **7 structured**, 17 unknown |
| Diagonal motion 17 | 0/24 | 8 structured | **9 structured**, 15 unknown |
| Each motion direction + scale-3 correlated noise | 0/24 each | 24 unknown each | 24 unknown each |

Scale-1 correlated-noise masking improved on this corpus, but it was converted
to uncertainty, not correct blur recognition. Vertical and diagonal motion have
MORE structured results than v1. These regressions independently prevent a claim
that v2 solves directional blur. Strong structure can survive in an unaffected
direction; axis profiles do not resolve all orientations or establish blur absence.

The full condition/reason/transition data, including noise-only and dark controls,
are in the [compact receipt](_baseline_logs/quality_observer_v2_2026-10-28.json)
and generated `holdout/summary.json`.

## Sharp coverage and diagnostic losses

| Sharp holdout family | V1 structured | V2 structured |
|---|---:|---:|
| Sparse sine strokes | 3/8 | **8/8** |
| Elliptic annuli | 7/8 | 4/8 |
| Offset chevron bands | 4/8 | 4/8 |

Overall structured coverage is **16/24 = 66.7%**, below the frozen **75%**
requirement. V2 loses six v1-structured sharp cases and gains eight formerly
insufficient cases; a small net increase cannot conceal the losses. The eight
unknown sharp cases are ambiguous profile concentration, not noise rejection.

All **384/384** periodic sharp phase controls are unknown in v2. V1 calls all
structured. The production filter admits 28/64 cell-8 phases at each size, versus
64/64 for cells 7 and 11. V2 does NOT solve that aliasing problem by recognizing
sharp periodic structure: it abstains on every periodic control.

No flat/noise/clipping control becomes structured. Correlated flat fields are
unknown; white/shot fields are noise dominated; unclipped flats have insufficient
structure; clipped flats are unknown. None is evidence of successful perception.

## Cost and frozen verdict

All five screening criteria other than overall sharp coverage pass. Therefore
the fixed verdict is **rejected_research_candidate**. No automatic integration
or production gate modification follows even from a promising screening result.

At 320x480, the largest condition-level v2 p95 in final development is **15.312 ms**;
in holdout it is **13.223 ms**, below the predeclared 25 ms screen. The first,
unoptimized development run reached 55.561 ms for one condition. Those runs have
different source hashes; their timings are not interchangeable.

Timing is one desktop Dart/JIT call per image, including allocation/cold effects,
excluding file IO. Main final scoring ran after tests/analysis completed. Ordinary
experimental condition/size groups have 12 samples, so nearest-rank p95 equals
their maximum. These small samples do not establish stable phone cost, tail
latency, thermal behavior or native inference performance.

## Verification and evidence

- **22** focused Flutter checks pass, including the existing v1 observer/freeze
  and production benchmark input contracts, plus eight new v2 checks.
- **29** simulation Python checks pass, including six v2 test methods with actual
  Dart scoring of reduced fixture corpora and corruption/no-overwrite cases.
- Whole-project `flutter analyze --no-pub`: **no issues found**.
- Development and holdout source/pixel identities checked before/after scoring;
  full matrix, partial/final result agreement and finite metrics validated.
- Original production source is unchanged:
  `d7cbef341199a793a9226b9dd42966d1094dd47f1f2e92ae0c1f0da07956cf0b`.
- V1 source is unchanged:
  `5d8bf9760896cc8287c28115800224cbc4b2103d7d015711f0e67c81f12f0e56`.

Local generated artifacts are under `output/simulation-lab/quality-observer-v2/`:
`development/`, `development-final/`, `holdout/` and `verification/`. Each corpus
has a no-overwrite `seal.json`: 495 bound files for each development run, 895 for
holdout. Logs, manifest/result/source hashes and the state-equivalence check are
bound by the compact receipt. Generated inputs/results are local ignored files;
they have not been uploaded to the private research release. Reproduction
commands are in the [simulation guide](../tool/simulation/README.md).

The first unit pass failed thin-curve classification and a diffuse-texture reason
check. The same-sign lobe correction and stronger explicit texture control were
made before actual corpus generation. The initial analyzer found two brace lints;
the final whole-project analysis is clean. Failures were not holdout results.

Full Flutter suite, APK/emulator runs, real camera, audio, TalkBack and physical
device cost were not run for this offline change. They are separate from the
focused checks. `promotionAllowed=false`; generic geometry stays shadow-only and
walking guidance stays disabled.

## Next bounded work

Do not promote this candidate or tune it on these holdout cases. A successor
needs a new unseen protocol addressing orientation and profile ambiguity, sharp
periodic/low-contrast coverage, and cases where noise and blur are intrinsically
ambiguous. The immediate practical evidence gap remains a named-phone stationary
session; use the [device checklist](stationary-device-acceptance-checklist-2026-10-27.md).
Minute-scale lifecycle/thermal work and independently labelled physical perception
scenes remain uncompleted by this experiment.

"""Hold the side-unknown follow-up while a nearer warning is still armed.

Development replay only. Each turn experiment cue stream runs through the
Kotlin Research sequence twice: unchanged and with the follow-up hold.
Warning requests must match tick for tick. Targets are read only for scoring.
"""

import csv
from itertools import groupby
import json

from audit_side_check import DRIVER, replay, score, write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
from replay_turns import OUT as TURNS, PAIR_DRIVER, arguments, load_streams
from walk_geometry import HERE

OUT = TURNS.parent / "followups"
# The 14 December turn replay. The unchanged streams must reproduce it.
TURN_FRAMES = TURNS / "frames.csv"
TURN_FRAMES_SHA = "cea2d927ef543dff3f161521662971dea5d3c5c87452bad8d2c9267d0b7b4846"
SPEECH_US = 1_500_000  # Simulated utterance in SideCheckReplay.java.
HOLD = "_hold"
IDENTITY = ("walk", "frame", "t_us", "request")
CUT_FIELDS = ["stream", "walk", "frame", "cue", "by_frame", "by", "after_us"]


def interruptions(rows, stream):
    """Requests replaced by another request before their simulated speech ends.

    A cancellation with no new request within 1.5 s is not visible here.
    """
    cut = []
    for walk, group in groupby(rows, key=lambda r: r["walk"]):
        requests = [r for r in group if r[stream] != "-"]
        for before, after in zip(requests, requests[1:]):
            if after["t_us"] - before["t_us"] < SPEECH_US:
                cut.append(dict(stream=stream, walk=walk, frame=before["frame"], cue=before[stream],
                                by_frame=after["frame"], by=after[stream],
                                after_us=after["t_us"] - before["t_us"]))
    return cut


def outcomes(rows, label):
    """Where each unchanged side-unknown request went once the hold applies."""
    held = label + HOLD
    result = []
    for walk, group in groupby(rows, key=lambda r: r["walk"]):
        frames = list(group)
        for i, row in enumerate(frames):
            if row[label] != "UNKNOWN":
                continue
            later = next((r for r in frames[i:] if r[held] != "-"), None)
            if later is None:
                outcome = "dropped"
            elif later[held] == "UNKNOWN":
                outcome = "same_tick" if later is row else "delayed"
            else:
                outcome = "warning_first" if later[held] == "WARNING" else "side_cue"
            result.append(dict(stream=label, walk=walk, frame=row["frame"], t_us=row["t_us"],
                               target_m=row["target_m"], outcome=outcome,
                               next_frame=later and later["frame"], next_cue=later and later[held],
                               next_range_m=later and later["range_m"],
                               wait_us=later and later["t_us"] - row["t_us"]))
    return result


def compare(args, streams, reference):
    rows = []
    for label, cues in streams.items():
        trial = replay(args, False, cues, hold=True)
        if not rows:
            rows = [{k: r[k] for k in ("walk", "kind", "frame", "t_us", "target_m", "range_m", "request")}
                    for r in trial]
        for row, current, saved in zip(rows, trial, reference, strict=True):
            if (any(current[k] != row[k] for k in (*IDENTITY, "range_m")) or
                    any(str(row[k]) != saved[k] for k in IDENTITY) or current["early_patch"] != saved[label]):
                raise ValueError(f"{label} no longer reproduces the turn replay at {row['walk']} {row['frame']}")
            if (current["early_patch"] == "WARNING") != (current["early_hold"] == "WARNING"):
                raise ValueError(f"The hold moved a warning at {row['walk']} {row['frame']}")
            row[label] = current["early_patch"]
            row[label + HOLD] = current["early_hold"]
    return rows


def main():
    args = arguments(__doc__)
    if digest(TURN_FRAMES) != TURN_FRAMES_SHA:
        raise ValueError("Expected the 14 December turn replay frames")
    with TURN_FRAMES.open(encoding="utf-8") as file:
        reference = list(csv.DictReader(file))
    _, streams = load_streams(args)
    rows = compare(args, streams, reference)
    labels = [*streams, *(label + HOLD for label in streams)]
    totals, walks = score(rows, ["request", *labels])
    cut = [c for label in labels for c in interruptions(rows, label)]
    moved = [o for label in streams for o in outcomes(rows, label)]
    summary = {"recordings": len({r["walk"] for r in rows}), "samples": len(rows), "streams": totals,
               "interrupted": {label: {"all": sum(c["stream"] == label for c in cut),
                                       "unknown": sum(c["stream"] == label and c["cue"] == "UNKNOWN" for c in cut)}
                               for label in labels},
               "unknown_outcomes": {label: {k: sum(o["stream"] == label and o["outcome"] == k for o in moved)
                                            for k in ("same_tick", "delayed", "warning_first",
                                                      "side_cue", "dropped")}
                                    for label in streams},
               "sha256": {p.name: digest(p) for p in (TURN_FRAMES, DRIVER, PAIR_DRIVER,
                                                      KOTLIN_CLASSES / CAPTURE_PACKAGE / "SideCheckSequence.class",
                                                      HERE / "audit_side_check.py", HERE / "replay_turns.py",
                                                      HERE / "replay_followups.py")}}
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "frames.csv", rows)
    write_csv(OUT / "walks.csv", walks)
    write_csv(OUT / "interruptions.csv", cut, CUT_FIELDS)
    write_csv(OUT / "unknown_outcomes.csv", moved)
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    print(f"{len(rows)} ticks across {summary['recordings']} development recordings")
    for label in labels:
        s = totals[label]
        print(label, "ahead", s["ahead"]["in_range"], ">=1.5", s["ahead"]["at_least_1_5"],
              "empty", s["empty"]["warned"], "beside", s["beside"]["warned"],
              "railing", s["real_hazard"]["warned"],
              "unknown", sum(k["unknown"] for k in s.values()),
              "interrupted", summary["interrupted"][label]["unknown"])


if __name__ == "__main__":
    main()

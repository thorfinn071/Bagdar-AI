"""Test the side-unknown hold over simulated warning and follow-up durations."""

from collections import Counter
import csv
from itertools import groupby, product
import json
from pathlib import Path

from audit_side_check import DRIVER, SPEECH_MODES as MODES, replay, write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
from replay_followups import OUT as FOLLOWUPS
from replay_turns import arguments, load_streams

OUT = FOLLOWUPS.parent / "speech-timing"
REFERENCE = FOLLOWUPS / "frames.csv"
FROZEN = "60bb15c72fc17e6726c9895afde15163b9578e4b9ff6a0aa4c1d62195e55498d"
TIMINGS = tuple(product((1000, 1500, 2000), (1000, 1500, 2000, 2500)))
PROTECTED = {"WARNING", "CHECK_LEFT", "CHECK_RIGHT"}


def followups(rows, column, duration_ms):
    """Distinguish replacement, explicit cancellation and incomplete observation."""
    for walk, group in groupby(rows, key=lambda r: r["walk"]):
        frames = list(group)
        events = [r for r in frames if r[column] != "-"]
        for i, event in enumerate(events):
            if event[column] != "UNKNOWN":
                continue
            after = events[i + 1] if i + 1 < len(events) else None
            observed = (after or frames[-1])["t_us"] - event["t_us"]
            if observed >= duration_ms * 1000:
                outcome = "time_available"
            elif after is None:
                outcome = "clip_ended"
            elif after[column] == "CANCEL":
                outcome = "cancelled"
            else:
                outcome = "replaced"
            yield dict(walk=walk, frame=event["frame"], t_us=event["t_us"], outcome=outcome,
                       observed_us=observed, next_frame=after and after["frame"], next=after and after[column])


def check(rows, frozen, label, timings=TIMINGS):
    for row, saved in zip(rows, frozen, strict=True):
        if any(str(row[k]) != saved[k] for k in ("walk", "frame", "t_us", "request", "range_m")):
            raise ValueError("Mismatched replay input")
        for key, source in (("immediate_1500_1500", label), ("hold_1500_1500", label + "_hold")):
            if ("-" if row[key] == "CANCEL" else row[key]) != saved[source]:
                raise ValueError(f"Frozen {source} cue changed at {row['walk']} {row['frame']}")
        for w, u in timings:
            cues = [row[f"{mode}_{w}_{u}"] for mode in MODES]
            if any(c in PROTECTED for c in cues) and len(set(cues)) != 1:
                raise ValueError(f"Warning or side cue moved at {row['walk']} {row['frame']}")


def summarize(rows, label, timings=TIMINGS):
    counts, events = [], []
    for w, u in timings:
        for mode in MODES:
            column = f"{mode}_{w}_{u}"
            info = dict(stream=label, warning_ms=w, followup_ms=u, mode=mode)
            outcomes = list(followups(rows, column, u))
            events.extend({**info, **e} for e in outcomes)
            totals = Counter(e["outcome"] for e in outcomes)
            counts.append(dict(**info, warnings=sum(r[column] == "WARNING" for r in rows),
                               side=sum(r[column].startswith("CHECK_") for r in rows),
                               unknown=len(outcomes), replaced=totals["replaced"], cancelled=totals["cancelled"],
                               time_available=totals["time_available"], clip_ended=totals["clip_ended"]))
    return counts, events


def main():
    args = arguments(__doc__)
    if digest(REFERENCE) != FROZEN:
        raise ValueError("Expected the frozen December 15 follow-up comparison")
    with REFERENCE.open(encoding="utf-8") as file:
        saved = list(csv.DictReader(file))
    _, streams = load_streams(args)
    counts, events, nominal = [], [], []
    for label, cues in streams.items():
        rows = replay(args, False, cues, timings=TIMINGS)
        check(rows, saved, label)
        totals, messages = summarize(rows, label)
        counts.extend(totals)
        events.extend(messages)
        for row in rows:
            fields = {k: row[k] for k in ("walk", "frame", "t_us", "range_m")}
            nominal.append(dict(stream=label, **fields, **{mode: row[f"{mode}_1500_1500"] for mode in MODES}))
        for t in totals:
            if t["warning_ms"] == t["followup_ms"] == 1500:
                print(label, t["mode"], "warnings", t["warnings"], "unknown", t["unknown"],
                      "replaced", t["replaced"], "cancelled", t["cancelled"], "end", t["clip_ended"])
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "counts.csv", counts)
    write_csv(OUT / "unknown.csv", events)
    write_csv(OUT / "nominal.csv", nominal)
    inputs = (REFERENCE, DRIVER, Path(__file__), Path(__file__).with_name("audit_side_check.py"),
              KOTLIN_CLASSES / CAPTURE_PACKAGE / "SideCheckSequence.class")
    report = {"recordings": len({r["walk"] for r in saved}), "ticks": len(saved),
              "timing_pairs": len(TIMINGS), "streams": list(streams), "modes": MODES,
              "sha256": {path.name: digest(path) for path in inputs}}
    (OUT / "summary.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

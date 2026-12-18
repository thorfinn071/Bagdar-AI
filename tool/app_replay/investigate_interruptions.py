"""Trace neutral speech interrupted by warnings, and compare a replay-only wait.

The Kotlin sequence runs before scoring. Join the two policies by the warning
that owns a follow-up, never by the nearest request in another episode.
"""

from collections import Counter, deque
import csv
from itertools import groupby, product
import json
from pathlib import Path
from tempfile import TemporaryDirectory

from audit_side_check import DRIVER, replay, write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
from replay_speech_timing import (FROZEN, MODES, PROTECTED, REFERENCE, TIMINGS,
                                  check, followups, summarize)
from replay_turns import arguments, load_streams

OUT = REFERENCE.parent.parent / "interruption-audit"
COMBINED = "moving_and_paused"
SWEEP = tuple(product(range(1000, 2001, 100), range(1000, 2501, 100)))
# December 15 controls. Reconstruct them from this run, without touching those files.
CONTROL = {
    "nominal.csv": "7c62b218e06c849aefbf3643f23283edae3e9d7efcb11c0843702aa53721de81",
    "counts.csv": "dcb93bcfa11d71ab4ff54c19a40557857ed3bf21fb1b209970b01732852f8a31",
    "unknown.csv": "4a207039bf94b9dab4a641dc4289accb8f54a2892fc39faeb22f6907192d9b7f",
}


def trigger(first, gap_us, initial_range, current_range):
    """Decode both Kotlin predicates. An initial/rearmed warning takes precedence."""
    if first:
        return "initial_or_rearmed"
    near = initial_range > 1.15 and current_range <= 1.0
    renewal = gap_us >= 2_000_000
    if near and renewal:
        return "near_and_renewal"
    if near:
        return "near"
    if renewal:
        return "renewal"
    raise ValueError("Warning without a matching trigger")


def paired(frames, w, u):
    old, trial, evidence = (f"{key}_{w}_{u}" for key in ("finish", "renewal", "evidence"))
    outcomes = {key: {e["frame"]: e for e in followups(frames, key, u)} for key in (old, trial)}
    episodes, ranges = [], deque()
    last = source = None
    for row in frames:
        frame, now = row["frame"], row["t_us"]
        a, b, support = row[old], row[trial], row[evidence]
        if a != b and (a in PROTECTED or b in PROTECTED):
            raise ValueError(f"Protected cue moved at {row['walk']} {frame} for {w}/{u}")
        if support not in ("first", "accepted", "start_only", "-"):
            raise ValueError("Unexpected confirmation trace")
        metres = None if row["range_m"] == "null" else float(row["range_m"])
        if metres is None or (ranges and now - ranges[-1][0] >= 250_000):
            ranges.clear()
        if metres is not None:
            ranges.append((now, metres))
            while now - ranges[0][0] > 400_000:
                ranges.popleft()
        if a == "WARNING":
            if support not in ("first", "accepted") or metres is None:
                raise ValueError("Unconfirmed warning")
            gap = None if last is None else now - last["t_us"]
            if support == "accepted" and source is None:
                raise ValueError("No preceding warning")
            cause = trigger(support == "first", gap, source, metres)
            if episodes:
                episodes[-1].update(next_warning=frame, trigger=cause, next_range_m=metres,
                                    last_confirmation=last["frame"], gap_at_warning_us=gap)
            episodes.append(dict(walk=row["walk"], warning_frame=frame, initial_range_m=metres,
                                 next_warning=None, trigger=None, next_range_m=None,
                                 last_confirmation=None, gap_at_warning_us=None))
            source = metres
        elif support == "first":
            raise ValueError("First confirmation without a warning")
        if support in ("first", "accepted"):
            last = row
        if a == "UNKNOWN" or b == "UNKNOWN":
            if not episodes or last is None:
                raise ValueError("Unpaired neutral message")
            item = episodes[-1]
            for key, name in ((old, "control"), (trial, "trial")):
                if row[key] != "UNKNOWN":
                    continue
                if name in item:
                    raise ValueError("Repeated neutral message for one warning")
                item[name] = outcomes[key][frame]
            if a == "UNKNOWN":
                drop = max(m for _, m in ranges) - metres if ranges else None
                item.update(confirmation_frame=last["frame"], gap_at_request_us=now - last["t_us"],
                            support=support, range_m=metres, range_samples=len(ranges),
                            decrease_m=drop)
    for item in episodes:
        before, after = item.pop("control", None), item.pop("trial", None)
        if not before and not after:
            continue
        if not before or (after and after["t_us"] < before["t_us"]):
            raise ValueError("New or earlier neutral request")
        if before["next"] == "WARNING" and before["next_frame"] != item["next_warning"]:
            raise ValueError("Replacement crosses warning episodes")
        yield dict(**item, frame=before["frame"], control=before["outcome"],
                   observed_us=before["observed_us"], margin_us=before["observed_us"] - u * 1000,
                   trial_frame=after and after["frame"], trial=after["outcome"] if after else "withheld",
                   delay_us=after and after["t_us"] - before["t_us"])


def compare(rows, label, timings=TIMINGS):
    totals, events = [], []
    for w, u in timings:
        info = dict(stream=label, warning_ms=w, followup_ms=u)
        pairs = [e for _, group in groupby(rows, key=lambda r: r["walk"]) for e in paired(list(group), w, u)]
        events.extend({**info, **e} for e in pairs)
        counts = dict(**info, warnings=sum(r[f"finish_{w}_{u}"] == "WARNING" for r in rows))
        for policy in ("control", "trial"):
            stats = Counter(e[policy] for e in pairs)
            for outcome in ("time_available", "replaced", "cancelled", "clip_ended", "withheld"):
                counts[f"{policy}_{outcome}"] = stats[outcome]
        counts["lost_available"] = sum(e["control"] == "time_available" and
                                       e["trial"] != "time_available" for e in pairs)
        counts["delayed"] = sum(bool(e["delay_us"]) for e in pairs)
        totals.append(counts)
    return totals, events


def main():
    args = arguments(__doc__)
    if digest(REFERENCE) != FROZEN:
        raise ValueError("Expected the frozen December 15 follow-up comparison")
    with REFERENCE.open(encoding="utf-8") as file:
        saved = list(csv.DictReader(file))
    _, streams = load_streams(args)
    baseline = {key: [] for key in CONTROL}
    results, events = [], []
    sweep, sweep_events = [], []
    for label, cues in streams.items():
        timings = SWEEP if label == COMBINED else TIMINGS
        rows = replay(args, False, cues, timings=timings, renewal=True)
        check(rows, saved, label, timings)
        counts, messages = summarize(rows, label)
        baseline["counts.csv"].extend(counts)
        baseline["unknown.csv"].extend(messages)
        for row in rows:
            fields = {k: row[k] for k in ("walk", "frame", "t_us", "range_m")}
            baseline["nominal.csv"].append(dict(stream=label, **fields,
                                                **{m: row[f"{m}_1500_1500"] for m in MODES}))
        totals, details = compare(rows, label, timings)
        if label == COMBINED:
            sweep, sweep_events = totals, details
        results.extend(r for r in totals if (r["warning_ms"], r["followup_ms"]) in TIMINGS)
        events.extend(r for r in details if (r["warning_ms"], r["followup_ms"]) in TIMINGS)
    with TemporaryDirectory() as tmp:
        for name, expected in CONTROL.items():
            path = Path(tmp) / name
            write_csv(path, baseline[name])
            if digest(path) != expected:
                raise ValueError(f"December 15 control changed in {name}")
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "comparison.csv", results)
    write_csv(OUT / "followups.csv", events)
    write_csv(OUT / "sweep.csv", sweep)
    write_csv(OUT / "sweep-followups.csv", sweep_events)
    paths = [REFERENCE, DRIVER, Path(__file__), Path(__file__).with_name("audit_side_check.py"),
             Path(__file__).with_name("replay_speech_timing.py"),
             KOTLIN_CLASSES / CAPTURE_PACKAGE / "SideCheckSequence.class",
             OUT / "comparison.csv", OUT / "followups.csv", OUT / "sweep.csv", OUT / "sweep-followups.csv"]
    summary = dict(recordings=len({r["walk"] for r in saved}), ticks=len(saved),
                   timing_pairs=len(TIMINGS), streams=list(streams), controls=CONTROL, sweep_pairs=len(sweep),
                   sha256={p.name: digest(p) for p in paths})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    groups = {label: [r for r in results if r["stream"] == label] for label in streams}
    for label, subset in [*groups.items(), (COMBINED + " sweep", sweep)]:
        print(label, "across", len(subset), "duration pairs")
        for measure in ("replaced", "cancelled", "time_available", "clip_ended", "withheld"):
            print(" ", measure, *(sum(r[f"{p}_{measure}"] for r in subset) for p in ("control", "trial")))


if __name__ == "__main__":
    main()

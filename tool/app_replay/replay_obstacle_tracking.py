"""Measure low-surface identity in shadow, keeping every ordinary decision unchanged."""

from collections import Counter
import json
from pathlib import Path
from tempfile import TemporaryDirectory

from audit_side_check import write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
import replay_depth_priority as priority
from replay_turns import arguments
import stress_depth as stress

OUT = priority.OUT.parent / "tracking"
FROZEN = {
    "runs.csv": "ed1683a0f7949c1f11e9c776eea7b6f58e8fa2d5582435fcd88cced64c704309",
    "walks.csv": "fb55200e555667b1afff9a959c56dfb6d4da94a40d7ea2da9f3c7edb21f11ae9",
    "requests.csv": "4854de924527c546f7ca1586d0c6fc582c26dc7e0239ea137693b29899e27822",
}
PAIRS = "2610cae19db16d545355ade9577940afb24be9d84160501b05c9b35dc3ffae4e"
CONFIRMED = {"FIRST", "NEW", "SAME", "RETURN"}
UNRESOLVED = {"MISSING", "AMBIGUOUS", "PENDING"}


def parse(trace, cost):
    if cost == stress.SKIP:
        if trace:
            raise ValueError("Skipped tick supplied a track")
        return "SKIP", 0, False
    state, number, support = trace.split(",")
    track = int(number)
    if (state not in CONFIRMED | UNRESOLVED or track < 0 or (track > 0) != (state in CONFIRMED)
            or support not in ("true", "false")):
        raise ValueError("Invalid association")
    if not 0 <= cost < stress.TTL_US and (track or state != "MISSING" or support != "false"):
        raise ValueError("Stale or unavailable evidence")
    return state, track, support == "true"


def scripted(command, cases):
    """Score identity after processing. Neither the change time nor labels reach the tracker."""
    results = []
    for spec, ticks, diagnostics in stress.scripted_runs(command, cases):
        events = stress.requests(ticks, ticks[-1]["t_us"])
        warnings = [r["t_us"] for r in events if r[stress.CONTROL] == "WARNING"]
        comparison = [r["t_us"] for r in events if r[stress.TRIAL] == "WARNING"]
        observations = []
        for tick, (trace, cost) in zip(ticks, diagnostics, strict=True):
            state, number, supported = parse(trace, cost)
            if tick and number:
                observations.append((tick["done_us"], state, number, supported))
        start, end = spec["second_tick"] * 100_000, spec["end_tick"] * 100_000
        if not comparison or comparison[0] >= start:
            raise ValueError("Missing first request")
        first = next((n for t, _, n, _ in observations if t == comparison[0]), None)
        second = [(t, state, n, ok) for t, state, n, ok in observations if start <= t <= end]
        if not first or not second:
            raise ValueError("Expected measurable scripted targets")
        t, state, number, _ = second[0]
        identity = "same" if first == number else "new" if state == "NEW" else "unresolved"
        # This is the earliest ordinary evidence for a separate object, never a speech command.
        supported = next((ts for ts, _, n, ok in second if ok and number == n), None)
        ordinary = next((ts for ts in warnings if start <= ts <= end), None)
        previous = next((ts for ts in comparison if start <= ts <= end), None)
        distinct = spec["case"] in ("ordinary", "brief") or spec["shift_cm"] != 0
        results.append(dict(**spec, distinct=distinct, identity=identity, first_id=first, second_id=number,
                            identity_us=t, ordinary_support_us=supported, ordinary_second_us=ordinary,
                            old_shadow_second_us=previous, old_shadow_requests=" ".join(map(str, comparison)),
                            conflict=identity == "new" and supported is not None and
                            supported - comparison[0] < 1_500_000,
                            extra_switches=sum(s == "NEW" for _, s, _, _ in second[1:])))
    return results


def split_trace(raw, ordinary):
    """Remove diagnostics before running the unmodified priority comparison."""
    with raw.open(encoding="ascii") as source, ordinary.open("w", encoding="ascii") as target:
        for line in source:
            measurements, suffix = line.rstrip("\r\n").split("\t", 1)
            print(measurements, file=target)
            yield suffix.split("\t")


def recorded(groups, expected, matrices, counts, raw, tmp):
    ordinary = Path(tmp) / "ordinary.txt"
    associations = list(split_trace(raw, ordinary))
    rows, events = priority.evaluate(groups, expected, matrices, counts, ordinary)
    for name, data in priority.reports(rows, events).items():
        path = Path(tmp) / name
        write_csv(path, data)
        if digest(path) != FROZEN[name]:
            raise ValueError(f"Changed priority comparison {name}")
    requests = {(r["walk"], r["mode"], r["phase"], r["frame"]): r for r in events}
    lines = iter(associations)
    walks, decisions = [], []
    for walk, frames in groups.items():
        tracks = list(zip(*(next(lines) for _ in frames), strict=True))
        end = frames[-1]["t_us"]
        for i, (plan, series) in enumerate(zip(priority.PRIMARY, tracks, strict=True)):
            key = dict(walk=walk, mode=plan.mode, phase=plan.phase)
            stats = Counter()
            preview_id = None
            last_seen = {}
            for frame, entry, costs in zip(frames, series, matrices[walk], strict=True):
                main, extra = costs[3*i+1:3*i+3]
                cost = max(main, extra)
                state, number, supported = parse(entry, cost)
                if frame["t_us"] + max(0, cost) > end:
                    continue
                stats[state] += 1
                event = requests.pop((walk, plan.mode, plan.phase, frame["frame"]), None)
                if event and event["decision_us"] != frame["t_us"] + max(0, cost):
                    raise ValueError("Mismatched decision clock")
                if number:
                    last_seen[number] = frame["t_us"]
                relation = "-"
                if event and event["preview"] == "true":
                    preview_id = number
                elif event and preview_id is not None and event["ordinary"] != "-":
                    if event["ordinary"] == "WARNING":
                        relation = "unresolved"
                        if preview_id and number and supported:
                            if preview_id == number:
                                relation = "same"
                            elif frame["t_us"] - last_seen[preview_id] < 2_000_000:
                                relation = "different"
                        stats[relation] += 1
                    preview_id = None
                if event or state in ("RETURN", "NEW", "FIRST", "AMBIGUOUS"):
                    decisions.append(dict(**key, frame=frame["frame"], source_us=frame["t_us"],
                                          decision_us=frame["t_us"] + max(0, cost), state=state, track=number,
                                          ordinary_support=supported, relation=relation,
                                          **{k: event[k] if event else "-" for k in ("ordinary", "shadow", "preview")}))
            walks.append(dict(**key, **{k.lower() + "_ticks": stats[k]
                                       for k in sorted(CONFIRMED | UNRESOLVED | {"SKIP"})},
                              preview_same=stats["same"], preview_different=stats["different"],
                              preview_unresolved=stats["unresolved"]))
    if requests or next(lines, None) is not None:
        raise ValueError("Unpaired track or request")
    return {"walks.csv": walks, "decisions.csv": decisions}, digest(ordinary)


def main():
    args = arguments(__doc__)
    groups, expected = stress.references()
    if digest(stress.OUT / "pairs.csv") != PAIRS:
        raise ValueError("Expected the December 18 stress pairs")
    with TemporaryDirectory() as tmp:
        cmd, scheduler = priority.build(args, tmp)
        cmd.insert(1, "-Dbagdar.tracking=true")
        pairs = scripted(cmd, list(stress.scripts()))
        for current, old in zip(pairs, stress.cadence.read_csv(stress.OUT / "pairs.csv"), strict=True):
            if (current["old_shadow_requests"] != old["requests_us"] or
                    str(current["ordinary_second_us"] or "") != old["ordinary_second_us"]):
                raise ValueError("Scripted requests changed")
        matrices, counts = priority.schedule(scheduler, groups)
        raw = Path(tmp) / "tracking.txt"
        stress.export(args, groups, tmp, cmd, raw, plans=matrices)
        files, prior_hash = recorded(groups, expected, matrices, counts, raw, tmp)
        raw_hash = digest(raw)
    files["pairs.csv"] = pairs
    OUT.mkdir(parents=True, exist_ok=True)
    for name, rows in files.items():
        write_csv(OUT / name, rows)
    sources = [Path(__file__), Path(stress.__file__), stress.DRIVER, Path(priority.__file__), priority.DRIVER,
               *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class" for name in
                 ("LiveDepthLane", "LowFootprintTrace", "LowFootprint", "ObstacleTracker", "DepthWorkPriority"))]
    summary = dict(development_recordings=len(groups), schedules=len(priority.PRIMARY), synthetic_cases=len(pairs),
                   frozen_priority=FROZEN, frozen_pairs=PAIRS, stripped_trace_sha256=prior_hash,
                   worker_trace_sha256=raw_hash, sources={p.name: digest(p) for p in sources},
                   results={name: digest(OUT / name) for name in files})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("Scripted identities", Counter((r["distinct"], r["identity"]) for r in pairs))
    print("Recording schedules", len(files["walks.csv"]), "new", sum(r["new_ticks"] for r in files["walks.csv"]))


if __name__ == "__main__":
    main()

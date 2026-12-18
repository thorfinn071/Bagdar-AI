"""Check ordinary-first admission against the isolated ordinary stream, on development inputs."""

from dataclasses import replace
from itertools import groupby
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

import stress_depth as stress
from audit_side_check import write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
from replay_turns import arguments
from walk_geometry import HERE

OUT = stress.OUT.parent / "priority"
DRIVER = HERE / "DepthPrioritySchedule.java"
PRIMARY = stress.PRIMARY
CONTROL, TRIAL = stress.CONTROL, stress.TRIAL
PREVIOUS = {
    "requests.csv": "2ebf6efa1b94b5658fa98ed781a16c440de148cb5cdc4794058b24b577620d64",
    "runs.csv": "0c44dc8a0d6d18c99e29cc3e95cf3d21397ce160f31238b500d18272f8dfe148",
}


def build(args, tmp):
    detector = stress.build(args, tmp)
    javac = args.jdk / "bin/javac" if args.jdk else "javac"
    subprocess.run([str(javac), "-cp", detector[2], "-d", tmp, str(DRIVER)], check=True)
    return [detector[0], "-Dbagdar.priority=true", *detector[1:]], [*detector[:-1], DRIVER.stem]


def schedule(command, groups):
    payload = []
    for frames in groups.values():
        times = [f["t_us"] for f in frames]
        payload.append(f"{len(times)},{len(PRIMARY)}")
        for tick in zip(times, *(p.arrivals(times) for p in PRIMARY), strict=True):
            payload.append(",".join(map(str, tick)))
    result = subprocess.run(command, input="\n".join(payload)+"\n", text=True, check=True, stdout=subprocess.PIPE)
    lines = iter(result.stdout.splitlines())
    matrices, stats = {}, {}
    for name, frames in groups.items():
        times = [f["t_us"] for f in frames]
        columns = []
        for p in PRIMARY:
            values = list(map(int, next(lines).split(",")))
            protected, optional = values[3::2], values[4::2]
            isolated = list(replace(p, ordinary_only=True).schedule(times))
            if protected != isolated or len(optional) != len(times):
                raise ValueError(f"Ordinary admission changed in {name} {p}")
            superseded, expired, busy = values[:3]
            completed = sum(d != stress.SKIP for d in optional)
            if completed + superseded + expired + busy != sum(d != stress.SKIP for d in p.arrivals(times)):
                raise ValueError("Preview accounting changed")
            if any(d >= stress.TTL_US for d in optional):
                raise ValueError("Stale preview admitted")
            stats[name, p] = dict(preview_completed=completed, superseded=superseded,
                                  preview_expired=expired, busy=busy)
            columns.extend((isolated, protected, optional))
        matrices[name] = list(zip(*columns, strict=True))
    if next(lines, None) is not None:
        raise ValueError("Trailing admission trace")
    return matrices, stats


def merge(frame, costs, outputs):
    """Return the authoritative decision plus a separate, optional comparison input."""
    reference, ordinary, preview = outputs
    baseline, real, extra = costs
    if baseline != real or reference != ordinary:
        raise ValueError(f"Changed ordinary measurement at {frame['walk']} {frame['frame']}")
    primary = stress.decode(ordinary, frame, real)
    other = stress.decode(preview, frame, extra)
    if primary and (primary["motion"] != "ordinary" or primary["preview"] != "false"):
        raise ValueError("Preview logic ran on the ordinary path")
    if other and other[CONTROL] != "-":
        raise ValueError("Preview attempted to publish a speech request")
    if other is None and primary is None:
        return None, None
    if other is None:
        # A busy or expired optional job cannot establish patch continuity.
        other = dict(primary, preview="false", motion="unavailable", low_x="null", low_z="null")
    elif primary is not None and real != extra:
        raise ValueError("Simultaneous jobs must use the same cost profile")
    # Allow the old merge rule to read ordinary speech for comparison only.
    other[CONTROL] = primary[CONTROL] if primary else "-"
    return primary, other


def check_frozen(trace, shared):
    # Compare exact timestamps and cues to the 20 independent runs from the
    # earlier stress study. The other 27 have no additional worker contention.
    known = {(p.mode, p.phase) for p in stress.PLANS if p.ordinary_only}
    keys = ("mode", "phase", "walk", "frame", "source_us", "decision_us", "ordinary")
    def signature(r):
        return tuple(str(r[k]) for k in keys)
    old = [signature(x) for x in shared if x["ordinary_only"] == "True"]
    new = [signature(x) for x in trace if (x["mode"], x["phase"]) in known and x["ordinary"] != "-"]
    if old != new:
        raise ValueError("Frozen ordinary-only events changed")


def evaluate(groups, expected, matrices, counts, raw):
    rows, trace = [], []
    with raw.open(encoding="ascii") as file:
        for name, frames in groups.items():
            observations = [[] for _ in PRIMARY]
            matrix = matrices[name]
            for frame, costs in zip(frames, matrix, strict=True):
                head, *outputs = next(file).rstrip("\r\n").split("|")
                if head != f"{frame['frame']},{frame['t_us']}" or len(outputs) != len(costs):
                    raise ValueError("Unpaired priority measurement")
                for i, group in enumerate(observations):
                    pos = 3 * i
                    group.append(merge(frame, costs[pos:pos+3], outputs[pos:pos+3]))
            ref = expected[name]["in_range_frame"]
            reference = frames[int(ref)//2] if ref else None
            for i, (plan, series) in enumerate(zip(PRIMARY, observations, strict=True)):
                ordinary, shadow = zip(*series, strict=True)
                costs = [c[3*i+1] for c in matrix]
                end = frames[-1]["t_us"]
                published = stress.requests(ordinary, end, ordinary_only=True)
                comparison = stress.requests(shadow, end)
                if [(r["t_us"], r[CONTROL]) for r in published] != [
                        (r["t_us"], r[CONTROL]) for r in comparison if r[CONTROL] != "-"]:
                    raise ValueError("Ordinary speech clock changed")
                main = stress.score(replace(plan, ordinary_only=True), frames, costs, published, reference)
                alt = stress.score(plan, frames, costs, comparison, reference)
                if i == 0:
                    for k in ("first_frame", "in_range_frame", "early", "warnings"):
                        if ("" if alt[k] is None else str(alt[k])) != expected[name][k]:
                            raise ValueError(f"Clean preview changed on {name} {k}")
                rows.append(dict(**main, **counts[name, plan],
                                 shadow_early=alt["early"], shadow_warnings=alt["warnings"],
                                 shadow_overlaps=alt["overlap"], shadow_in_range_frame=alt["in_range_frame"],
                                 shadow_decision_us=alt["decision_us"], shadow_extra=alt["extra"]))
                for r in comparison:
                    trace.append(dict(mode=plan.mode, phase=plan.phase, walk=name, frame=r["frame"],
                                      source_us=r["source_us"], decision_us=r["t_us"], ordinary=r[CONTROL],
                                      shadow=r[TRIAL], preview=r["early_stable_1500_1500"]))
        if file.read():
            raise ValueError("Unexpected extra priority measurements")
    return rows, trace


def reports(rows, trace):
    old = stress.cadence.read_csv(stress.OUT / "requests.csv")
    check_frozen(trace, old)
    shared = [r for r in stress.cadence.read_csv(stress.OUT / "runs.csv") if r["ordinary_only"] == "False"]
    totals = []
    for p, baseline in zip(PRIMARY, shared, strict=True):
        if (p.mode, p.phase) != (baseline["mode"], int(baseline["phase"])):
            raise ValueError("Unpaired baseline")
        selected = [r for r in rows if r["mode"] == p.mode and r["phase"] == p.phase]
        current = stress.totals(selected)
        # The score schema calls the unchanged ordinary output ordinary_only.
        # Separate shadow counts show that opportunistic work was also exercised.
        for k in ("preview_completed", "superseded", "preview_expired", "busy", "shadow_early",
                  "shadow_warnings", "shadow_overlaps", "shadow_extra"):
            current[k] = sum(r[k] for r in selected)
        current["shadow_misses"] = sum(r["kind"] == "ahead" and r["shadow_in_range_frame"] is None
                                       for r in selected)
        for k in ("skipped_ordinary", "warnings", "misses", "at_least_1_5", "replaced", "real_hazard",
                  "over_250ms", "empty", "beside"):
            current["shared_" + k] = int(baseline[k])
        totals.append(current)
    return {"runs.csv": totals, "walks.csv": rows, "requests.csv": trace}


def main():
    args = arguments(__doc__)
    if any(digest(stress.OUT / k) != h for k, h in PREVIOUS.items()):
        raise ValueError("Expected the December 18 stress comparison")
    groups, expected = stress.references()
    with TemporaryDirectory() as tmp:
        detector, scheduler = build(args, tmp)
        matrices, counts = schedule(scheduler, groups)
        raw = Path(tmp) / "trial.txt"
        stress.export(args, groups, tmp, detector, raw, plans=matrices)
        rows, trace = evaluate(groups, expected, matrices, counts, raw)
        files = reports(rows, trace)
        trace_hash = digest(raw)
    OUT.mkdir(parents=True, exist_ok=True)
    for name, data in files.items():
        write_csv(OUT / name, data)
    sources = [Path(__file__), DRIVER, Path(stress.__file__), stress.DRIVER, stress.cadence.DRIVER,
               Path(stress.speed.__file__), *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{k}.class"
               for k in ("DepthWorkPriority", "DepthWorkPriority$Job", "ApproachSpeedTrial",
                         "LiveDepthLane", "SideCheckSequence", "LiveDepthReading"))]
    summary = dict(development_recordings=len(groups), schedules=len(PRIMARY),
                   checked_ordinary_ticks=sum(r["scheduled"] for r in rows),
                   checked_recording_schedules=len(rows), frozen_stress=PREVIOUS,
                   worker_trace_sha256=trace_hash, sources={p.name: digest(p) for p in sources},
                   results={name: digest(OUT / name) for name in files})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("Verified ordinary-only agreement across", len(rows), "recording schedules")
    for mode, runs in groupby(files["runs.csv"], key=lambda r: r["mode"]):
        runs = list(runs)
        print(mode, {k: sum(r[k] for r in runs) for k in ("misses", "real_hazard", "shadow_early")})


if __name__ == "__main__":
    main()

"""Causal trajectory trial on the existing dev recordings. No live output."""
from collections import defaultdict
import csv
import json
from math import hypot
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory

import baseline
import evaluate
import investigate_delays as delays
import replay_depth_priority as priority
import replay_turns as turns
import stress_depth as stress
from audit_side_check import write_csv
from export_lidar import digest, write_walk
from replay_obstacle_tracking import FROZEN
from trajectory_warning import Patch, TrajectoryWarning
from walk_geometry import HERE, REPO, WALKS, read_walks

OUT = REPO / "output/trajectory"
DRIVER = HERE / "TrajectoryLane.java"


def controls(args, manifest):
    """A new Core run has a new commit header. Check its baseline and every
    camera dispatch against the hash-pinned research run, leaving both intact."""
    run, walks = evaluate.read_log(evaluate.DEFAULT_LOG)
    original, rows = evaluate.evaluate(run, walks, manifest)
    saved = turns.read(evaluate.DEFAULT_BASELINE)
    check = baseline.compare(saved, baseline.make_baseline(run, walks, original, rows))
    if original["walks_missing"] or any(check[k] for k in ("problems", "changes", "regressions")):
        raise ValueError(f"Core replay must match baseline: {check}")
    for path, sha in delays.FROZEN.items():
        if digest(path) != sha:
            raise ValueError(f"Research input changed: {path.name}")
    events, trace = defaultdict(list), defaultdict(list)
    with delays.LOG.open(encoding="utf-8") as f:
        header = json.loads(next(f))
        if header["baseline"] != digest(evaluate.DEFAULT_BASELINE):
            raise ValueError("Changed Core reference")
        for line in f:
            e = json.loads(line)
            if "walk" in e:
                events[e["walk"]].append(e)
    with delays.TRACE.open(encoding="utf-8") as f:
        for row in csv.DictReader(f):
            trace[row["walk"]].append(row)
    samples = turns.read(delays.SAMPLES)
    features = turns.read(turns.geometry.FEATURES)
    if samples["manifest_sha256"] != digest(WALKS) or features["export"] != digest(Path(turns.geometry.__file__)):
        raise ValueError("Development manifest or geometry changed")
    runs, pairs = [], []
    for spec, packet in zip(manifest, samples["walks"], strict=True):
        name = spec["id"]
        camera = [dict(e, stream="live") for e in events[name]
                  if e["type"] == "dispatch" and e["stream"] == "camera"]
        if (packet["walk"] != name or packet["sha256"] != spec["sha256"] or
                camera != walks[name].dispatches["live"]):
            raise ValueError(f"Changed recording or camera dispatch in {name}")
        ticks, pairing = turns.measure(packet, features["walks"][name], events[name],
                                       trace[name], args.captures / spec["archive"])
        runs.append(ticks)
        pairs.append(pairing)
    return saved, walks, turns.supports(runs, pairs)[stress.speed.COMBINED]


def replay(args, tmp):
    manifest = read_walks()["walks"]
    saved, core, cues = controls(args, manifest)
    groups, expected = stress.references()
    if list(groups) != [w["id"] for w in manifest]:
        raise ValueError("Unexpected dev recording order")
    detector, scheduler = priority.build(args, tmp)
    matrices, counts = priority.schedule(scheduler, groups)
    paths = []
    for i, spec in enumerate(manifest):
        name = spec["id"]
        path = tmp / f"{i}.bin"
        paths.append(path)
        packet = write_walk(spec, args.captures / spec["archive"], path, saved, all_frames=True)
        with Path(str(path) + ".plan").open("w", encoding="ascii") as file:
            print(len(matrices[name][0]), file=file)
            for r, ticks in zip(groups[name], matrices[name], strict=True):
                frame, t = r["frame"], r["t_us"]
                if packet["frames"][frame]["t_us"] != t:
                    raise ValueError("Unpaired sensor tick")
                print(frame, t, cues.pop((name, frame, t), "-"), *ticks, sep=",", file=file)
    if cues:
        raise ValueError("Unused corroboration")
    print("Replaying the priority detector and checking all 47 schedules", flush=True)
    raw = tmp / "priority.txt"
    with raw.open("w", encoding="ascii") as out:
        subprocess.run([*detector, *paths], check=True, stdout=out)
    rows, events = priority.evaluate(groups, expected, matrices, counts, raw)
    for name, data in priority.reports(rows, events).items():
        write_csv(tmp / name, data)
        if digest(tmp / name) != FROZEN[name]:
            raise ValueError(f"Research control changed: {name}")
    javac = args.jdk / "bin/javac" if args.jdk else "javac"
    subprocess.run([str(javac), "-cp", detector[3], "-d", tmp, DRIVER], check=True)
    with (tmp / "rot.csv").open("w", encoding="ascii") as out:
        subprocess.run([detector[0], "-cp", detector[3], DRIVER.stem, *paths], check=True, stdout=out)
    return core, groups, matrices


def read_patch(reader, tick):
    frame, us, *values = next(reader)
    if (int(frame), int(us)) != (tick["frame"], tick["t_us"]):
        raise ValueError("Unpaired trajectory input")
    if not values:
        return None
    x, z, near, side, cells, optical = values
    return Patch(float(x), float(z), float(near), float(side), int(cells), float(optical))


def compare(frames, plan, costs, patches, requests, target):
    narrow, wide = TrajectoryWarning(), TrajectoryWarning(radius=.40)
    events = []
    end = frames[-1]["t_us"]
    for frame, cost, patch in zip(frames, costs, patches, strict=True):
        source = frame["t_us"]
        now = source + max(0, cost)
        if cost == stress.SKIP or now > end:
            continue
        ordinary = requests.pop((frame["frame"], source, now), "-")
        # Scenarios interrupt depth, not the independent pose stream. No
        # patch survives a depth outage. A skipped tick provides no evidence.
        empty = (0 <= cost < stress.TTL_US and frame["state"] == "NO_OBSERVATION"
                 and frame["normal_low"] == "false")
        current = narrow.update(source, now, patch, empty, ordinary)
        full = wide.update(source, now, patch, empty, ordinary)
        if ordinary != "-" and (current != ordinary or full != ordinary):
            raise ValueError("An ordinary cue was changed")
        if current == full == ordinary == "-":
            continue
        # Only now use target information for scoring.
        offset = None
        if current != ordinary and target:
            offset = hypot(patch.x - target[0], patch.z - target[1])
        events.append(dict(walk=frame["walk"], mode=plan.mode, phase=plan.phase, frame=frame["frame"],
                           source_us=source, decision_us=now, target_m=frame["target_m"],
                           ordinary=ordinary, candidate=current, wide=full, patch_offset_m=offset))
    if requests:
        raise ValueError("Unconsumed ordinary cue")
    return events


def metrics(events, stream):
    warnings = [e for e in events if e[stream] == "WARNING"]
    inside = [e for e in warnings if e["target_m"] is not None and e["target_m"] <= 2.5]
    first = inside[0] if inside else None
    return dict(count=len(warnings), first_us=warnings[0]["decision_us"] if warnings else None,
                us=first and first["decision_us"], metres=first and first["target_m"],
                beyond=sum((e["target_m"] or 0) > 2.5 for e in warnings),
                overlaps=sum(b["decision_us"] - a["decision_us"] < 1_500_000
                             for a, b in zip(warnings, warnings[1:])))


def differences(old, new, kind):
    a, b = old["us"], new["us"]
    gain = a - b if a is not None and b is not None else None
    issues = []
    if a is not None and b is None:
        issues.append("lost")
    if gain is not None and gain < 0:
        issues.append("later")
    if kind == "real_hazard" and old["count"] and not new["count"]:
        issues.append("lost railing")
    if new["count"] > old["count"] and kind in ("empty", "beside"):
        issues.append("control interruption")
    if new["overlaps"] > old["overlaps"]:
        issues.append("overlap")
    if new["beyond"] > old["beyond"]:
        issues.append("outside range")
    return dict(gain_us=gain, added=new["count"] - old["count"],
                recovered=a is None and b is not None, regressions=", ".join(issues))


def evaluate_all(tmp, groups, matrices, core):
    pending = defaultdict(dict)
    for e in stress.cadence.read_csv(tmp / "requests.csv"):
        if e["ordinary"] != "-":
            key = e["walk"], e["mode"], int(e["phase"])
            tick = tuple(int(e[k]) for k in ("frame", "source_us", "decision_us"))
            if tick in pending[key]:
                raise ValueError("Duplicate request")
            pending[key][tick] = e["ordinary"]
    targets = {w["id"]: (w.get("target") or {}).get("xz") for w in read_walks()["walks"]}
    rows, trace = [], []
    with (tmp / "rot.csv").open(encoding="ascii") as f:
        reader = csv.reader(f)
        for name, series in groups.items():
            frames = series[::3]
            patches = [read_patch(reader, tick) for tick in frames]
            kind = frames[0]["kind"]
            if (kind == "ahead") != bool(targets[name]):
                raise ValueError("Unexpected target")
            for i, plan in enumerate(priority.PRIMARY):
                key = name, plan.mode, plan.phase
                costs = [v[3*i+1] for v in matrices[name][::3]]
                events = compare(frames, plan, costs, patches, pending.pop(key, {}), targets[name])
                trace.extend(events)
                old, new, wide = (metrics(events, k) for k in ("ordinary", "candidate", "wide"))
                row = dict(walk=name, kind=kind, mode=plan.mode, phase=plan.phase,
                           **differences(old, new, kind))
                for label, counts in (("old", old), ("new", new), ("wide", wide)):
                    row.update({label+"_"+k: v for k, v in counts.items()})
                rows.append(row)
        if pending or next(reader, None) is not None:
            raise ValueError("Trailing trajectory input or ordinary requests")
    # Confirm the independent scorer recovers every saved per-walk measure
    # used in this comparison, including completions dropped at the clip end.
    for r, ref in zip(rows, stress.cadence.read_csv(tmp / "walks.csv"), strict=True):
        for key, col in (("walk", "walk"), ("mode", "mode"), ("phase", "phase"),
                         ("kind", "kind"), ("old_count", "warnings"), ("old_us", "decision_us"),
                         ("old_metres", "in_range_m"), ("old_overlaps", "overlap")):
            if ("" if r[key] is None else str(r[key])) != ref[col]:
                raise ValueError(f"Scoring disagreement for {r['walk']} in {col}")
    clean = []
    for r in rows:
        if r["mode"] != "clean":
            continue
        w = core[r["walk"]]
        dispatches = w.dispatches["live"]
        first, beyond = evaluate.ahead_result(w, dispatches) if w.kind == "ahead" else (None, 0)
        clean.append(dict(**r, core_count=len(dispatches), core_us=first and first[0]["t_us"],
                          core_metres=first and first[1], core_beyond=beyond,
                          core_first_us=dispatches[0]["t_us"] if dispatches else None))
    if len(clean) != 41 or len(rows) != 41 * len(priority.PRIMARY):
        raise ValueError("Incomplete trajectory evaluation")
    return {"walks.csv": clean, "schedules.csv": rows, "events.csv": trace}


def summary(rows):
    totals = dict(cases=len(rows), earlier=sum((r["gain_us"] or 0) > 0 for r in rows),
                  recovered=sum(r["recovered"] for r in rows), added=sum(r["added"] for r in rows),
                  regressions=sum(bool(r["regressions"]) for r in rows))
    for label in ("old", "new", "wide"):
        distances = [r[label+"_metres"] for r in rows if r[label+"_us"] is not None]
        totals[label] = dict(caught=len(distances), median_m=median(distances) if distances else None,
                             at_least_1_5=sum(d >= 1.5 for d in distances),
                             **{k: sum(r[label+"_"+k] for r in rows)
                                for k in ("count", "beyond", "overlaps")},
                             **{k: sum(r[label+"_count"] > 0 for r in rows if r["kind"] == k)
                                for k in ("empty", "beside", "real_hazard")})
    return totals


def main():
    args = turns.arguments(__doc__)
    with TemporaryDirectory() as folder:
        tmp = Path(folder)
        core, groups, matrices = replay(args, tmp)
        files = evaluate_all(tmp, groups, matrices, core)
        hashes = {p.name: digest(p) for p in (tmp/"priority.txt", tmp/"rot.csv", WALKS, DRIVER,
                  Path(__file__), HERE/"trajectory_warning.py", evaluate.DEFAULT_LOG, evaluate.DEFAULT_BASELINE)}
    OUT.mkdir(parents=True, exist_ok=True)
    for name, data in files.items():
        write_csv(OUT / name, data)
    result = dict(scope="Development only. Repeated schedules. Simulated warning requests.",
                  clean=summary(files["walks.csv"]), all_schedules=summary(files["schedules.csv"]),
                  sources=hashes, verified_controls=FROZEN,
                  results={name: digest(OUT / name) for name in files})
    report = json.dumps(result, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(report+"\n", encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()

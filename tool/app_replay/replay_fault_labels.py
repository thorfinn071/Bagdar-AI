"""Rebuild the Stage 2 and 3 support labels for every fault schedule, then rerun
the ordinary worker, the trajectory layer and the recovery comparison, with and
without the pose-history candidate. Development recordings only. No device output."""
from collections import Counter, defaultdict
import csv
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import evaluate
import fault_labels as labels
import replay_late_warnings as late
import replay_trajectory as trajectory
import replay_warning_recovery as recovery
import stage3_features as geometry
from audit_side_check import support_map, write_csv
from evaluate_lidar import read
from export_lidar import INPUTS, digest, read_png
from walk_geometry import HERE, REPO, WALKS, load_odometry, read_walks, walk_stem

OUT = REPO / "output/fault-labels"
PRIORITY, STRESS = trajectory.priority, trajectory.stress
FLAG = "-Dbagdar.faultLabels=true"
DELAYS = trajectory.delays


def inputs(groups):
    """Stage 2 and 3 inputs per recording, checked against the stress ticks."""
    samples = read(DELAYS.SAMPLES)["walks"]
    features = read(geometry.FEATURES)["walks"]
    rows = defaultdict(list)
    with DELAYS.TRACE.open(encoding="utf-8") as f:
        for row in csv.DictReader(f):
            rows[row["walk"]].append(row)
    camera = defaultdict(dict)
    for (name, frame, _), label in support_map().items():
        if label in labels.CAMERA_LABELS:
            camera[name][frame] = label
    log = defaultdict(lambda: ([], []))
    with DELAYS.LOG.open(encoding="utf-8") as f:
        for line in f:
            e = json.loads(line)
            if e.get("type") == "rate_decision":
                log[e["walk"]][0].append(e)
            elif e.get("type") == "decision":
                log[e["walk"]][1].append(e)
    for name, packet in zip(groups, samples, strict=True):
        ticks = [(f["frame"], f["t_us"]) for f in groups[name][::3]]
        if (packet["walk"] != name or ticks != [(s["frame"], s["t_us"]) for s in packet["frames"]]
                or ticks != [(f["frame"], f["t_us"]) for f in features[name]]
                or [(*t, s["state"]) for t, s in zip(ticks, packet["frames"])] !=
                [(int(r["frame"]), int(r["t_us"]), r["state"]) for r in rows[name]]):
            raise ValueError(f"Unpaired Stage 2 or 3 input in {name}")
        if {d["frame"] for d in log[name][1] if d["camera"]} != set(camera[name]):
            raise ValueError(f"Camera labels and camera cues differ in {name}")
    return samples, features, rows, camera, log


def chair_cache(args, spec, packet, features):
    """Direction-free chair supports. Only ticks with a chair box and a supported floor."""
    rgb = read(INPUTS / (walk_stem(spec["id"]) + ".json"))["frames"]
    result = []
    with ZipFile(args.captures / spec["archive"]) as z:
        prefix, _ = load_odometry(z)
        for s, r, f in zip(packet["frames"], rgb, features, strict=True):
            if (s["frame"], s["t_us"]) != (r["frame"], r["t_us"]):
                raise ValueError("Wrong camera frame")
            boxes = [b for b in r["detections"] if b[0] == "chair"]
            if not boxes or f["floor_cells"] < 8:
                result.append([])
                continue
            n = s["frame"]
            depth = read_png(z, f"{prefix}depth/{n:06d}.png", {"I;16", "I;16B"})[::2, ::2]
            confidence = read_png(z, f"{prefix}confidence/{n:06d}.png", {"L"})[::2, ::2]
            points = geometry.project(s, packet["native_size"], depth, confidence)
            result.append(labels.chair_supports(boxes, points))
    return result


def recompute(args, groups, matrices, *, keep_pose=False):
    """Labels per (walk, mode, phase): frame -> label, and the frames whose Stage 2
    decisions differ from the clean schedule. The clean schedule must reproduce
    the gate log, the Stage 3 features and the shared labels."""
    samples, features, rows, camera, log = inputs(groups)
    manifest = read_walks()["walks"]
    schedules, chairs, payload = {}, {}, []
    for spec, packet in zip(manifest, samples, strict=True):
        name = spec["id"]
        schedules[name] = [[r[3*i+1] for r in matrices[name][::3]] for i in range(len(PRIORITY.PRIMARY))]
        chairs[name] = chair_cache(args, spec, packet, features[name])
        payload.append(labels.gate_inputs(packet, schedules[name]))
    gates = labels.run_dart(labels.GATES, payload)
    keys = ("reason", "metric", "support_frame", "unavailable")
    runs, metas, moved = [], [], {}
    for packet, walk_gates in zip(samples, gates, strict=True):
        name = packet["walk"]
        clean = walk_gates[0]
        rates, decisions = log[name]
        if ([tuple(t[0][k] for k in keys) for t in clean] != [tuple(e[k] for k in keys) for e in rates] or
                [tuple(t[1][k] for k in keys) for t in clean if t[1]] != [tuple(e[k] for k in keys) for e in decisions]):
            raise ValueError(f"Stage 2 gates changed on the clean schedule in {name}")
        floor = [f["floor_cells"] for f in features[name]]
        for i, (plan, costs, gate) in enumerate(zip(PRIORITY.PRIMARY, schedules[name], walk_gates, strict=True)):
            moved[name, plan.mode, plan.phase] = {
                s["frame"] for s, a, b in zip(packet["frames"], gate, clean, strict=True)
                if a is not None and any(x and y and tuple(x[k] for k in keys) != tuple(y[k] for k in keys)
                                         for x, y in zip(a, b, strict=True))}
            feats = labels.stage3(packet["frames"], floor, chairs[name], costs, keep_pose=keep_pose)
            if i == 0 and any(a[k] != b[k] for a, b in zip(feats, features[name], strict=True) for k in a):
                raise ValueError(f"Stage 3 features changed on the clean schedule in {name}")
            ticks, pairing = labels.turns(packet["frames"], rows[name], feats, gate, chairs[name],
                                          keep_pose=keep_pose)
            runs.append(pairing)
            metas.append((name, plan, ticks))
    flat = iter(labels.run_dart(labels.PAIRS, runs))
    result = {}
    for name, plan, ticks in metas:
        pairs = [next(flat) for _ in ticks]
        result[name, plan.mode, plan.phase] = labels.labels(ticks, pairs, camera[name])
    if next(flat, None) is not None:
        raise ValueError("Unpaired ChairPair results")
    return result, moved


def write_plans(tmp, groups, recomputed, *, supplements=None):
    """Copy each plan and append one label column per schedule. Return the shared labels."""
    shared = {}
    for i, name in enumerate(groups):
        frames = set()
        with (tmp / f"{i}.bin.plan").open(encoding="ascii") as old, \
                (tmp / f"{i}.bin.fault.plan").open("w", encoding="ascii", newline="\n") as new:
            new.write(next(old))
            for line in old:
                fields = line.rstrip("\n").split(",")
                frame = int(fields[0])
                frames.add(frame)
                shared[name, frame] = fields[2]
                column = [recomputed[name, p.mode, p.phase].get(frame, "-") for p in PRIORITY.PRIMARY]
                if column[0] != fields[2]:
                    raise ValueError(f"Clean labels changed at {name} {frame}")
                if supplements is not None:
                    for j, p in enumerate(PRIORITY.PRIMARY):
                        added = supplements[name, p.mode, p.phase].get(frame)
                        if added is not None:
                            if column[j] != "-" or added not in ("first_chair", "first_low"):
                                raise ValueError(f"Invalid first-warning supplement at {name} {frame}")
                            column[j] = added
                new.write(",".join(fields + column) + "\n")
        if any(set(recomputed[name, p.mode, p.phase]) - frames for p in PRIORITY.PRIMARY):
            raise ValueError(f"Unused label in {name}")
    return shared


def worker(detector, flags, tmp, groups, raw):
    paths = [tmp / f"{i}.bin" for i in range(len(groups))]
    with raw.open("w", encoding="ascii") as out:
        subprocess.run([detector[0], *flags, *detector[1:], *paths], check=True, stdout=out)
    return digest(raw)


def stack(tmp, folder, groups, matrices, counts, core, raw):
    """Ordinary requests, then the unchanged trajectory and recovery layers."""
    _, expected = STRESS.references()
    rows, trace = PRIORITY.evaluate(groups, expected, matrices, counts, raw)
    folder.mkdir()
    write_csv(folder / "requests.csv", trace)
    write_csv(folder / "walks.csv", rows)
    (folder / "rot.csv").write_bytes((tmp / "rot.csv").read_bytes())
    controls = trajectory.evaluate_all(folder, groups, matrices, core)
    totals = trajectory.summary(controls["schedules.csv"])
    for name in recovery.BASE:
        path = folder / ("ref_" + name)
        write_csv(path, controls[name])
        controls[name] = STRESS.cadence.read_csv(path)
    return trace, recovery.evaluate_pairs(groups, matrices, core, controls), totals


def ordinary(trace):
    result = defaultdict(list)
    for r in trace:
        if r["ordinary"] != "-":
            result[r["walk"], r["mode"], int(r["phase"])].append(
                (int(r["frame"]), int(r["decision_us"]), r["ordinary"]))
    return result


def paired(reference, variant):
    """recovery.measure on the recovery ("after") stream of two runs."""
    ref, new = late.streams(reference["events.csv"]), late.streams(variant["events.csv"])
    rows = []
    for r in reference["schedules.csv"]:
        key = r["walk"], r["mode"], r["phase"]
        a, b = ref.get(key, []), new.get(key, [])
        before = recovery.measure(a, "after", r["end_us"])
        after = recovery.measure(b, "after", r["end_us"])
        def cues(events):
            return [(e["frame"], e["decision_us"], e["after"]) for e in events if e["after"] != "-"]
        row = dict(walk=key[0], mode=key[1], phase=key[2], kind=r["kind"], cues_changed=cues(a) != cues(b),
                   **recovery.compare(r["kind"], before, after),
                   neutral_cut_regression=after["neutral_cut"] > before["neutral_cut"],
                   neutral_end_regression=after["neutral_past_end"] > before["neutral_past_end"],
                   unknown_delta=after["unknown"] - before["unknown"], end_us=r["end_us"])
        for side, counts in (("before", before), ("after", after)):
            row.update({side + "_" + k: v for k, v in counts.items()})
        rows.append(row)
    if len(rows) != 1927:
        raise ValueError("Incomplete pairing")
    return rows


def label_changes(shared, recomputed, costs, moved):
    """Per schedule, compare labels on ticks the worker observed. Also tally all
    changes. On an admitted tick, say whether a Stage 2 gate decision changed or
    only the history behind the Stage 3 and post-turn checks."""
    per, tally = {}, Counter()
    for key, tick in costs.items():
        name = key[0]
        current = recomputed[key]
        changed = 0
        for frame, cost in tick.items():
            a, b = shared.get((name, frame), "-"), current.get(frame, "-")
            if a == b:
                continue
            state = ("skipped" if cost == STRESS.SKIP else "unavailable" if not labels.admitted(cost)
                     else "admitted_gate_changed" if frame in moved[key] else "admitted_gate_unchanged")
            kind = "lost" if b == "-" else "added" if a == "-" else "relabelled"
            tally[f"{kind}:{a}->{b}:{state}"] += 1
            changed += state != "skipped"
        per[key] = changed
    return per, dict(sorted(tally.items()))


def label_totals(shared, recomputed, costs):
    totals = defaultdict(Counter)
    for key, tick in costs.items():
        for frame, cost in tick.items():
            if cost == STRESS.SKIP:
                continue
            totals["shared"][shared.get((key[0], frame), "-")] += 1
            totals["recomputed"][recomputed[key].get(frame, "-")] += 1
    return {k: {label: n for label, n in sorted(v.items()) if label != "-"} for k, v in totals.items()}


def by_mode(rows):
    result = {}
    for mode in dict.fromkeys(r["mode"] for r in rows):
        selected = [r for r in rows if r["mode"] == mode]
        result[mode] = {side: dict(
            caught=sum(r[side + "_us"] is not None for r in selected),
            at_least_1_5=sum(r[side + "_us"] is not None and r[side + "_metres"] >= late.COMPARISON_M
                             for r in selected),
            warnings=sum(r[side + "_count"] for r in selected)) for side in ("before", "after")}
        result[mode]["later_or_lost"] = sum("later" in r["warning_regressions"] or "lost" in r["warning_regressions"]
                                            for r in selected)
    return result


def main():
    args = trajectory.turns.arguments(__doc__)
    with TemporaryDirectory() as folder:
        tmp = Path(folder)
        core, groups, matrices = trajectory.replay(args, tmp)
        reference = late.frozen_recovery(tmp, groups, matrices, core)
        print("Rebuilding support labels for", len(PRIORITY.PRIMARY), "schedules", flush=True)
        recomputed, moved = recompute(args, groups, matrices)
        shared = write_plans(tmp, groups, recomputed)
        _, costs = late.labels_and_costs(tmp, groups, matrices)
        per_schedule, tally = label_changes(shared, recomputed, costs, moved)

        detector, scheduler = PRIORITY.build(args, tmp)
        again, counts = PRIORITY.schedule(scheduler, groups)
        if again != matrices:
            raise ValueError("Worker admission changed between runs")
        print("Replaying the ordinary worker with rebuilt labels", flush=True)
        hashes = {"labels": worker(detector, [FLAG], tmp, groups, tmp / "labels.txt"),
                  "labels_pose": worker(detector, [FLAG, late.FLAG], tmp, groups, tmp / "labels_pose.txt")}
        trace, rebuilt, rebuilt_versions = stack(tmp, tmp / "labels", groups, matrices, counts, core,
                                                 tmp / "labels.txt")
        pose_trace, rebuilt_pose, _ = stack(tmp, tmp / "labels_pose", groups, matrices, counts, core,
                                            tmp / "labels_pose.txt")
        # The starting baseline and the trajectory version on shared labels, from the frozen run.
        shared_versions = trajectory.summary(trajectory.evaluate_all(tmp, groups, matrices, core)["schedules.csv"])

        # Shared labels against rebuilt labels, same recovery policy.
        frozen_ordinary = ordinary(STRESS.cadence.read_csv(tmp / "requests.csv"))
        rebuilt_ordinary = ordinary(trace)
        label_rows = paired(reference, rebuilt)
        for row in label_rows:
            key = row["walk"], row["mode"], row["phase"]
            row["label_changes"] = per_schedule[key]
            row["ordinary_changed"] = frozen_ordinary.get(key) != rebuilt_ordinary.get(key)
            if row["ordinary_changed"] and not row["label_changes"]:
                raise ValueError(f"Ordinary cues changed without a label change: {key}")

        # The pose-history candidate on rebuilt labels. It acts only on faulted ticks.
        pose_ordinary = ordinary(pose_trace)
        pose = paired(rebuilt, rebuilt_pose)
        late_rows, clean = [], {}
        events = late.streams(rebuilt["events.csv"])
        for r in rebuilt["schedules.csv"]:
            if r["mode"] == "clean" and r["kind"] == "ahead":
                first = next((e for e in events[r["walk"], "clean", 0]
                              if e["after"] == "WARNING" and e["target_m"] is not None
                              and e["target_m"] <= 2.5), None)
                clean[r["walk"]] = first and first["frame"]
        for row in pose:
            key = row["walk"], row["mode"], row["phase"]
            row["faulted"] = any(c == STRESS.INVALID or c >= STRESS.TTL_US for c in costs[key].values())
            row["ordinary_changed"] = rebuilt_ordinary.get(key) != pose_ordinary.get(key)
            if row["ordinary_changed"] and not row["faulted"]:
                raise ValueError(f"Ordinary cues changed without a depth fault: {key}")
            if row["before_metres"] is not None and row["before_metres"] < late.COMPARISON_M:
                support = {(key[0], f): v for f, v in recomputed[key].items()}
                result = late.explain(row, groups, support, costs, clean.get(key[0]))
                result["shared_support"] = shared.get((key[0], clean.get(key[0])), "-")
                # The clean run's label on that frame needed depth or history the fault removed.
                if result["cause"] == "depth_only_path_reset" and result["shared_support"] != "-":
                    result["cause"] = "label_lost_in_fault"
                late_rows.append(dict(result, rebuilt_m=row["before_metres"], pose_m=row["after_metres"],
                                      gain_us=row["gain_us"]))
        sources = {p.name: digest(p) for p in (
            tmp / "priority.txt", tmp / "rot.csv", WALKS, STRESS.DRIVER, Path(__file__),
            Path(labels.__file__), labels.GATES, labels.PAIRS, HERE / "lidar_gate.dart",
            HERE / "stage3_policy.dart", Path(late.__file__), Path(recovery.__file__),
            Path(trajectory.__file__), DELAYS.SAMPLES, DELAYS.LOG, DELAYS.TRACE, geometry.FEATURES,
            evaluate.DEFAULT_LOG, evaluate.DEFAULT_BASELINE)}
        changed_labels = [dict(walk=k[0], mode=k[1], phase=k[2], frame=f, cost=c,
                               shared=shared.get((k[0], f), "-"), rebuilt=recomputed[k].get(f, "-"))
                          for k, tick in costs.items() for f, c in tick.items()
                          if shared.get((k[0], f), "-") != recomputed[k].get(f, "-")]

    OUT.mkdir(parents=True, exist_ok=True)
    files = {"labels.csv": changed_labels, "shared_vs_rebuilt.csv": label_rows, "pose_on_rebuilt.csv": pose,
             "late.csv": late_rows, "events.csv": rebuilt["events.csv"],
             "pose_events.csv": rebuilt_pose["events.csv"]}
    for name, data in files.items():
        write_csv(OUT / name, data)
    result = dict(
        scope="Paired development replay only. Repeated fault schedules, simulated speech.",
        labels=dict(observed_ticks=label_totals(shared, recomputed, costs), changes=tally,
                    schedules_with_changes=sum(v > 0 for v in per_schedule.values())),
        shared_vs_rebuilt=dict(all_schedules=late.summary(label_rows), by_mode=by_mode(label_rows),
                               ordinary_changed=sum(r["ordinary_changed"] for r in label_rows)),
        pose_on_rebuilt=dict(all_schedules=late.summary(pose),
                             ordinary_changed=sum(r["ordinary_changed"] for r in pose)),
        versions={side: dict(baseline=totals["old"], trajectory=totals["new"],
                             recovery=late.summary(label_rows)["before" if side == "shared" else "after"])
                  for side, totals in (("shared", shared_versions), ("rebuilt", rebuilt_versions))},
        late={c: sum(r["cause"] == c for r in late_rows) for c in sorted({r["cause"] for r in late_rows})},
        late_fixed=sum((r["pose_m"] or 0) >= late.COMPARISON_M for r in late_rows),
        verified_recovery=late.FROZEN, worker_sha256=hashes, sources=sources,
        results={name: digest(OUT / name) for name in files})
    report = json.dumps(result, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(report + "\n", encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()

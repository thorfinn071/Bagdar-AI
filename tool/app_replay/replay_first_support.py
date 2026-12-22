"""Development replay of first-warning support against the motion-history result."""
from collections import Counter
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import evaluate
import fault_labels as labels
import first_support as support
import replay_fault_labels as fault
import replay_late_warnings as late
import replay_motion_history as motion
import replay_trajectory as trajectory
from audit_side_check import write_csv
from export_lidar import INPUTS, digest, read_png
from walk_geometry import HERE, REPO, WALKS, load_odometry, read_walks, walk_stem

OUT = REPO / "output/first-support"
WORKER = "eff161c665caca3d7fe0f8fc089f62b50834341d58e864fe1803f3e88f4eb095"
EVENTS = "dbe8262f114be645b8b68dc8fee29eeb47339348678729285deefc80b4b7ba43"


def features(args, spec, packet, saved, *, broad=False):
    """Pose and per-frame geometry can be shared. Temporal depth is paired per schedule."""
    rgb = fault.read(INPUTS / (walk_stem(spec["id"]) + ".json"))["frames"]
    view = support.View()
    result = []
    with ZipFile(args.captures / spec["archive"]) as z:
        prefix, _ = load_odometry(z)
        for s, r, f in zip(packet["frames"], rgb, saved, strict=True):
            if (s["frame"], s["t_us"]) != (r["frame"], r["t_us"]):
                raise ValueError("Camera frame mismatch")
            state = view.observe(s, require_progress=not broad)
            face = None
            boxes = [b for b in r["detections"] if b[0] == "chair"]
            if (boxes and s["state"] == "OBSTACLE" and f["floor_cells"] >= 8
                    and state[1] is not None and .5 <= (s["coverage"] or 0) <= 1):
                n = s["frame"]
                depth = read_png(z, f"{prefix}depth/{n:06d}.png", {"I;16", "I;16B"})[::2, ::2]
                confidence = read_png(z, f"{prefix}confidence/{n:06d}.png", {"L"})[::2, ::2]
                points = fault.geometry.project(s, packet["native_size"], depth, confidence)
                face = support.chair_face(boxes, points, state[1], s["range_m"])
            result.append(support.candidates(s, f["floor_cells"], state, face, view.settled_lane()))
    return result


def additions(args, groups, costs, original, *, broad=False):
    packets, saved, _, _, _ = fault.inputs(groups)
    payload, data = [], {}
    for spec, packet in zip(read_walks()["walks"], packets, strict=True):
        name = spec["id"]
        data[name] = features(args, spec, packet, saved[name], broad=broad)
        schedules = [list(costs[name, p.mode, p.phase].values()) for p in fault.PRIORITY.PRIMARY]
        payload.append(labels.gate_inputs(packet, schedules))
    gates = labels.run_dart(labels.GATES, payload)
    runs, meta = [], []
    for packet, walk_gates in zip(packets, gates, strict=True):
        name = packet["walk"]
        for p, gate in zip(fault.PRIORITY.PRIMARY, walk_gates, strict=True):
            run, lows = support.observations(packet["frames"], gate, data[name])
            runs.append(run)
            key = name, p.mode, p.phase
            if broad:
                active, still = support.disrupted(packet["frames"], costs[key].values()), None
            else:
                active, still = support.recovery(packet["frames"], costs[key].values())
            meta.append((key, lows, active, still))
    pairs = iter(labels.run_dart(labels.PAIRS, runs))
    extra, trace = {}, {}
    for (key, lows, active, still), run in zip(meta, runs, strict=True):
        extra[key], trace[key] = {}, {}
        for tick in run:
            rate = tick["rate"]
            frame = rate["frame"]
            paired = next(pairs)
            if still is not None and (rate["support_frame"], frame) not in still:
                paired[2] = False
            label = "first_chair" if any(paired) else "first_low" if frame in lows else None
            if label and frame in active and frame not in original[key]:
                partner = rate["support_frame"]
                now = rate["t_us"] + costs[key][frame]
                prior = trace[key].get(partner)
                if (not labels.admitted(costs[key][frame]) or not prior or
                        not labels.admitted(costs[key][partner]) or not 0 < now - prior["t_us"] <= labels.TTL_US):
                    raise ValueError(f"Unconfirmed supplement: {key} {frame}")
                extra[key][frame] = label
            trace[key][frame] = dict(t_us=rate["t_us"], gate=rate["reason"], partner=rate["support_frame"],
                                     active=frame in active,
                                     fits="|".join(n for n, ok in zip(("long", "short", "stationary"), paired)
                                                   if ok), low_pair=frame in lows)
    if next(pairs, None) is not None:
        raise ValueError("Unpaired chair results")
    return extra, trace


def late_cases(rows, groups, costs, original, trace, extra):
    """Scoring only. Find every late case with a recorded approach outside 1.5 m."""
    cases, audit = [], []
    for r in rows:
        if not 0 < (r["before_metres"] or 0) < 1.5:
            continue
        name, mode, phase = key = r["walk"], r["mode"], r["phase"]
        frames = groups[name][::3]
        if max(f["target_m"] for f in frames) < 1.5:
            continue
        times = {f["t_us"] + c: f["frame"] for f in frames if labels.admitted(c := costs[key][f["frame"]])}
        before, after = times[r["before_us"]], times.get(r["after_us"])
        cases.append(dict(walk=name, mode=mode, phase=phase, before_frame=before, after_frame=after,
                          before_m=r["before_metres"], after_m=r["after_metres"], gain_us=r["gain_us"],
                          reached_1_5=(r["after_metres"] or 0) >= 1.5, added=extra[key].get(after, "-")))
        for f in frames:
            frame = f["frame"]
            if frame > before or f["target_m"] > 2.5:
                continue
            detail = trace[key].get(frame, {})
            audit.append(dict(walk=name, mode=mode, phase=phase, frame=frame, source_us=f["t_us"],
                              target_m=f["target_m"], cost=costs[key][frame], gate=detail.get("gate", "skipped"),
                              partner=detail.get("partner"), active=detail.get("active"),
                              fits=detail.get("fits"), low_pair=detail.get("low_pair"),
                              original=original[key].get(frame, "-"), extra=extra[key].get(frame, "-"),
                              before_first=frame == before, after_first=frame == after))
    return cases, audit


def main():
    args = trajectory.turns.arguments(__doc__)
    with TemporaryDirectory() as folder:
        tmp = Path(folder)
        core, groups, matrices = trajectory.replay(args, tmp)
        late.frozen_recovery(tmp, groups, matrices, core)
        _, costs = late.labels_and_costs(tmp, groups, matrices)
        detector, scheduler = fault.PRIORITY.build(args, tmp)
        again, counts = fault.PRIORITY.schedule(scheduler, groups)
        if again != matrices:
            raise ValueError("Changed admission schedule")
        print("Reconstructing the two motion histories", flush=True)
        short, _ = fault.recompute(args, groups, matrices)
        long, _ = fault.recompute(args, groups, matrices, keep_pose=True)
        original = {k: labels.supplement(short[k], long[k]) for k in costs}
        hashes = {}

        def run(name, extra=None):
            print("Replaying", name, "on", len(costs), "scenarios", flush=True)
            fault.write_plans(tmp, groups, original, supplements=extra)
            raw = tmp / (name + ".txt")
            hashes[name] = fault.worker(detector, [fault.FLAG, late.FLAG], tmp, groups, raw)
            trace, result, _ = fault.stack(tmp, tmp / name, groups, matrices, counts, core, raw)
            return fault.ordinary(trace), result

        base = run("motion")
        write_csv(tmp / "reference.csv", base[1]["events.csv"])
        if hashes["motion"] != WORKER or digest(tmp / "reference.csv") != EVENTS:
            raise ValueError("Motion reference changed")
        print("Verified reference. Checking fresh pairs", flush=True)
        broad_extra, _ = additions(args, groups, costs, original, broad=True)
        broad = run("broad", broad_extra)
        extra, trace = additions(args, groups, costs, original)
        chairs = {k: {n: v for n, v in m.items() if v == "first_chair"} for k, m in extra.items()}
        chair = run("chair", chairs)
        full = run("full", extra)

        def compare(trial, added):
            rows = fault.paired(base[1], trial[1])
            for row in rows:
                key = row["walk"], row["mode"], row["phase"]
                row["ordinary_changed"] = base[0].get(key) != trial[0].get(key)
                row["additions"] = len(added[key])
                if (row["ordinary_changed"] or row["cues_changed"]) and not added[key]:
                    raise ValueError(f"Changed requests without added support: {key}")
            return rows

        broad_rows = compare(broad, broad_extra)
        chair_rows = compare(chair, chairs)
        rows = compare(full, extra)
        cases, audit = late_cases(rows, groups, costs, original, trace, extra)
        sources = {p.name: digest(p) for p in (
            WALKS, tmp / "priority.txt", tmp / "rot.csv", fault.STRESS.DRIVER, Path(__file__),
            Path(support.__file__), Path(motion.__file__), Path(fault.__file__), Path(labels.__file__),
            Path(late.__file__), Path(trajectory.__file__), HERE / "stage3_features.py", HERE / "turn_heading.py",
            labels.GATES, labels.PAIRS, HERE / "lidar_gate.dart", HERE / "stage3_policy.dart",
            HERE / "replay_warning_recovery.py", HERE / "warning_recovery.py", HERE / "trajectory_warning.py",
            fault.DELAYS.SAMPLES, fault.DELAYS.LOG, fault.DELAYS.TRACE, fault.geometry.FEATURES,
            evaluate.DEFAULT_LOG, evaluate.DEFAULT_BASELINE)}

    OUT.mkdir(parents=True, exist_ok=True)
    added = [dict(walk=k[0], mode=k[1], phase=k[2], frame=n, label=v, cost=costs[k][n], **trace[k][n])
             for k, m in extra.items() for n, v in m.items()]
    files = {"schedules.csv": rows, "chair.csv": chair_rows, "late.csv": cases, "frames.csv": audit,
             "broad.csv": broad_rows, "broad_events.csv": broad[1]["events.csv"],
             "support.csv": added, "reference.csv": base[1]["events.csv"], "events.csv": full[1]["events.csv"],
             "chair_events.csv": chair[1]["events.csv"]}
    for name, data in files.items():
        write_csv(OUT / name, data)
    report = dict(scope="Offline development only. Simulated failures and speech requests.",
                  recordings=len(groups), scenarios=len(rows), broad=motion.summarize(broad_rows),
                  chair=motion.summarize(chair_rows),
                  full=motion.summarize(rows), clean=motion.summarize([r for r in rows if r["mode"] == "clean"]),
                  by_mode=fault.by_mode(rows), labels=dict(Counter(r["label"] for r in added)),
                  late_cases=len(cases), reached_1_5=sum(c["reached_1_5"] for c in cases),
                  sources=sources, worker_sha256=hashes, results={k: digest(OUT / k) for k in files})
    content = json.dumps(report, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(content + "\n", encoding="utf-8")
    print(content)


if __name__ == "__main__":
    main()

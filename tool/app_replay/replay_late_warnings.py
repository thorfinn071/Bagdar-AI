"""Explain the late first warnings left by the recovery replay, and test one
research-only change: the forward trial keeps its pose history through an
injected depth fault. Development recordings only. No device output."""
from collections import Counter, defaultdict
import json
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

import evaluate
import replay_trajectory as trajectory
import replay_warning_recovery as recovery
from audit_side_check import write_csv
from export_lidar import digest
from walk_geometry import HERE, REPO, WALKS

OUT = REPO / "output/late-warnings"
PRIORITY, STRESS = trajectory.priority, trajectory.stress
FLAG = "-Dbagdar.poseAcrossGaps=true"
# The paired recovery result from docs/research-warning-recovery-2026-12-19.md.
FROZEN = {
    "schedules.csv": "26d5a3de33e7216ae782cb8c080d05b01998cc1a1b3c18c1e1a0b1cf7d10aef6",
    "changes.csv": "0c366db25504f3d41f3c98c4917b98dbcf287647653d823fcc27656255bb14a3",
    "walks.csv": "ed1a0d39dd2d683601a0bcba59053eb7da04eb0532c5d63eeb1b73a2d07c05c4",
    "events.csv": "9c12b38f61487066d20dae12548dc3356e58bc9d117aff6a1fb84db34c2e51a4",
}
COMPARISON_M = 1.5
LIDAR_LABELS = {"chair", "first_chair", "low", "first_low"}  # "core" and "centre_stop" are camera only


def frozen_recovery(tmp, groups, matrices, core):
    """Rebuild the trajectory reference and the recovery pairs. Check every hash."""
    controls = trajectory.evaluate_all(tmp, groups, matrices, core)
    for name, expected in recovery.BASE.items():
        path = tmp / ("ref_" + name)
        write_csv(path, controls[name])
        if digest(path) != expected:
            raise ValueError(f"Changed trajectory reference: {name}")
        controls[name] = STRESS.cadence.read_csv(path)
    files = recovery.evaluate_pairs(groups, matrices, core, controls)
    for name, expected in FROZEN.items():
        path = tmp / ("recovery_" + name)
        write_csv(path, files[name])
        if digest(path) != expected:
            raise ValueError(f"Changed recovery reference: {name}")
    return files


def pose_variant(args, tmp, groups, matrices, core):
    """Rerun the ordinary worker with the flag, then the unchanged upper layers."""
    detector, scheduler = PRIORITY.build(args, tmp)
    again, counts = PRIORITY.schedule(scheduler, groups)
    if again != matrices:
        raise ValueError("Worker admission changed between runs")
    raw = tmp / "pose.txt"
    paths = [tmp / f"{i}.bin" for i in range(len(groups))]
    with raw.open("w", encoding="ascii") as out:
        subprocess.run([detector[0], FLAG, *detector[1:], *paths], check=True, stdout=out)
    _, expected = STRESS.references()
    rows, trace = PRIORITY.evaluate(groups, expected, matrices, counts, raw)
    folder = tmp / "pose"
    folder.mkdir()
    write_csv(folder / "requests.csv", trace)
    write_csv(folder / "walks.csv", rows)
    shutil.copy(tmp / "rot.csv", folder / "rot.csv")
    controls = trajectory.evaluate_all(folder, groups, matrices, core)
    for name in recovery.BASE:
        path = folder / ("ref_" + name)
        write_csv(path, controls[name])
        controls[name] = STRESS.cadence.read_csv(path)
    return trace, recovery.evaluate_pairs(groups, matrices, core, controls), digest(raw)


def ordinary_changes(tmp, trace):
    """Pair ordinary worker requests with and without the flag."""
    def key(r):
        return r["walk"], r["mode"], int(r["phase"])
    def cues(rows):
        result = defaultdict(list)
        for r in rows:
            if r["ordinary"] != "-":
                result[key(r)].append((int(r["frame"]), int(r["decision_us"]), r["ordinary"]))
        return result
    before = cues(STRESS.cadence.read_csv(tmp / "requests.csv"))
    after = cues(STRESS.cadence.read_csv(tmp / "pose" / "requests.csv"))
    return {k for k in before.keys() | after.keys() if before.get(k) != after.get(k)}


def streams(trace):
    result = defaultdict(list)
    for e in trace:
        key = e["walk"], e["mode"], e["phase"]
        result[key].append(e)
    return result


def labels_and_costs(tmp, groups, matrices):
    """Camera and Stage 2 support labels as the worker saw them, with each tick's cost."""
    support = {}
    for i, name in enumerate(groups):
        with (tmp / f"{i}.bin.plan").open(encoding="ascii") as file:
            next(file)
            for line in file:
                frame, _, cue, *_ = line.rstrip().split(",")
                support[name, int(frame)] = cue
    costs = {}
    for name, series in groups.items():
        frames = series[::3]
        for i, plan in enumerate(PRIORITY.PRIMARY):
            values = [r[3*i+1] for r in matrices[name][::3]]
            costs[name, plan.mode, plan.phase] = {f["frame"]: c for f, c in zip(frames, values, strict=True)}
    return support, costs


def label_partners(tmp, support, costs, reference):
    """A replay limit that predates this experiment. The Stage 2 and 3 labels
    pair LiDAR on this tick with the previous one, but they come from the
    unfaulted recording. Count ordinary warnings whose partner tick the
    schedule removed, and how many of them are scored first warnings."""
    first = {}
    for e in reference["events.csv"]:
        if e["after"] == "WARNING" and e["target_m"] is not None and e["target_m"] <= 2.5:
            first.setdefault((e["walk"], e["mode"], e["phase"]), (e["frame"], e["target_m"]))
    tally = Counter()
    for r in STRESS.cadence.read_csv(tmp / "requests.csv"):
        key, frame = (r["walk"], r["mode"], int(r["phase"])), int(r["frame"])
        if r["ordinary"] != "WARNING" or support.get((r["walk"], frame), "-") not in LIDAR_LABELS:
            continue
        previous = costs[key].get(frame - 6)
        if previous is None or 0 <= previous < STRESS.TTL_US:
            continue
        kind = "no_result" if previous == STRESS.SKIP else "unavailable"
        tally[kind + "_warnings"] += 1
        scored = first.get(key)
        if scored and scored[0] == frame:
            tally[kind + "_first_in_range"] += 1
            tally[kind + "_first_at_least_1_5_m"] += scored[1] >= COMPARISON_M
    return dict(sorted(tally.items()))


def explain(row, groups, support, costs, clean_frame):
    """Scoring only, after both policies have finished. Classify one late run."""
    name, mode, phase = row["walk"], row["mode"], row["phase"]
    frames = groups[name][::3]
    inside = [f for f in frames if f["target_m"] is not None and f["target_m"] <= 2.5]
    tick = costs[name, mode, phase]
    def admitted(frame):
        return 0 <= tick[frame] < STRESS.TTL_US
    later = [f for f in inside if f["frame"] >= (clean_frame or 0) and admitted(f["frame"])]
    first = later[0] if later else None
    if max(f["target_m"] for f in inside) < COMPARISON_M:
        cause = "inside_1_5_m_at_start"
    elif first is None or first["target_m"] < COMPARISON_M:
        cause = "no_admitted_depth_before_1_5_m"
    elif support.get((name, clean_frame), "-") == "-":
        cause = "depth_only_path_reset"
    else:
        cause = "support_label_inside_fault"
    return dict(walk=name, mode=mode, phase=phase, cause=cause, clean_frame=clean_frame,
                clean_support=support.get((name, clean_frame), "-"),
                clean_tick_cost=tick.get(clean_frame), first_admitted_frame=first and first["frame"],
                first_admitted_m=first and first["target_m"])


def pair(groups, reference, variant, ordinary, support, costs):
    ref, new = streams(reference["events.csv"]), streams(variant["events.csv"])
    kinds = {(r["walk"], r["mode"], r["phase"]): r["kind"] for r in reference["schedules.csv"]}
    ends = {(r["walk"], r["mode"], r["phase"]): r["end_us"] for r in reference["schedules.csv"]}
    clean = {}
    for r in reference["schedules.csv"]:
        if r["mode"] == "clean" and r["kind"] == "ahead":
            first = next((e for e in ref[r["walk"], "clean", 0] if e["after"] == "WARNING"
                          and e["target_m"] is not None and e["target_m"] <= 2.5), None)
            clean[r["walk"]] = first and first["frame"]
    rows, late = [], []
    for key, kind in kinds.items():
        # The flag acts only on ticks with an invalid or expired depth result.
        faulted = any(c == STRESS.INVALID or c >= STRESS.TTL_US for c in costs[key].values())
        if key in ordinary and not faulted:
            raise ValueError(f"Ordinary cues changed without a depth fault: {key}")
        a, b = ref.get(key, []), new.get(key, [])
        before = recovery.measure(a, "after", ends[key])
        after = recovery.measure(b, "after", ends[key])
        result = recovery.compare(kind, before, after)
        sequence = [(e["frame"], e["decision_us"], e["after"]) for e in a if e["after"] != "-"]
        changed = sequence != [(e["frame"], e["decision_us"], e["after"]) for e in b if e["after"] != "-"]
        row = dict(walk=key[0], mode=key[1], phase=key[2], kind=kind, faulted=faulted,
                   ordinary_changed=key in ordinary, cues_changed=changed,
                   **result, neutral_cut_regression=after["neutral_cut"] > before["neutral_cut"],
                   neutral_end_regression=after["neutral_past_end"] > before["neutral_past_end"],
                   unknown_delta=after["unknown"] - before["unknown"], end_us=ends[key])
        for side, counts in (("before", before), ("after", after)):
            row.update({side + "_" + k: v for k, v in counts.items()})
        rows.append(row)
        if before["metres"] is not None and before["metres"] < COMPARISON_M:
            late.append(dict(explain(row, groups, support, costs, clean.get(key[0])),
                             recovery_frame=next(e["frame"] for e in a if e["after"] == "WARNING"
                                                 and e["target_m"] is not None and e["target_m"] <= 2.5),
                             recovery_m=before["metres"], recovery_us=before["us"],
                             new_m=after["metres"], new_us=after["us"], gain_us=result["gain_us"]))
    if len(rows) != 1927:
        raise ValueError("Incomplete pairing")
    return rows, late


def summary(rows):
    totals = dict(cases=len(rows), ordinary_changed=sum(r["ordinary_changed"] for r in rows),
                  cues_changed=sum(r["cues_changed"] for r in rows),
                  earlier=sum((r["gain_us"] or 0) > 0 for r in rows),
                  recovered=sum(r["recovered"] for r in rows),
                  warning_regressions=sum(bool(r["warning_regressions"]) for r in rows),
                  neutral_cut_regressions=sum(r["neutral_cut_regression"] for r in rows),
                  neutral_end_regressions=sum(r["neutral_end_regression"] for r in rows))
    for label in ("before", "after"):
        distances = [r[label + "_metres"] for r in rows if r[label + "_us"] is not None]
        totals[label] = dict(
            caught=len(distances), at_least_1_5=sum(d >= COMPARISON_M for d in distances),
            **{k: sum(r[label + "_" + k] for r in rows) for k in
               ("count", "beyond", "overlaps", "unknown", "neutral_cut", "neutral_past_end",
                "stop_cut", "stop_past_end")},
            **{k: sum(r[label + "_count"] > 0 for r in rows if r["kind"] == k)
               for k in ("empty", "beside", "real_hazard")})
    return totals


def main():
    args = trajectory.turns.arguments(__doc__)
    with TemporaryDirectory() as folder:
        tmp = Path(folder)
        core, groups, matrices = trajectory.replay(args, tmp)
        reference = frozen_recovery(tmp, groups, matrices, core)
        trace, variant, pose_hash = pose_variant(args, tmp, groups, matrices, core)
        ordinary = ordinary_changes(tmp, trace)
        support, costs = labels_and_costs(tmp, groups, matrices)
        rows, late = pair(groups, reference, variant, ordinary, support, costs)
        partners = label_partners(tmp, support, costs, reference)
        sources = {p.name: digest(p) for p in (tmp / "priority.txt", tmp / "rot.csv", WALKS,
                   STRESS.DRIVER, Path(__file__), Path(recovery.__file__), HERE / "warning_recovery.py",
                   Path(trajectory.__file__), HERE / "trajectory_warning.py",
                   trajectory.delays.SAMPLES, evaluate.DEFAULT_LOG, evaluate.DEFAULT_BASELINE)}
    OUT.mkdir(parents=True, exist_ok=True)
    files = {"schedules.csv": rows, "late.csv": late, "events.csv": variant["events.csv"],
             "changes.csv": [r for r in rows if r["cues_changed"] or r["ordinary_changed"]]}
    for name, data in files.items():
        write_csv(OUT / name, data, fields=list(rows[0]) if name == "changes.csv" else None)
    result = dict(scope="Paired development replay only. Repeated fault schedules, simulated speech.",
                  variant="Forward trial keeps pose history through injected depth faults (" + FLAG + ")",
                  clean=summary([r for r in rows if r["mode"] == "clean"]), all_schedules=summary(rows),
                  late={c: sum(r["cause"] == c for r in late) for c in sorted({r["cause"] for r in late})},
                  late_fixed=sum((r["new_m"] or 0) >= COMPARISON_M for r in late),
                  label_partner_faults=partners,
                  verified_recovery=FROZEN, pose_worker_sha256=pose_hash, sources=sources,
                  results={name: digest(OUT / name) for name in files})
    report = json.dumps(result, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(report + "\n", encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()

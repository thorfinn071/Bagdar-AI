"""Compare motion through simulated depth failures against rebuilt fault labels.

Offline development only. Rebuild both policies from the same recordings,
verify the previous worker and cue trace, then test the forward trial separately.
"""
from collections import Counter
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import evaluate
import fault_labels as labels
import replay_fault_labels as fault
import replay_late_warnings as late
import replay_trajectory as trajectory
from audit_side_check import write_csv
from export_lidar import digest
from walk_geometry import HERE, REPO, WALKS

OUT = REPO / "output/motion-history"
# Rebuilt-label reference from docs/research-fault-labels-2026-12-19.md.
WORKER = "13986acd91e2328e7dd89ecd5a81f222a33ae9577fd021e1806ec4e514f49616"
EVENTS = "39a8770b3fa018d76a2cc2278c976fe0067c8da4ebc19293fb916e250f564b29"


def label_diffs(costs, baseline, candidate):
    """Only current depth observations may gain or lose a LiDAR label."""
    changes = []
    for key, ticks in costs.items():
        old, new = baseline[key], candidate[key]
        for frame, cost in ticks.items():
            a, b = old.get(frame, "-"), new.get(frame, "-")
            if not labels.admitted(cost) and b in labels.LIDAR_LABELS:
                raise ValueError(f"Depth label without current input: {key} {frame}")
            if a == b:
                continue
            if a in labels.CAMERA_LABELS or b in labels.CAMERA_LABELS:
                raise ValueError(f"Camera label changed: {key} {frame}")
            changes.append(dict(walk=key[0], mode=key[1], phase=key[2], frame=frame,
                                cost=cost, before=a, after=b))
    return changes


def compare(base, trial, costs, changes, *, forward=False):
    old, new = base[0], trial[0]
    rows = fault.paired(base[1], trial[1])
    changed = Counter((r["walk"], r["mode"], r["phase"]) for r in changes)
    for r in rows:
        key = r["walk"], r["mode"], r["phase"]
        r["ordinary_changed"] = old.get(key) != new.get(key)
        r["label_changes"] = changed[key]
        altered = r["ordinary_changed"] or r["cues_changed"]
        if (altered or changed[key]) and all(labels.admitted(c) for c in costs[key].values()):
            raise ValueError(f"Changed results without depth loss: {key}")
        if altered and not changed[key] and not forward:
            raise ValueError(f"Changed cues without a changed label: {key}")
    return rows


def summarize(rows):
    result = late.summary(rows)
    result.update(later=sum((r["gain_us"] or 0) < 0 for r in rows),
                  lost=sum("lost" in r["warning_regressions"].split(", ") for r in rows),
                  gained_at_1_5=sum((r["before_metres"] or 0) < 1.5 <= (r["after_metres"] or 0)
                                    for r in rows),
                  lost_at_1_5=sum((r["after_metres"] or 0) < 1.5 <= (r["before_metres"] or 0)
                                  for r in rows))
    return result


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
        hashes = {}

        def run(name, flags):
            print("Replaying", name, "on", len(costs), "scenarios", flush=True)
            raw = tmp / (name + ".txt")
            hashes[name] = fault.worker(detector, flags, tmp, groups, raw)
            trace, result, _ = fault.stack(tmp, tmp / name, groups, matrices, counts, core, raw)
            return fault.ordinary(trace), result

        print("Rebuilding the fault-label reference", flush=True)
        baseline, _ = fault.recompute(args, groups, matrices)
        fault.write_plans(tmp, groups, baseline)
        base = run("rebuilt", [fault.FLAG])
        write_csv(tmp / "reference.csv", base[1]["events.csv"])
        if hashes["rebuilt"] != WORKER or digest(tmp / "reference.csv") != EVENTS:
            raise ValueError("The rebuilt-label reference changed")

        print("Verified previous results. Rebuilding with separate motion history", flush=True)
        candidate, _ = fault.recompute(args, groups, matrices, keep_pose=True)
        changes = label_diffs(costs, baseline, candidate)
        fault.write_plans(tmp, groups, candidate)
        trial = run("motion", [fault.FLAG])
        rows = compare(base, trial, costs, changes)
        combined = run("combined", [fault.FLAG, late.FLAG])
        combined_rows = compare(base, combined, costs, changes, forward=True)
        # Preserve the short-history pairs that can precede the longer
        # estimate on a turn. Only fill missing first-warning support.
        extra = {k: labels.supplement(baseline[k], candidate[k]) for k in costs}
        additions = label_diffs(costs, baseline, extra)
        fault.write_plans(tmp, groups, extra)
        supplement = run("supplement", [fault.FLAG])
        supplement_rows = compare(base, supplement, costs, additions)
        both = run("supplement_forward", [fault.FLAG, late.FLAG])
        both_rows = compare(base, both, costs, additions, forward=True)
        sources = {p.name: digest(p) for p in (
            WALKS, tmp / "priority.txt", tmp / "rot.csv", fault.STRESS.DRIVER,
            Path(__file__), Path(fault.__file__), Path(labels.__file__), Path(late.__file__),
            Path(trajectory.__file__), HERE / "turn_heading.py", HERE / "stage3_features.py",
            labels.GATES, labels.PAIRS, HERE / "lidar_gate.dart", HERE / "stage3_policy.dart",
            HERE / "replay_warning_recovery.py", HERE / "warning_recovery.py",
            HERE / "trajectory_warning.py", fault.DELAYS.SAMPLES, fault.DELAYS.LOG,
            fault.DELAYS.TRACE, fault.geometry.FEATURES, evaluate.DEFAULT_LOG, evaluate.DEFAULT_BASELINE)}

    OUT.mkdir(parents=True, exist_ok=True)
    files = {"schedules.csv": rows, "combined.csv": combined_rows,
             "changes.csv": [r for r in rows if r["cues_changed"] or r["ordinary_changed"]],
             "labels.csv": changes, "reference.csv": base[1]["events.csv"],
             "events.csv": trial[1]["events.csv"], "combined_events.csv": combined[1]["events.csv"],
             "supplement_labels.csv": additions, "supplement.csv": supplement_rows,
             "supplement_events.csv": supplement[1]["events.csv"],
             "supplement_forward.csv": both_rows, "supplement_forward_events.csv": both[1]["events.csv"]}
    for name, data in files.items():
        fields = None
        if name.endswith("labels.csv"):
            fields = ("walk", "mode", "phase", "frame", "cost", "before", "after")
        elif name == "changes.csv":
            fields = list(rows[0])
        write_csv(OUT / name, data, fields=fields)
    report = dict(scope="Development recordings, simulated failures and speech requests only.",
                  recordings=len(groups), schedules=dict(Counter(p.mode for p in fault.PRIORITY.PRIMARY)),
                  clean=late.summary([r for r in rows if r["mode"] == "clean"]),
                  motion=summarize(rows), by_mode=fault.by_mode(rows), combined=summarize(combined_rows),
                  supplement=summarize(supplement_rows), supplement_by_mode=fault.by_mode(supplement_rows),
                  supplement_forward=summarize(both_rows),
                  labels=dict(Counter(r["before"] + "->" + r["after"] for r in changes)),
                  sources=sources, worker_sha256=hashes,
                  results={name: digest(OUT / name) for name in files})
    content = json.dumps(report, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(content + "\n", encoding="utf-8")
    print(content)


if __name__ == "__main__":
    main()

"""Replay failure recovery against the frozen trajectory result on development data."""
from collections import defaultdict
import json
from math import dist
from pathlib import Path
from tempfile import TemporaryDirectory

import evaluate
import replay_trajectory as trajectory
from audit_side_check import write_csv
from export_lidar import digest
from stage3_results import MARKS, triangulate
from trajectory_warning import TTL_US
from walk_geometry import HERE, REPO, WALKS
from warning_recovery import PHRASE_US, Reading, Recovery

OUT = REPO / "output/trajectory-recovery"
BASE = {
    "walks.csv": "8286440429b1a5d070c9796f0f8933e74e433917794f188c2d76f6ba879d6fb1",
    "schedules.csv": "3bdfba5e514e6e17dfbc32da0fe34f6387d476bb5971d2b817c814ec79525d02",
    "events.csv": "cf1314a58f3fae0eb170fd30106875797bca3e9d064c28d80addf3d2c926b27a",
}


def readings(frames, samples, core):
    """Join the two input sources on frame and source time, before fault injection."""
    camera = {(e["frame"], e["t_us"]): e for e in core.depth_frames}
    emergency = {e["t_us"] for e in core.dispatches["live"] if e["priority"] == "p0Emergency"
                 and e["speech_key"] == "hazard_low_obstacle"}
    result = []
    for f, sample in zip(frames, samples, strict=True):
        key = f["frame"], f["t_us"]
        if key != (sample["frame"], sample["t_us"]) or f["state"] != sample["state"]:
            raise ValueError("Unpaired depth")
        c = camera.pop(key, None)
        if (f["frame"] % 12 == 0) != (c is not None):
            raise ValueError("Unpaired camera")
        usable = bool(c and c["rejection"] is None and c["plane"] and c["plane"]["accepted"])
        hit = bool(usable and c["low"] and c["low"]["hit"])
        stop = bool(usable and c["low"] and c["low"]["confirmed"] and any(
            a["type"] == "lowObstacle" and a["zone"] == "center" and a["critical"] for a in c["alerts"]))
        measured = (sample["state"] == "OBSTACLE" and sample["reason"] == "positive_depth_returns"
                    and sample["cells"] >= 8 and .5 <= (sample["coverage"] or 0) <= 1)
        sparse = sample["state"] == "UNAVAILABLE" and sample["reason"] == "sparse_depth"
        result.append(Reading(sparse, hit, stop, stop and f["t_us"] in emergency,
                              sample["range_m"] if measured else None,
                              sample["floor_m"] if measured else None, tuple(sample["pose"])))
    if camera:
        raise ValueError("Trailing camera frames")
    return result


def simulate(frames, inputs, costs, requests):
    policy = Recovery()
    events = []
    for f, reading, cost in zip(frames, inputs, costs, strict=True):
        source = f["t_us"]
        now = source + max(0, cost)
        if cost == trajectory.stress.SKIP or now > frames[-1]["t_us"]:
            continue
        before = requests.pop((f["frame"], source, now), "-")
        current = reading if 0 <= cost < TTL_US else None
        after, reason = policy.update(source, now, current, before)
        if after == before == "-":
            continue
        if after == "WARNING" and current is None:
            raise ValueError("Missing or expired sample issued a warning")
        events.append(dict(frame=f["frame"], source_us=source, decision_us=now,
                           before=before, after=after, reason=reason, target_m=f["target_m"],
                           input_status="current" if current else "expired" if cost >= TTL_US else "invalid",
                           return_m=current.metres if current else None,
                           sparse=current and current.sparse, camera_hit=current and current.camera_hit,
                           centre_stop=current and current.centre_stop, emergency=current and current.emergency))
    if requests:
        raise ValueError("Unpaired baseline cues")
    return events


def cases(groups, matrices, core, controls):
    packets = trajectory.turns.read(trajectory.delays.SAMPLES)["walks"]
    pending = defaultdict(dict)
    for e in controls["events.csv"]:
        key = e["walk"], e["mode"], int(e["phase"])
        stamp = tuple(int(e[k]) for k in ("frame", "source_us", "decision_us"))
        if stamp in pending[key]:
            raise ValueError("Duplicate control event")
        pending[key][stamp] = e["candidate"]
    for (name, series), packet in zip(groups.items(), packets, strict=True):
        if packet["walk"] != name:
            raise ValueError("Unexpected input order")
        frames = series[::3]
        data = readings(frames, packet["frames"], core[name])
        for i, plan in enumerate(trajectory.priority.PRIMARY):
            key = name, plan.mode, plan.phase
            costs = [r[3*i+1] for r in matrices[name][::3]]
            events = simulate(frames, data, costs, pending.pop(key, {}))
            yield key, frames[0]["kind"], events, packet
    if pending:
        raise ValueError("Unknown control recordings")



def measure(events, stream, end):
    cues = [e for e in events if e[stream] != "-"]
    values = trajectory.metrics(events, stream)
    values.update(unknown=sum(e[stream] == "UNKNOWN" for e in cues),
                  first_target_m=next((e["target_m"] for e in cues if e[stream] == "WARNING"), None))
    for cue, label in (("UNKNOWN", "neutral"), ("WARNING", "stop")):
        values[label+"_cut"] = sum(a[stream] == cue and b["decision_us"] - a["decision_us"] < PHRASE_US
                                   for a, b in zip(cues, cues[1:]))
        values[label+"_past_end"] = int(bool(cues) and cues[-1][stream] == cue
                                       and cues[-1]["decision_us"] + PHRASE_US > end)
    return values


def compare(kind, before, after):
    metric = "first_us" if kind == "real_hazard" else "us"
    a, b = before[metric], after[metric]
    gain = a - b if a is not None and b is not None else None
    issues = []
    if a is not None and b is None:
        issues.append("lost")
    if gain is not None and gain < 0:
        issues.append("later")
    if (before["metres"] or 0) >= 1.5 > (after["metres"] or 0):
        issues.append("lost 1.5 m")
    if kind in ("empty", "beside") and after["count"] > before["count"]:
        issues.append("control warning")
    for field in ("overlaps", "beyond", "stop_cut", "stop_past_end"):
        if after[field] > before[field]:
            issues.append(field)
    return dict(gain_us=gain, recovered=a is None and b is not None,
                added=after["count"]-before["count"], warning_regressions=", ".join(issues))


def evaluate_pairs(groups, matrices, core, controls):
    rows, trace = [], []
    checks = {}
    trials = cases(groups, matrices, core, controls)
    for (key, kind, events, packet), ref in zip(trials, controls["schedules.csv"], strict=True):
        name, mode, phase = key
        identity = dict(walk=name, mode=mode, phase=phase, kind=kind)
        end = packet["frames"][-1]["t_us"]
        before, after = [measure(events, side, end) for side in ("before", "after")]
        expected = {**identity, **{"new_"+k: before[k] for k in trajectory.metrics(events, "before")}}
        for field, value in expected.items():
            if str(ref[field]) != ("" if value is None else str(value)):
                raise ValueError(f"Trajectory reference mismatch {key} {field}")

        # Only for auditing, AFTER the policy has finished the entire run.
        if name in MARKS and name not in checks:
            frames = {f["frame"]: f for f in packet["frames"]}
            xz = triangulate(frames, MARKS[name], packet["native_size"])["xyz"][::2]
            checks[name] = {i: dist(f["pose"][12:15:2], xz) for i, f in frames.items()}
        changes = [e["reason"] for e in events if e["before"] != e["after"]]
        row = dict(**identity, **compare(kind, before, after), changes=", ".join(changes),
                   warning_changed=any(e["before"] != e["after"] and "WARNING" in
                                       (e["before"], e["after"]) for e in events),
                   neutral_changed=any(e["before"] != e["after"] and "UNKNOWN" in
                                       (e["before"], e["after"]) for e in events),
                   unknown_delta=after["unknown"] - before["unknown"],
                   neutral_cut_regression=after["neutral_cut"] > before["neutral_cut"],
                   neutral_end_regression=after["neutral_past_end"] > before["neutral_past_end"],
                   end_us=end)
        for side, counts in (("before", before), ("after", after)):
            row.update({side+"_"+k: v for k, v in counts.items()})
        rows.append(row)
        for event in events:
            trace.append(dict(**identity, **event,
                              alternate_m=checks.get(name, {}).get(event["frame"])))
    if len({(r["walk"], r["mode"], r["phase"]) for r in rows}) != 1927:
        raise ValueError("Incomplete or duplicate schedule keys")
    return {"schedules.csv": rows, "changes.csv": [r for r in rows if r["changes"]],
            "walks.csv": [r for r in rows if r["mode"] == "clean"], "events.csv": trace}


def summary(rows):
    totals = dict(cases=len(rows), changed=sum(bool(r["changes"]) for r in rows),
                  warnings_changed=sum(r["warning_changed"] for r in rows),
                  earlier=sum((r["gain_us"] or 0) > 0 for r in rows),
                  recovered=sum(r["recovered"] for r in rows),
                  warning_regressions=sum(bool(r["warning_regressions"]) for r in rows),
                  neutral_cut_regressions=sum(r["neutral_cut_regression"] for r in rows),
                  neutral_end_regressions=sum(r["neutral_end_regression"] for r in rows))
    for label in ("before_", "after_"):
        distances = [r[label+"metres"] for r in rows if r[label+"us"] is not None]
        totals[label[:-1]] = dict(
            caught=len(distances), at_least_1_5=sum(d >= 1.5 for d in distances),
            **{k: sum(r[label+k] for r in rows) for k in
               ("count", "beyond", "overlaps", "unknown", "neutral_cut", "neutral_past_end",
                "stop_cut", "stop_past_end")},
            **{k: sum(r[label+"count"] > 0 for r in rows if r["kind"] == k)
               for k in ("empty", "beside", "real_hazard")})
    return totals


def main():
    args = trajectory.turns.arguments(__doc__)
    with TemporaryDirectory() as folder:
        tmp = Path(folder)
        core, groups, matrices = trajectory.replay(args, tmp)
        controls = trajectory.evaluate_all(tmp, groups, matrices, core)
        for name, expected in BASE.items():
            path = tmp / ("ref_" + name)
            write_csv(path, controls[name])
            if digest(path) != expected:
                raise ValueError(f"Changed trajectory reference: {name}")
            controls[name] = trajectory.stress.cadence.read_csv(path)
        files = evaluate_pairs(groups, matrices, core, controls)
        sources = {p.name: digest(p) for p in (tmp/"priority.txt", tmp/"rot.csv", WALKS,
                   trajectory.DRIVER, Path(trajectory.__file__), HERE/"trajectory_warning.py",
                   Path(__file__), HERE/"warning_recovery.py", HERE/"stage3_results.py",
                   trajectory.delays.SAMPLES, evaluate.DEFAULT_LOG, evaluate.DEFAULT_BASELINE)}
    OUT.mkdir(parents=True, exist_ok=True)
    for name, rows in files.items():
        write_csv(OUT / name, rows)
    result = dict(scope="Paired development replay only. Repeated fault schedules, simulated speech.",
                  clean=summary(files["walks.csv"]), all_schedules=summary(files["schedules.csv"]),
                  sources=sources, verified_trajectory=BASE,
                  results={name: digest(OUT / name) for name in files})
    report = json.dumps(result, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(report+"\n", encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()

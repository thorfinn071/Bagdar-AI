"""Separate timing trial for the first extra depth return after a long gap.

Replay only. Read the verified ordinary cue stream and the actual preview
admissions. Never borrow a skipped or superseded job, or issue live feedback.
"""
from collections import defaultdict
import csv
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import numpy as np

import first_support as support
import replay_first_support as first
import replay_depth_priority as priority
import replay_warning_recovery as recovery
import stress_depth as stress
from audit_side_check import write_csv
from export_lidar import digest
from fault_labels import TTL_US, admitted
from turn_heading import inside, within
from walk_geometry import REPO, frame_times_us, heading_xz, load_odometry, positions_xz, read_walks

OUT = REPO / "output/gap-recheck"


def point(frame):
    if (frame["state"] == "NO_OBSERVATION" and frame["normal_low"] == "true"
            and frame["supported"] == "true" and 1.15 < float(frame["range_m"]) <= 2):
        p = np.array([float(frame["low_x"]), float(frame["low_z"])])
        if np.isfinite(p).all():
            return p
    return None


def matches(a, b, first_pose, second_pose, lane):
    """Two measured, close world points in a settled camera and travel lane."""
    u, v = point(a), point(b)
    if lane is None or u is None or v is None or np.linalg.norm(u - v) > .10:
        return False
    origin, view = first_pose
    pos, optical = second_pose
    if (optical is None or not within(view, optical, 4) or np.linalg.norm(pos - origin) > .05
            or abs(float(a["range_m"]) - float(b["range_m"])) > .10):
        return False
    axis, offset = lane
    return all(inside(q - p, axis) and abs(support.side(q - origin, axis) - offset) <= .40
               and inside(q - p, camera) and abs(support.side(q - p, camera)) <= .20
               for q, p, camera in ((u, origin, view), (v, pos, optical)))


def geometry(frames, samples, path):
    """Frame-local measurements and pose-only fits. Schedule admission is applied separately."""
    with ZipFile(path) as archive:
        _, poses = load_odometry(archive)
    times, positions = frame_times_us(poses), positions_xz(poses)
    view, eligible = support.View(), {}
    for i, sample in enumerate(samples[:-1]):
        origin, optical, _ = view.observe(sample)
        a, b = frames[3*i:3*i+2]
        n = b["frame"]
        if (sample["frame"] != a["frame"] or sample["t_us"] != a["t_us"] or
                times[n] != b["t_us"] or n != a["frame"] + 2):
            raise ValueError("Unpaired preview capture")
        if (sample["low_xzr"] and (sample["coverage"] or 0) >= .5 and
                matches(a, b, (origin, optical), (positions[n], heading_xz(poses[n])), view.settled_lane())):
            eligible[n] = view.history[0][0]
    return eligible


def recheck(frames, costs, eligible, *, require_continuity=True):
    """Only the first normal return after a break, then the next preview result."""
    last = None
    for i in range(0, len(frames)-1, 3):
        a, b = frames[i:i+2]
        ordinary, preview = costs[i][1], costs[i+1][2]
        if not admitted(ordinary):
            continue
        now, previous = a["t_us"], last
        last = a
        if previous is None or now - previous["t_us"] < TTL_US or not admitted(preview):
            continue
        done = b["t_us"] + preview
        if (now + ordinary > b["t_us"] or not 0 < done - now < TTL_US
                or b["frame"] not in eligible):
            continue
        if require_continuity:
            # Veto a new object or a discontinuous pose track. The previous
            # return can never substitute for either fresh observation.
            anchor = point(previous)
            if (previous["t_us"] < eligible[b["frame"]] or anchor is None
                    or any(np.linalg.norm(point(f) - anchor) > .10 for f in (a, b))):
                continue
        return b, done
    return None


def apply(events, frames, result):
    """An earlier generic warning can cover one immediate confirmation.
    Keep distinct, near, stale, and emergency requests independent."""
    if result is None or (events and events[0]["decision_us"] <= result[1]):
        return events
    frame, now = result
    out = [dict(frame=frame["frame"], source_us=frame["t_us"], decision_us=now,
                after="WARNING", reason="fresh_recheck", target_m=frame["target_m"])]
    for i, e in enumerate(events):
        if (i == 0 and e["after"] == "WARNING" and e["input_status"] == "current"
                and e["emergency"] != "True" and e["centre_stop"] != "True"
                and e["frame"] == frame["frame"] + 4
                and 0 < e["decision_us"] - frame["t_us"] < TTL_US):
            p = point(frames[e["frame"] // 2])
            if p is not None and np.linalg.norm(p - point(frame)) <= .10:
                e = dict(e, after="-", reason="same_patch_already_speaking")
        out.append(e)
    return out


def margin_us(frames, decision_us):
    """Score only. Interpolate the first inward crossing between measured samples."""
    if decision_us is None or frames[0]["target_m"] < 1.5:
        return None
    for a, b in zip(frames, frames[1:]):
        if a["target_m"] >= 1.5 > b["target_m"]:
            fraction = (a["target_m"] - 1.5) / (a["target_m"] - b["target_m"])
            return a["t_us"] + round(fraction * (b["t_us"] - a["t_us"])) - decision_us
    return None


def comparison(ref, row, frames):
    """Link both experiments to the same motion-history reference."""
    field = "first_us" if row["kind"] == "real_hazard" else "us"
    old = int(ref["before_" + field]) if ref["before_" + field] else None
    new = row["after_" + field]
    result = {k: row[k] for k in ("walk", "mode", "phase", "kind")}
    result.update(before_us=old, ordinary_us=row["before_" + field], recheck_us=new,
                  gain_us=old - new if old is not None and new is not None else None,
                  before_m=ref["before_metres"], ordinary_m=row["before_metres"], recheck_m=row["after_metres"],
                  before_count=ref["before_count"], ordinary_count=row["before_count"],
                  recheck_count=row["after_count"],
                  margin_us=margin_us(frames, new) if row["kind"] == "ahead" else None)
    return result


def main():
    args = first.trajectory.turns.arguments(__doc__)
    saved = first.fault.read(first.OUT / "summary.json")
    for name in ("events.csv", "schedules.csv", "late.csv"):
        if digest(first.OUT / name) != saved["results"][name]:
            raise ValueError(f"Changed first-support result: {name}")
    if digest(first.fault.DELAYS.SAMPLES) != saved["sources"]["samples.json"]:
        raise ValueError("Changed pose stream")
    groups, _ = stress.references()
    with TemporaryDirectory() as tmp:
        _, scheduler = priority.build(args, Path(tmp))
        matrices, _ = priority.schedule(scheduler, groups)
    pending = defaultdict(list)
    with (first.OUT / "events.csv").open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            if r["after"] != "-":
                pending[r["walk"], r["mode"], int(r["phase"])].append(dict(
                    r, frame=int(r["frame"]), decision_us=int(r["decision_us"]),
                    target_m=float(r["target_m"]) if r["target_m"] else None))
    refs = iter(stress.cadence.read_csv(first.OUT / "schedules.csv"))
    rows, loose, trace, combined = [], [], [], []
    packets = first.fault.read(first.fault.DELAYS.SAMPLES)["walks"]
    for spec, packet in zip(read_walks()["walks"], packets, strict=True):
        name, path = spec["id"], args.captures / spec["archive"]
        if packet["walk"] != name or digest(path) != spec["sha256"]:
            raise ValueError("Wrong pose or capture identity")
        frames = groups[name]
        eligible = geometry(frames, packet["frames"], path)
        for j, plan in enumerate(priority.PRIMARY):
            ref = next(refs)
            key = name, plan.mode, plan.phase
            if key != (ref["walk"], ref["mode"], int(ref["phase"])):
                raise ValueError("Schedule mismatch")
            costs = [r[3*j:3*j+3] for r in matrices[name]]
            base = pending.pop(key, [])
            before = recovery.measure(base, "after", int(ref["end_us"]))
            for field, value in before.items():
                if ref["after_" + field] != ("" if value is None else str(value)):
                    raise ValueError(f"Mismatched reference {key} {field}")
            identity = dict(walk=name, mode=plan.mode, phase=plan.phase, kind=ref["kind"])
            for continuity, results in ((False, loose), (True, rows)):
                new = apply(base, frames, recheck(frames, costs, eligible, require_continuity=continuity))
                after = recovery.measure(new, "after", int(ref["end_us"]))
                row = dict(**identity, **recovery.compare(ref["kind"], before, after),
                           cues_changed=base != new, ordinary_changed=False,
                           neutral_cut_regression=after["neutral_cut"] > before["neutral_cut"],
                           neutral_end_regression=after["neutral_past_end"] > before["neutral_past_end"])
                for label, values in (("before", before), ("after", after)):
                    row.update({label + "_" + k: v for k, v in values.items()})
                results.append(row)
                if base != new and continuity:
                    for e in new:
                        trace.append(dict(**identity, **{k: e[k] for k in (
                            "frame", "source_us", "decision_us", "after", "reason", "target_m")}))
            combined.append(comparison(ref, rows[-1], frames))
    if pending or next(refs, None) is not None or len(rows) != 1927 or len(loose) != len(rows):
        raise ValueError("Incomplete comparison")
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "schedules.csv", rows)
    write_csv(OUT / "unrestricted.csv", loose)
    write_csv(OUT / "changes.csv", trace)
    write_csv(OUT / "comparison.csv", combined)

    def key(r):
        return r["walk"], r["mode"], int(r["phase"])

    selected = {key(r) for r in stress.cadence.read_csv(first.OUT / "late.csv")}
    late = [r for r in combined if key(r) in selected]
    if len(late) != len(selected):
        raise ValueError("Missing late scenarios")
    write_csv(OUT / "late.csv", late)
    report = dict(scope="Separate preview timing simulation only. Fixed ordinary cue stream.",
                  totals=first.motion.summarize(rows), unrestricted=first.motion.summarize(loose),
                  reference=saved["results"]["events.csv"],
                  comparison=digest(OUT / "comparison.csv"), late=digest(OUT / "late.csv"),
                  unrestricted_sha256=digest(OUT / "unrestricted.csv"),
                  runner=digest(Path(__file__)), schedules=digest(OUT / "schedules.csv"),
                  changes=digest(OUT / "changes.csv"))
    (OUT / "summary.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()

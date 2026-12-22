"""Compare speech scheduling on all admitted ticks after the first-support replay."""
from collections import Counter, defaultdict
import csv
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import replay_first_support as first
import replay_gap_recheck as gap
import replay_warning_recovery as recovery
import speech_followup as speech
import stress_depth as stress
from audit_side_check import write_csv
from export_lidar import INPUTS, digest, read_png
from fault_labels import admitted
from walk_geometry import REPO, read_walks, walk_stem

OUT = REPO / "output/speech-followup"
FROZEN = {
    first.OUT / "events.csv": "f4a6f70ce144c0902c7d43ac5304d57a2ac3b61decfb9e7f56d541b76a3707d5",
    first.OUT / "schedules.csv": "a2ed9d212c745596224f4a57fb2e50fa2f2ec4eb8ecb09833c328dbcc8e1896f",
    first.OUT / "support.csv": "c188cf4f6db69a6e29b9c367d3d824db251d496d817b51f47df232ee79248942",
    gap.OUT / "schedules.csv": "66a714627170c92aebf911629d4a880d933c3bac7cdd892e2b6464fc4b03dd8f",
}


def key(r):
    return r["walk"], r["mode"], int(r["phase"])


def read(path):
    with path.open(encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f))


def inputs():
    for path, sha in FROZEN.items():
        if digest(path) != sha:
            raise ValueError(f"Unexpected reference: {path}")
    saved = first.fault.read(first.OUT / "summary.json")
    for path in (first.fault.DELAYS.SAMPLES, first.fault.geometry.FEATURES, Path(first.support.__file__)):
        if digest(path) != saved["sources"][path.name]:
            raise ValueError(f"Changed measurement input: {path}")
    queue, labels = defaultdict(dict), defaultdict(dict)
    for r in read(first.OUT / "events.csv"):
        if r["after"] != "-":
            e = dict(r, frame=int(r["frame"]), source_us=int(r["source_us"]),
                     decision_us=int(r["decision_us"]), target_m=float(r["target_m"]) if r["target_m"] else None)
            if e["frame"] in queue[key(r)]:
                raise ValueError("Duplicate cue")
            queue[key(r)][e["frame"]] = e
    for r in read(first.OUT / "support.csv"):
        labels[key(r)][int(r["frame"])] = r["label"]
    return queue, labels


def observations(path, packet, floors):
    """Use per-frame geometry only. Worker admission happens before any depth enters the policy."""
    frames = first.fault.read(INPUTS / (walk_stem(packet["walk"]) + ".json"))["frames"]
    view, track, result = first.support.View(), 0, []
    with ZipFile(path) as z:
        prefix, _ = first.load_odometry(z)
        for s, rgb, floor in zip(packet["frames"], frames, floors, strict=True):
            n = s["frame"]
            if (n, s["t_us"]) != (rgb["frame"], rgb["t_us"]):
                raise ValueError("Unpaired camera frame")
            origin, optical, _ = view.observe(s)
            if len(view.history) <= 1:
                track += 1
            if origin is None or s["state"] == "UNAVAILABLE":
                result.append(None)
                continue
            metres, point = None, None
            if s["state"] == "OBSTACLE" and s["reason"] == "positive_depth_returns":
                metres = s["range_m"]
                boxes = [b for b in rgb["detections"] if b[0] == "chair"]
                if (boxes and metres and floor["floor_cells"] >= 8 and s["cells"] >= 8
                        and .5 <= (s["coverage"] or 0) <= 1):
                    depth = read_png(z, f"{prefix}depth/{n:06d}.png", {"I;16", "I;16B"})[::2, ::2]
                    conf = read_png(z, f"{prefix}confidence/{n:06d}.png", {"L"})[::2, ::2]
                    cloud = first.fault.geometry.project(s, packet["native_size"], depth, conf)
                    face = first.support.chair_face(boxes, cloud, optical, metres)
                    if face:
                        point = tuple(origin + face["xz"])
            elif s["state"] == "NO_OBSERVATION" and s["low_xzr"]:
                metres = s["low_xzr"][2]
            result.append(speech.Observation(metres, point, tuple(optical), track))
    return result


def protected(event):
    return (event["reason"] != "baseline" or event["input_status"] != "current"
            or any(event[k] != "False" for k in ("camera_hit", "centre_stop", "emergency")))


def simulate(frames, observations, costs, queue, labels, **options):
    policy = speech.FollowUp(**options)
    result, trace = [], []
    end = frames[-1]["t_us"]
    for f, raw, cost in zip(frames, observations, costs, strict=True):
        n, source = f["frame"], f["t_us"]
        now = source + max(0, cost)
        if cost == stress.SKIP or now > end:
            continue
        event = queue.get(n)
        if event and (source, now) != (event["source_us"], event["decision_us"]):
            raise ValueError("Changed input clock")
        cue = event["after"] if event else "-"
        obs = raw if admitted(cost) else None
        if cue == "WARNING" and not admitted(cost):
            raise ValueError("Invalid warning source")
        label = labels.get(n) if admitted(cost) else None
        output, reason = policy.update(source, now, obs, cue, support=label,
                                        protected=bool(cue == "WARNING" and protected(event)))
        if cue == output == "-":
            continue
        if output != "-":
            result.append(event if cue == output else dict(frame=n, source_us=source, decision_us=now,
                          after=output, reason=reason, target_m=f["target_m"]))
        trace.append(dict(frame=n, source_us=source, decision_us=now, before=cue, after=output,
                          reason=reason, support=label, metres=obs.metres if obs else None,
                          protected=cue == "WARNING" and protected(event), target_m=f["target_m"]))
    if sum(e["before"] != "-" for e in trace) != len(queue):
        raise ValueError("Unconsumed reference cue")
    return result, trace, policy.due is not None


def completed(values):
    return values["unknown"] - values["neutral_cut"] - values["neutral_past_end"]


def score(identity, base, trial, end, saved, pending):
    before, after = [recovery.measure(events, "after", end) for events in (base, trial)]
    for field, value in before.items():
        if saved["after_" + field] != ("" if value is None else str(value)):
            raise ValueError(f"Changed reference {identity} {field}")
    for field in ("first_us", "us", "metres"):
        if before[field] != after[field]:
            raise ValueError(f"Changed first warning {identity} {field}")
    row = dict(**identity, **recovery.compare(identity["kind"], before, after),
               ordinary_changed=False, cues_changed=base != trial, pending_at_end=pending,
               neutral_cut_regression=after["neutral_cut"] > before["neutral_cut"],
               neutral_end_regression=after["neutral_past_end"] > before["neutral_past_end"])
    for label, values in (("before", before), ("after", after)):
        row.update({label + "_" + k: v for k, v in values.items()})
        row[label + "_completed"] = completed(values)
    return row


def main():
    args = stress.arguments(__doc__)
    queue, labels = inputs()
    groups, _ = stress.references()
    packets = first.fault.read(first.fault.DELAYS.SAMPLES)["walks"]
    floors = first.fault.read(first.fault.geometry.FEATURES)["walks"]
    refs = iter(read(first.OUT / "schedules.csv"))
    previews = iter(read(gap.OUT / "schedules.csv"))
    with TemporaryDirectory() as tmp:
        _, scheduler = gap.priority.build(args, Path(tmp))
        matrices, _ = gap.priority.schedule(scheduler, groups)
    rows, preview_rows, traces, defer_only, chair_only = [], [], [], [], []
    for spec, packet in zip(read_walks()["walks"], packets, strict=True):
        name, path = spec["id"], args.captures / spec["archive"]
        if name != packet["walk"] or digest(path) != spec["sha256"]:
            raise ValueError("Capture mismatch")
        series = groups[name]
        frames = series[::3]
        eligible = gap.geometry(series, packet["frames"], path)
        samples = observations(path, packet, floors[name])
        for j, plan in enumerate(stress.PRIMARY):
            ref, preview = next(refs), next(previews)
            k = name, plan.mode, plan.phase
            if k != key(ref) or k != key(preview):
                raise ValueError("Unpaired schedule")
            identity = dict(walk=name, mode=plan.mode, phase=plan.phase, kind=ref["kind"])
            matrix = [r[3*j:3*j+3] for r in matrices[name]]
            costs = [r[1] for r in matrix[::3]]
            events, support = queue.pop(k, {}), labels.pop(k, {})
            base, end = list(events.values()), int(ref["end_us"])
            for dest, options in ((defer_only, dict(combine=False)), (chair_only, dict(defer=False)), (rows, {})):
                trial, trace, pending = simulate(frames, samples, costs, events, support, **options)
                dest.append(score(identity, base, trial, end, ref, pending))
            traces.extend(dict(**identity, **e) for e in trace)
            recheck = gap.recheck(series, matrix, eligible)
            preview_rows.append(score(identity, gap.apply(base, series, recheck),
                                      gap.apply(trial, series, recheck), end, preview, pending))
            rows[-1].update(motion_count=int(ref["before_count"]), motion_cut=int(ref["before_neutral_cut"]))
    if (queue or labels or len(rows) != 1927 or len({key(r) for r in rows}) != len(rows)
            or next(refs, None) is not None or next(previews, None) is not None):
        raise ValueError("Incomplete replay")
    OUT.mkdir(parents=True, exist_ok=True)
    files = {"schedules.csv": rows, "events.csv": traces, "preview.csv": preview_rows,
             "defer.csv": defer_only, "chair.csv": chair_only}
    for name, data in files.items():
        write_csv(OUT / name, data)
    report = dict(scope="Offline speech scheduling. Simulated 1.5 s phrases.",
                  ordinary=first.motion.summarize(rows), preview=first.motion.summarize(preview_rows),
                  defer_only=first.motion.summarize(defer_only), chair_only=first.motion.summarize(chair_only),
                  actions=Counter(e["reason"] for e in traces),
                  pending_at_end=sum(r["pending_at_end"] for r in rows),
                  fewer_completed=sum(r["after_completed"] < r["before_completed"] for r in rows),
                  sources={str(p.relative_to(REPO)): digest(p) for p in (
                      *FROZEN, Path(__file__), Path(speech.__file__), Path(gap.__file__), Path(recovery.__file__),
                      first.fault.DELAYS.SAMPLES, first.fault.geometry.FEATURES, first.WALKS)},
                  results={name: digest(OUT / name) for name in files})
    content = json.dumps(report, indent=2, allow_nan=False)
    (OUT / "summary.json").write_text(content + "\n", encoding="utf-8")
    print(content)


if __name__ == "__main__":
    main()

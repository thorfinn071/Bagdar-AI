"""Paired development scores and post-replay checks. Keep the generated contact sheet local."""

from collections import Counter, defaultdict
from copy import copy
import csv
import json
from math import dist
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

import evaluate
from evaluate_lidar import LOG, SAMPLES, load_run, read
from export_lidar import INPUTS, digest
from stage3_features import FEATURES, OUTPUT
from walk_geometry import HERE, walk_stem

STREAMS = ("path_low", "travel_chair", "aligned_chair", "stage3", "continuous_lane", "chair_only")
REPLAY = OUTPUT / "replay.jsonl"
# Visually picked bottom-edge midpoints in upright 480 x 640 RGB, for evaluation only.
# Coordinates are (original frame number, x pixel, y pixel).
MARKS = {
    "third-test/20_cm_box.zip": [(0, 246, 412), (108, 210, 405), (228, 246, 494),
                                 (324, 279, 490), (360, 227, 522), (396, 186, 591)],
    "third-test/30_cm_box.zip": [(0, 248, 435), (108, 216, 444), (228, 225, 505), (324, 224, 578)],
}


def triangulate(frames, marks, size):
    """Closest point to annotated camera rays. Uses odometry and intrinsics, never depth pixels."""
    a, b = [], []
    for i, x, y in marks:
        f = frames[i]
        pose = np.array(f["pose"]).reshape(4, 4, order="F")
        fx, fy, cx, cy = f["intrinsics"]
        u, v = (y + .5) * size[0] / 640 - .5, (479.5 - x) * size[1] / 480 - .5
        ray = pose[:3, :3] @ [(u - cx) / fx, (cy - v) / fy, -1]
        project = np.eye(3) - np.outer(ray, ray) / (ray @ ray)
        a.append(project)
        b.append(project @ pose[:3, 3])
    if len(a) < 3 or np.linalg.cond(sum(a)) > 1e4:
        raise ValueError("Insufficient parallax for target check")
    xyz = np.linalg.solve(sum(a), sum(b))
    leave_one_out = [np.linalg.solve(sum(a) - m, sum(b) - v) for m, v in zip(a, b, strict=True)]
    return {"xyz": xyz.tolist(), "max_ray_residual_m": float(np.linalg.norm(a @ xyz - b, axis=1).max()),
            "max_leave_one_out_change_m": float(np.linalg.norm(leave_one_out - xyz, axis=1).max())}


def sensitivity(run, walks, manifest, packet):
    checks = {}
    subset = [m for m in manifest if m["id"] not in MARKS]
    excluded, _ = evaluate.evaluate(run, {k: w for k, w in walks.items() if k not in MARKS}, subset,
                                    streams=STREAMS)
    for w in packet["walks"]:
        k = w["walk"]
        if k not in MARKS:
            continue
        frames = {s["frame"]: s for s in w["frames"]}
        check = triangulate(frames, MARKS[k], w["native_size"])
        xz = np.array(check["xyz"])[[0, 2]]
        saved = next(m for m in manifest if m["id"] == k)["target"]["xz"]
        check["saved_offset_m"] = float(np.linalg.norm(xz - saved))
        check["patch_offset_m"] = float(np.linalg.norm(xz - frames[228]["low_xzr"][:2]))
        checks[k] = check
        # Replace distances in a temporary scoring copy only, after all inference.
        walks[k] = copy(walks[k])
        walks[k].frames = [(t, float(np.linalg.norm(xz - np.array(f["pose"])[[12, 14]])), walking)
                           for (t, _, walking), f in zip(walks[k].frames, w["frames"], strict=True)]
    if set(checks) != set(MARKS):
        raise ValueError("Missing recording for target check")
    alternative, _ = evaluate.evaluate(run, walks, manifest, streams=STREAMS)
    return {"points": checks, "excluded": {s: excluded["streams"][s]["ahead"] for s in STREAMS},
            "rgb_positions": {s: alternative["streams"][s]["ahead"] for s in STREAMS}}


def review(groups, features):
    """One local frame per request that reached delivery, plus upper-only observations."""
    sheet = Image.new("RGB", (6 * 200, 305 * ((len(groups) + 5) // 6)))
    for j, ((name, frame), tags) in enumerate(sorted(groups.items())):
        index = frame // 6
        f = features[name][index]
        path = INPUTS / (walk_stem(name) + ".y8")
        with path.open("rb") as raw:
            raw.seek(index * 640 * 480)
            image = Image.frombytes("L", (640, 480), raw.read(640 * 480))
        image = image.transpose(Image.Transpose.ROTATE_270).resize((192, 256)).convert("RGB")
        if f["chair"]:
            x0, y0, x1, y1 = f["chair"]["box"]
            ImageDraw.Draw(image).rectangle((x0 * 192, y0 * 256, x1 * 192, y1 * 256), outline="yellow")
        x, y = j % 6 * 200, j // 6 * 305
        sheet.paste(image, (x, y))
        label = f"{name.split('/')[0]}  {frame}\n{name.split('/')[1][:29]}\n{' '.join(sorted(tags))}"
        ImageDraw.Draw(sheet).multiline_text((x, y + 256), label, fill="white")
    sheet.save(OUTPUT / "review.png")


def request_geometry(request, feature, sample, decisions, target):
    """Audit what supported a request, before any arbitration or speech delay."""
    source = request["source"]
    if source == "chair":
        point = feature["chair"]["xz"]
        decision = decisions["rate_decision", request["frame"]]
    elif source == "low":
        point = sample["low_xzr"][:2]
        decision = decisions["decision", request["frame"]]
    else:
        point = decision = None
    if decision and (decision["t_us"] != request["t_us"] or decision["metric"] != request["key"]):
        raise ValueError("Wrong measurement for dispatched request")
    return {"pair_start_frame": decision["support_frame"] if decision else None,
            "point_to_target_m": round(dist(point, target["xz"]), 3) if point and target else None}


def queue_check(request, dispatch, schedule, requests):
    """Check for uninterrupted matching cues up to promotion, before that tick's new input.

    This audits recency of the response, not physical identity or validity of a new depth map.
    """
    start = last = request["t_us"]
    if dispatch < start:
        raise ValueError("Dispatch before admission")
    if dispatch == start:
        return "immediate", 0
    for t in schedule:
        if t <= start or t >= dispatch:
            continue
        matches = [r for r in requests.get(t, ()) if not r["repeat"] and
                   all(r[field] == request[field] for field in ("source", "key", "critical", "pan"))]
        if len(matches) != 1 or t - last > 250_000:
            return "interrupted", None
        last = t
    age = dispatch - last
    return ("recent_matching_cue" if age <= 250_000 else "stale"), age


def score():
    run, walks, manifest, stage2, packet, _ = load_run()
    data = read(FEATURES)
    features = data["walks"]
    if data["samples"] != digest(SAMPLES) or data["export"] != digest(HERE / "stage3_features.py"):
        raise ValueError("Re-export features from the current samples and exporter")
    events = [json.loads(line) for line in REPLAY.read_text(encoding="utf-8").splitlines()]
    if events[0] != {"type": "run", "reference": digest(LOG), "features": digest(FEATURES),
                     "policy": digest(HERE / "stage3_policy.dart"), "runner": digest(HERE / "stage3_replay_test.dart")}:
        raise ValueError("Stale Stage 3 replay")
    if events[-1] != {"type": "completed", "walks": len(walks)}:
        raise ValueError("Incomplete replay")
    if [e["walk"] for e in events if e["type"] == "end_walk"] != [w["id"] for w in manifest]:
        raise ValueError("Walk list changed")
    if any(digest(INPUTS / (walk_stem(k) + ".y8")) != w.inputs["y8"] for k, w in walks.items()):
        raise ValueError("Camera pixels changed")
    targets = {m["id"]: m.get("target") for m in manifest}
    samples = {w["walk"]: {f["frame"]: f for f in w["frames"]} for w in packet["walks"]}
    for w in walks.values():
        w.dispatches.pop("path_low", None)
        w.outputs.pop("path_low", None)
    requests, admitted, delivery = {}, {}, defaultdict(dict)
    history = defaultdict(lambda: defaultdict(list))
    groups = defaultdict(set)
    for e in events[1:-1]:
        k = e["walk"]
        w = walks[k]
        if e["type"] == "end_walk":
            if e["frames"] != len(w.frames):
                raise ValueError("Missing camera frames")
            continue
        s = e["stream"]
        if s not in STREAMS:
            raise ValueError("Unexpected replay stream")
        action = (k, s, e.get("action_id"))
        if e["type"] == "request" and not e["repeat"]:
            history[k, s][e["t_us"]].append(e)
            if (k, s, e["t_us"], e["key"]) in requests:
                raise ValueError("Ambiguous request for this action")
            requests[k, s, e["t_us"], e["key"]] = e
        elif e["type"] == "trace" and e["event"] == "admitted":
            admitted[action] = e["t_us"]
        elif e["type"] == "dispatch":
            w.dispatches[s].append(e)
        elif e["type"] == "output":
            delivery[action][e["channel"]] = e["t_us"]
            w.outputs[s][e["channel"]] += 1
    warnings = []
    for k, w in walks.items():
        if w.dispatches["path_low"] != [e for e in stage2[k] if e["type"] == "dispatch" and e["stream"] == "path_low"]:
            raise ValueError("Stage 2 did not reproduce")
        decisions = {(e["type"], e["frame"]): e for e in stage2[k] if e["type"] in ("decision", "rate_decision")}
        camera = {e["frame"]: e for e in w.depth_frames}
        schedules = {kind: [d["t_us"] for d in stage2[k] if d["type"] == kind]
                     for kind in ("decision", "rate_decision")}
        by_frame = {f["frame"]: f for f in features[k]}
        for f in features[k]:
            if f["upper"] == "upper_only":
                groups[k, f["frame"]].add("upper")
        for stream in STREAMS:
            for event in w.dispatches[stream]:
                action = (k, stream, event["action_id"])
                request = requests[k, stream, admitted[action], event["speech_key"]]
                frame = request["frame"]
                groups[k, frame].add(("P", "T", "A", "3", "L", "C")[STREAMS.index(stream)])
                ticks = schedules["rate_decision" if request["source"] == "chair" else "decision"]
                status, age = queue_check(request, event["t_us"], ticks, history[k, stream])
                speech = delivery[action].get("speech")
                rgb = camera[frame] if request["source"] == "core" else {}
                warnings.append({"walk": k, "stream": stream, "source": request["source"], "key": request["key"],
                                 "critical": request["critical"], "pan": request["pan"],
                                 "camera_low_hit": rgb.get("low", {}).get("hit"),
                                 "camera_low_confirmed": rgb.get("low", {}).get("confirmed"),
                                 "camera_floor": rgb.get("plane", {}).get("reason"),
                                 "depth_state": samples[k][frame]["state"],
                                 "chair_point": by_frame[frame]["chair"] is not None,
                                 **request_geometry(request, by_frame[frame], samples[k][frame], decisions, targets[k]),
                                 "frame": frame, "request_us": request["t_us"], "dispatch_us": event["t_us"],
                                 "speech_us": speech, "haptic_us": delivery[action].get("haptic"),
                                 "earcon_us": delivery[action].get("earcon"),
                                 "queue_check": status, "last_matching_cue_age_us": age,
                                 "speech_delay_us": speech - request["t_us"] if speech is not None else None,
                                 "target_m": w.target_at(event["t_us"])})
    summary, rows = evaluate.evaluate(run, walks, manifest, streams=STREAMS)
    summary["sensitivity"] = sensitivity(run, walks.copy(), manifest, packet)
    summary["sources"] = {**events[0], "results": digest(Path(__file__)), "log": digest(REPLAY)}
    summary["review_frames"] = len(groups)
    frames = [f for walk in features.values() for f in walk]
    summary["diagnostics"] = {key: dict(Counter(str(f[key]) for f in frames))
                              for key in ("heading", "head_in_view", "upper")}
    summary["diagnostics"]["motion_estimates"] = sum(f["motion"] is not None for f in frames)
    summary["diagnostics"]["head_probes"] = dict(sum(
        (Counter(f["head_probes"] or {"unavailable": 9}) for f in frames), Counter()))
    summary["diagnostics"]["overhang_support"] = sum(f["overhang_support"] is True for f in frames)
    summary["diagnostics"]["weak_floor"] = sum(f["heading"] != "unavailable" and f["floor_cells"] < 8 for f in frames)
    def critical_starts(stream):
        return Counter(tuple(row[key] for key in ("walk", "key", "pan", "request_us", "dispatch_us",
                                                  "speech_us", "earcon_us", "haptic_us"))
                       for row in warnings if row["stream"] == stream and row["critical"])

    control = critical_starts("aligned_chair")
    for stream in STREAMS:
        critical = critical_starts(stream)
        summary["streams"][stream]["delivery"] = {
            "filtered_requests": dict(Counter(e["source"] for e in events
                                              if e.get("stream") == stream and e.get("repeat"))),
            "critical_dispatches": critical.total(),
            "critical_control_events_missing_or_changed": (control - critical).total(),
            "critical_events_new_or_changed": (critical - control).total(),
            "counts": dict(sum((w.outputs[stream] for w in walks.values()), Counter())),
            "after_first": sum(max(0, len(w.dispatches[stream]) - 1) for w in walks.values()),
            "by_source": dict(Counter(e["source"] for e in warnings if e["stream"] == stream)),
        }
    if critical_starts("chair_only") != control:
        raise ValueError("Chair repeat rule changed critical delivery relative to aligned_chair")
    review(groups, features)
    return summary, rows, warnings


def main():
    summary, rows, warnings = score()
    for name, values in (("walks", rows), ("warnings", warnings)):
        with (OUTPUT / f"{name}.csv").open("w", newline="", encoding="utf-8") as out:
            writer = csv.DictWriter(out, fieldnames=list(values[0]))
            writer.writeheader()
            writer.writerows(values)
    (OUTPUT / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    for stream, result in summary["streams"].items():
        print(stream, result["ahead"], result["delivery"])
    print(OUTPUT)


if __name__ == "__main__":
    main()

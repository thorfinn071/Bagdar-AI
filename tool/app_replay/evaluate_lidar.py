"""Score paired development streams with the app evaluator. Refuse partial or mixed runs."""

from collections import Counter, defaultdict
import csv
import json
from math import dist

import baseline
import evaluate
from export_lidar import ROOT, digest
from walk_geometry import HERE, WALKS, read_walks

STREAMS = ("camera", "lidar", "combined", "path_low", "lidar_rgb_rate")
LOG = ROOT / "comparison.jsonl"
SAMPLES = ROOT / "samples.json"


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def load_run():
    manifest = read_walks()["walks"]
    run, walks = evaluate.read_log(evaluate.DEFAULT_LOG)
    original, rows = evaluate.evaluate(run, walks, manifest)
    old = read(evaluate.DEFAULT_BASELINE)
    current = baseline.make_baseline(run, walks, original, rows)
    check = baseline.compare(old, current)
    if original["walks_missing"] or any(check[key] for key in ("changes", "regressions", "problems")):
        raise ValueError(f"Reproduce the full Core baseline first: {check}")
    logs = [json.loads(line) for line in LOG.read_text(encoding="utf-8").splitlines()]
    if logs[0] != {"type": "comparison", "control": digest(evaluate.DEFAULT_LOG),
                   "samples": digest(SAMPLES), "baseline": digest(evaluate.DEFAULT_BASELINE)}:
        raise ValueError("Comparison input hashes disagree")
    if logs[-1] != {"type": "completed", "walks": len(manifest)}:
        raise ValueError("Comparison did not finish")
    packet = read(SAMPLES)
    if packet["manifest_sha256"] != digest(WALKS):
        raise ValueError("Development manifest changed")
    events = defaultdict(list)
    for e in logs[1:-1]:
        w = walks[e["walk"]]
        if "stream" in e and e["stream"] not in STREAMS:
            raise ValueError("Unknown stream")
        if e["type"] == "dispatch":
            w.dispatches[e["stream"]].append(e)
        if e["type"] == "output":
            w.outputs[e["stream"]][e["channel"]] += 1
        events[w.id].append(e)
    for w in walks.values():
        for kind, schedule in [("decision", [d["t_us"] for d in w.depth_frames]),
                               ("rate_decision", [t for t, _, _ in w.frames])]:
            if [e["t_us"] for e in events[w.id] if e["type"] == kind] != schedule:
                raise ValueError(f"Incomplete {kind} schedule for {w.id}")
        if [{**e, "stream": "live"} for e in w.dispatches["camera"]] != w.dispatches["live"]:
            raise ValueError(f"{w.id}: camera dispatch mismatch")
    return run, walks, manifest, events, packet, logs[0]


def unavailable_us(decisions, end_us):
    """Until the next depth tick, cap measurement support at the 250 ms freshness budget."""
    total = 0
    for i, e in enumerate(decisions):
        until = decisions[i + 1]["t_us"] if i + 1 < len(decisions) else end_us
        gap = until - e["t_us"]
        total += gap if e["unavailable"] else max(0, gap - 250_000)
    return total


def write_csv(name, rows):
    with (ROOT / name).open("w", newline="", encoding="utf-8") as out:
        writer = csv.DictWriter(out, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


def warnings(walk, stream, events, samples, target):
    """Attach evidence to the request time, even for a later queued delivery."""
    key = "rate_decision" if stream == "lidar_rgb_rate" else "decision"
    decisions = {e["t_us"]: e for e in events if e["type"] == key}
    outputs = defaultdict(dict)
    for e in events:
        if e["type"] == "output" and e["stream"] == stream:
            outputs[e["action_id"]][e["channel"]] = e["t_us"]
    admitted = {e["action_id"]: e["t_us"] for e in events if e.get("stream") == stream
                and e["type"] == "trace" and e["event"] == "admitted"}
    for event in walk.dispatches[stream]:
        action = event["action_id"]
        request = admitted[action]
        d = decisions[request]
        sample = samples[request]
        metric = stream in ("lidar", "lidar_rgb_rate") or (
            stream == "combined" and d["combined_source"] == "lidar") or (
            stream == "path_low" and d["path_low_added"])
        patch = sample["low_xzr"] if metric else None
        offset = round(dist(target["xz"], patch[:2]), 3) if target and patch else None
        yield {"walk": walk.id, "stream": stream, "source": "lidar" if metric else "camera",
               "speech_key": event["speech_key"], "pair_start_frame": d["support_frame"] if metric else None,
               "decision_frame": d["frame"], "request_us": request, "dispatch_us": event["t_us"],
               "speech_us": outputs[action].get("speech"), "haptic_us": outputs[action].get("haptic"),
               "target_distance_m": walk.target_at(event["t_us"]), "low_patch_target_offset_m": offset}


def table(rows, walks):
    cells = defaultdict(dict)
    for row in rows:
        if row["kind"] == "ahead":
            value = f"{row['distance_m']:.2f}" if row["caught"] else "miss"
            if row["early"]:
                value += "*"
        else:
            value = str(row["warnings"])
        cells[row["walk"]][row["stream"]] = value
    lines = ["| Walk | Role | Camera | LiDAR | Combined | Path low | Faster LiDAR |",
             "| --- | --- | ---: | ---: | ---: | ---: | ---: |"]
    for walk in walks:
        name = walk["id"]
        role = "railing" if walk.get("real_hazard") else walk["kind"]
        values = " | ".join(cells[name][s] for s in STREAMS)
        lines.append(f"| `{name}` | {role} | {values} |")
    return "\n".join(lines) + "\n"


def main():
    run, walks, manifest, events, packet, hashes = load_run()
    summary, rows = evaluate.evaluate(run, walks, manifest, streams=STREAMS)
    samples = {w["walk"]: {s["t_us"]: s for s in w["frames"]} for w in packet["walks"]}
    targets = {w["id"]: w.get("target") for w in manifest}
    output_rows = []
    for row in rows:
        walk = walks[row["walk"]]
        stream = row["stream"]
        trace = events[walk.id]
        output_rows.extend(warnings(walk, stream, trace, samples[walk.id], targets[walk.id]))
        row.update({channel: walk.outputs[stream][channel] for channel in ("speech", "haptic", "earcon")})
        row["after_first"] = max(0, row["warnings"] - 1)
        row["episodes"] = evaluate.episodes([e["t_us"] for e in walk.dispatches[stream]])
    for stream in STREAMS:
        subset = [r for r in rows if r["stream"] == stream]
        summary["streams"][stream]["delivery"] = {
            key: sum(r[key] for r in subset) for key in ("speech", "haptic", "earcon", "after_first", "episodes")}
    quality = {}
    for kind in ("decision", "rate_decision"):
        by_walk = {k: [e for e in trace if e["type"] == kind] for k, trace in events.items()}
        quality[kind] = {"counts": dict(Counter(d["reason"] for ds in by_walk.values() for d in ds)),
                         "unavailable_us": {k: unavailable_us(ds, walks[k].frames[-1][0])
                                            for k, ds in by_walk.items()}}
    summary["metric_quality"] = quality
    summary["travel_heading_frames"] = sum(
        f["heading_known"] for w in packet["walks"] for f in w["frames"][::2])
    # Post-hoc sensitivity check only. Preserve the full manifest and original results.
    disputed = {"third-test/20_cm_box.zip", "third-test/30_cm_box.zip"}
    sensitivity, _ = evaluate.evaluate(
        run, {k: w for k, w in walks.items() if k not in disputed},
        [w for w in manifest if w["id"] not in disputed], streams=STREAMS)
    summary["sensitivity"] = {"excluded": sorted(disputed),
                              "ahead": {s: sensitivity["streams"][s]["ahead"] for s in STREAMS}}
    summary["duration_us"] = sum(w.duration_us for w in walks.values())
    summary["provenance"] = {**hashes, "log": digest(LOG), "classes": packet["classes"],
                             "export": packet["sources"], "manifest": digest(WALKS),
                             "tools": {name: digest(HERE / name) for name in (
                                 "lidar_comparison_test.dart", "lidar_gate.dart", "app_replay.dart",
                                 "evaluate_lidar.py", "evaluate.py", "review_lidar.py")}}
    write_csv("walks.csv", rows)
    write_csv("warnings.csv", output_rows)
    (ROOT / "walks.md").write_text(table(rows, manifest), encoding="utf-8")
    (ROOT / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    print("Development replay. Distance is a proximity proxy, not target identification.")
    for stream, metrics in summary["streams"].items():
        ahead = metrics["ahead"]
        print(f"{stream}: {ahead['caught']}/{ahead['walks']} in range, {ahead['warned_at_1.5m_or_more']} "
              f"at >=1.5m, {metrics['empty']['warnings']} empty, {metrics['beside']['warned']} side, "
              f"{ahead['early_warnings']} outside 2.5m")
    print(ROOT)


if __name__ == "__main__":
    main()

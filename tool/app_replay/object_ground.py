"""Where on the floor are the objects the simulated YOLO warnings were about?

For every `object_sim` warning in replay.jsonl, take the YOLO box of the warned track (the
highest-confidence detection with that label in the camera frame), and put its bottom centre on
the floor with the app's camera model (review_page.floor_forward). Then count which warnings a
floor-position gate would keep: inside the low-obstacle lane's half-width and within the replay's
2.5 m catch distance. Both limits come from the app and the evaluator, not from these results.

    python -B tool/app_replay/object_ground.py     # writes output/app-replay/object-ground/report.md

Exploratory: the gate is scored on the same 41 dev walks it is described on, and the floor
position assumes the bottom of the box touches the floor.
"""

import argparse
from collections import defaultdict
import json
import math
from pathlib import Path

import review_page as rp
from walk_geometry import REPO, read_walks

DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "object-ground"
HALF_WIDTH_M = 0.4  # LowObstacleDetector.kLaneHalfWidthM
WITHIN_M = 2.5  # evaluate.CAUGHT_WITHIN_M


def floor_point(box, pitch_deg):
    """(forward, lateral) in metres of the bottom centre of an upright-normalised box."""
    x1, _, x2, y2 = box
    forward, z = rp.floor_forward(y2, pitch_deg)
    if not math.isfinite(z):
        return math.inf, math.nan
    tx = ((x1 + x2) / 2 - 0.5) * rp.PORTRAIT_ASPECT / rp.FOCAL_PER_LONG_SIDE
    return forward, tx * z


def warned_box(detections, tracks):
    labels = {track["label"] for track in tracks}
    candidates = [d for d in detections if d[0] in labels] or detections
    return max(candidates, key=lambda d: d[1]) if candidates else None


def rows(log, inputs_dir, walks_path):
    _, logged = rp.read_log(log)
    catalogue = {walk["id"]: walk for walk in read_walks(walks_path)["walks"]}
    out = []
    for walk_id, walk in logged.items():
        warnings = sorted((d for d in walk["dispatch"] if d["stream"] == "object_sim"), key=lambda d: d["t_us"])
        if not warnings:
            continue
        inputs = rp.WalkInputs(inputs_dir, walk_id)
        for warning in warnings:
            camera = rp.last_at(walk["camera"], warning["t_us"])
            depth = rp.last_at(walk["depth"], warning["t_us"])
            pitch = depth["pitch"] if depth else math.nan
            frame = inputs.frames[inputs.index_at(warning["t_us"])]
            box = warned_box(frame["detections"], camera["tracks"] if camera else [])
            forward, lateral = floor_point(box[2:], pitch) if box else (math.nan, math.nan)
            out.append({
                "walk": walk_id,
                "kind": walk["header"]["kind"],
                "object": catalogue.get(walk_id, {}).get("object"),
                "t": round(warning["t_us"] / 1e6, 2),
                "speech_key": warning["speech_key"],
                "label": box[0] if box else None,
                "confidence": round(box[1], 2) if box else None,
                "forward_m": round(forward, 2) if math.isfinite(forward) else None,
                "lateral_m": round(lateral, 2) if math.isfinite(lateral) else None,
                "target_m": camera["target_m"] if camera else None,
                "kept": bool(box) and forward <= WITHIN_M and abs(lateral) <= HALF_WIDTH_M,
            })
    if not out:
        raise SystemExit(f"{log}: no object_sim warnings")
    return out


def summary(table):
    groups = defaultdict(lambda: {"warnings": 0, "kept": 0, "walks": set(), "walks_kept": set(), "first_kept": {}})
    for row in table:
        chair_ahead = row["kind"] == "ahead" and row["object"] == "chair"
        group = groups["ahead, chair" if chair_ahead else row["kind"] if row["kind"] != "ahead" else "ahead, other"]
        group["warnings"] += 1
        group["walks"].add(row["walk"])
        if row["kept"]:
            group["kept"] += 1
            group["walks_kept"].add(row["walk"])
            group["first_kept"].setdefault(row["walk"], row["forward_m"])
    return groups


def markdown(table, groups):
    lines = [
        "# Simulated YOLO warnings placed on the floor",
        "",
        f"Gate: floor point within {HALF_WIDTH_M} m of the lane axis and {WITHIN_M} m ahead. "
        "Software replay of the dev walks; exploratory, not held out.",
        "",
        "| Walks | Warnings | Kept by the gate | Walks warned before | Walks warned with the gate |",
        "| --- | --- | --- | --- | --- |",
    ]
    for name in ("empty", "beside", "ahead, other", "ahead, chair"):
        if name in groups:
            g = groups[name]
            lines.append(f"| {name} | {g['warnings']} | {g['kept']} | {len(g['walks'])} | {len(g['walks_kept'])} |")
    chair = groups.get("ahead, chair")
    if chair and chair["first_kept"]:
        lines += ["", "First kept warning on each chair-ahead walk, floor distance: "
                  + ", ".join(f"`{w}` {d} m" for w, d in sorted(chair["first_kept"].items()))]
    lines += ["", "| Walk | Kind | t (s) | Speech | YOLO | Forward (m) | Lateral (m) | LiDAR target (m) | Kept |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for r in table:
        lines.append(f"| `{r['walk']}` | {r['kind']} | {r['t']} | `{r['speech_key']}` | {r['label']} {r['confidence']} "
                     f"| {r['forward_m']} | {r['lateral_m']} | {r['target_m']} | {'yes' if r['kept'] else ''} |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--log", type=Path, default=rp.DEFAULT_LOG)
    parser.add_argument("--inputs", type=Path, default=rp.DEFAULT_INPUTS)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    from walk_geometry import WALKS
    table = rows(args.log, args.inputs, WALKS)
    groups = summary(table)
    args.output.mkdir(parents=True, exist_ok=True)
    report = markdown(table, groups)
    (args.output / "report.md").write_text(report, encoding="utf-8")
    (args.output / "rows.json").write_text(json.dumps(table, indent=1), encoding="utf-8")
    print("\n".join(report.split("\n")[:12]))


if __name__ == "__main__":
    main()

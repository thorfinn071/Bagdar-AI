"""Locate the object of every `ahead` walk from LiDAR, and store it in walks.json.

The answer key for "how far away was the object when the app warned" is the object's position on
the floor, in the recording's ARKit world x/z. It comes from the frozen LiDAR method
`flat_plus_continued_low` (tool/research_capture/corridor_08/frozen.json), replayed per frame on
the dev walks. The input is a folder of per-frame JSONL rows with the fields `frame`, `states`,
`flc_branch`, `lidar.range_p10_m` and `low.{rangeM, worldXM, worldZM}`, one file per walk named
`<walk id with / replaced by __>.jsonl` (for example the 2026-12-08 camera-gap replay).

Per walk, the LiDAR warning frames that show the object are chosen by its kind, because walls at
corridor turns also make LiDAR warnings:
- a chair: frames whose LiDAR lane returns overlap a YOLO "chair" box;
- an 11-12 cm box or backpack: frames from the low-obstacle branch;
- anything else (a closed laptop, 20 and 30 cm boxes): the longest LiDAR warning episode.
Frames with the object 0.5-1.95 m ahead become floor points and the median is the position. A
low-obstacle frame gives its point directly. An ordinary LiDAR frame gives camera position + camera
heading * range. The spread and the range check are written next to the position so a reviewer can
reject a bad one.

    python tool/app_replay/derive_targets.py output/camera-gap-2026-12-08/replay
"""

import argparse
from hashlib import file_digest
import json
from pathlib import Path
from zipfile import ZipFile

import numpy as np

from walk_geometry import DEFAULT_CAPTURES, WALKS, heading_xz, load_odometry, positions_xz, read_walks, walk_stem

LIDAR_METHOD = "flat_plus_continued_low"
LIDAR_BRANCHES = {"lidar", "rgb_and_lidar", "low_depth"}
MERGE_GAP_NS = 250_000_000  # frozen merge_gap_ms
NEAR_M, FAR_M = 0.5, 1.95


def lidar_warns(row):
    return row["states"][LIDAR_METHOD] == "warning" and row["flc_branch"] in LIDAR_BRANCHES


def episodes(rows):
    found, episode = [], []
    for row in rows:
        if not lidar_warns(row):
            continue
        if episode and row["t_ns"] - episode[-1]["t_ns"] > MERGE_GAP_NS:
            found.append(episode)
            episode = []
        episode.append(row)
    if episode:
        found.append(episode)
    return found


def object_frames(rows, description):
    """The LiDAR warning frames that show the walk's object (see the module docstring)."""
    warned = [row for row in rows if lidar_warns(row)]
    if "chair" in description:
        return [row for row in warned if row["lidar"].get("yolo_label") == "chair"], "LiDAR returns on a YOLO chair box"
    if any(f"{size} cm" in description for size in ("11", "12")):
        return [row for row in warned if row["flc_branch"] == "low_depth"], "low-obstacle branch"
    longest = max(episodes(rows), key=len, default=[])
    return longest, "longest LiDAR warning episode"


def floor_point(row, xz, poses):
    low = row.get("low")
    if row["flc_branch"] == "low_depth" and low:
        return low["rangeM"], np.array([low["worldXM"], low["worldZM"]]), "low"
    distance = row["lidar"].get("range_p10_m")
    heading = heading_xz(poses[row["frame"]])
    if distance is None or heading is None:
        return None
    return distance, xz[row["frame"]] + heading * distance, "heading"


def locate(rows, xz, poses, description):
    chosen, selection = object_frames(rows, description)
    points, ranges, frames, kinds = [], [], [], set()
    for row in chosen:
        found = floor_point(row, xz, poses)
        if found is None or not NEAR_M <= found[0] <= FAR_M:
            continue
        points.append(found[1])
        ranges.append(found[0])
        frames.append(row["frame"])
        kinds.add(found[2])
    if not points:
        return None
    points = np.array(points)
    target = np.median(points, axis=0)
    spread = float(np.median(np.linalg.norm(points - target, axis=1)))
    distances = np.linalg.norm(xz[frames] - target, axis=1)
    range_error = float(np.median(np.abs(distances - np.array(ranges))))
    return {
        "xz": [round(float(v), 4) for v in target],
        "method": f"{LIDAR_METHOD}, {selection}, {'+'.join(sorted(kinds))} points",
        "frames": [frames[0], frames[-1]],
        "points": len(points),
        "spread_m": round(spread, 3),
        "range_check_m": round(range_error, 3),
        "start_distance_m": round(float(np.linalg.norm(xz[0] - target)), 2),
        "end_distance_m": round(float(np.linalg.norm(xz[-1] - target)), 2),
        "min_distance_m": round(float(np.linalg.norm(xz - target, axis=1).min()), 2),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("lidar_rows", type=Path, help="folder of per-frame LiDAR JSONL rows, one file per walk")
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--walks", type=Path, default=WALKS)
    parser.add_argument("--dry-run", action="store_true", help="print the positions without writing walks.json")
    args = parser.parse_args()

    data = read_walks(args.walks)
    for walk in data["walks"]:
        walk.pop("target", None)
        if walk["kind"] != "ahead":
            continue
        rows_path = args.lidar_rows / f"{walk_stem(walk['id'])}.jsonl"
        rows = [json.loads(line) for line in rows_path.read_text(encoding="utf-8").splitlines()]
        with ZipFile(args.captures / walk["archive"]) as archive:
            _, poses = load_odometry(archive)
        if len(poses) != walk["frames"] or len(rows) != walk["frames"]:
            raise SystemExit(f"{walk['id']}: frame counts differ between archive, LiDAR rows and walks.json")
        target = locate(rows, positions_xz(poses), poses, walk["object"])
        if target is None:
            raise SystemExit(f"{walk['id']}: no LiDAR warning frames 0.5-1.95 m ahead")
        with rows_path.open("rb") as stream:
            target["lidar_rows_sha256"] = file_digest(stream, "sha256").hexdigest()
        walk["target"] = target
        print(f"{walk['id']:52} start {target['start_distance_m']:5.2f} m  closest {target['min_distance_m']:5.2f} m"
              f"  spread {target['spread_m']:.3f}  range check {target['range_check_m']:.3f}"
              f"  {target['points']:3} points  {target['method'].split(', ')[-1]}")
    if not args.dry_run:
        args.walks.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()

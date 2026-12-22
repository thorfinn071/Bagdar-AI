"""Run the LiDAR obstacle lane on ARKitScenes dev recordings and check it against a laser scan.

The iPad depth and the laser-scanned depth go through the same compiled Kotlin lane. Laser frames
fall between two camera poses, so each gets an interpolated pose and is compared with the nearest
iPad reading (at most 50 ms away) in room coordinates. The laser points are the reference. The
real floor is the lowest large level surface in the whole recording's laser points, because the
lane's own floor finder can settle on a bed or a table in both scans. The existing drivers are used
unchanged: LidarSamples.java (lane and travel direction), lidar_gate.dart (two-reading check) and
TrajectoryLane.java with trajectory_warning.py (early warning along the direction of travel).

People here scan rooms. They do not walk towards an obstacle, so this measures false detections,
misses and floor error at single moments. It cannot measure how early a walker is warned. Rules
that need YOLO or MiDaS are left out.

--floor finder replays LiveFloorFinder through FloorFinderReplay.java and writes to dev-finder. The
laser reference does not change. Holdout recordings are refused, except by --final-check, which runs
once, only with the exact files in frozen_floor.json, and scores both floor methods.
"""
import argparse
from bisect import bisect_left
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import csv
from hashlib import file_digest
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

REPO = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(Path(__file__).parent), str(REPO / "tool/app_replay"), str(REPO / "tool/research_capture")]

import numpy as np
from PIL import Image

from benchmark_stray_low_obstacles import CAPTURE_PACKAGE, KOTLIN_CLASSES, find_stdlib
from fetch_recordings import DATA, DEPTH, MANIFEST, stamp
from trajectory_warning import Patch, TrajectoryWarning

OUT = REPO / "output/arkitscenes/dev"
HERE = Path(__file__).resolve().parent
FROZEN = HERE / "frozen_floor.json"
FINAL = OUT.with_name("final-check")
APP = REPO / "tool/app_replay"
DRIVERS = (REPO / "tool/research_capture/StrayLowObstacleBenchmark.java", APP / "LidarSamples.java",
           APP / "DepthCadence.java", APP / "TrajectoryLane.java")
FINDER = HERE / "FloorFinderReplay.java"
JDK = Path(os.environ.get("JAVA_HOME") or "C:/Program Files/Android/Android Studio/jbr")
W, H, NATIVE = 128, 96, (256, 192)
CONFIDENCE = np.array([0, 127, 255], dtype=np.uint8)
Z_UP_TO_Y_UP = np.array([[1, 0, 0], [0, 0, 1], [0, -1, 0]], dtype=float)
OPENCV_TO_OPENGL = np.diag([1., -1., -1.])
SKEW_S = 0.0095
LASER_SKEW_S, POSE_GAP_S = .0505, .15

# Fixed before the first run. The laser lane is shrunk to call a miss and widened to call a false
# detection, so an object on the lane's edge counts as neither.
INNER = dict(side=.30, near=.85, far=1.90, low=.07, high=1.25)
OUTER = dict(side=.50, near=.65, far=2.10, low=.035, high=1.35)
MIN_CELLS = 8
PATCH_RADIUS_M = .15
RAISED_M, FLAT_M = .04, .03
# The iPhone walks were held 0.87-1.26 m above the floor and tilted 1-28 degrees down (1st to 99th
# percentile). Tablets are held higher, so the height limit is wider here.
POSTURE = dict(height=(.85, 1.60), pitch=(0., 35.))
# Set to 10 cm at first. Two dev homes turned out to have a second floor level 11-13 cm higher, so
# errors between the two limits are not judged.
RIGHT_FLOOR_M, WRONG_FLOOR_M = .10, .25
PLACE_M = .30


def rodrigues(v):
    angle = float(np.linalg.norm(v))
    if angle < 1e-12:
        return np.eye(3)
    x, y, z = np.asarray(v) / angle
    k = np.array([[0, -z, y], [z, 0, -x], [-y, x, 0]])
    return np.eye(3) + np.sin(angle) * k + (1 - np.cos(angle)) * (k @ k)


def camera_pose(values):
    """World-to-camera axis-angle and translation (z up) to an OpenGL camera-to-world pose (y up)."""
    rotation = rodrigues(values[:3])
    pose = np.eye(4)
    pose[:3, :3] = Z_UP_TO_Y_UP @ rotation.T @ OPENCV_TO_OPENGL
    pose[:3, 3] = Z_UP_TO_Y_UP @ (-rotation.T @ np.asarray(values[3:6]))
    return pose


def turn_vector(rotation):
    """Inverse of rodrigues for the small turns between neighbouring poses."""
    angle = np.arccos(np.clip((np.trace(rotation) - 1) / 2, -1, 1))
    if angle < 1e-9:
        return np.zeros(3)
    skew = rotation - rotation.T
    return np.array([skew[2, 1], skew[0, 2], skew[1, 0]]) * angle / (2 * np.sin(angle))


def pose_between(path, stamps, t):
    """Camera pose at t from the poses on each side. None at the ends or across a gap."""
    i = bisect_left(stamps, t)
    if i < len(stamps) and abs(stamps[i] - t) < 1e-6:
        return camera_pose(path[i][1:])
    if not 0 < i < len(stamps) or stamps[i] - stamps[i - 1] > POSE_GAP_S:
        return None
    a, b = camera_pose(path[i - 1][1:]), camera_pose(path[i][1:])
    share = (t - stamps[i - 1]) / (stamps[i] - stamps[i - 1])
    pose = np.eye(4)
    pose[:3, :3] = a[:3, :3] @ rodrigues(share * turn_vector(a[:3, :3].T @ b[:3, :3]))
    pose[:3, 3] = (1 - share) * a[:3, 3] + share * b[:3, 3]
    return pose


def nearest(stamps, t, skew=SKEW_S):
    i = bisect_left(stamps, t)
    best = min((j for j in (i - 1, i) if 0 <= j < len(stamps)), key=lambda j: abs(stamps[j] - t), default=None)
    return best if best is not None and abs(stamps[best] - t) <= skew else None


class Images:
    def __init__(self, path):
        self.zip = ZipFile(path)
        named = sorted((stamp(n), n) for n in self.zip.namelist() if not n.endswith("/"))
        self.stamps, self.names = [t for t, _ in named], [n for _, n in named]

    def at(self, t):
        i = nearest(self.stamps, t)
        return None if i is None else self.zip.read(self.names[i])


def picture(data, size, modes):
    with Image.open(io.BytesIO(data)) as image:
        if image.size != size or image.mode not in modes:
            raise ValueError(f"Unexpected image {image.size} {image.mode}")
        return np.asarray(image)


def header(us, intrinsics, pose):
    return struct.pack(">q4f", us, *intrinsics) + pose.astype(">f4").tobytes(order="F")


def convert(video_id, tmp):
    """Write LidarSamples inputs for the iPad and the laser, and a padded one for TrajectoryLane."""
    folder, tmp = DATA / video_id, Path(tmp)
    lines = (folder / "lowres_wide.traj").read_text(encoding="ascii").splitlines()
    path = sorted([float(v) for v in line.split()] for line in lines if line.strip())
    stamps = [row[0] for row in path]
    depth, confidence = Images(folder / DEPTH), Images(folder / "confidence.zip")
    laser, camera = Images(folder / "highres_depth.zip"), Images(folder / "lowres_wide_intrinsics.zip")
    ticks, blobs, scans, truth = [], [], [], []
    for row in path:
        t = row[0]
        images = [source.at(t) for source in (depth, confidence)]
        lens = camera.at(t)
        if None in images or lens is None:
            continue
        width, height, *intrinsics = map(float, lens.split())
        if (width, height) != NATIVE:
            raise ValueError("Unexpected camera size")
        us = round((t - path[0][0]) * 1e6)
        if ticks and us <= ticks[-1]["t_us"]:
            continue
        pose = camera_pose(row[1:])
        mm = picture(images[0], NATIVE, {"I;16", "I;16B", "I"})[::2, ::2]
        level = picture(images[1], NATIVE, {"L"})[::2, ::2]
        blobs.append(header(us, intrinsics, pose) + mm.astype(">u2").tobytes() + CONFIDENCE[level].tobytes())
        ticks.append(dict(t_us=us, stamp=t, intrinsics=intrinsics, pose=pose.flatten(order="F").tolist(),
                          valid_high=int(((mm > 0) & (level == 2)).sum()), laser=None))
    chosen = {}
    for t, name in zip(laser.stamps, laser.names):
        i = nearest([tick["stamp"] for tick in ticks], t, LASER_SKEW_S)
        if i is not None and (i not in chosen or abs(t - ticks[i]["stamp"]) < abs(chosen[i][0] - ticks[i]["stamp"])):
            chosen[i] = t, name
    for i, (t, name) in sorted(chosen.items(), key=lambda item: item[1][0]):
        pose, lens = pose_between(path, stamps, t), camera.at(t)
        if pose is None or lens is None:
            continue
        intrinsics = list(map(float, lens.split()))[2:]
        us = round((t - path[0][0]) * 1e6)
        # 15 laser pixels per kept iPad pixel. Take the one at the same place in the image.
        scan = picture(laser.zip.read(name), (1920, 1440), {"I;16", "I;16B", "I"})[3::15, 3::15].astype(np.uint16)
        truth.append(header(us, intrinsics, pose) + scan.astype(">u2").tobytes() +
                     np.where(scan > 0, 255, 0).astype(np.uint8).tobytes())
        ticks[i]["laser"] = len(scans)
        scans.append(dict(t_us=us, intrinsics=intrinsics, pose=pose.flatten(order="F").tolist()))
    blank = bytes(len(blobs[0]))
    for kind, frames, pad in (("ipad", blobs, 0), ("laser", truth, 0), ("travel", blobs, 5)):
        with (tmp / f"{video_id}.{kind}").open("wb") as out:
            out.write(struct.pack(">5i", W, H, *NATIVE, len(frames) * (pad + 1)))
            for blob in frames:
                out.write(blob)
                for _ in range(pad):
                    out.write(blank)
    return ticks, scans


def points(scan, data, view):
    """Room height of every laser pixel, and its place in the lane of the iPad reading `view`."""
    depth = np.frombuffer(data, dtype=">u2").reshape(H, W).astype(float) / 1000
    pose, own = (np.array(p["pose"]).reshape(4, 4, order="F") for p in (scan, view))
    fx, fy, cx, cy = scan["intrinsics"]
    v, u = np.mgrid[0:H, 0:W] * 2.
    rays = np.stack(((u - cx) / fx, (cy - v) / fy, -np.ones_like(u)), axis=-1) @ pose[:3, :3].T
    world = rays * depth[:, :, None] + pose[:3, 3]
    axis = -own[[0, 2], 2]
    axis = axis / np.linalg.norm(axis)
    flat = world[:, :, [0, 2]] - own[[0, 2], 3]
    level = rays[:, :, [0, 2]]
    return dict(ray_y=rays[:, :, 1], ray_ahead=level @ axis, ray_side=level @ [-axis[1], axis[0]],
                origin_y=pose[1, 3], world=world, y=world[:, :, 1], xz=world[:, :, [0, 2]], ahead=flat @ axis,
                side=flat @ [-axis[1], axis[0]], valid=depth > 0)


def room_floor(heights):
    """Height of the lowest level surface with at least 30% of the points of the largest one."""
    y = np.concatenate(heights)
    low = np.floor(y.min() * 100) / 100
    count = np.bincount(np.floor((y - low) * 100).astype(int))
    window = np.convolve(count, np.ones(3), "same")
    first = int(np.argmax(window >= .3 * window.max()))
    # Climb to the top of that surface's own peak.
    peak = first + int(np.argmax(window[first:first + 6]))
    near = y[abs(y - (low + (peak + .5) / 100)) <= .03]
    return float(np.median(near))


def lane_seen(p, floor_y, lane):
    """Share of laser rays through the lane that returned a depth."""
    x, z, y = p["ray_side"], p["ray_ahead"], p["ray_y"]
    camera = p["origin_y"] - floor_y
    with np.errstate(divide="ignore", invalid="ignore"):
        start, end = lane["near"] / z, lane["far"] / z
        end = np.minimum(end, lane["side"] / abs(x))
        a, b = (lane["low"] - camera) / y, (lane["high"] - camera) / y
        crosses = (z > 0) & (np.maximum(start, np.minimum(a, b)) <= np.minimum(end, np.maximum(a, b)))
    return float(p["valid"][crosses].mean()) if crosses.sum() >= 200 else 0.


def cells(mask):
    return int((mask[1:, 1:] & mask[:-1, 1:] & mask[1:, :-1] & mask[:-1, :-1]).sum())


def lane_mask(p, floor_y, lane):
    height = p["y"] - floor_y
    return (p["valid"] & (abs(p["side"]) <= lane["side"]) & (p["ahead"] >= lane["near"]) &
                 (p["ahead"] <= lane["far"]) & (height >= lane["low"]) & (height <= lane["high"]))


def patch_truth(p, floor_y, xz):
    """What the laser shows where the iPad reported a low obstacle."""
    near = p["valid"] & (np.hypot(*(p["xz"] - np.asarray(xz)).transpose(2, 0, 1)) <= PATCH_RADIUS_M)
    if near.sum() < MIN_CELLS:
        return "not_seen", None
    height = (p["y"] - floor_y)[near]
    top = float(np.percentile(height, 95))
    if (height >= RAISED_M).sum() >= MIN_CELLS:
        return "raised", top
    return ("flat" if top < FLAT_M else "unclear"), top


def positive(sample):
    return sample["state"] == "OBSTACLE" or bool(sample["low_xzr"])


def floor_height(pose, sample):
    return None if sample["floor_m"] is None else pose[13] - sample["floor_m"]


def compare(tick, ipad, laser, p, floor_y):
    """One moment, iPad against laser. None when the laser cannot judge it."""
    if lane_seen(p, floor_y, INNER) < .5:
        return None
    own = floor_height(tick["pose"], ipad)
    lane = lane_mask(p, floor_y, INNER)
    inner, outer = cells(lane), cells(lane_mask(p, floor_y, OUTER))
    if ipad["state"] == "UNAVAILABLE":
        verdict = "unavailable_obstacle" if inner >= MIN_CELLS else "unavailable_other"
    elif positive(ipad):
        verdict = "false" if outer < MIN_CELLS else "agrees"
    else:
        verdict = "miss" if inner >= MIN_CELLS else "quiet_clear" if outer < MIN_CELLS else "edge"
    if own is not None and RIGHT_FLOOR_M < abs(own - floor_y) <= WRONG_FLOOR_M:
        verdict = "second_level"
    result = dict(verdict=verdict, inner=inner, outer=outer, laser_state=laser["state"],
                  wrong_floor=own is not None and abs(own - floor_y) > WRONG_FLOOR_M)
    if ipad["low_xzr"]:
        result["patch"], result["patch_top_m"] = patch_truth(p, floor_y, ipad["low_xzr"][:2])
    if verdict == "miss":
        result["miss_top_m"] = float(np.percentile((p["y"] - floor_y)[lane], 95))
        result["miss_ahead_m"] = float(np.percentile(p["ahead"][lane], 10))
    return result


def depth_error(tick, blob, p):
    """Median iPad minus laser depth. Laser points up to 3 m are placed in the iPad image."""
    ipad = np.frombuffer(blob[:2 * W * H], dtype=">u2").reshape(H, W).astype(float) / 1000
    level = np.frombuffer(blob[2 * W * H:], dtype=np.uint8).reshape(H, W)
    pose = np.array(tick["pose"]).reshape(4, 4, order="F")
    fx, fy, cx, cy = tick["intrinsics"]
    x, y, z = np.moveaxis((p["world"][p["valid"]] - pose[:3, 3]) @ pose[:3, :3], 1, 0)
    keep = (-z > .2) & (-z <= 3)
    x, y, metres = x[keep], y[keep], -z[keep]
    column = np.rint((x / metres * fx + cx) / 2).astype(int)
    row = np.rint((cy - y / metres * fy) / 2).astype(int)
    inside = (column >= 0) & (column < W) & (row >= 0) & (row < H)
    column, row, metres = column[inside], row[inside], metres[inside]
    good = (ipad[row, column] > 0) & (level[row, column] == 255)
    return None if good.sum() < 500 else float(np.median(ipad[row, column][good] - metres[good]))


def pitch_down(tick):
    return float(np.degrees(np.arcsin(np.clip(tick["pose"][9], -1, 1))))


def upright(tick, height):
    """The camera is held roughly as on the iPhone walks."""
    lo, hi = POSTURE["pitch"]
    return height is not None and POSTURE["height"][0] <= height <= POSTURE["height"][1] and lo <= pitch_down(tick) <= hi


def java(classpath, name, files):
    result = subprocess.run([str(JDK / "bin/java"), "-Xmx1g", "-cp", classpath, name, *map(str, files)], check=True,
                            stdout=subprocess.PIPE, text=True)
    return result.stdout.splitlines()


def measure(video_id, tmp, classpath, finder=False):
    tmp = Path(tmp)
    ticks, taken = convert(video_id, tmp)
    names = {k: tmp / f"{video_id}.{k}" for k in ("ipad", "laser", "travel")}
    if finder:
        both = [line.split("\t") for line in java(classpath, FINDER.stem, ["finder", names["ipad"]])]
        ipad, travel = [json.loads(sample) for sample, _ in both], [f"0,0,{text}".rstrip(",") for _, text in both]
    else:
        ipad = [json.loads(line) for line in java(classpath, "LidarSamples", [names["ipad"]])]
        travel = java(classpath, "TrajectoryLane", [names["travel"]])
    laser = [json.loads(line) for line in java(classpath, "LidarSamples", [names["laser"]])] if taken else []
    names["travel"].unlink()
    size = 88 + 3 * W * H
    scan = lambda k: scans[k * size + 88:k * size + 88 + 2 * W * H]
    blobs, scans = names["ipad"].read_bytes()[20:], names["laser"].read_bytes()[20:]
    early, rows = TrajectoryWarning(), []
    if [o["t_us"] for o in laser] != [s["t_us"] for s in taken]:
        raise ValueError("Unpaired laser frames")
    views = {t["laser"]: t for t in ticks if t["laser"] is not None}
    placed = [points(taken[k], scan(k), views[k]) for k in range(len(taken))]
    floor_y = room_floor([p["y"][p["valid"]] for p in placed]) if placed else None
    for i, (tick, sample, line) in enumerate(zip(ticks, ipad, travel, strict=True)):
        if sample["t_us"] != tick["t_us"]:
            raise ValueError("Changed order")
        sample.update(frame=i, valid_high=tick["valid_high"], stamp=tick["stamp"], pitch=pitch_down(tick),
                      pose=tick["pose"], truth=None, depth_error_m=None)
        p = None
        if tick["laser"] is not None:
            k = tick["laser"]
            p = placed[k]
            sample["truth"] = compare(tick, sample, laser[k], p, floor_y)
            sample["depth_error_m"] = depth_error(tick, blobs[i * size + 88:(i + 1) * size], p)
        own = floor_height(tick["pose"], sample)
        sample["floor_error_m"] = None if None in (own, floor_y) else own - floor_y
        sample["camera_height_m"] = None if floor_y is None else tick["pose"][13] - floor_y
        sample["upright"] = upright(tick, sample["camera_height_m"])
        values = line.split(",")[2:]
        patch = None
        if values:
            x, z, near, side, count, optical = values
            patch = Patch(float(x), float(z), float(near), float(side), int(count), float(optical))
        empty = sample["state"] == "NO_OBSERVATION" and not sample["low_xzr"]
        sample["early"] = early.update(tick["t_us"], tick["t_us"], patch, empty, "-") == "WARNING"
        sample["early_xz"] = [patch.x, patch.z] if sample["early"] else None
        if sample["early"]:
            if sample["truth"]:
                sample["early_truth"] = patch_truth(p, floor_y, sample["early_xz"])[0]
            early = TrajectoryWarning()
        rows.append(sample)
    return video_id, rows


def gates(recordings):
    """The project's Dart gate at 10 readings a second. No simulated delays."""
    keys = ("frame", "t_us", "state", "reason", "cells", "floor_m", "coverage", "range_m", "low_xzr", "valid_high")
    payload = [dict(rotation=90, schedules=[[0] * len(rows)], samples=[{k: s[k] for k in keys} for s in rows])
               for rows in recordings.values()]
    result = subprocess.run(["dart", str(APP / "fault_gates.dart")], input=json.dumps(payload, allow_nan=False),
                            text=True, stdout=subprocess.PIPE, check=True, shell=os.name == "nt")
    for rows, (run,) in zip(recordings.values(), json.loads(result.stdout), strict=True):
        for sample, (gate, slow) in zip(rows, run, strict=True):
            sample["gate"] = gate["reason"]
            # path_low_added in the walk replay: a pair 200 ms apart, in the direction of travel.
            # LidarSamples estimates travel on the same every-other readings.
            sample["low_warning"] = bool(slow and slow["metric"] == "hazard_low_obstacle" and sample["low_in_travel"])


def places(rows, chosen):
    """Group repeated reports of one spot, so a slow pan does not count it many times."""
    found = []
    for sample in rows:
        if not chosen(sample):
            continue
        xz = np.array(sample["low_xzr"][:2])
        for place in found:
            if np.linalg.norm(place["xz"] - xz) <= PLACE_M:
                place["samples"].append(sample)
                break
        else:
            found.append(dict(xz=xz, samples=[sample]))
    return found


def place_truth(place):
    seen = Counter(s["truth"]["patch"] for s in place["samples"] if s["truth"] and "patch" in s["truth"])
    judged = {k: seen[k] for k in ("raised", "flat", "unclear") if seen[k]}
    return max(judged, key=judged.get) if judged else "not_checked"


def quantiles(values):
    values = [v for v in values if v is not None]
    if not values:
        return None
    return dict(n=len(values), median=float(np.median(values)), p05=float(np.percentile(values, 5)),
                p95=float(np.percentile(values, 95)), abs_p95=float(np.percentile(np.abs(values), 95)))


def summarize(rows, group=lambda s: True):
    rows = [s for s in rows if group(s)]
    checked = [s for s in rows if s["truth"]]
    verdicts = Counter(s["truth"]["verdict"] for s in checked)
    confirmed = [s for s in rows if s["gate"] == "lowPair"]
    floors = [s["floor_error_m"] for s in rows if s["floor_error_m"] is not None]
    return dict(moments=len(rows), laser_checked=len(checked), states=dict(Counter(s["state"] for s in rows)),
                unavailable=dict(Counter(s["reason"] for s in rows if s["state"] == "UNAVAILABLE")),
                verdicts=dict(verdicts), low_confirmed=len(confirmed),
                low_confirmed_truth=dict(Counter(s["truth"]["patch"] for s in confirmed if s["truth"])),
                low_warning_moments=sum(s["low_warning"] for s in rows),
                early_warnings=dict(Counter(s.get("early_truth", "not_checked") for s in rows if s["early"])),
                floors=len(floors), remembered_floors=sum(s.get("floor_seen") is False and s["floor_m"] is not None
                                                          for s in rows),
                wrong_floor=sum(abs(e) > WRONG_FLOOR_M for e in floors),
                verdicts_right_floor=dict(Counter(s["truth"]["verdict"] for s in checked
                                                  if not s["truth"]["wrong_floor"])),
                floor_error_m=quantiles([e for e in floors if abs(e) <= RIGHT_FLOOR_M]),
                depth_error_m=quantiles([s["depth_error_m"] for s in rows]))


def digest(path):
    with Path(path).open("rb") as f:
        return file_digest(f, "sha256").hexdigest()


def frozen_files():
    """Everything that can change a result, by hash."""
    classes = KOTLIN_CLASSES / CAPTURE_PACKAGE
    names = ("LiveDepthLane", "FloorEstimate", "LiveFloorFinder", "LiveFloorFinder$Companion",
             "LiveFloorFinder$Sighting", "LowObstacleConfirmation")
    sources = (Path(__file__).resolve(), HERE / "compare_floor.py", MANIFEST, FINDER, *DRIVERS, APP / "lidar_gate.dart",
               APP / "fault_gates.dart", APP / "trajectory_warning.py")
    return {**{f"{n}.class": digest(classes / f"{n}.class") for n in names}, **{p.name: digest(p) for p in sources}}


def check_final(only):
    if only:
        raise ValueError("The final check uses every holdout recording")
    if FINAL.exists():
        raise ValueError(f"The holdout was already opened: {FINAL}")
    if not FROZEN.exists() or json.loads(FROZEN.read_text(encoding="utf-8"))["files"] != frozen_files():
        raise ValueError("Freeze these exact files in frozen_floor.json before opening the holdout")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", nargs="*", help="dev video ids")
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--floor", choices=("current", "finder"), default="current")
    parser.add_argument("--final-check", action="store_true", help="open the holdout, once")
    args = parser.parse_args()
    listed = json.loads(MANIFEST.read_text(encoding="utf-8"))["recordings"]
    chosen = [r["video_id"] for r in listed if r["split"] == ("holdout" if args.final_check else "dev")]
    if args.final_check:
        check_final(args.only)
        FINAL.mkdir(parents=True)
        for floor in ("current", "finder"):
            replay(chosen, FINAL / floor, args.workers, floor == "finder")
        return
    if args.only:
        if set(args.only) - set(chosen):
            parser.error("Only dev recordings may be opened")
        chosen = [v for v in chosen if v in args.only]
    replay(chosen, OUT if args.floor == "current" else OUT.with_name("dev-finder"), args.workers, args.floor == "finder")


def replay(videos, out, workers, finder):
    with TemporaryDirectory() as tmp:
        classpath = os.pathsep.join(map(str, (tmp, KOTLIN_CLASSES, find_stdlib())))
        subprocess.run([str(JDK / "bin/javac"), "-encoding", "UTF-8", "-cp", classpath, "-d", tmp,
                        *map(str, DRIVERS), *([str(FINDER)] if finder else [])], check=True)
        with ProcessPoolExecutor(workers) as pool:
            count = len(videos)
            recordings = dict(pool.map(measure, videos, [tmp] * count, [classpath] * count, [finder] * count))
    gates(recordings)
    out.mkdir(parents=True, exist_ok=True)
    spots = []
    for name, rows in recordings.items():
        for kind, chosen in (("confirmed", lambda s: s["gate"] == "lowPair"), ("warning", lambda s: s["low_warning"])):
            for place in places(rows, chosen):
                first = place["samples"][0]
                spots.append(dict(video_id=name, kind=kind, moments=len(place["samples"]), truth=place_truth(place),
                                  upright=any(s["upright"] for s in place["samples"]), first_stamp=first["stamp"],
                                  range_m=first["low_xzr"][2], floor_error_m=first["floor_error_m"], top_m=(first["truth"] or {}).get("patch_top_m"),
                                  x=float(place["xz"][0]), z=float(place["xz"][1])))
    with (out / "places.csv").open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, spots[0].keys() if spots else ["video_id"], lineterminator="\n")
        writer.writeheader()
        writer.writerows(spots)
    (out / "moments.json").write_text(json.dumps(recordings, allow_nan=False), encoding="utf-8")
    everything = [s for rows in recordings.values() for s in rows]
    report = dict(
        scope="Offline. Room scans, not walks. Object labels and MiDaS not used.",
        all=summarize(everything), upright=summarize(everything, lambda s: s["upright"]),
        places={k: {g: dict(Counter(s["truth"] for s in spots if s["kind"] == k and (g == "all" or s["upright"])))
                    for g in ("all", "upright")} for k in ("confirmed", "warning")},
        per_recording={k: summarize(v) for k, v in recordings.items()},
        floor="finder" if finder else "current", files=frozen_files())
    (out / "summary.json").write_text(json.dumps(report, indent=1, allow_nan=False) + "\n", encoding="utf-8")
    print(json.dumps({k: report[k] for k in ("all", "upright", "places")}, indent=1))


if __name__ == "__main__":
    main()

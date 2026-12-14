"""Development measurements for the geometry replay. No target positions or walk labels enter inference."""

import argparse
from collections import deque
import json
from pathlib import Path
from zipfile import ZipFile

import numpy as np

from evaluate_lidar import SAMPLES, load_run, read
from export_lidar import INPUTS, digest, read_png
from walk_geometry import DEFAULT_CAPTURES, REPO, load_odometry, walk_stem

OUTPUT = REPO / "output/app-lidar-stage3"
FEATURES = OUTPUT / "features.json"
V, U = np.indices((96, 128))
# Native depth pixel centres sampled at even indices, upright RGB rotated clockwise.
U = (2 * U + .5) / 256
V = (2 * V + .5) / 192


def cells(mask):
    return int((mask[1:, 1:] & mask[:-1, 1:] & mask[1:, :-1] & mask[:-1, :-1]).sum())


def heading(history, now, origin, optical):
    """Short travel estimate after turns. Only use the optical axis during a stationary scan."""
    if history and (now <= history[-1][0] or now - history[-1][0] > 250_000):
        history.clear()
    history.append((now, origin))
    while now - history[0][0] > 800_000:
        history.popleft()
    delta = origin - history[0][1]
    displacement = np.linalg.norm(delta)
    if now - history[0][0] < 400_000:
        return None, "short"
    if max(np.linalg.norm(origin - p) for _, p in history) <= .05:
        return optical, "stationary"
    if displacement < .15:
        return None, "short"
    length = np.linalg.norm(np.diff([p for _, p in history], axis=0), axis=1).sum()
    direction = delta / displacement
    if displacement < .9 * length or direction @ optical < np.cos(np.deg2rad(25)):
        return None, "turn"
    return direction, "travel"


def motion_probe(history, now, person, origin, optical):
    """Shadow only. Fit a single unambiguous 3D track in world space and in the camera's current axes."""
    if person is None:
        history.clear()
        return None
    point = np.array(person["xz"])
    if (not np.isfinite([point, origin, optical]).all() or
            not np.isclose(np.linalg.norm(optical), 1)):
        history.clear()
        return None
    if history:
        gap = (now - history[-1][0]) / 1e6
        if not 0 < gap <= .25 or np.linalg.norm(point - history[-1][1]) > .10 + 2 * gap:
            history.clear()
    history.append((now, point, origin))
    while now - history[0][0] > 800_000:
        history.popleft()
    if len(history) < 3 or now - history[0][0] < 400_000:
        return None
    times = np.array([(t - now) / 1e6 for t, _, _ in history])
    points = np.array([p for _, p, _ in history])
    centres = np.array([p for _, _, p in history])
    times -= times.mean()
    weights = times / (times @ times)
    world = weights @ points
    relative = weights @ (points - centres)
    closing = float(-relative @ optical)
    ahead = float((point - origin) @ optical)
    cross = np.array([-optical[1], optical[0]])
    time = ahead / closing if closing > .1 and ahead > 0 else None
    return {"world_speed": float(np.linalg.norm(world)), "world_velocity": world.tolist(),
            "closing": closing, "plane_time": time,
            "lateral_at_plane": float((point - origin + time * relative) @ cross) if time is not None else None}


def head_probes(f, size, depth, valid):
    """Project nine probes, then compare each with the nearest sampled depth pixel.

    Camera depth is axial. A closer return may occlude the probe. A farther
    return does not establish that an intervening obstacle would be detected.
    """
    pose = np.array(f["pose"]).reshape(4, 4, order="F")
    forward = -pose[:, 2][:3].copy()
    forward[1] = 0
    forward /= np.linalg.norm(forward)
    right = np.cross(forward, [0, 1, 0])
    offsets = np.array([forward * z + right * x + [0, 1.6 - f["floor_m"], 0]
                        for z in (.75, 1.25, 2.) for x in (-.4, 0., .4)])
    x, y, z = (offsets @ pose[:3, :3]).T
    fx, fy, cx, cy = f["intrinsics"]
    with np.errstate(divide="ignore", invalid="ignore"):
        u, v = cx - fx * x / z, cy + fy * y / z
    inside = (z < 0) & (u >= 0) & (u < size[0]) & (v >= 0) & (v < size[1])
    # The subsampled native PNG uses indices 0,2,...,254 and 0,2,...,190.
    col = np.rint(((u[inside] + .5) * 256 / size[0] - .5) / 2).astype(int)
    row = np.rint(((v[inside] + .5) * 192 / size[1] - .5) / 2).astype(int)
    matched = (row >= 0) & (row < 96) & (col >= 0) & (col < 128)
    ii = row[matched], col[matched]
    supported = valid[ii]
    delta = (depth[ii] / 1000 + z[inside][matched])[supported]
    return {"outside": int((~inside).sum()), "unknown": int(inside.sum() - len(delta)),
            "nearer": int((delta < -.10).sum()), "within_10cm": int((abs(delta) <= .10).sum()),
            "farther": int((delta > .10).sum())}


def project(sample, size, depth, confidence):
    pose = np.array(sample["pose"]).reshape(4, 4, order="F")
    fx, fy, cx, cy = sample["intrinsics"]
    x = (U * size[0] - .5 - cx) / fx
    y = (cy - V * size[1] + .5) / fy
    rays = np.stack((x, y, -np.ones_like(x)), axis=-1) @ pose[:3, :3].T
    relative = rays * (depth[:, :, None] / 1000)
    valid = (depth > 0) & (confidence == 2)
    if int(valid.sum()) != sample["valid_high"]:
        raise ValueError("Valid depth count disagrees with Kotlin input")
    return relative[:, :, [0, 2]], relative[:, :, 1] + sample["floor_m"], valid


def object_support(box, xz, height, valid, origin, direction):
    """Localize before lane clipping so a chair's inside edge cannot stand for its centre."""
    label, score, left, top, right, bottom = box
    if label not in ("chair", "person") or not .5 <= score <= 1 or not (
            0 <= left < right <= 1 and 0 <= top < bottom <= 1):
        return None
    dx, dy = (right - left) / 4, (bottom - top) / 4
    middle = ((1 - V >= left + dx) & (1 - V <= right - dx) &
              (U >= top + dy) & (U <= bottom - dy))
    mask = middle & valid & (height >= .15) & (height <= 1.30)
    if cells(mask) < 8:
        return None
    centre = np.median(xz[mask], axis=0)
    patch = mask & (np.square(xz - centre).sum(axis=2) <= .20 ** 2)
    count = cells(patch)
    if count < 8 or patch.sum() < mask.sum() * .5:
        return None
    point = np.median(xz[patch], axis=0)
    forward = float(point @ direction) if direction is not None else None
    side = float(point @ [-direction[1], direction[0]]) if direction is not None else None
    return {"label": label, "xz": (origin + point).tolist(), "cells": count,
            "range": forward, "lateral": side, "box": box[2:]}


def overhead(xz, height, valid, optical):
    # Shadow diagnostic only. A wall spans the body band too. The absence
    # of a lower return does not establish free space beneath the points.
    forward = xz @ optical
    side = xz @ [-optical[1], optical[0]]
    lane = valid & (forward >= .75) & (forward <= 2) & (np.abs(side) <= .4)
    upper = lane & (height > 1.30) & (height <= 1.90)
    if cells(upper) < 8:
        return "insufficient_upper_returns"
    distance = np.median(forward[upper])
    lower = lane & (height > .15) & (height <= 1.30) & (np.abs(forward - distance) <= .20)
    return "body_and_upper" if cells(lower) >= 8 else "upper_only"


def overhang_support(xz, height, valid, optical, camera_height):
    """Look for actual rays passing below an upper patch. Only call for upper_only."""
    forward = xz @ optical
    side = xz @ [-optical[1], optical[0]]
    upper = (valid & (forward >= .75) & (forward <= 2) & (np.abs(side) <= .4)
             & (height > 1.30) & (height <= 1.90))
    if cells(upper) < 8:
        return False
    distance = np.median(forward[upper])
    patch = upper & (np.abs(forward - distance) <= .10)
    if cells(patch) < 8:
        return False
    # Intersect farther rays with the vertical plane at the putative overhang.
    behind = valid & (forward > distance + .2)
    scale = np.divide(distance, forward, out=np.zeros_like(forward), where=behind)
    h = camera_height + (height - camera_height) * scale
    x = side * scale
    left, right = np.percentile(side[patch], [10, 90])
    below = behind & (h >= .5) & (h <= 1.30) & (x >= left) & (x <= right)
    return cells(below) >= 8


def extract(packet, meta, path):
    if digest(path) != packet["sha256"] or digest(meta) != packet["meta_sha256"]:
        raise ValueError("ZIP or RGB metadata changed")
    history, motion = deque(), deque()
    frames = []
    with ZipFile(path) as z:
        prefix, _ = load_odometry(z)
        for f, rgb in zip(packet["frames"], read(meta)["frames"], strict=True):
            i = f["frame"]
            if (i, f["t_us"]) != (rgb["frame"], rgb["t_us"]):
                raise ValueError("Wrong camera frame")
            pose = np.array(f["pose"]).reshape(4, 4, order="F")
            origin, optical = pose[[0, 2], 3], -pose[[0, 2], 2]
            item = {"frame": i, "t_us": f["t_us"], "chair": None, "person": None,
                    "heading": "unavailable", "upper": "unavailable", "floor_cells": 0,
                    "head_in_view": None, "head_probes": None, "overhang_support": None, "motion": None}
            frames.append(item)
            if (f["state"] == "UNAVAILABLE" or f["floor_m"] is None or
                    not np.isfinite(pose).all() or np.linalg.norm(optical) < .1):
                history.clear()
                motion.clear()
                continue
            optical = optical / np.linalg.norm(optical)
            direction, item["heading"] = heading(history, f["t_us"], origin, optical)
            depth = read_png(z, f"{prefix}depth/{i:06d}.png", {"I;16", "I;16B"})[::2, ::2]
            confidence = read_png(z, f"{prefix}confidence/{i:06d}.png", {"L"})[::2, ::2]
            xz, height, valid = project(f, packet["native_size"], depth, confidence)
            item["upper"] = overhead(xz, height, valid, optical)
            if item["upper"] == "upper_only":
                item["overhang_support"] = overhang_support(xz, height, valid, optical, f["floor_m"])
            item["head_probes"] = head_probes(f, packet["native_size"], depth, valid)
            item["head_in_view"] = 9 - item["head_probes"]["outside"]
            floor = (valid & (np.abs(height) <= .05) & (xz @ optical >= .45) &
                     (xz @ optical <= 3.5) & (np.abs(xz @ [-optical[1], optical[0]]) <= .75))
            item["floor_cells"] = cells(floor)
            if item["floor_cells"] < 8:
                motion.clear()
                continue
            observations = [p for box in rgb["detections"]
                            if (p := object_support(box, xz, height, valid, origin, direction))]
            people = [p for p in observations if p["label"] == "person"]
            # A second detection without good depth is still an ambiguous identity.
            person_boxes = sum(b[0] == "person" and b[1] >= .5 for b in rgb["detections"])
            if len(people) == person_boxes == 1:
                item["person"] = people[0]
            item["motion"] = motion_probe(motion, f["t_us"], item["person"], origin, optical)
            chairs = [p for p in observations if p["label"] == "chair" and p["range"] is not None
                      and .75 <= p["range"] <= 2 and abs(p["lateral"]) <= .4]
            if len(chairs) == 1 and f["state"] == "OBSTACLE" and abs(chairs[0]["range"] - f["range_m"]) <= .4:
                item["chair"] = chairs[0]
                rel = np.array(chairs[0]["xz"]) - origin
                item["chair"]["optical_side"] = float(rel @ [-optical[1], optical[0]])
    return frames


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    args = parser.parse_args()
    _, _, manifest, _, packet, _ = load_run()
    data = {"samples": digest(SAMPLES), "export": digest(Path(__file__)), "walks": {}}
    for w, p in zip(manifest, packet["walks"], strict=True):
        if w["id"] != p["walk"] or w["sha256"] != p["sha256"]:
            raise ValueError("Wrong recording")
        data["walks"][w["id"]] = extract(p, INPUTS / (walk_stem(w["id"]) + ".json"),
                                         args.captures / w["archive"])
    OUTPUT.mkdir(parents=True, exist_ok=True)
    FEATURES.write_text(json.dumps(data, separators=(",", ":"), allow_nan=False), encoding="utf-8")
    print(f"{len(manifest)} walks, {sum(map(len, data['walks'].values()))} ticks, {digest(FEATURES)}")


if __name__ == "__main__":
    main()

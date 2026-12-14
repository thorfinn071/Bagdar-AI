"""Silent Stage 3 checks on project-generated range images. No held-out motion layouts."""

from collections import Counter, deque
import gzip
import json
from pathlib import Path

import numpy as np
from PIL import Image

from export_lidar import digest
from stage3_features import OUTPUT, REPO, cells, motion_probe, overhead, overhang_support

ROOT = REPO / "test/fixtures/spatial_safety"
UPPER_SETS = ("blender-egocentric-v1", "blender-temporal-v2", "blender-context-v3")
MOTION_SET = "camera-metric-motion-v1"


def checked(root, asset):
    path = (root / asset["path"]).resolve()
    if not path.is_relative_to(root.resolve()) or digest(path) != asset["sha256"]:
        raise ValueError(f"Unexpected fixture: {path.name}")
    return path


def unproject(radial, rotation, fx, fy, cx, cy):
    """Blender radial depth along unit rays. Axes here are right, forward, up."""
    v, u = np.indices(radial.shape)
    rays = np.stack(((u + .5 - cx) / fx, (v + .5 - cy) / fy, np.ones_like(u)), axis=-1)
    return (rays @ rotation.T) * (radial / np.linalg.norm(rays, axis=-1))[:, :, None]


def upper_trial(root, frame):
    pose = frame["cameraPose"]
    pitch, roll, yaw = pose["rotationEulerRadians"]
    if roll != 0:
        raise ValueError("Unsupported rotation")
    cp, sp, cy, sy = np.cos(pitch), np.sin(pitch), np.cos(yaw), np.sin(yaw)
    # Local image axes (right, down, forward) in the fixture's world frame.
    rotation = np.array([[cy, sy * cp, -sy * sp], [sy, -cy * cp, cy * sp], [0., -sp, -cp]])
    with Image.open(checked(root, frame["depth"])) as image:
        depth = np.array(image) / 1000
    h, w = depth.shape
    fx = w / (2 * np.tan(pose["horizontalFovRadians"] / 2))
    fy = h / (2 * np.tan(pose["verticalFovRadians"] / 2))
    xyz = unproject(depth, rotation, fx, fy, w / 2, h / 2)
    floor = pose["locationMetres"][2]
    points, height = xyz[:, :, :2], xyz[:, :, 2] + floor
    args = points, height, depth > 0, np.array([-sy, cy])
    status = overhead(*args)
    supported = status == "upper_only" and overhang_support(*args, floor)
    return {"upper": status, "supported": supported}, points, height, args[-1]


def score_upper():
    rows, hashes = [], {}
    for name in UPPER_SETS:
        root = ROOT / name
        path = root / "corpus-manifest.json"
        hashes[name] = digest(path)
        manifest = json.loads(path.read_text(encoding="utf-8"))
        for scene in manifest["assets"]:
            for i, frame in enumerate(scene.get("frames", [scene])):
                result, points, height, optical = upper_trial(root, frame)
                # Semantic IDs are only read after the geometry decision.
                with Image.open(checked(root, frame["semantic"])) as mask:
                    labelled = np.array(mask) == 5
                # Some labels are high doorway lintels outside the tested band.
                ahead = points @ optical
                side = points @ [-optical[1], optical[0]]
                in_band = labelled & (ahead >= .75) & (ahead <= 2) & (np.abs(side) <= .4)
                in_band &= (height > 1.30) & (height <= 1.90)
                rows.append({"scene": scene["sceneId"], "frame": i, "overhead_pixels": int(labelled.sum()),
                             "in_band_cells": cells(in_band), **result})
    return {"manifests": hashes, "frames": rows}


def single_surface(xyz, valid, *, isolate_front=True):
    """Synthetic motion adapter. Find one isolated, vertical, body-sized depth component.

    Reject cropped components and tall walls. This substitutes for the RGB
    box only in the rendered block scenes. It cannot recognize people.
    """
    _, y, height = xyz.transpose(2, 0, 1)
    observed = valid & (height >= .45) & (height <= 2.1) & (y > 0) & (y < 3.5)
    if not observed.any():
        return None
    # Group neighbouring columns of the range image. A depth jump breaks the component.
    columns = np.flatnonzero(observed.any(axis=0))
    mid = np.array([np.median(y[observed[:, col], col]) for col in columns])
    cuts = np.where((np.diff(columns) > 1) | (abs(np.diff(mid)) > .15))[0] + 1
    candidates = []
    for group in np.split(columns, cuts):
        if len(group) < 4 or group[0] == 0 or group[-1] == observed.shape[1] - 1:
            continue
        points = xyz[:, group][observed[:, group]]
        if isolate_front:
            # The same columns can see a doorway above a crossing block.
            # Localize only a coherent surface near the dominant return.
            front = np.abs(points[:, 1] - np.median(points[:, 1])) <= .10
            if front.sum() <= .5 * len(points):
                continue
            points = points[front]
        lo, hi = np.percentile(points, [2, 98], axis=0)
        if (.15 <= hi[0] - lo[0] <= 1.2 and hi[1] - lo[1] <= .5 and
                hi[2] - lo[2] >= .45 and hi[2] < 1.9):
            candidates.append({"xz": np.median(points[:, :2], axis=0).tolist()})
    return candidates[0] if len(candidates) == 1 else None


def motion_trial(root, frames, *, isolate_front):
    history, rows = deque(), []
    for frame in frames:
        def pixels(key, dtype):
            content = gzip.decompress(checked(root, frame[key]).read_bytes())
            return np.frombuffer(content, dtype).reshape(frame["height"], frame["width"])

        radial = pixels("depth", "<f4")
        valid = (pixels("validity", "u1") == 1) & np.isfinite(radial) & (radial > 0)
        rotation = np.array(frame["cameraToWalkingRotation"]).reshape(3, 3)
        origin = np.array(frame["cameraOriginM"])
        xyz = unproject(radial, rotation, frame["fx"], frame["fy"], frame["cx"], frame["cy"])
        axis = rotation[:2, 2]
        if frame["poseQuality"] != 1 or not np.isfinite(origin).all() or np.linalg.norm(axis) < .1:
            history.clear()
            point = estimate = None
        else:
            point = single_surface(xyz + origin, valid, isolate_front=isolate_front)
            estimate = motion_probe(history, frame["capturedOffsetUs"], point, origin[:2],
                                    axis / np.linalg.norm(axis))
        rows.append({"frame": frame["frameId"], "point": point, "estimate": estimate})
    return rows


def score_motion(*, isolate_front=True):
    root = ROOT / MOTION_SET
    source, labels = root / "manifest.json", root / "annotations.json"
    manifest = json.loads(source.read_text(encoding="utf-8"))
    if manifest["depthSemantics"] != "euclideanRangeMetres":
        raise ValueError("Expected radial depth")
    trials = {}
    for layout in manifest["layouts"]:
        if layout["split"] != "validation":
            continue
        if not layout["id"].startswith("validation-"):
            raise ValueError("Unexpected split")
        trials[layout["id"]] = motion_trial(root, layout["frames"], isolate_front=isolate_front)
    # Pose, visible depth and validity are the only inputs to motion_trial.
    truth = {l["layoutId"]: l for l in json.loads(labels.read_text(encoding="utf-8"))["layouts"]
             if l["layoutId"] in trials}
    stats = {}
    for key, rows in trials.items():
        ref = {f["frameId"]: f for f in truth[key]["frames"]}
        errors = []
        for row in rows:
            if row["frame"] not in ref or row["estimate"] is None:
                continue
            v = ref[row["frame"]]["objectVelocityMps"]
            if v is not None:
                error = float(np.linalg.norm(np.array(row["estimate"]["world_velocity"]) - v[:2]))
                errors.append(error)
                row["velocity_error_mps"] = error
                row["observation_sufficient_label"] = ref[row["frame"]]["observationSufficient"]
        stats[key] = {"frames": len(rows), "localized": sum(r["point"] is not None for r in rows),
                      "estimates": sum(r["estimate"] is not None for r in rows), "scored": len(errors),
                      "max_error_mps": max(errors, default=None)}
    return {"manifest": digest(source), "labels": digest(labels), "stats": stats, "trials": trials}


def main():
    upper, motion = score_upper(), score_motion()
    for positive in (True, False):
        rows = [r for r in upper["frames"] if (r["in_band_cells"] >= 8) == positive]
        print("in-band overhead", positive, len(rows), Counter(r["upper"] for r in rows),
              "supported", sum(r["supported"] for r in rows))
    for key, values in motion["stats"].items():
        print(key, values)
    result = {"runner": digest(Path(__file__)), "geometry": digest(Path(__file__).with_name("stage3_features.py")),
              "upper": upper, "motion": motion, "all_column_motion": score_motion(isolate_front=False)}
    OUTPUT.mkdir(parents=True, exist_ok=True)
    (OUTPUT / "fixtures.json").write_text(json.dumps(result, allow_nan=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

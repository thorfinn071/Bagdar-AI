"""Evaluate three offline obstacle-warning rules on paired Stray Scanner frames."""

import argparse
from collections import Counter
import csv
import json
from pathlib import Path
from zipfile import ZipFile

import numpy as np
from PIL import Image, ImageDraw

from analyze_stray_scanner import DEPTH_SIZE, read_png
from prepare_stray_replay import MAP_SIZE, read_odometry, sha

WIDTH_M = 0.80
RANGE_M = (0.75, 2.0)
HEIGHT_ABOVE_FLOOR_M = (0.15, 1.30)
BASELINE_CAMERA_HEIGHT_M = 0.90
MIN_DEPTH_COVERAGE = 0.50
MIN_OBSTACLE_PIXELS = 20
MIDAS_QUANTILE = 0.70
MIN_LABEL_COVERAGE = 0.50
METHODS = ("yolo_midas", "lidar", "lidar_yolo")
UP = np.array([0.0, 1.0, 0.0])
NATIVE_Y, NATIVE_X = np.indices(DEPTH_SIZE[::-1], dtype=float)


def camera_calibration_and_rotation(meta):
    """The exported quaternion maps native right/down/forward to ARKit world."""
    q = np.array([float(meta[key]) for key in ("qx", "qy", "qz", "qw")])
    fx, fy, cx, cy = (float(meta[key]) for key in ("fx", "fy", "cx", "cy"))
    norm = np.linalg.norm(q)
    if not (0.98 <= norm <= 1.02 and np.isfinite([fx, fy, cx, cy]).all() and fx > 0 and fy > 0):
        raise ValueError("Invalid per-frame pose or intrinsics")
    vector, scalar = q[:3] / norm, q[3] / norm
    basis = np.eye(3)
    camera_to_world = (basis + 2 * np.cross(vector, np.cross(vector, basis) + scalar * basis)).T
    return np.array([fx, fy, cx, cy]), camera_to_world


def camera_geometry(meta):
    intrinsics, camera_to_world = camera_calibration_and_rotation(meta)
    forward = camera_to_world[:, 2].copy()
    forward[1] = 0
    if np.linalg.norm(forward) < 0.1:
        raise ValueError("Camera heading is nearly vertical")
    forward /= np.linalg.norm(forward)
    right = np.cross(forward, UP)
    lane_to_camera = camera_to_world.T @ np.column_stack((right, UP, forward))
    return intrinsics, lane_to_camera


def lane_ray(x, y, rgb_size, geometry):
    fx, fy, cx, cy = geometry[0]
    u = x * rgb_size[0] - 0.5
    v = y * rgb_size[1] - 0.5
    camera_ray = np.stack(((u - cx) / fx, (v - cy) / fy, np.ones_like(u)), axis=-1)
    return camera_ray @ geometry[1]


def project(points, rgb_size, geometry, rotation):
    fx, fy, cx, cy = geometry[0]
    x, y, z = (np.asarray(points) @ geometry[1].T).T
    u = (fx * x / z + cx + 0.5) / rgb_size[0]
    v = (fy * y / z + cy + 0.5) / rgb_size[1]
    return np.column_stack((1 - v, u) if rotation == 90 else (u, v))


def upright(array, rotation):
    return np.rot90(array, -1) if rotation == 90 else array


def status(state, reason, **evidence):
    return {"state": state, "reason": reason, **evidence}


def yolo_midas_decision(detections, depth, rgb_size, geometry, rotation,
                        camera_height_m=BASELINE_CAMERA_HEIGHT_M):
    if depth is None or not np.isfinite(depth).all():
        return status("unavailable", "midas_map_missing_or_invalid")
    threshold = float(np.quantile(depth, MIDAS_QUANTILE))
    for item in detections:
        left, top, right, bottom = item["uprightBoxNormalized"]
        center_x = (left + right) / 2
        u, v = (bottom, 1 - center_x) if rotation == 90 else (center_x, bottom)
        ray = lane_ray(np.asarray(u), np.asarray(v), rgb_size, geometry)
        if ray[1] >= 0:
            continue
        x, _, z = ray * (-camera_height_m / ray[1])
        if abs(x) > WIDTH_M / 2 or not RANGE_M[0] <= z <= RANGE_M[1]:
            continue
        # Use the central half of the box in both dimensions to reduce edge mixing.
        dx, dy = (right - left) / 4, (bottom - top) / 4
        x0, y0 = np.floor(np.array([left + dx, top + dy]) * MAP_SIZE).astype(int)
        x1, y1 = np.ceil(np.array([right - dx, bottom - dy]) * MAP_SIZE).astype(int)
        relative_depth = float(np.median(depth[y0:y1, x0:x1]))
        if relative_depth >= threshold:
            return status("alert", "yolo_ground_anchor_in_lane_and_midas_near_rank", label=item["label"],
                          yoloScore=item["score"], midasObjectMedian=relative_depth,
                          midasFrameQuantile=threshold, groundAnchorXzM=[float(x), float(z)])
    return status("no_alert", "no_yolo_box_with_lane_anchor_and_near_rank", midasFrameQuantile=threshold)


def estimate_floor(points, valid, rotation):
    z = points[..., 2]
    allowed = valid & (z > 0.45) & (z < 3.5)
    y = upright(points[..., 1], rotation)
    mask = upright(allowed, rotation)
    height, width = y.shape
    region = np.s_[round(height * 0.70):, round(width * 0.15):round(width * 0.85)]
    sample = y[region][mask[region]]
    if sample.size < 100:
        return None
    anchor = np.quantile(sample, 0.30)
    support = sample[np.abs(sample - anchor) <= 0.035]
    if support.size < 0.30 * sample.size:
        return None
    height_m = float(-np.median(support))
    if not 0.4 <= height_m <= 1.8:
        return None
    return height_m, float(support.size / sample.size)


def projected_mask(rays, floor_height):
    near = np.zeros(rays.shape[:2])
    far = np.full(rays.shape[:2], np.inf)
    bounds = ((-WIDTH_M / 2, WIDTH_M / 2),
              tuple(height - floor_height for height in HEIGHT_ABOVE_FLOOR_M), RANGE_M)
    for component, (lower, upper) in zip(np.moveaxis(rays, -1, 0), bounds):
        parallel = abs(component) < 1e-9
        divisor = np.where(parallel, 1.0, component)
        a, b = lower / divisor, upper / divisor
        near = np.maximum(near, np.where(parallel, 0.0, np.minimum(a, b)))
        far = np.minimum(far, np.where(parallel, np.inf if lower <= 0 <= upper else -np.inf,
                                      np.maximum(a, b)))
    return near < far


def lidar_decision(sample, index, rays, rotation):
    if sample is None:
        return status("unavailable", "lidar_map_missing"), None
    source_index, depth_mm, confidence = sample
    if source_index != index:
        return status("unavailable", "lidar_map_from_different_frame", depthSourceFrame=source_index), None
    valid = (depth_mm > 0) & (confidence == 2)
    points = rays * (depth_mm[..., None] / 1000.0)
    floor = estimate_floor(points, valid, rotation)
    if floor is None:
        return status("unavailable", "lidar_floor_height_unresolved"), None
    floor_height, floor_inlier_fraction = floor
    projected = projected_mask(rays, floor_height)
    count = int(projected.sum())
    coverage = float((valid & projected).sum() / count) if count else 0.0
    evidence = {"floorHeightBelowCameraM": floor_height, "floorInlierFraction": floor_inlier_fraction,
                "projectedValidDepthFraction": coverage}
    x, y, z = np.moveaxis(points, -1, 0)
    h = y + floor_height
    hits = (valid & (abs(x) <= WIDTH_M / 2) & (z >= RANGE_M[0]) & (z <= RANGE_M[1])
            & (h >= HEIGHT_ABOVE_FLOOR_M[0]) & (h <= HEIGHT_ABOVE_FLOOR_M[1]))
    # Retain cells with a fully supported 2×2 neighborhood to reject isolated returns.
    cells = hits[:-1, :-1] & hits[1:, :-1] & hits[:-1, 1:] & hits[1:, 1:]
    support = np.zeros_like(hits)
    for dy, dx in ((0, 0), (1, 0), (0, 1), (1, 1)):
        support[dy:dy + cells.shape[0], dx:dx + cells.shape[1]] |= cells
    support_count = int(support.sum())
    evidence["obstacleSupportPixels"] = support_count
    if support_count >= MIN_OBSTACLE_PIXELS:
        return status("alert", "lidar_obstacle_returns_inside_lane", **evidence,
                      forwardRangeP10M=float(np.quantile(z[support], 0.10))), support
    if coverage < MIN_DEPTH_COVERAGE:
        return status("unavailable", "lidar_projected_depth_coverage_low", **evidence), None
    return status("no_alert", "no_supported_obstacle_returns_inside_lane", **evidence), None


def label_lidar(lidar, support, detections, rotation):
    if support is None:
        return lidar.copy()
    image_mask = upright(support, rotation)
    ys, xs = np.nonzero(image_mask)
    u = (xs + 0.5) / image_mask.shape[1]
    v = (ys + 0.5) / image_mask.shape[0]
    best = (0.0, 0.0, None)
    for item in detections:
        left, top, right, bottom = item["uprightBoxNormalized"]
        coverage = float(np.mean((u >= left) & (u < right) & (v >= top) & (v < bottom)))
        if (coverage, item["score"]) > best[:2]:
            best = (coverage, item["score"], item["label"])
    coverage, score, label = best
    if coverage >= MIN_LABEL_COVERAGE:
        return {**lidar, "label": label, "labelCoverage": coverage, "yoloScore": score}
    return {**lidar, "label": None, "labelCoverage": coverage}


def decisions(detections, midas, sample, index, rays, rgb_size, geometry, rotation):
    lidar, support = lidar_decision(sample, index, rays, rotation)
    return {"yolo_midas": yolo_midas_decision(detections, midas, rgb_size, geometry, rotation),
            "lidar": lidar, "lidar_yolo": label_lidar(lidar, support, detections, rotation)}, support


def annotated_frame(image, row, support, geometry, rgb_size, rotation):
    result = image.copy()
    draw = ImageDraw.Draw(result)
    floor = row["lidar"].get("floorHeightBelowCameraM")
    if floor is not None:
        for height, color in ((0, "#5df0ff"), (HEIGHT_ABOVE_FLOOR_M[1], "#ffe45c")):
            points = [[x, height - floor, z] for x, z in ((-WIDTH_M / 2, RANGE_M[0]),
                (-WIDTH_M / 2, RANGE_M[1]), (WIDTH_M / 2, RANGE_M[1]), (WIDTH_M / 2, RANGE_M[0]))]
            projected = project(points, rgb_size, geometry, rotation) * image.size
            corners = [tuple(point) for point in projected]
            draw.line(corners + corners[:1], fill=color, width=3)
            if height == 0:
                floor_corners = corners
            else:
                for low, high in zip(floor_corners, corners):
                    draw.line((low, high), fill="#d8f9f6", width=1)
    if support is not None:
        mask = Image.fromarray(upright(support, rotation)).resize(image.size, Image.Resampling.NEAREST)
        result.paste(Image.blend(result, Image.new("RGB", image.size, "#ff63b2"), 0.55), mask=mask)
    return result


def read_scene(path, source, cached, cache_dir):
    if sha(path) != source["archiveSha256"] or cached["archiveSha256"] != source["archiveSha256"]:
        raise ValueError(f"Archive identity mismatch: {path.name}")
    maps_path = cache_dir / cached["mapFile"]
    preview_path = cache_dir / cached["previewFile"]
    if sha(maps_path) != cached["mapSha256"] or sha(preview_path) != cached["previewSha256"]:
        raise ValueError("MiDaS cache digest mismatch")
    with np.load(maps_path, allow_pickle=False) as cache:
        maps = cache["inverse_depth"]
    expected_count = source["frameCount"]
    if (maps.shape != (expected_count, MAP_SIZE, MAP_SIZE) or maps.dtype != np.dtype("<f4")
            or expected_count != cached["frameCount"] or cached["previewFrame"] != source["previewFrame"]):
        raise ValueError("MiDaS cache layout or frame count mismatch")
    with Image.open(preview_path) as image:
        preview = image.convert("RGB")
    return maps, preview


def replay(path, source, cached, cache_dir, rotation):
    maps, preview = read_scene(path, source, cached, cache_dir)
    rgb_size = source["rgbSize"]
    x = (NATIVE_X + 0.5) / DEPTH_SIZE[0]
    y = (NATIVE_Y + 0.5) / DEPTH_SIZE[1]
    rows, faults = [], []
    previous = None
    identical_pairs = 0
    with ZipFile(path) as archive:
        prefix, odometry = read_odometry(archive)
        epoch = float(odometry[0]["timestamp"])
        for index, (meta, source_frame, midas) in enumerate(zip(odometry, source["frames"], maps, strict=True)):
            elapsed = float(meta["timestamp"]) - epoch
            if (int(meta["frame"]) != index or source_frame["frame"] != index
                    or round(elapsed, 6) != source_frame["elapsedCaptureS"]):
                raise ValueError(f"Frame index/clock mismatch at {path.name}:{index}")
            geometry = camera_geometry(meta)
            rays = lane_ray(x, y, rgb_size, geometry)
            depth = read_png(archive, f"{prefix}depth/{index:06d}.png", {"I;16", "I;16B"})
            confidence = read_png(archive, f"{prefix}confidence/{index:06d}.png", {"L"})
            sample = (index, depth, confidence)
            if previous is not None and np.array_equal(previous[1], depth) and np.array_equal(previous[2], confidence):
                identical_pairs += 1
            detections = source_frame["detections"]
            result, support = decisions(detections, midas, sample, index, rays, rgb_size, geometry, rotation)
            rows.append({"frame": index, "elapsedCaptureS": round(elapsed, 6), **result})
            if index == source["previewFrame"]:
                annotated = annotated_frame(preview, result, support, geometry, rgb_size, rotation)
            if source["previewFrame"] <= index < source["previewFrame"] + 3:
                for name, boxes, relative, lidar in (("missing_lidar", detections, midas, None),
                    ("repeated_lidar", detections, midas, previous), ("hidden_yolo", [], midas, sample),
                    ("missing_midas", detections, None, sample)):
                    fault, _ = decisions(boxes, relative, lidar, index, rays, rgb_size, geometry, rotation)
                    faults.append({"fault": name, "frame": index, "elapsedCaptureS": round(elapsed, 6), **fault})
            previous = sample
    return rows, faults, annotated, identical_pairs


def counts(rows):
    return {method: dict(Counter(row[method]["state"] for row in rows)) for method in METHODS}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--empty", type=Path, required=True)
    parser.add_argument("--obstacle", type=Path, required=True)
    parser.add_argument("--model-report", type=Path, required=True)
    parser.add_argument("--cache-dir", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.output_dir.exists():
        parser.error("Choose a new output directory")
    source = json.loads(args.model_report.read_text(encoding="utf-8"))
    manifest_path = args.cache_dir / "manifest.json"
    cached = json.loads(manifest_path.read_text(encoding="utf-8"))
    if (cached["schemaVersion"] != 1 or source["schemaVersion"] != 1
            or cached["modelReportSha256"] != sha(args.model_report)
            or source["rotationClockwiseDegrees"] not in (0, 90)):
        raise ValueError("MiDaS cache and model report differ or are unsupported")
    rotation = source["rotationClockwiseDegrees"]
    report = {
        "schemaVersion": 1, "scope": "Development-only static offline replay",
        "toolSha256": sha(Path(__file__)), "modelReportSha256": sha(args.model_report),
        "mapManifestSha256": sha(manifest_path), "rotationClockwiseDegrees": rotation,
        "captureClock": "Odometry elapsed time. Synthetic faults use source index. Native LiDAR freshness is unverified.",
        "poseConventionSource": "https://github.com/strayrobots/scanner/blob/main/StrayScanner/Helpers/OdometryEncoder.swift",
        "lane": {"widthM": WIDTH_M, "forwardRangeM": RANGE_M, "heightAboveFloorM": HEIGHT_ABOVE_FLOOR_M,
                 "heading": "camera forward projected onto gravity-horizontal plane"},
        "lidarPolicy": {"minimumConfidence": 2, "minimumSupportedPixels": MIN_OBSTACLE_PIXELS,
                        "minimumProjectedValidDepthFractionForSilence": MIN_DEPTH_COVERAGE,
                        "support": "in-lane depth returns with a fully supported 2x2 neighborhood"},
        "baselinePolicy": {"assumedCameraHeightM": BASELINE_CAMERA_HEIGHT_M, "midasFrameQuantile": MIDAS_QUANTILE,
                           "anchor": "box bottom center intersected with nominal level floor"},
        "fusionPolicy": {"minimumLidarSupportInsideYoloBoxFraction": MIN_LABEL_COVERAGE,
                         "labelOnly": True},
        "noAlertMeaning": "Silence in the warning replay. Passage clearance is outside the measured scope.",
        "scenes": {},
    }
    previews = []
    for key, path in (("empty", args.empty), ("obstacle", args.obstacle)):
        rows, faults, preview, duplicates = replay(path, source[key], cached["scenes"][key], args.cache_dir, rotation)
        expected = "no_alert" if key == "empty" else "alert"
        report["scenes"][key] = {"archive": path.name, "archiveSha256": source[key]["archiveSha256"],
                                  "expectedSceneState": expected, "frameCount": len(rows),
                                  "identicalConsecutiveLidarPayloadPairs": duplicates,
                                  "previewFrame": source[key]["previewFrame"], "normalCounts": counts(rows),
                                  "faultCounts": {name: counts([row for row in faults if row["fault"] == name])
                                                  for name in dict.fromkeys(row["fault"] for row in faults)},
                                  "frames": rows, "faultFrames": faults}
        previews.append((key, preview, rows[source[key]["previewFrame"]]))
    args.output_dir.mkdir()
    with (args.output_dir / "report.json").open("x", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
        stream.write("\n")
    with (args.output_dir / "decisions.csv").open("x", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("scene", "case", "frame", "capture_s", "method", "state", "reason", "label", "lidar_forward_p10_m"))
        for key, scene in report["scenes"].items():
            for row in scene["frames"] + scene["faultFrames"]:
                for method in METHODS:
                    result = row[method]
                    writer.writerow((key, row.get("fault", "normal"), row["frame"], row["elapsedCaptureS"],
                                     method, result["state"], result["reason"], result.get("label"),
                                     result.get("forwardRangeP10M")))
    sheet = Image.new("RGB", (max(image.width for _, image, _ in previews) * 2 + 24,
                              max(image.height for _, image, _ in previews) + 86), "#17191d")
    draw = ImageDraw.Draw(sheet)
    for index, (key, image, row) in enumerate(previews):
        x = 8 + index * (sheet.width // 2)
        draw.text((x, 8), f"{key} / frame {row['frame']} / LiDAR: {row['lidar']['state']}", fill="white")
        sheet.paste(image, (x, 30))
    draw.text((8, sheet.height - 46), "Cyan: floor footprint   Yellow: top of warning volume", fill="white")
    draw.text((8, sheet.height - 25), "Pink: LiDAR returns supporting an obstacle warning", fill="white")
    sheet.save(args.output_dir / "lane-preview.png")
    print(f"Wrote {args.output_dir.resolve()}")


if __name__ == "__main__":
    main()

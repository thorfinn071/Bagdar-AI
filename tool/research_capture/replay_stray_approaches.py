"""Replay Bagdar's research warning rules on moving Stray Scanner recordings."""

import argparse
from collections import Counter
from contextlib import closing
import csv
from itertools import groupby
import json
import math
from pathlib import Path
from zipfile import ZipFile

import numpy as np
from PIL import Image, ImageDraw

from analyze_stray_scanner import DEPTH_SIZE, analyze_recording, read_png
from compare_stray_models import detect, infer, load_models, rgb_frames
from prepare_stray_replay import MAP_SIZE, read_odometry, sha
from replay_stray_warnings import (
    BASELINE_CAMERA_HEIGHT_M, HEIGHT_ABOVE_FLOOR_M, METHODS, NATIVE_X, NATIVE_Y,
    RANGE_M, WIDTH_M, annotated_frame, camera_geometry, decisions, lane_ray,
    yolo_midas_decision,
)

MEASURED_HEIGHT_METHOD = "yolo_midas_measured_height"


def state_intervals(rows, method):
    intervals = []
    for state, consecutive in groupby(rows, key=lambda row: row[method]["state"]):
        block = list(consecutive)
        first, last = block[0], block[-1]
        intervals.append({
            "state": state, "firstFrame": first["frame"], "lastFrame": last["frame"],
            "firstCaptureS": first["elapsedCaptureS"], "lastCaptureS": last["elapsedCaptureS"],
            "firstForwardTravelM": first["forwardTravelM"],
            "firstLidarForwardP10M": first[method].get("forwardRangeP10M"),
        })
    return intervals


def replay_scene(path, models, rotation, camera_height_m, output):
    detector, labels, net, blobs = models
    validated = analyze_recording(path, (0, 0, *DEPTH_SIZE))
    rgb_size = validated["rgbSize"]
    print(f"{path.name}: validated {validated['frameCount']} paired frames", flush=True)
    rows, samples = [], []
    with ZipFile(path) as archive:
        prefix, odometry = read_odometry(archive)
        horizontal = np.array([[float(meta["x"]), float(meta["z"])] for meta in odometry])
        if not np.isfinite(horizontal).all():
            raise ValueError(f"Invalid camera position in {path.name}")
        offset = horizontal - horizontal[0]
        travel = float(np.linalg.norm(offset[-1]))
        progress = offset @ (offset[-1] / travel) if travel > 0 else np.zeros(len(offset))
        sample_indices = set(np.linspace(0, len(odometry) - 1, min(6, len(odometry)), dtype=int))
        with closing(rgb_frames(archive, prefix, *rgb_size)) as frames:
            for meta, source, pixels in zip(odometry, validated["frames"], frames, strict=True):
                index = source["frame"]
                rgb = Image.frombytes("RGB", rgb_size, pixels)
                if rotation == 90:
                    rgb = rgb.transpose(Image.Transpose.ROTATE_270)
                detections = detect(detector, rgb, labels)
                ys = np.arange(MAP_SIZE) * rgb.height // MAP_SIZE
                xs = np.arange(MAP_SIZE) * rgb.width // MAP_SIZE
                image = np.asarray(rgb)[ys[:, None], xs[None, :]]
                midas = infer(net, *blobs, image.astype(np.float32) / 255)
                depth = read_png(archive, f"{prefix}depth/{index:06d}.png", {"I;16", "I;16B"})
                confidence = read_png(archive, f"{prefix}confidence/{index:06d}.png", {"L"})
                geometry = camera_geometry(meta)
                width, height = DEPTH_SIZE
                rays = lane_ray((NATIVE_X + 0.5) / width, (NATIVE_Y + 0.5) / height, rgb_size, geometry)
                results, support = decisions(detections, midas, (index, depth, confidence),
                                             index, rays, rgb_size, geometry, rotation)
                results[MEASURED_HEIGHT_METHOD] = yolo_midas_decision(
                    detections, midas, rgb_size, geometry, rotation, camera_height_m)
                row = {"frame": index, "elapsedCaptureS": source["elapsedCaptureS"],
                       "forwardTravelM": round(float(progress[index]), 4),
                       "detections": detections, **results}
                rows.append(row)
                if index in sample_indices:
                    rgb.thumbnail((188, 252), Image.Resampling.BILINEAR)
                    samples.append((row, annotated_frame(rgb, row, support, geometry, rgb_size, rotation)))
                if (index + 1) % 100 == 0 or index + 1 == validated["frameCount"]:
                    print(f"{path.name}: replayed {index + 1}/{validated['frameCount']}", flush=True)

    save_preview(samples, output / f"{path.stem}-lane.png")
    methods = (*METHODS, MEASURED_HEIGHT_METHOD)
    return {
        "archive": path.name, "archiveSha256": validated["archiveSha256"],
        "frameCount": validated["frameCount"], "captureDurationS": validated["captureDurationS"],
        "captureRateHz": validated["captureRateHz"], "encodedVideoRate": validated["encodedVideoRate"],
        "horizontalEndDisplacementM": round(travel, 4),
        "framesWithChairDetection": sum(any(item["label"] == "chair" for item in row["detections"])
                                        for row in rows),
        "stateCounts": {method: dict(Counter(row[method]["state"] for row in rows)) for method in methods},
        "stateIntervals": {method: state_intervals(rows, method) for method in methods},
        "frames": rows,
    }


def save_preview(samples, path):
    tile_width = max(image.width for _, image in samples) + 10
    tile_height = max(image.height for _, image in samples)
    sheet = Image.new("RGB", (tile_width * len(samples) + 8, tile_height + 70), "#17191d")
    draw = ImageDraw.Draw(sheet)
    for index, (row, image) in enumerate(samples):
        x = 6 + index * tile_width
        draw.text((x, 7), f"#{row['frame']}  {row['elapsedCaptureS']:.2f} s", fill="white")
        draw.text((x, 23), f"LiDAR: {row['lidar']['state']}", fill="white")
        sheet.paste(image, (x, 40))
    draw.text((6, tile_height + 48), "Cyan: test lane on floor | Yellow: top | Pink: warning support",
              fill="white")
    sheet.save(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ahead", type=Path, required=True)
    parser.add_argument("--side", type=Path, required=True)
    parser.add_argument("--empty", type=Path, required=True)
    parser.add_argument("--camera-height-m", type=float, required=True)
    parser.add_argument("--rotate-cw", type=int, choices=(0, 90), required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    scenes = {"ahead": args.ahead, "side": args.side, "empty": args.empty}
    if args.output_dir.exists() or len({path.resolve() for path in scenes.values()}) != len(scenes):
        parser.error("Use three different archives and a new output directory")
    if not math.isfinite(args.camera_height_m) or args.camera_height_m <= 0:
        parser.error("Camera height must be positive and finite")

    detector, labels, net, blobs, yolo, midas, label_path = load_models()
    args.output_dir.mkdir()
    report = {
        "schemaVersion": 1, "scope": "Development-only moving-camera offline replay",
        "captureClock": "Elapsed odometry time. Forward travel is projected onto net horizontal displacement.",
        "rotationClockwiseDegrees": args.rotate_cw,
        "lane": {"widthM": WIDTH_M, "forwardRangeM": RANGE_M, "heightAboveFloorM": HEIGHT_ABOVE_FLOOR_M},
        "cameraHeightM": {"baseline": BASELINE_CAMERA_HEIGHT_M, "measuredApprox": args.camera_height_m},
        "models": {"yolo": yolo, "midas": midas, "labelsSha256": sha(label_path)},
        "toolSha256": {name: sha(Path(__file__).with_name(name)) for name in (
            Path(__file__).name, "compare_stray_models.py", "replay_stray_warnings.py", "analyze_stray_scanner.py",
        )},
        "scenes": {},
    }
    for name, path in scenes.items():
        result = replay_scene(path, (detector, labels, net, blobs), args.rotate_cw,
                              args.camera_height_m, args.output_dir)
        report["scenes"][name] = result
        print(f"{name}: {result['stateCounts']}", flush=True)

    with (args.output_dir / "report.json").open("x", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
        stream.write("\n")
    with (args.output_dir / "decisions.csv").open("x", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("scene", "frame", "capture_s", "forward_travel_m", "method", "state", "reason",
                         "label", "lidar_forward_p10_m"))
        for name, scene in report["scenes"].items():
            for row in scene["frames"]:
                for method in scene["stateCounts"]:
                    result = row[method]
                    writer.writerow((name, row["frame"], row["elapsedCaptureS"], row["forwardTravelM"],
                                     method, result["state"], result["reason"], result.get("label"),
                                     result.get("forwardRangeP10M")))
    print(f"Wrote {args.output_dir.resolve()}", flush=True)


if __name__ == "__main__":
    main()

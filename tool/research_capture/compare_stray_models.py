"""Compare Bagdar's bundled models and Stray Scanner LiDAR on the same frames."""

import argparse
from collections import Counter
from contextlib import closing
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from zipfile import ZipFile

import ncnn
import numpy as np
from PIL import Image, ImageDraw, __version__ as pillow_version
import tensorflow as tf

from analyze_stray_scanner import (
    DEPTH_SIZE, MAX_IMAGE_BYTES, MAX_VIDEO_BYTES, analyze_recording, archive_file, read_png,
)

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tool/model_benchmark"))
from evaluate_blender_detectors import Detector, MODEL_MANIFEST, box_iou, decode, nms, sha256
from generate_context_ncnn_depth import BIN, PARAM, infer, ncnn_blob_names

CHAIR_THRESHOLD = 0.35
MIN_ROI_OVERLAP = 0.50


def upright_box(roi, rotation):
    left, top, right, bottom = roi
    width, height = DEPTH_SIZE
    if rotation == 90:
        return (1 - bottom / height, left / width, 1 - top / height, right / width)
    return (left / width, top / height, right / width, bottom / height)


def rgb_frames(archive, prefix, width, height):
    with tempfile.TemporaryDirectory(prefix="bagdar-stray-rgb-") as temporary:
        video = Path(temporary) / "rgb.mp4"
        entry = archive_file(archive, prefix + "rgb.mp4", MAX_VIDEO_BYTES)
        with archive.open(entry) as source, video.open("xb") as target:
            shutil.copyfileobj(source, target)
        with tempfile.TemporaryFile() as errors, subprocess.Popen([
            "ffmpeg", "-v", "error", "-xerror", "-ignore_editlist", "1", "-noautorotate",
            "-i", str(video), "-map", "0:v:0", "-fps_mode", "passthrough", "-pix_fmt", "rgb24",
            "-c:v", "rawvideo", "-threads:v", "1", "-f", "rawvideo", "pipe:1",
        ], stdout=subprocess.PIPE, stderr=errors) as process:
            try:
                frame_bytes = width * height * 3
                while pixels := process.stdout.read(frame_bytes):
                    if len(pixels) != frame_bytes:
                        raise ValueError("Truncated RGB frame")
                    yield pixels
                if process.wait() != 0:
                    errors.seek(0)
                    raise RuntimeError(errors.read().decode(errors="replace"))
            finally:
                if process.poll() is None:
                    process.kill()


def detect(detector, rgb, labels):
    size = detector.size
    tensor = np.asarray(rgb.resize((size, size), Image.Resampling.BILINEAR), dtype=np.float32) / 255
    detector.interpreter.set_tensor(detector.input["index"], tensor[None])
    detector.interpreter.invoke()
    raw = detector.interpreter.get_tensor(detector.output["index"])
    boxes, scores, classes, _ = decode(raw, detector.decoder_id)
    above = scores > CHAIR_THRESHOLD
    boxes, scores, classes = boxes[above], scores[above], classes[above]
    detections = []
    for index in nms(boxes, scores, classes):
        x0, y0, x1, y1 = box = np.clip(boxes[index], 0, 1).tolist()
        if x0 < x1 and y0 < y1:
            detections.append({"label": labels[classes[index]], "score": float(scores[index]),
                               "uprightBoxNormalized": box})
    return detections


def box_coverage(box, roi):
    x0, y0, x1, y1 = roi
    width = max(0, min(box[2], x1) - max(box[0], x0))
    height = max(0, min(box[3], y1) - max(box[1], y0))
    return width * height / ((x1 - x0) * (y1 - y0))


def map_roi(depth, roi):
    height, width = depth.shape
    left, top, right, bottom = np.ceil(np.array(roi) * [width, height, width, height] - 0.5).astype(int)
    return depth[top:bottom, left:right]


def percentiles(values):
    if len(values) == 0:
        return None
    return dict(zip(("p05", "median", "p95"), np.percentile(values, [5, 50, 95]).tolist()))


def summarize(rows):
    matched = [row for row in rows if row["matchedChair"] is not None]
    boxes = np.array([row["matchedChair"]["uprightBoxNormalized"] for row in matched]).reshape(-1, 4)
    consecutive = [box_iou(before, after[None])[0]
                   for a, b, before, after in zip(matched, matched[1:], boxes, boxes[1:])
                   if b["frame"] == a["frame"] + 1]
    lidar = [row["medianDepthMm"] for row in rows if row["medianDepthMm"] is not None]
    background = [row["lidarBackgroundMedianMm"] for row in rows if row["lidarBackgroundMedianMm"] is not None]
    paired_depth = [row for row in rows if row["medianDepthMm"] is not None
                    and row["lidarBackgroundMedianMm"] is not None]
    contrasts = [row["midasTargetMinusBackground"] for row in rows]
    return {
        "yolo": {
            "framesWithEachLabel": dict(sorted(Counter(label for row in rows
                for label in {item["label"] for item in row["detections"]}).items())),
            "framesWithChairInTargetRoi": len(matched),
            "matchedChairScore": percentiles([row["matchedChair"]["score"] for row in matched]),
            "centerXPercentOfUprightFrame": percentiles(50 * (boxes[:, 0] + boxes[:, 2])),
            "centerYPercentOfUprightFrame": percentiles(50 * (boxes[:, 1] + boxes[:, 3])),
            "adjacentMatchedPairs": len(consecutive),
            "adjacentMatchedBoxIou": percentiles(consecutive),
        },
        "midas": {
            "targetFrameMediansRaw": percentiles([row["midasTargetMedian"] for row in rows]),
            "backgroundFrameMediansRaw": percentiles([row["midasBackgroundMedian"] for row in rows]),
            "targetMinusBackgroundRaw": percentiles(contrasts),
            "framesWithTargetNearer": sum(value > 0 for value in contrasts),
        },
        "lidar": {
            "framesWithValidTarget": len(lidar),
            "targetFrameMediansMm": percentiles(lidar),
            "framesWithValidBackground": len(background),
            "backgroundFrameMediansMm": percentiles(background),
        },
        "pairedDepth": {
            "framesWithBothLidarRegionsValid": len(paired_depth),
            "framesWithLidarTargetNearer": sum(row["medianDepthMm"] < row["lidarBackgroundMedianMm"]
                                               for row in paired_depth),
            "framesWithBothModelsTargetNearer": sum(
                row["medianDepthMm"] < row["lidarBackgroundMedianMm"]
                and row["midasTargetMinusBackground"] > 0 for row in paired_depth),
        },
    }


def preview(rgb, row, target, background):
    scale = min(300 / rgb.width, 400 / rgb.height)
    view = rgb.resize((round(rgb.width * scale), round(rgb.height * scale)), Image.Resampling.BILINEAR)
    draw = ImageDraw.Draw(view)
    marks = [(target, "#ffe45c", "Target ROI"), (background, "#5df0ff", "Background ROI")]
    if (chair := row["matchedChair"]) is not None:
        marks.insert(0, (chair["uprightBoxNormalized"], "#8fff75", f"chair {chair['score']:.2f}"))
    for box, color, label in marks:
        x0, y0, x1, y1 = [round(value * extent) for value, extent in zip(box, view.size * 2)]
        draw.rectangle((x0, y0, x1, y1), outline=color, width=2)
        draw.text((x0 + 1, y0 - 16), label, fill=color, stroke_width=2, stroke_fill="black")
    return view


def compare(path, args, detector, labels, net, blobs):
    lidar = analyze_recording(path, args.target_roi)
    width, height = lidar["rgbSize"]
    target = upright_box(args.target_roi, args.rotate_cw)
    background = upright_box(args.background_roi, args.rotate_cw)
    left, top, right, bottom = args.background_roi
    rows = []
    with ZipFile(path) as archive:
        odometry = next(name for name in archive.namelist()
                        if re.fullmatch(r"(?:[\w-]+/)?odometry\.csv", name))
        prefix = odometry.removesuffix("odometry.csv")
        with closing(rgb_frames(archive, prefix, width, height)) as frames:
            for source, pixels in zip(lidar["frames"], frames, strict=True):
                index = source["frame"]
                rgb = Image.frombytes("RGB", (width, height), pixels)
                if args.rotate_cw == 90:
                    rgb = rgb.transpose(Image.Transpose.ROTATE_270)
                detections = detect(detector, rgb, labels)
                matched = next((item for item in detections if item["label"] == "chair"
                                and box_coverage(item["uprightBoxNormalized"], target) >= MIN_ROI_OVERLAP), None)
                array = np.asarray(rgb)
                ys = np.arange(256) * rgb.height // 256
                xs = np.arange(256) * rgb.width // 256
                raw = infer(net, *blobs, array[ys[:, None], xs[None, :]].astype(np.float32) / 255)
                target_median = float(np.median(map_roi(raw, target)))
                background_median = float(np.median(map_roi(raw, background)))
                depth = read_png(archive, f"{prefix}depth/{index:06d}.png", {"I;16", "I;16B"})
                conf = read_png(archive, f"{prefix}confidence/{index:06d}.png", {"L"})
                region = depth[top:bottom, left:right]
                valid = region[(region > 0) & (conf[top:bottom, left:right] == 2)]
                row = {**source, "rgbNativeSha256": hashlib.sha256(pixels).hexdigest(),
                       "detections": detections, "matchedChair": matched,
                       "midasTargetMedian": target_median, "midasBackgroundMedian": background_median,
                       "midasTargetMinusBackground": target_median - background_median,
                       "lidarBackgroundMedianMm": float(np.median(valid)) if valid.size else None,
                       "lidarBackgroundHighConfidencePositivePixels": int(valid.size)}
                rows.append(row)
                if index == lidar["frameCount"] // 2:
                    sample = preview(rgb, row, target, background)
                if (index + 1) % 50 == 0 or index + 1 == lidar["frameCount"]:
                    print(f"{path.name}: {index + 1}/{lidar['frameCount']}", flush=True)
    lidar["frames"] = rows
    return {**lidar, "summary": summarize(rows), "previewFrame": lidar["frameCount"] // 2}, sample


def load_models():
    controls = {item["modelId"]: item for item in json.loads(MODEL_MANIFEST.read_text())["controls"]}
    yolo = controls["yolov8n-int8-control-416"]
    detector = Detector(yolo, "tflite")
    label_path = ROOT / "assets/labels.txt"
    labels = label_path.read_text().splitlines()
    midas = controls["midas-small-ncnn"]
    if {"param": sha256(PARAM), "bin": sha256(BIN)} != midas["artifactSha256"]:
        raise ValueError("MiDaS model hash mismatch")
    net = ncnn.Net()
    net.opt.num_threads = 4
    net.opt.use_vulkan_compute = False
    if net.load_param(str(PARAM)) or net.load_model(str(BIN)):
        raise RuntimeError("MiDaS model load failed")
    return detector, labels, net, ncnn_blob_names(PARAM), yolo, midas, label_path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--empty", type=Path, required=True)
    parser.add_argument("--obstacle", type=Path, required=True)
    parser.add_argument("--target-roi", type=int, nargs=4, required=True)
    parser.add_argument("--background-roi", type=int, nargs=4, required=True)
    parser.add_argument("--rotate-cw", type=int, choices=(0, 90), required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.output_dir.exists() or args.empty.resolve() == args.obstacle.resolve():
        parser.error("Use two different archives and a new output directory")
    for roi in (args.target_roi, args.background_roi):
        left, top, right, bottom = roi
        if not (0 <= left < right <= DEPTH_SIZE[0] and 0 <= top < bottom <= DEPTH_SIZE[1]):
            parser.error("ROI must be inside the 256 x 192 native depth map")
    detector, labels, net, blobs, yolo, midas, label_path = load_models()
    empty, empty_sample = compare(args.empty, args, detector, labels, net, blobs)
    obstacle, obstacle_sample = compare(args.obstacle, args, detector, labels, net, blobs)
    report = {
        "schemaVersion": 1,
        "scope": "Offline Windows CPU diagnostic on two static recordings",
        "pairingBasis": "Full decoded RGB track in presentation order; zero-based export index and odometry clock",
        "decode": "FFmpeg -ignore_editlist 1 -noautorotate -fps_mode passthrough, rgb24",
        "rotationClockwiseDegrees": args.rotate_cw,
        "targetRoiNativeDepthPixels": args.target_roi,
        "backgroundRoiNativeDepthPixels": args.background_roi,
        "roiConvention": "xyxy, end exclusive; MiDaS sampled at pixel centers after rotation",
        "runtime": {"python": sys.version.split()[0], "tensorflow": tf.__version__, "ncnn": ncnn.__version__,
                    "numpy": np.__version__, "pillow": pillow_version,
                    "ffmpeg": subprocess.check_output(["ffmpeg", "-version"], text=True).splitlines()[0]},
        "yolo": {"artifact": yolo, "labelsSha256": sha256(label_path), "threads": 1,
                 "preprocess": "Upright RGB, PIL bilinear stretch to 416x416, RGB/255, NHWC",
                 "scoreThresholdExclusive": CHAIR_THRESHOLD, "classwiseNmsIou": 0.45,
                 "match": "Highest-score chair covering at least half of the target ROI"},
        "midas": {"artifact": midas, "threads": 4, "inputBlob": blobs[0], "outputBlob": blobs[1],
                  "preprocess": "Upright RGB, full-frame nearest stretch to 256x256, RGB/255, CHW",
                  "semantics": "Raw relative inverse depth; larger means nearer"},
        "lidar": {"validPixel": "Positive depth and Stray Scanner confidence = 2", "unit": "mm"},
        "toolSha256": {path.relative_to(ROOT).as_posix(): sha256(path) for path in (
            Path(__file__).resolve(), ROOT / "tool/research_capture/analyze_stray_scanner.py",
            ROOT / "tool/model_benchmark/evaluate_blender_detectors.py",
            ROOT / "tool/model_benchmark/generate_context_ncnn_depth.py", ROOT / "tools/ncnn/parity_test.py",
        )},
        "empty": empty,
        "obstacle": obstacle,
    }
    args.output_dir.mkdir()
    sheet = Image.new("RGB", (624, 434), "#151515")
    draw = ImageDraw.Draw(sheet)
    for x, name, scene, sample in ((8, "Empty", empty, empty_sample),
                                   (316, "Chair", obstacle, obstacle_sample)):
        draw.text((x, 8), f"{name} / frame {scene['previewFrame']}", fill="white")
        sheet.paste(sample, (x, 26))
    sheet.save(args.output_dir / "frame-preview.png")
    with (args.output_dir / "report.json").open("x", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
        stream.write("\n")
    print(f"Wrote {args.output_dir.resolve()}")


if __name__ == "__main__":
    main()

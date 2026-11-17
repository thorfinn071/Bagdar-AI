"""Inspect two Stray Scanner RGB-D exports and compare a depth-image region."""

import argparse
import csv
import hashlib
import io
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from zipfile import BadZipFile, ZipFile

import numpy as np
from PIL import Image


DEPTH_SIZE = (256, 192)
MAX_VIDEO_BYTES = 512 * 1024 * 1024
MAX_METADATA_BYTES = 4 * 1024 * 1024
MAX_IMAGE_BYTES = 1024 * 1024
MAX_FRAMES = 3600


def archive_file(archive, name, size_limit):
    entry = archive.getinfo(name)
    if not 0 < entry.file_size <= size_limit:
        raise ValueError(f"Unexpected size for {name}")
    return entry


def inspect_video(archive, name):
    entry = archive_file(archive, name, MAX_VIDEO_BYTES)
    with tempfile.TemporaryDirectory(prefix="bagdar-stray-") as temporary:
        video = Path(temporary) / "rgb.mp4"
        with archive.open(entry) as source, video.open("xb") as target:
            shutil.copyfileobj(source, target)
        # Stray Scanner exports may trim the last sample via an MP4 edit list.
        # Decode the full track to check its cardinality against the frame IDs.
        result = subprocess.run(
            ["ffprobe", "-v", "error", "-ignore_editlist", "1",
             "-select_streams", "v:0", "-count_frames", "-show_entries",
             "stream=width,height,nb_read_frames,avg_frame_rate", "-of", "json",
             str(video)], capture_output=True, text=True, timeout=120, check=True,
        )
    if result.stderr.strip():
        raise ValueError(f"RGB video has decoding errors: {result.stderr.strip()}")
    streams = json.loads(result.stdout)["streams"]
    if len(streams) != 1:
        raise ValueError("Missing RGB video stream")
    stream = streams[0]
    return (int(stream["nb_read_frames"]), (stream["width"], stream["height"]),
            stream["avg_frame_rate"])


def read_png(archive, name, modes):
    entry = archive_file(archive, name, MAX_IMAGE_BYTES)
    with Image.open(io.BytesIO(archive.read(entry))) as image:
        if image.format != "PNG" or image.size != DEPTH_SIZE or image.mode not in modes:
            raise ValueError(f"Unexpected PNG shape or encoding for {name}")
        return np.asarray(image)


def analyze_recording(path, roi):
    left, top, right, bottom = roi
    if not (0 <= left < right <= DEPTH_SIZE[0] and 0 <= top < bottom <= DEPTH_SIZE[1]):
        raise ValueError("ROI must be inside the 256 × 192 depth image")
    with ZipFile(path) as archive:
        names = [entry.filename for entry in archive.infolist() if not entry.is_dir()]
        if len(names) != len(set(names)):
            raise ValueError("Duplicate files in export")
        manifests = [name for name in names if re.fullmatch(r"(?:[\w-]+/)?odometry\.csv", name)]
        if len(manifests) != 1:
            raise ValueError("Expected one Stray Scanner recording per ZIP")
        odometry = manifests[0]
        prefix = odometry.removesuffix("odometry.csv")
        csv_file = archive_file(archive, odometry, MAX_METADATA_BYTES)
        frames = list(csv.DictReader(io.StringIO(archive.read(csv_file).decode("utf-8-sig")),
                                     skipinitialspace=True))
        if not 2 <= len(frames) <= MAX_FRAMES:
            raise ValueError("Expected 2–3600 odometry rows")
        frame_ids = [f"{index:06d}" for index in range(len(frames))]
        if [row["frame"] for row in frames] != frame_ids:
            raise ValueError("Odometry frame IDs must be contiguous and zero-based")
        timestamps = [float(row["timestamp"]) for row in frames]
        if not all(math.isfinite(stamp) for stamp in timestamps) or any(
            following <= previous for previous, following in zip(timestamps, timestamps[1:])
        ):
            raise ValueError("Odometry timestamps must increase strictly")
        for folder in ("depth", "confidence"):
            directory = f"{prefix}{folder}/"
            if {name for name in names if name.startswith(directory)} != {
                f"{directory}{frame_id}.png" for frame_id in frame_ids
            }:
                raise ValueError(f"{folder} files do not match the odometry frame IDs")

        results = []
        for frame_id, stamp in zip(frame_ids, timestamps):
            depth = read_png(archive, f"{prefix}depth/{frame_id}.png", {"I;16", "I;16B"})
            confidence = read_png(archive, f"{prefix}confidence/{frame_id}.png", {"L"})
            if np.any(confidence > 2):
                raise ValueError(f"Unexpected confidence value at frame {frame_id}")
            region = depth[top:bottom, left:right]
            reliable = region[(region > 0) & (confidence[top:bottom, left:right] == 2)]
            results.append({
                "frame": int(frame_id),
                "elapsedCaptureS": round(stamp - timestamps[0], 6),
                "medianDepthMm": float(np.median(reliable)) if reliable.size else None,
                "highConfidencePositivePixels": int(reliable.size),
            })
        rgb_count, rgb_size, encoded_rate = inspect_video(archive, prefix + "rgb.mp4")
    if rgb_count != len(frames):
        raise ValueError(f"Decoded RGB frame count {rgb_count} differs from odometry count {len(frames)}")
    if rgb_size[0] * DEPTH_SIZE[1] != rgb_size[1] * DEPTH_SIZE[0]:
        raise ValueError("RGB and depth aspect ratios differ")
    duration = timestamps[-1] - timestamps[0]
    medians = [row["medianDepthMm"] for row in results if row["medianDepthMm"] is not None]
    roi_area = (right - left) * (bottom - top)
    with path.open("rb") as stream:
        archive_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    return {
        "archive": path.name,
        "archiveSha256": archive_hash,
        "frameCount": rgb_count,
        "rgbSize": rgb_size,
        "encodedVideoRate": encoded_rate,
        "captureDurationS": round(duration, 6),
        "captureRateHz": round((len(frames) - 1) / duration, 3),
        "framesWithValidRoi": len(medians),
        "roiHighConfidencePositiveFraction": (
            sum(row["highConfidencePositivePixels"] for row in results) / (len(frames) * roi_area)
        ),
        "roiMedianDepthMm": float(np.median(medians)) if medians else None,
        "roiFrameMedianP05Mm": float(np.percentile(medians, 5)) if medians else None,
        "roiFrameMedianP95Mm": float(np.percentile(medians, 95)) if medians else None,
        "frames": results,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--empty", type=Path, required=True)
    parser.add_argument("--obstacle", type=Path, required=True)
    parser.add_argument("--roi", type=int, nargs=4, metavar=("LEFT", "TOP", "RIGHT", "BOTTOM"),
                        required=True, help="Depth pixels in native image orientation, end exclusive")
    parser.add_argument("--reference-m", type=float, help="Approximate independent distance")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.reference_m is not None and not (math.isfinite(args.reference_m) and args.reference_m > 0):
            raise ValueError("Reference distance must be finite and positive")
        if args.empty.resolve() == args.obstacle.resolve():
            raise ValueError("Supply two different recordings")
        if args.output.exists():
            raise ValueError("Choose a new output path")
        empty = analyze_recording(args.empty, args.roi)
        obstacle = analyze_recording(args.obstacle, args.roi)
        before, after = empty["roiMedianDepthMm"], obstacle["roiMedianDepthMm"]
        report = {
            "schemaVersion": 1,
            "sourceFormat": "stray-scanner",
            "pairingBasis": "export frame index, verified RGB count, odometry clock",
            "depthSize": DEPTH_SIZE,
            "roiNativeDepthPixels": args.roi,
            "approximateReferenceM": args.reference_m,
            "medianDepthReductionMm": before - after if before is not None and after is not None else None,
            "empty": empty,
            "obstacle": obstacle,
        }
        with args.output.open("x", encoding="utf-8") as stream:
            json.dump(report, stream, indent=2, allow_nan=False)
            stream.write("\n")
    except (OSError, ValueError, KeyError, BadZipFile, subprocess.SubprocessError) as error:
        parser.exit(1, f"Stray Scanner analysis failed: {error}\n")
    print(f"Wrote {args.output.resolve()}")


if __name__ == "__main__":
    main()

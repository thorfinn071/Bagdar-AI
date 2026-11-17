"""Replay Stray Scanner exports through Bagdar's compiled Android research detector."""

import argparse
from collections import defaultdict
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
from zipfile import ZipFile

import numpy as np

from analyze_stray_scanner import DEPTH_SIZE, analyze_recording, read_png
from prepare_stray_replay import read_odometry
from replay_stray_warnings import camera_calibration_and_rotation

ROOT = Path(__file__).resolve().parents[2]
DRIVER = Path(__file__).with_name("StrayLowObstacleBenchmark.java")
KOTLIN_CLASSES = ROOT / "build/app/tmp/kotlin-classes/researchDebug"
CAPTURE_PACKAGE = Path("com/example/bagdar/capture")
CONFIDENCE_BYTES = np.array([0, 127, 255], dtype=np.uint8)
OPENCV_TO_OPENGL = np.diag([1, -1, -1])


def find_stdlib():
    settings = (ROOT / "android/settings.gradle.kts").read_text(encoding="utf-8")
    match = re.search(r'id\("org.jetbrains.kotlin.android"\) version "([^"]+)"', settings)
    if match is None:
        raise ValueError("Set --kotlin-stdlib to the Kotlin runtime used by the research build")
    version = match.group(1)
    gradle = Path(os.environ.get("GRADLE_USER_HOME", Path.home() / ".gradle"))
    cache = gradle / f"caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-stdlib/{version}"
    jars = sorted(cache.glob(f"*/kotlin-stdlib-{version}.jar"))
    if not jars:
        raise ValueError("Kotlin runtime not found. Compile :app:compileResearchDebugKotlin or pass --kotlin-stdlib")
    return jars[0]


def write_inputs(path, target):
    validated = analyze_recording(path, (0, 0, *DEPTH_SIZE))
    validated.pop("frames")
    with ZipFile(path) as archive, target.open("wb") as stream:
        prefix, rows = read_odometry(archive)
        stream.write(struct.pack(">5i", DEPTH_SIZE[0] // 2, DEPTH_SIZE[1] // 2,
                                 *validated["rgbSize"], len(rows)))
        start_s = float(rows[0]["timestamp"])
        for index, row in enumerate(rows):
            intrinsics, rotation = camera_calibration_and_rotation(row)
            position = np.array([float(row[key]) for key in "xyz"])
            if not np.isfinite(position).all():
                raise ValueError(f"Non-finite pose in {path.name} at frame {index}")
            pose = np.eye(4, dtype=">f4")
            pose[:3, :3] = rotation @ OPENCV_TO_OPENGL
            pose[:3, 3] = position
            source_ns = 1 + round((float(row["timestamp"]) - start_s) * 1e9)
            stream.write(struct.pack(">q", source_ns))
            stream.write(intrinsics.astype(">f4").tobytes())
            stream.write(pose.tobytes(order="F"))
            depth = read_png(archive, f"{prefix}depth/{index:06d}.png", {"I;16", "I;16B"})[::2, ::2]
            confidence = read_png(archive, f"{prefix}confidence/{index:06d}.png", {"L"})[::2, ::2]
            stream.write(depth.astype(">u2").tobytes())
            stream.write(CONFIDENCE_BYTES[confidence].tobytes())
    return validated


def scenario_results(csv_text, captures):
    per_capture = [defaultdict(list) for _ in captures]
    for row in csv.DictReader(io.StringIO(csv_text)):
        first = row["first_ns"]
        per_capture[int(row["scene"])][row["scenario"]].append({
            "offsetS": int(row["offset_ns"]) / 1e9,
            "samples": int(row["samples"]),
            "unavailable": int(row["unavailable"]),
            "confirmed": int(row["confirmed"]),
            "firstConfirmationS": int(first) / 1e9 if first != "null" else None,
            "firstRangeM": float(row["first_range_m"]) if first != "null" else None,
            "longestContinuousConfirmationS": float(row["longest_run_s"]),
        })

    for capture, cases in zip(captures, per_capture, strict=True):
        scenarios = {}
        for name, runs in cases.items():
            ranges = [run["firstRangeM"] for run in runs if run["firstRangeM"] is not None]
            scenarios[name] = {
                "runsWithConfirmation": len(ranges),
                "runs": len(runs),
                "firstRangeMMinMax": [min(ranges), max(ranges)] if ranges else None,
                "results": runs,
            }
        if not scenarios or scenarios["recorded"]["results"][0]["samples"] != capture["frameCount"]:
            raise ValueError(f"Incomplete JVM replay for {capture['archive']}")
        capture["scenarios"] = scenarios


def heading_results(csv_text, captures):
    per_capture = [[] for _ in captures]
    for row in csv.DictReader(io.StringIO(csv_text)):
        def number(key):
            return None if row[key] == "null" else float(row[key])

        per_capture[int(row["scene"])].append({
            "frame": int(row["frame"]),
            "captureS": int(row["elapsed_ns"]) / 1e9,
            "cameraState": row["camera_state"],
            "cameraReason": row["camera_reason"],
            "cameraRangeM": number("camera_range_m"),
            "cameraCells": int(row["camera_cells"]),
            "cameraLowConfirmed": row["camera_low_confirmed"] == "true",
            "motionState": row["motion_state"],
            "motionReason": row["motion_reason"],
            "motionRangeM": number("motion_range_m"),
            "motionCells": int(row["motion_cells"]),
            "motionLowConfirmed": row["motion_low_confirmed"] == "true",
            "motionRelativeToCameraDeg": number("motion_relative_to_camera_deg"),
        })
    for capture, frames in zip(captures, per_capture, strict=True):
        if len(frames) != capture["frameCount"] or any(row["frame"] != index for index, row in enumerate(frames)):
            raise ValueError(f"Incomplete JVM heading replay for {capture['archive']}")
        capture["headingFrames"] = frames


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Compile :app:compileResearchDebugKotlin first. The benchmark uses ffprobe, NumPy and Pillow.",
    )
    parser.add_argument("archives", type=Path, nargs="+")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"),
                        help="JDK 17 or newer (defaults to JAVA_HOME, then java on PATH)")
    parser.add_argument("--kotlin-stdlib", type=Path, help="Kotlin runtime if stored outside the Gradle cache")
    parser.add_argument("--mask-seed", type=int, default=593503,
                        help="random seed for the simulated confidence gaps (default 593503)")
    parser.add_argument("--compare-heading", action="store_true",
                        help="compare the camera heading with estimated recent movement on each frame")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("--output must be a new file")
    if not -(2**63) <= args.mask_seed < 2**63:
        parser.error("--mask-seed must fit in a signed 64-bit integer")
    paths = [KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class"
             for name in ("LiveDepthLane", "LowObstacleConfirmation")]
    if not all(path.is_file() for path in paths):
        parser.error("Compile :app:compileResearchDebugKotlin before running this benchmark")

    java = args.jdk / "bin/java" if args.jdk else "java"
    stdlib = args.kotlin_stdlib or find_stdlib()
    with tempfile.TemporaryDirectory(prefix="bagdar-low-obstacle-benchmark-") as temporary:
        inputs = [Path(temporary) / f"{index}.bin" for index in range(len(args.archives))]
        captures = []
        for archive, target in zip(args.archives, inputs, strict=True):
            capture = write_inputs(archive, target)
            capture["label"] = f"{archive.parent.name}/{archive.name}"
            captures.append(capture)
            print(f"{capture['label']}  {capture['frameCount']} matched frames", flush=True)
        classpath = os.pathsep.join((str(KOTLIN_CLASSES), str(stdlib.resolve())))
        mode = "heading" if args.compare_heading else str(args.mask_seed)
        result = subprocess.run([str(java), "-cp", classpath, str(DRIVER), mode, *map(str, inputs)],
                                check=True, stdout=subprocess.PIPE, text=True)
        if args.compare_heading:
            heading_results(result.stdout, captures)
        else:
            scenario_results(result.stdout, captures)

    report = {
        "scope": "Desktop research replay using iPhone recordings and simulated depth faults",
        "classSha256": {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in paths},
        "captures": captures,
    }
    if args.compare_heading:
        report["scope"] = "Desktop comparison of camera heading and recent phone movement in iPhone recordings"
    else:
        report["maskSeed"] = args.mask_seed
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("x", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
        stream.write("\n")
    print(args.output.resolve())


if __name__ == "__main__":
    main()

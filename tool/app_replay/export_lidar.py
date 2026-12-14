"""Export Kotlin measurements for Core depth ticks and a camera-rate diagnostic (dev only)."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
from zipfile import ZipFile

import numpy as np

from walk_geometry import (DEFAULT_CAPTURES, HERE, REPO, WALKS, camera_calibration_and_rotation,
                           frame_times_us, load_odometry, read_walks, walk_stem)
from benchmark_stray_low_obstacles import (CAPTURE_PACKAGE, CONFIDENCE_BYTES, DEPTH_SIZE, DRIVER as HEADING,
                                           KOTLIN_CLASSES,
                                           OPENCV_TO_OPENGL, find_stdlib, read_png)

ROOT = REPO / "output/app-lidar"
INPUTS = REPO / "output/app-replay/inputs"
DRIVER = HERE / "LidarSamples.java"
FORMAT = "bagdar-lidar-samples-v1"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def schedule(walk, meta, poses):
    if (walk["split"] != "dev" or walk["id"] != meta["walk"] or walk["sha256"] != meta["sha256"]
            or len(poses) != walk["frames"] or meta["sensor_rotation_deg"] != 90):
        raise ValueError("Expected matching development recording, frame count and rotation")
    width, height = meta["native_size"]
    if width <= 0 or height <= 0 or width * DEPTH_SIZE[1] != height * DEPTH_SIZE[0]:
        raise ValueError("Native RGB and depth aspect ratios disagree")
    times = frame_times_us(poses)
    selected = meta["frames"]
    if [f["frame"] for f in selected] != list(range(0, len(poses), 6)):
        raise ValueError("Expected every sixth original frame on the Core camera schedule")
    for order, f in enumerate(selected):
        i = f["frame"]
        expected = order // 2 if order % 2 == 0 else None
        if int(poses[i]["frame"]) != i or f["t_us"] != times[i] or f.get("depth") != expected:
            raise ValueError(f"Camera/odometry identity mismatch at {walk['id']} frame {i}")
    return selected


def write_walk(walk, path, tmp, baseline, *, all_frames=False):
    meta_path = INPUTS / (walk_stem(walk["id"]) + ".json")
    if digest(meta_path) != baseline["inputs"][walk["id"]]["json"] or digest(path) != walk["sha256"]:
        raise ValueError(f"{walk['id']}: source ZIP or app input changed")
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    frames = []
    with ZipFile(path) as archive, tmp.open("wb") as binary:
        prefix, poses = load_odometry(archive)
        selected = schedule(walk, meta, poses)
        if all_frames:
            if any(int(row["frame"]) != i for i, row in enumerate(poses)):
                raise ValueError("Nonconsecutive source frames")
            selected = [{"frame": i, "t_us": t} for i, t in enumerate(frame_times_us(poses))]
        binary.write(struct.pack(">5i", 128, 96, *meta["native_size"], len(selected)))
        for frame in selected:
            i = frame["frame"]
            row = poses[i]
            intrinsics, rotation = camera_calibration_and_rotation(row)
            pose = np.eye(4, dtype=">f4")
            pose[:3, :3] = rotation @ OPENCV_TO_OPENGL
            pose[:3, 3] = [float(row[key]) for key in "xyz"]
            if not np.isfinite(pose).all():
                raise ValueError(f"Invalid pose in {path.name} frame {i}")
            depth = read_png(archive, f"{prefix}depth/{i:06d}.png", {"I;16", "I;16B"})[::2, ::2]
            confidence = read_png(archive, f"{prefix}confidence/{i:06d}.png", {"L"})[::2, ::2]
            if confidence.max() > 2:
                raise ValueError(f"Invalid confidence in {path.name} frame {i}")
            # Zero depth stays invalid. Map ARKit categories to the research detector's scale.
            binary.write(struct.pack(">q4f", frame["t_us"], *intrinsics))
            binary.write(pose.tobytes(order="F"))
            binary.write(depth.astype(">u2").tobytes())
            binary.write(CONFIDENCE_BYTES[confidence].tobytes())
            frames.append({"frame": i, "t_us": frame["t_us"], "intrinsics": intrinsics.tolist(),
                           "pose": pose.flatten(order="F").tolist(), "valid_high": int(
                               np.count_nonzero((depth > 0) & (confidence == 2)))})
    return {"walk": walk["id"], "sha256": walk["sha256"], "meta_sha256": digest(meta_path),
            "rotation": meta["sensor_rotation_deg"], "native_size": meta["native_size"],
            "sample_sha256": digest(tmp), "frames": frames}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"))
    args = parser.parse_args()
    java = args.jdk / "bin/java" if args.jdk else "java"
    javac = args.jdk / "bin/javac" if args.jdk else "javac"
    stdlib = find_stdlib()
    classes = KOTLIN_CLASSES / CAPTURE_PACKAGE
    class_hashes = {name: digest(classes / (name + ".class")) for name in
                    ("LiveDepthLane", "LowObstacleEvidence", "LaneObservation", "LaneState",
                     "LowObstacleConfirmation", "LowObstacleConfirmation$Companion")}
    baseline = json.loads((HERE / "baseline.json").read_text(encoding="utf-8"))
    walks = read_walks()["walks"]
    packet = {"format": FORMAT, "manifest_sha256": digest(WALKS), "classes": class_hashes,
              "sources": {p.name: digest(p) for p in (Path(__file__), DRIVER, HEADING, stdlib)},
              "tracking": "unreported", "depth_clock": "indexed_odometry", "walks": []}
    with tempfile.TemporaryDirectory() as folder:
        binaries = []
        for index, walk in enumerate(walks):
            tmp = Path(folder) / f"{index}.bin"
            packet["walks"].append(write_walk(walk, args.captures / walk["archive"], tmp, baseline))
            binaries.append(tmp)
        cp = os.pathsep.join(map(str, (folder, KOTLIN_CLASSES, stdlib)))
        subprocess.run([str(javac), "-encoding", "UTF-8", "-cp", cp, "-d", folder,
                        str(HEADING), str(DRIVER)], check=True)
        result = subprocess.run([str(java), "-cp", cp, DRIVER.stem, *map(str, binaries)], check=True,
                                stdout=subprocess.PIPE, text=True)
        frames = [f for w in packet["walks"] for f in w["frames"]]
        for f, line in zip(frames, result.stdout.splitlines(), strict=True):
            measurement = json.loads(line)
            if measurement["t_us"] != f["t_us"]:
                raise ValueError("Kotlin sample order changed")
            f.update(measurement)
    ROOT.mkdir(parents=True, exist_ok=True)
    out = ROOT / "samples.json"
    out.write_text(json.dumps(packet, allow_nan=False, separators=(",", ":")), encoding="utf-8")
    print(f"{len(walks)} dev walks, {len(frames)} matched samples, {digest(out)}")


if __name__ == "__main__":
    main()

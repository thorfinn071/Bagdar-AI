"""Check the Dart port of the LiDAR low-obstacle branch against the frozen Java/Kotlin code.

For each recorded walk, this script writes the depth-frame inputs once
(`write_inputs` from `benchmark_stray_low_obstacles.py`), runs them through
the frozen Java driver and compiled Kotlin classes in the frozen mode, runs the
same inputs through `replay_bin.dart`, and compares the two CSV files row by
row. States, reasons, counts and flags must be identical strings. Ranges and
positions must be the same single-precision value. The logged heading angle is
a double from `atan2`, so it may differ in the last bits; it is reported
separately and is not part of any warning decision.

Run from the repository root:

    python -B tool/lidar_port/compare_java_dart.py --output output/lidar-port-check
"""

import argparse
import csv
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "tool" / "research_capture"
LOCK = TOOLS / "corridor_08" / "frozen.json"
DRIVER = TOOLS / "StrayLowObstacleBenchmark.java"
FROZEN_MODE = "heading_fitted_low_warnings_independent_fits_continue_low"
DART_SOURCES = (
    "lib/safety/perception/depth_sensor/float32.dart",
    "lib/safety/perception/depth_sensor/depth_lane.dart",
    "lib/safety/perception/depth_sensor/walking_heading.dart",
    "lib/safety/perception/depth_sensor/low_obstacle_pipeline.dart",
    "tool/lidar_port/replay_bin.dart",
)
KOTLIN_SOURCES = (
    "android/app/src/research/kotlin/com/example/bagdar/capture/LiveDepthLane.kt",
    "android/app/src/research/kotlin/com/example/bagdar/capture/LowObstacleConfirmation.kt",
    "tool/research_capture/StrayLowObstacleBenchmark.java",
)
FLOAT_COLUMNS = frozenset(
    ["camera_range_m", "motion_range_m"]
    + [f"{prefix}_low_{field}" for prefix in ("fitted", "corroborated", "continued")
       for field in ("range_m", "x", "z", "floor_m")]
)
ANGLE_COLUMN = "motion_relative_to_camera_deg"
ANGLE_TOLERANCE = 1e-9


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def float32_bits(text):
    """Bits of the single-precision value a CSV cell names. Both Java's
    Float.toString and Dart's double.toString identify it uniquely."""
    return struct.unpack(">I", struct.pack(">f", float(text)))[0]


def compare_cell(column, java, dart):
    """Returns (equal, angle_difference). angle_difference is None except for the angle column."""
    if java == dart:
        return True, 0.0 if column == ANGLE_COLUMN and java != "null" else None
    if "null" in (java, dart):
        return False, None
    if column in FLOAT_COLUMNS:
        return float32_bits(java) == float32_bits(dart), None
    if column == ANGLE_COLUMN:
        a, b = float(java), float(dart)
        difference = abs(a - b)
        return difference <= ANGLE_TOLERANCE * max(1.0, abs(a)), difference
    return False, None


def compare_rows(header, java_rows, dart_rows, labels, examples_per_scene=5):
    """Compares parsed CSV rows. labels maps the scene field to a walk ID."""
    if len(java_rows) != len(dart_rows):
        raise ValueError(f"row counts differ: Java {len(java_rows)}, Dart {len(dart_rows)}")
    scenes = {}
    max_angle = 0.0
    for java, dart in zip(java_rows, dart_rows, strict=True):
        if java[:2] != dart[:2]:
            raise ValueError(f"rows out of step: Java {java[:2]}, Dart {dart[:2]}")
        label = labels[java[0]]
        scene = scenes.setdefault(label, {"frames": 0, "identical_frames": 0, "mismatched_frames": 0,
                                          "mismatched_columns": {}, "examples": [],
                                          "angle_not_identical": 0, "low_warning_frames_java": 0,
                                          "low_warning_frames_dart": 0})
        scene["frames"] += 1
        mismatched = []
        angle_exact = True
        for column, java_cell, dart_cell in zip(header, java, dart, strict=True):
            equal, difference = compare_cell(column, java_cell, dart_cell)
            if difference is not None:
                max_angle = max(max_angle, difference)
                angle_exact = angle_exact and java_cell == dart_cell
            if not equal:
                mismatched.append(column)
        if not angle_exact:
            scene["angle_not_identical"] += 1
        for rows, key in ((java, "low_warning_frames_java"), (dart, "low_warning_frames_dart")):
            if low_warning(dict(zip(header, rows))):
                scene[key] += 1
        if mismatched:
            scene["mismatched_frames"] += 1
            for column in mismatched:
                scene["mismatched_columns"][column] = scene["mismatched_columns"].get(column, 0) + 1
            if len(scene["examples"]) < examples_per_scene:
                scene["examples"].append({"frame": int(java[1]), "columns": {
                    column: {"java": java[header.index(column)], "dart": dart[header.index(column)]}
                    for column in mismatched}})
        elif angle_exact:
            scene["identical_frames"] += 1
    return scenes, max_angle


def low_warning(row):
    """The frozen journal's low warning: a confirmed one, else a continued one."""
    if row["corroborated_warning_state"] == "OBSTACLE" and row["corroborated_low_range_m"] != "null":
        return True
    return (row["low_continuation_used"] == "true" and row["continued_warning_state"] == "OBSTACLE"
            and row["continued_low_range_m"] != "null")


def read_csv(path):
    with open(path, encoding="utf-8", newline="") as stream:
        reader = csv.reader(stream)
        return next(reader), list(reader)


def check_frozen(lock, classes, stdlib):
    for name, expected in lock["class_sha256"].items():
        path = classes / "com/example/bagdar/capture" / name
        if not path.is_file() or sha256(path) != expected:
            raise ValueError(f"frozen research class missing or changed: {path}")
    if sha256(stdlib) != lock["kotlin_stdlib_sha256"]:
        raise ValueError(f"Kotlin runtime differs from the frozen build: {stdlib}")
    for relative in KOTLIN_SOURCES:
        if sha256(ROOT / relative) != lock["repo_sha256"][relative]:
            raise ValueError(f"frozen source changed: {relative}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", type=Path, required=True, help="new directory for the report")
    parser.add_argument("--walks", type=Path, default=ROOT / "tool/app_replay/walks.json")
    parser.add_argument("--captures", type=Path, default=Path.home() / "Desktop/BagdarCaptures")
    parser.add_argument("--kotlin-classes", type=Path,
                        default=ROOT / "build/app/tmp/kotlin-classes/researchDebug",
                        help="compiled researchDebug classes (hash-checked against frozen.json)")
    parser.add_argument("--kotlin-stdlib", type=Path, help="Kotlin runtime jar (default: Gradle cache)")
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"))
    parser.add_argument("--limit", type=int, help="only the first N walks, for a quick check")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("--output must be a new directory")

    sys.path.insert(0, str(TOOLS))
    from benchmark_stray_low_obstacles import find_stdlib, write_inputs

    lock = json.loads(LOCK.read_text(encoding="utf-8"))
    stdlib = args.kotlin_stdlib or find_stdlib()
    check_frozen(lock, args.kotlin_classes, stdlib)
    walks = json.loads(args.walks.read_text(encoding="utf-8"))["walks"]
    if any(walk["split"] != "dev" for walk in walks):
        raise ValueError("only dev walks may be replayed here")
    walks = walks[:args.limit] if args.limit else walks
    java = args.jdk / "bin/java" if args.jdk else "java"
    dart = shutil.which("dart")
    if dart is None:
        raise ValueError("dart is not on PATH")

    args.output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="bagdar-lidar-port-") as temporary:
        temporary = Path(temporary)
        inputs, labels = [], {}
        for index, walk in enumerate(walks):
            archive = args.captures / walk["archive"]
            if sha256(archive) != walk["sha256"]:
                raise ValueError(f"{walk['id']}: archive hash differs from walks.json")
            target = temporary / f"{index}.bin"
            capture = write_inputs(archive, target)
            if capture["frameCount"] != walk["frames"]:
                raise ValueError(f"{walk['id']}: {capture['frameCount']} frames, walks.json says {walk['frames']}")
            inputs.append(target)
            labels[str(index)] = walk["id"]
            print(f"{walk['id']}: {walk['frames']} frames", flush=True)

        java_csv = temporary / "java.csv"
        started = time.perf_counter()
        classpath = os.pathsep.join((str(args.kotlin_classes), str(Path(stdlib).resolve())))
        with java_csv.open("w", encoding="utf-8", newline="") as stream:
            subprocess.run([str(java), "-cp", classpath, str(DRIVER), FROZEN_MODE, *map(str, inputs)],
                           check=True, stdout=stream)
        java_seconds = time.perf_counter() - started

        executable = temporary / "replay_bin.exe"
        subprocess.run([dart, "compile", "exe", str(ROOT / "tool/lidar_port/replay_bin.dart"),
                        "-o", str(executable)], check=True, cwd=ROOT, stdout=subprocess.DEVNULL)
        dart_csv = temporary / "dart.csv"
        started = time.perf_counter()
        subprocess.run([str(executable), "--output", str(dart_csv), *map(str, inputs)], check=True)
        dart_seconds = time.perf_counter() - started

        java_header, java_rows = read_csv(java_csv)
        dart_header, dart_rows = read_csv(dart_csv)
        if java_header != dart_header:
            raise ValueError(f"headers differ:\nJava {java_header}\nDart {dart_header}")
        scenes, max_angle = compare_rows(java_header, java_rows, dart_rows, labels)
        for name, path in (("java.csv.gz", java_csv), ("dart.csv.gz", dart_csv)):
            with path.open("rb") as source, gzip.open(args.output / name, "wb") as target:
                shutil.copyfileobj(source, target)

    totals = {key: sum(scene[key] for scene in scenes.values()) for key in (
        "frames", "identical_frames", "mismatched_frames", "angle_not_identical",
        "low_warning_frames_java", "low_warning_frames_dart")}
    report = {
        "scope": "Software replay of dev Stray Scanner walks. Compares the Dart port with the frozen "
                 "Java/Kotlin low-obstacle branch on identical inputs. Not a phone test.",
        "mode": FROZEN_MODE,
        "walks": len(walks),
        "totals": totals,
        "max_angle_difference_deg": max_angle,
        "angle_tolerance_relative": ANGLE_TOLERANCE,
        "seconds": {"java": round(java_seconds, 1), "dart_aot": round(dart_seconds, 1)},
        "frozen_sha256": {
            "classes": lock["class_sha256"],
            "kotlin_stdlib": lock["kotlin_stdlib_sha256"],
            "sources": {relative: lock["repo_sha256"][relative] for relative in KOTLIN_SOURCES},
        },
        "dart_sha256": {relative: sha256(ROOT / relative) for relative in DART_SOURCES},
        "csv_sha256": {name: sha256(args.output / name) for name in ("java.csv.gz", "dart.csv.gz")},
        "scenes": scenes,
    }
    (args.output / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({key: report[key] for key in ("walks", "totals", "max_angle_difference_deg", "seconds")},
                     indent=2))
    return 0 if totals["mismatched_frames"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())

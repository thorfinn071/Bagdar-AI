"""Replay the frozen corridor warning methods and score independently reviewed passes."""

import argparse
import csv
from hashlib import file_digest
from importlib.metadata import version
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import BadZipFile, ZipFile

from evaluate_obstacle_warnings import (
    NS_PER_MINUTE, NS_PER_MS, ContactTiming, evaluate, read_journal, validate_pass,
)


TOOLS = Path(__file__).resolve().parent
REPO = TOOLS.parents[1]
METHODS = ("camera_only", "base", "flat_causal", "flat_plus_confirmed_low", "flat_plus_continued_low")
SPLITS = ("dev", "test")
JOURNAL_STATES = {"alert": "warning", "no_alert": "available", "unavailable": "unavailable"}
PREVIOUS = "h3-pilot-2026-11-23/all-archives"
FLOOR = "source-quality-2026-11-24"
DEFAULT_LOCK = TOOLS / "corridor_08" / "frozen.json"


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def write_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n", encoding="utf-8")


def sha256(path):
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def check_frozen(lock, pilot_root):
    if lock["methods"] != list(METHODS):
        raise ValueError("comparison methods differ from the frozen protocol")
    for root, files in ((REPO, lock["repo_sha256"]), (pilot_root, lock["pilot_sha256"])):
        for relative, digest in files.items():
            if sha256(root / relative) != digest:
                raise ValueError(f"frozen input changed: {root / relative}")


def planned_passes(annotations, captures):
    if annotations.get("split") not in SPLITS:
        raise ValueError(f"annotations must set split to one of {', '.join(SPLITS)} before recording")
    passes = annotations["passes"]
    if not passes:
        raise ValueError("annotations must contain at least one pass")
    archives = {}
    for scene, annotation in passes.items():
        if not scene or not isinstance(annotation.get("time_source"), str) or not annotation["time_source"].strip():
            raise ValueError(f"{scene}: document the source of the capture times")
        if "support_review" in annotation:
            raise ValueError(f"{scene}: keep warning-source reviews in the separate review file")
        validate_pass(scene, annotation, METHODS)
        bounds = annotation.get("control_bounds_ns")
        if bounds is not None:
            control = annotation.get("control_ns")
            if (not isinstance(bounds, list) or len(bounds) != 2 or control is None
                    or any(type(edge) is not int for edge in bounds)
                    or not annotation["start_ns"] <= bounds[0] <= control <= bounds[1] <= annotation["end_ns"]):
                raise ValueError(f"{scene}: invalid interval for crossing the 1.50 m line")
        archive = annotation["archive"]
        if (not isinstance(archive, str) or Path(archive).name != archive or Path(archive).suffix.lower() != ".zip"
                or not (captures / archive).is_file()):
            raise ValueError(f"{scene}: expected the named Stray Scanner ZIP in {captures}: {archive!r}")
        archives[scene] = captures / archive
    if len(set(archives.values())) != len(archives):
        raise ValueError("each pass must use its own archive")
    return archives


def camera_support(rgb, method):
    """Camera-only warning: the YOLO + MiDaS decision on the RGB frame, with no LiDAR input."""
    decision = rgb[method]
    if decision["state"] not in JOURNAL_STATES:
        raise ValueError(f"unknown camera-only state: {decision['state']!r}")
    support = {"branch": "rgb_midas", "decision": decision,
               "boxes": rgb["detections"]} if decision["state"] == "alert" else None
    return decision["state"], support


def low_support(estimate):
    evidence = estimate["lowEvidence"]
    return {"branch": "low_depth", "location": evidence} if estimate["state"] == "OBSTACLE" and evidence else None


def write_pass(scene, archive, native, modules, journal):
    pruned, floor, quality, fuse = modules
    entry = {"sha256": native["archiveSha256"], "frames": native["frameCount"]}
    source = pruned.scene_replay(archive, entry)
    fused = fuse({"scenes": {"clip": source}}, floor.RGB_METHOD, 0.50)["clip"]["frames"]
    geometry = {row["frame"]: row for row in floor.analyze_archive(archive, entry, source, fuse)}
    support = []
    for rgb, frame, depth in zip(source["frames"], fused, native["headingFrames"], strict=True):
        index, time_ns = frame["frame"], frame["elapsedNs"]
        if index != depth["frame"] or abs(round(depth["captureS"] * 1e9) - time_ns) > 1000:
            raise ValueError(f"{scene}/{index}: RGB and depth replays disagree about frame or time")
        chosen, _ = quality.frame_decisions(frame, geometry.get(index))
        camera_state, camera = camera_support(rgb, floor.RGB_METHOD)
        if camera_state != frame["inputStates"]["rgb"]:
            raise ValueError(f"{scene}/{index}: camera-only decision differs from the fused RGB input")
        rgbd = frame["rgbd"]
        base_support = {"branch": rgbd.get("evidenceSource"), "decision": rgbd,
                        "boxes": rgb["detections"]} if chosen["base"] == "alert" else None
        flat_support = base_support if chosen["flat_causal"] == "alert" else None
        confirmed = low_support(depth["corroboratedWarning"])
        added = low_support(depth["continuedWarning"]) if depth["lowContinuationUsed"] else None
        if depth["lowContinuationUsed"] and (confirmed is not None or added is None):
            raise ValueError(f"{scene}/{index}: invalid low-obstacle continuation")
        evidence = (camera, base_support, flat_support, confirmed or flat_support, confirmed or flat_support or added)
        states = (camera_state, chosen["base"], chosen["flat_causal"], chosen["flat_causal"], chosen["flat_causal"])
        warnings = {}
        for method, state, item in zip(METHODS, states, evidence, strict=True):
            state = "warning" if item is not None else JOURNAL_STATES[state]
            journal.writerow((scene, index, time_ns, method, state))
            if item is not None:
                warnings[method] = item
        if warnings:
            support.append({"frame": index, "elapsed_ns": time_ns, "warnings": warnings})
    return support


def load_pilot_modules(pilot_root, lock):
    sys.path.extend(str(pilot_root / subdir) for subdir in (PREVIOUS, FLOOR))
    import replay_all
    import replay_pruned
    import measure_depth
    import compare_quality
    from replay_stray_fusion import replay as fuse

    replay_all.load_worker(REPO, lock["ncnn_threads"])
    if replay_all.fingerprints != lock["model_sha256"]:
        raise ValueError("YOLO, MiDaS or label hashes differ from the frozen models")
    return replay_pruned, measure_depth, compare_quality, fuse


def write_scores(output, manifest, annotations, journal, lock, review=None):
    if review is not None:
        unknown = set(review["passes"]) - set(annotations["passes"])
        if unknown:
            raise ValueError(f"review names unknown passes: {', '.join(sorted(unknown))}")
        _, decisions = read_journal(journal, set(annotations["passes"]))
        for scene, methods in review["passes"].items():
            pass_data = annotations["passes"][scene]
            pass_data["support_review"] = methods
            validate_pass(scene, pass_data, METHODS)
            for method, ranges in methods.items():
                warning_frames = {d.frame for d in decisions.get((method, scene), ()) if d.state == "warning"}
                for item in ranges:
                    first, last = item["first_frame"], item["last_frame"]
                    if last - first + 1 > len(warning_frames) or not all(
                        frame in warning_frames for frame in range(first, last + 1)
                    ):
                        raise ValueError(f"{scene}/{method}: review must cover warning frames only ({first}–{last})")

    contact = ContactTiming(**lock["contact_timing"]) if "contact_timing" in lock else None
    report = evaluate(manifest, annotations, journal, lock["max_state_ms"], lock["merge_gap_ms"], contact)
    write_json(output / "evaluation.json", report)
    with (output / "passes.csv").open("w", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("pass", "method", "target_id", "timely", "lead_ms", "longest_gap_ms",
                         "trailing_gap_ms", "false_episodes", "control_seconds", "false_per_control_minute",
                         "unverified_episodes", "coverage", "control_time_borderline",
                         "approach_speed_mps", "time_to_contact_ms", "warning_distance_m",
                         "warning_active_at_window_start", "contact_timely", "contact_time_borderline", "group"))
        for method, result in report["methods"].items():
            for scene, row in result["passes"].items():
                continuity = row["target_warning_continuity"] or {}
                duration = row["duration_ns"] if row["target_id"] is None else None
                false_episodes = len(row["episodes"]) if duration is not None else None
                bounds = annotations["passes"][scene].get("control_bounds_ns")
                first = row["first_target_warning_ns"]
                borderline = bounds[0] < first <= bounds[1] if bounds is not None and first is not None else None
                writer.writerow((scene, method, row["target_id"], row["timely"], ms(row["lead_time_ns"]),
                                 ms(continuity.get("longest_gap_ns")), ms(continuity.get("trailing_gap_ns")),
                                 false_episodes, duration / 1e9 if duration is not None else None,
                                 false_episodes * NS_PER_MINUTE / duration if duration is not None else None,
                                 sum(episode["match"] == "unverified" for episode in row["episodes"]),
                                 row["coverage"], borderline,
                                 row.get("approach_speed_mps"), ms(row.get("time_to_contact_ns")),
                                 row.get("warning_distance_m"), row.get("warning_active_at_window_start"),
                                 row.get("contact_timely"), contact_borderline(contact, row, bounds), row["group"]))
    write_json(output / "summary.json", {method: data["summary"] for method, data in report["methods"].items()})


def contact_borderline(contact, row, bounds):
    """True when the time-to-contact verdict flips somewhere inside the 1.50 m crossing interval."""
    first = row["first_target_warning_ns"]
    if contact is None or bounds is None or first is None:
        return None
    # A later control crossing means both more lead and a slower pace, so the margin grows with it.
    verdicts = set()
    for control in bounds:
        ttc = contact.time_to_contact_ns(first, row["start_ns"], control)
        verdicts.add(ttc is not None and ttc >= contact.min_time_to_contact_ms * NS_PER_MS)
    return len(verdicts) > 1


def ms(nanoseconds):
    return None if nanoseconds is None else nanoseconds / 1_000_000


def check_archives(archives):
    from prepare_stray_replay import read_odometry
    from replay_stray_warnings import camera_calibration_and_rotation

    digests = {}
    for scene, path in archives.items():
        with ZipFile(path) as archive:
            _, poses = read_odometry(archive)
        for pose in poses[::max(1, len(poses) // 25)]:
            gravity_up = camera_calibration_and_rotation(pose)[1][1]
            if not (gravity_up[0] < -0.5 and abs(gravity_up[0]) > abs(gravity_up[1])):
                raise ValueError(f"{scene}: capture orientation differs from the frozen 90° rotation")
        digests[scene] = sha256(path)
    if len(set(digests.values())) != len(digests):
        raise ValueError("duplicate Stray Scanner exports")
    return digests


def run(args, output):
    lock = read_json(args.lock)
    annotations = read_json(args.annotations)
    archives = planned_passes(annotations, args.captures)
    check_frozen(lock, args.pilot_root)
    if args.ffmpeg_bin:
        os.environ["PATH"] = str(args.ffmpeg_bin) + os.pathsep + os.environ["PATH"]
    for program in ("ffmpeg", "ffprobe"):
        if shutil.which(program) is None:
            raise ValueError(f"{program} is missing. Pass --ffmpeg-bin with the directory containing both executables")

    modules = load_pilot_modules(args.pilot_root, lock)
    from benchmark_stray_low_obstacles import CAPTURE_PACKAGE, KOTLIN_CLASSES, find_stdlib

    stdlib = find_stdlib()
    native_paths = {name: KOTLIN_CLASSES / CAPTURE_PACKAGE / name for name in lock["class_sha256"]}
    for name, path in native_paths.items():
        if not path.is_file() or sha256(path) != lock["class_sha256"][name]:
            raise ValueError(f"frozen research class missing or changed: {path}")
    if sha256(stdlib) != lock["kotlin_stdlib_sha256"]:
        raise ValueError(f"Kotlin runtime differs from the frozen build: {stdlib}")

    digests = check_archives(archives)
    native_path = output / "lidar-replay.json"
    command = [sys.executable, "-B", str(TOOLS / "benchmark_stray_low_obstacles.py"),
               *map(str, archives.values()), *lock["native_options"], "--kotlin-stdlib", str(stdlib),
               "--output", str(native_path)]
    if args.jdk:
        command.extend(("--jdk", str(args.jdk)))
    subprocess.run(command, check=True)
    native = read_json(native_path)
    if native["classSha256"] != {name: lock["class_sha256"][name] for name in native["classSha256"]}:
        raise ValueError("research classes changed during LiDAR replay")
    if native["driverSha256"] != lock["repo_sha256"]["tool/research_capture/StrayLowObstacleBenchmark.java"]:
        raise ValueError("Java driver changed during LiDAR replay")

    manifest = {"scope": annotations["scope"], "split": annotations["split"], "methods": list(METHODS), "passes": []}
    support = {}
    journal_path = output / "journal.csv"
    with journal_path.open("w", encoding="utf-8", newline="") as stream:
        journal = csv.writer(stream)
        journal.writerow(("scene", "frame", "elapsed_ns", "method", "state"))
        for (scene, path), capture in zip(archives.items(), native["captures"], strict=True):
            if (capture["archive"], capture["archiveSha256"]) != (path.name, digests[scene]):
                raise ValueError(f"{scene}: archive identity changed between validation and replay")
            if annotations["passes"][scene]["end_ns"] > round(capture["captureDurationS"] * 1e9):
                raise ValueError(f"{scene}: end of the annotated window exceeds the recorded capture time")
            print(f"{scene}: computing camera, RGB-D and LiDAR decisions for {capture['frameCount']} frames", flush=True)
            support[scene] = write_pass(scene, path, capture, modules, journal)
            manifest["passes"].append({"id": scene, "archive": path.name, "archive_sha256": digests[scene]})

    check_frozen(lock, args.pilot_root)
    write_json(output / "manifest.json", manifest)
    write_json(output / "warning-support.json", {"passes": support})
    write_json(output / "review.template.json", {"passes": {scene: {} for scene in archives}})
    write_json(output / "annotations.json", annotations)
    write_json(output / "frozen.json", lock)
    write_json(output / "receipt.json", {
        "source_review": "pending",
        "python": sys.version.split()[0],
        "packages": {name: version(name) for name in ("ncnn", "numpy", "Pillow", "tensorflow")},
        "ffmpeg": subprocess.check_output(["ffmpeg", "-version"], text=True).splitlines()[0],
        "sha256": {name: sha256(output / name) for name in (
            "annotations.json", "frozen.json", "manifest.json", "journal.csv", "warning-support.json", "lidar-replay.json",
        )},
    })
    write_scores(output, manifest, annotations, journal_path, lock)


def score(args, output):
    receipt = read_json(args.run_dir / "receipt.json")
    for name, expected in receipt["sha256"].items():
        if sha256(args.run_dir / name) != expected:
            raise ValueError(f"saved replay input changed: {name}")
    annotation = read_json(args.run_dir / "annotations.json")
    lock = read_json(args.run_dir / "frozen.json")
    relative = Path(__file__).resolve().relative_to(REPO).as_posix()
    for name in (relative, "tool/research_capture/evaluate_obstacle_warnings.py"):
        if sha256(REPO / name) != lock["repo_sha256"][name]:
            raise ValueError(f"frozen scorer changed: {name}")
    review = read_json(args.review)
    write_scores(output, read_json(args.run_dir / "manifest.json"), annotation, args.run_dir / "journal.csv", lock, review)
    write_json(output / "receipt.json", {"replay": receipt["sha256"], "review_sha256": sha256(args.review)})
    write_json(output / "review.json", review)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    replay = commands.add_parser("replay", help="run the frozen methods and write provisional scores")
    replay.add_argument("captures", type=lambda value: Path(value).resolve())
    replay.add_argument("annotations", type=Path)
    replay.add_argument("--pilot-root", type=lambda value: Path(value).resolve(), required=True)
    replay.add_argument("--lock", type=Path, default=DEFAULT_LOCK)
    replay.add_argument("--jdk", type=lambda value: Path(value).resolve())
    replay.add_argument("--ffmpeg-bin", type=lambda value: Path(value).resolve())
    replay.add_argument("--output", type=Path, required=True)
    grading = commands.add_parser("score", help="score the saved replay with reviewed warning-source ranges")
    grading.add_argument("run_dir", type=Path)
    grading.add_argument("review", type=Path)
    grading.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    if output.exists():
        parser.error(f"output must be a new directory: {output}")
    try:
        output.parent.mkdir(parents=True, exist_ok=True)
        with TemporaryDirectory(dir=output.parent, prefix=".warning-pilot-") as temporary:
            staging = Path(temporary) / "result"
            staging.mkdir()
            (run if args.command == "replay" else score)(args, staging)
            staging.rename(output)
    except (AttributeError, BadZipFile, ImportError, KeyError, OSError, RuntimeError, TypeError,
            ValueError, subprocess.CalledProcessError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")
    print(output)


if __name__ == "__main__":
    main()

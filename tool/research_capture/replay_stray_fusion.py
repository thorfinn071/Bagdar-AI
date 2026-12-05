"""Compare paired RGB-plus-LiDAR decisions with and without a depth quality gate."""

import argparse
from collections import Counter
import csv
from hashlib import sha256
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory


METHODS = ("rgbd", "rgbd_quality")
JOURNAL_STATES = {"alert": "warning", "no_alert": "available", "unavailable": "unavailable"}
RGB_METHODS = ("yolo_midas", "yolo_midas_measured_height")
DEFAULT_MIN_DEPTH_FRACTION = 0.50


def unit_fraction(value):
    return type(value) in (int, float) and math.isfinite(value) and 0 <= value <= 1


def same_rgb_box(rgb, labelled_lidar, detections):
    # The existing labeler attaches the score and label of the YOLO box that
    # overlaps its depth support. Scores alone cannot disambiguate tied boxes.
    label, score = rgb.get("label"), rgb.get("yoloScore")
    return (bool(label) and score is not None and labelled_lidar.get("state") == "alert"
            and labelled_lidar.get("label") == label
            and labelled_lidar.get("yoloScore") == score
            and sum(item["label"] == label and item["score"] == score for item in detections) == 1)


def fuse(frame, rgb_method, min_depth_fraction):
    rgb, lidar = frame[rgb_method], frame["lidar"]
    rgb_state, lidar_state = rgb["state"], lidar["state"]
    if rgb_state not in JOURNAL_STATES or lidar_state not in JOURNAL_STATES:
        raise ValueError("Input contains an unknown warning state")
    coverage = lidar.get("projectedValidDepthFraction")
    if coverage is not None and not unit_fraction(coverage):
        raise ValueError("Projected valid depth fraction must be between zero and one")

    if lidar_state == "alert":
        labelled_lidar = frame.get("lidar_yolo", {})
        both = rgb_state == "alert"
        if both and same_rgb_box(rgb, labelled_lidar, frame.get("detections", ())):
            result = {**labelled_lidar, "evidenceSource": "rgb_and_lidar", "reason": "rgb_box_matches_lidar_support"}
        else:
            result = {**lidar, "evidenceSource": "lidar",
                      "reason": "unassociated_alerts_prefer_lidar" if both else "lidar_alert"}
    elif rgb_state == "alert":
        result = {**rgb, "evidenceSource": "rgb", "reason": "rgb_alert"}
    elif rgb_state == "no_alert" or lidar_state == "no_alert":
        result = {"state": "no_alert", "reason": "available_inputs_do_not_warn"}
    else:
        result = {"state": "unavailable", "reason": "both_inputs_unavailable"}

    gated = result.copy()
    if min_depth_fraction > 0 and result["state"] != "unavailable":
        if coverage is None:
            gated = {"state": "unavailable", "reason": "quality_depth_coverage_unknown"}
        elif coverage < min_depth_fraction:
            gated = {"state": "unavailable", "reason": "quality_depth_coverage_below_threshold"}
    return {
        "inputStates": {"rgb": rgb_state, "lidar": lidar_state},
        "inputReasons": {"rgb": rgb.get("reason"), "lidar": lidar.get("reason")},
        "projectedValidDepthFraction": coverage,
        "rgbd": result, "rgbd_quality": gated,
    }


def replay(report, rgb_method, min_depth_fraction):
    if not unit_fraction(min_depth_fraction):
        raise ValueError("Minimum depth fraction must be between zero and one")
    if rgb_method not in RGB_METHODS:
        raise ValueError("Unsupported RGB method")
    if not report["scenes"]:
        raise ValueError("Expected at least one replay scene")
    scenes = {}
    for name, scene in report["scenes"].items():
        frames = scene["frames"]
        if not frames or len(frames) != scene["frameCount"]:
            raise ValueError(f"{name}: frame count mismatch")
        previous_ns = -1
        paired = []
        for index, frame in enumerate(frames):
            elapsed = frame["elapsedCaptureS"]
            if not math.isfinite(elapsed) or elapsed < 0:
                raise ValueError(f"{name}/{index}: invalid capture time")
            elapsed_ns = round(elapsed * 1_000_000_000)
            if frame["frame"] != index or elapsed_ns <= previous_ns:
                raise ValueError(f"{name}/{index}: frame indices or capture times are out of order")
            previous_ns = elapsed_ns
            paired.append({"frame": index, "elapsedNs": elapsed_ns, **fuse(frame, rgb_method, min_depth_fraction)})

        scenes[name] = {
            "archive": scene["archive"], "archiveSha256": scene["archiveSha256"], "frameCount": len(paired),
            "stateCounts": {method: dict(Counter(row[method]["state"] for row in paired)) for method in METHODS},
            "warningSources": dict(Counter(row["rgbd"]["evidenceSource"]
                                           for row in paired if row["rgbd"]["state"] == "alert")),
            "withheldWarningSources": dict(Counter(row["rgbd"]["evidenceSource"] for row in paired
                if row["rgbd"]["state"] == "alert" and row["rgbd_quality"]["state"] == "unavailable")),
            "frames": paired,
        }
    return scenes


def write_journal(path, scenes):
    with path.open("x", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("scene", "frame", "elapsed_ns", "method", "state", "reason",
                         "evidence_source", "projected_valid_depth_fraction"))
        # A model label is not an independently annotated target identity.
        for name, scene in scenes.items():
            for frame in scene["frames"]:
                for method in METHODS:
                    result = frame[method]
                    writer.writerow((name, frame["frame"], frame["elapsedNs"], method,
                                     JOURNAL_STATES[result["state"]], result["reason"],
                                     result.get("evidenceSource"), frame["projectedValidDepthFraction"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="report.json from the Stray warning replay")
    parser.add_argument("--rgb-method", choices=RGB_METHODS, default=RGB_METHODS[0])
    parser.add_argument("--min-depth-fraction", type=float, default=DEFAULT_MIN_DEPTH_FRACTION,
                        help="minimum projected high-confidence depth coverage; zero disables the gate")
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.output_dir.exists():
        parser.error("--output-dir must be a new directory")
    try:
        source = args.report.read_bytes()
        input_report = json.loads(source)
        scenes = replay(input_report, args.rgb_method, args.min_depth_fraction)
        report = {
            "schemaVersion": 1, "sourceReportSha256": sha256(source).hexdigest(),
            "fusionToolSha256": sha256(Path(__file__).read_bytes()).hexdigest(),
            "rgbMethod": args.rgb_method, "rgbGeometry": "uses recorded camera pose",
            "minProjectedValidDepthFraction": args.min_depth_fraction,
            "methods": METHODS, "scenes": scenes,
        }
        with TemporaryDirectory(dir=args.output_dir.parent, prefix=".stray-fusion-") as temporary:
            output = Path(temporary) / "result"
            output.mkdir()
            (output / "report.json").write_text(json.dumps(report, indent=2, allow_nan=False) + "\n",
                                                encoding="utf-8")
            write_journal(output / "decisions.csv", scenes)
            output.rename(args.output_dir.resolve())
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.exit(2, f"Fusion replay failed: {error}\n")
    print(f"Compared {len(scenes)} scenes with {sum(scene['frameCount'] for scene in scenes.values())} frames")


if __name__ == "__main__":
    main()

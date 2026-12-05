"""Score offline obstacle-warning logs against separately supplied pass annotations."""

import argparse
import csv
from dataclasses import asdict, dataclass
import json
from pathlib import Path


WARNING = "warning"
AVAILABLE = "available"
UNAVAILABLE = "unavailable"
HEADING_STATES = {
    "OBSTACLE": WARNING,
    "NO_OBSERVATION": AVAILABLE,
    "UNAVAILABLE": UNAVAILABLE,
}
HEADING_METHODS = {"lidar_camera": "camera_state", "lidar_motion": "motion_state"}
NS_PER_MS = 1_000_000
NS_PER_SECOND = 1_000_000_000
NS_PER_MINUTE = 60_000_000_000


@dataclass(frozen=True)
class Decision:
    frame: int
    time_ns: int
    state: str
    source_id: str | None = None


@dataclass(frozen=True)
class ContactTiming:
    """Floor marks measured from the target's near face and the required time before contact."""

    start_distance_m: float
    control_distance_m: float
    min_time_to_contact_ms: int

    def __post_init__(self):
        values = (self.start_distance_m, self.control_distance_m)
        if any(isinstance(value, bool) or not isinstance(value, (int, float)) for value in values):
            raise ValueError("mark distances must be numbers")
        if not self.start_distance_m > self.control_distance_m > 0:
            raise ValueError("expected start_distance_m > control_distance_m > 0")
        if type(self.min_time_to_contact_ms) is not int or self.min_time_to_contact_ms <= 0:
            raise ValueError("min_time_to_contact_ms must be a positive integer")

    def time_to_contact_ns(self, warning_ns, start_ns, control_ns):
        """Time left at the warning if the approach pace between the two marks continued to the target.

        The pace is measured from independently annotated crossings, not from algorithm output. The
        stretch after the control mark is extrapolated at that pace, because a slowdown before the
        stop line reflects the recording protocol rather than a person walking on unaware.
        """
        approach_ns = control_ns - start_ns
        if approach_ns <= 0:
            return None
        remaining_ns = round(
            approach_ns * self.control_distance_m / (self.start_distance_m - self.control_distance_m)
        )
        return control_ns - warning_ns + remaining_ns

    def approach_speed_mps(self, start_ns, control_ns):
        approach_ns = control_ns - start_ns
        if approach_ns <= 0:
            return None
        return (self.start_distance_m - self.control_distance_m) * NS_PER_SECOND / approach_ns


def read_journal(path, pass_ids):
    """Read a normalized CSV or a Stray heading comparison with both LiDAR methods."""
    with path.open(encoding="utf-8-sig", newline="") as stream:
        reader = csv.DictReader(stream)
        columns = set(reader.fieldnames or ())
        base_columns = {"scene", "frame", "elapsed_ns"}
        heading = base_columns.union(HEADING_METHODS.values()) <= columns
        normalized = base_columns.union({"method", "state"}) <= columns
        if not (heading or normalized):
            raise ValueError("unrecognized journal columns")
        methods = set(HEADING_METHODS) if heading else set()
        decisions = {}
        for line_number, row in enumerate(reader, 2):
            scene = row["scene"]
            if scene not in pass_ids:
                continue
            try:
                if heading:
                    entries = [
                        (method, HEADING_STATES[row[column]], None)
                        for method, column in HEADING_METHODS.items()
                    ]
                else:
                    entries = [(row["method"], row["state"], row.get("source_id") or None)]
                frame = int(row["frame"])
                time_ns = int(row["elapsed_ns"])
                if frame < 0 or time_ns < 0:
                    raise ValueError("negative frame index or capture time")
                for method, state, source_id in entries:
                    if not method or state not in HEADING_STATES.values():
                        raise ValueError(f"invalid method or state: {method!r}, {state!r}")
                    if source_id is not None and state != WARNING:
                        raise ValueError("source_id is only valid on warning rows")
                    series = decisions.setdefault((method, scene), [])
                    if series and (frame <= series[-1].frame or time_ns <= series[-1].time_ns):
                        raise ValueError(f"{method}/{scene}: duplicate or out-of-order frame/time")
                    series.append(Decision(frame, time_ns, state, source_id))
                    methods.add(method)
            except (KeyError, TypeError, ValueError) as error:
                raise ValueError(f"{path}:{line_number}: {error}") from error
    if not decisions:
        raise ValueError("no journal rows found for the selected passes")
    return sorted(methods), decisions


def validate_pass(scene, annotation, methods):
    start = annotation["start_ns"]
    end = annotation["end_ns"]
    control = annotation.get("control_ns")
    target = annotation["target_id"]
    if type(start) is not int or type(end) is not int or not 0 <= start < end:
        raise ValueError(f"{scene}: expected an increasing nonnegative window in nanoseconds")
    if target is not None and (not isinstance(target, str) or not target):
        raise ValueError(f"{scene}: target_id must be a nonempty string or null")
    if control is not None and (not target or type(control) is not int or not start <= control <= end):
        raise ValueError(f"{scene}: control_ns requires a target and must fall within the window")
    group = annotation.get("group")
    if group is not None and (not isinstance(group, str) or not group):
        raise ValueError(f"{scene}: group must be a nonempty string or absent")
    for method, ranges in annotation.get("support_review", {}).items():
        if method not in methods:
            raise ValueError(f"{scene}: unknown review method {method!r}")
        previous = -1
        for review in ranges:
            first, last = review["first_frame"], review["last_frame"]
            source = review["source_id"]
            if (type(first) is not int or type(last) is not int or not previous < first <= last
                    or not isinstance(source, str) or not source):
                raise ValueError(f"{scene}: expected ordered, disjoint frame ranges with a source_id")
            previous = last


def warning_source(decision, reviews):
    # A review can associate legacy returns with an independently annotated object.
    for review in reviews:
        if review["first_frame"] <= decision.frame <= review["last_frame"]:
            return review["source_id"]
    return decision.source_id


def add_warning(episodes, start, end, source, merge_gap):
    previous = episodes[-1] if episodes else None
    # Unknown sources can form a contiguous unresolved episode.
    allowed_gap = merge_gap if source is not None else 0
    if previous and previous["source_id"] == source and start - previous["end_ns"] <= allowed_gap:
        previous["end_ns"] = end
    else:
        episodes.append({"start_ns": start, "end_ns": end, "source_id": source})


def contact_fields(contact, start, control, first):
    """Time-to-contact timeliness for a positive pass with an annotated control crossing."""
    if contact is None or control is None:
        return {}
    speed = contact.approach_speed_mps(start, control)
    if speed is None:
        return {"approach_speed_mps": None, "time_to_contact_ns": None, "warning_distance_m": None,
                "warning_active_at_window_start": None, "contact_timely": None}
    ttc = None if first is None else contact.time_to_contact_ns(first, start, control)
    return {
        "approach_speed_mps": speed,
        "time_to_contact_ns": ttc,
        "warning_distance_m": None if ttc is None else speed * ttc / NS_PER_SECOND,
        # The window starts at the first mark, so an earlier warning is clipped and its margin is a lower bound.
        "warning_active_at_window_start": None if first is None else first == start,
        "contact_timely": ttc is not None and ttc >= contact.min_time_to_contact_ms * NS_PER_MS,
    }


def score_pass(series, annotation, method, max_state, merge_gap, contact=None):
    start, end = annotation["start_ns"], annotation["end_ns"]
    control = annotation.get("control_ns")
    target = annotation["target_id"]
    reviews = annotation.get("support_review", {}).get(method, [])
    covered = explicit_unavailable = skipped_frames = 0
    episodes = []
    last_target_end = None
    target_gaps = []
    for i, decision in enumerate(series):
        if decision.time_ns >= end:
            break
        next_decision = series[i + 1] if i + 1 < len(series) else None
        next_time = next_decision.time_ns if next_decision else end
        if next_decision and next_time > start:
            skipped_frames += next_decision.frame - decision.frame - 1
        left = max(start, decision.time_ns)
        right = min(end, next_time, decision.time_ns + max_state)
        if right <= left:
            continue
        if decision.state == UNAVAILABLE:
            explicit_unavailable += right - left
            continue
        covered += right - left
        if decision.state == WARNING:
            source = warning_source(decision, reviews)
            add_warning(episodes, left, right, source, merge_gap)
            if target is not None and source == target:
                if last_target_end is not None and left > last_target_end:
                    target_gaps.append(left - last_target_end)
                last_target_end = right

    continuity = None
    if last_target_end is not None:
        trailing_gap = end - last_target_end
        if trailing_gap:
            target_gaps.append(trailing_gap)
        continuity = {
            "gap_count": len(target_gaps),
            "total_gap_ns": sum(target_gaps),
            "longest_gap_ns": max(target_gaps, default=0),
            "trailing_gap_ns": trailing_gap,
        }

    for episode in episodes:
        source = episode["source_id"]
        if target is None:
            episode["match"] = "false_alarm"
        elif source is None:
            episode["match"] = "unverified"
        else:
            episode["match"] = "target" if source == target else "wrong_target"
    first = next((episode["start_ns"] for episode in episodes if episode["match"] == "target"), None)
    duration = end - start
    timely = None if control is None else first is not None and first <= control
    return {
        "group": annotation.get("group"),
        "target_id": target,
        "control_ns": control,
        "start_ns": start,
        "end_ns": end,
        "duration_ns": duration,
        "has_journal_rows": bool(series),
        "covered_ns": covered,
        "coverage": covered / duration,
        "unavailable_ns": duration - covered,
        "explicit_unavailable_ns": explicit_unavailable,
        "unlogged_ns": duration - covered - explicit_unavailable,
        "skipped_frame_indices": skipped_frames,
        "first_target_warning_ns": first,
        "target_warning_continuity": continuity,
        "lead_time_ns": control - first if control is not None and first is not None else None,
        "timely": timely,
        **contact_fields(contact, start, control, first),
        "episodes": episodes,
    }


def summarize(passes):
    controls = [row for row in passes if row["target_id"] is None]
    positives = [row for row in passes if row["target_id"] is not None]
    control_duration = sum(row["duration_ns"] for row in controls)
    eligible = [row for row in positives if row["control_ns"] is not None]
    false_alarms = sum(len(row["episodes"]) for row in controls)
    timely = sum(row["timely"] for row in eligible)
    duration = sum(row["duration_ns"] for row in passes)
    covered = sum(row["covered_ns"] for row in passes)
    contact = {}
    if any("contact_timely" in row for row in eligible):
        # Passes with a degenerate approach interval stay in the denominator as not timely.
        contact_timely = sum(bool(row["contact_timely"]) for row in eligible)
        speeds = [row["approach_speed_mps"] for row in eligible if row["approach_speed_mps"] is not None]
        contact = {
            "contact_timely_detections": contact_timely,
            "contact_timely_detection_rate": contact_timely / len(eligible),
            "approach_speed_mps_min": min(speeds, default=None),
            "approach_speed_mps_max": max(speeds, default=None),
        }
    return {
        "control_passes": len(controls),
        "control_duration_ns": control_duration,
        "false_alarm_episodes": false_alarms,
        "false_alarms_per_minute": false_alarms * NS_PER_MINUTE / control_duration if control_duration else None,
        "positive_passes": len(positives),
        "positive_passes_without_control_time": len(positives) - len(eligible),
        "timeliness_denominator": len(eligible),
        "timely_detections": timely,
        "timely_detection_rate": timely / len(eligible) if eligible else None,
        **contact,
        "wrong_target_episodes": sum(
            episode["match"] == "wrong_target" for row in positives for episode in row["episodes"]
        ),
        "unverified_positive_episodes": sum(
            episode["match"] == "unverified" for row in positives for episode in row["episodes"]
        ),
        "passes_without_journal_rows": sum(not row["has_journal_rows"] for row in passes),
        "duration_ns": duration,
        "covered_ns": covered,
        "unavailable_ns": duration - covered,
        "coverage": covered / duration,
    }


def evaluate(manifest, annotations, journal_path, max_state_ms, merge_gap_ms, contact=None):
    passes = manifest["passes"]
    by_scene = annotations["passes"]
    ids = [entry["id"] for entry in passes]
    if (not ids or any(not isinstance(scene, str) or not scene for scene in ids)
            or len(set(ids)) != len(ids) or set(ids) != set(by_scene)):
        raise ValueError("manifest and annotations must name the same nonempty set of unique passes")
    if max_state_ms <= 0 or merge_gap_ms < 0:
        raise ValueError("max_state_ms must be positive and merge_gap_ms must be nonnegative")
    declared_methods = manifest.get("methods")
    if declared_methods is not None and (
        not isinstance(declared_methods, list)
        or not declared_methods
        or any(not isinstance(method, str) or not method for method in declared_methods)
        or len(set(declared_methods)) != len(declared_methods)
    ):
        raise ValueError("manifest methods must be a nonempty list of unique method names")
    methods, journal = read_journal(journal_path, set(ids))
    if declared_methods is not None:
        unexpected = set(methods).difference(declared_methods)
        if unexpected:
            raise ValueError(f"journal contains undeclared methods: {', '.join(sorted(unexpected))}")
        methods = sorted(declared_methods)
    for scene in ids:
        validate_pass(scene, by_scene[scene], methods)
    results = {}
    for method in methods:
        per_pass = {}
        for scene in ids:
            per_pass[scene] = score_pass(
                journal.get((method, scene), []), by_scene[scene], method,
                max_state_ms * NS_PER_MS, merge_gap_ms * NS_PER_MS, contact,
            )
        summary = summarize(per_pass.values())
        groups = sorted({row["group"] for row in per_pass.values() if row["group"] is not None})
        if groups:
            # Short approach windows and long free walks answer different questions, so each keeps its own rates.
            summary["groups"] = {
                group: summarize([row for row in per_pass.values() if row["group"] == group]) for group in groups
            }
        results[method] = {"passes": per_pass, "summary": summary}
    report = {
        "manifest": manifest,
        "max_state_ms": max_state_ms,
        "merge_gap_ms": merge_gap_ms,
    }
    if contact is not None:
        report["contact_timing"] = asdict(contact)
    report["methods"] = results
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("annotations", type=Path)
    parser.add_argument("journal", type=Path)
    parser.add_argument("--max-state-ms", type=int, required=True)
    parser.add_argument("--merge-gap-ms", type=int, required=True)
    parser.add_argument("--min-time-to-contact-ms", type=int,
                        help="also score time-to-contact timeliness with this required margin")
    parser.add_argument("--start-distance-m", type=float, default=2.00,
                        help="distance of the window-start mark from the target near face")
    parser.add_argument("--control-distance-m", type=float, default=1.50,
                        help="distance of the control mark from the target near face")
    args = parser.parse_args()
    try:
        contact = None
        if args.min_time_to_contact_ms is not None:
            contact = ContactTiming(args.start_distance_m, args.control_distance_m, args.min_time_to_contact_ms)
        report = evaluate(
            json.loads(args.manifest.read_text(encoding="utf-8-sig")),
            json.loads(args.annotations.read_text(encoding="utf-8-sig")),
            args.journal, args.max_state_ms, args.merge_gap_ms, contact,
        )
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")
    print(json.dumps(report, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()

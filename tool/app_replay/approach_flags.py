"""How often the tracker flags a static object as approaching on the dev walks (audit finding H-07).

Every object in the 41 dev walks stands still, so every approach flag in the replay is false. This
reads the app replay log (replay.jsonl, written with the IMU sidecars of export_imu.py) and counts
the flags of six trackers that saw the same detections:

- `app`: the app's tracker as it is (fixed 1.8x threshold boost while walking);
- `imu`: the H-07 prototype, Tracker.egoMotion from EgoMotionEstimator on the recorded
  accelerometer and gyroscope, and the pitch of an OrientationService fed the recorded
  accelerometer. Only what a phone knows live;
- `true`: the same, with the odometry speed instead of the IMU speed bound. An oracle for
  scoring: it shows how much is left once the speed is exact. The app cannot do this;
- `edge`, `imu_edge`, `true_edge`: the three above with Tracker.ignoreSideCutGrowth, which takes
  no growth evidence from a box that touched a side edge of the frame within its size window.
  `edge` needs only the box coordinates.

The cost of the side-cut rule on these walks is counted as the track frames whose size window
holds a side-cut box: the rule takes no growth evidence from them. The heading change the
gyroscope saw over the previous second (EgoMotionEstimator.headingChangeDeg) is reported for the
app tracker's candidates, to show whether the phone was turning.

Two flags feed AlertManager._handleApproaching: `approaching` (vehicles, person, dog, cat) and
`dynamic` (any label). A flag is counted as a **candidate** when it passes that method's own
gates: an approaching track needs confidence >= 0.5 and no distance or one within 15 m; a dynamic
track needs confidence >= 0.45 and a distance in (0, 8] m; neither is spoken while the track is
`very close` (the close-range warning covers that). Rows are split by the replay's walking flag
(recorded speed over the last second above 0.3 m/s).

    python -B tool/app_replay/approach_flags.py   # writes output/app-replay/approach-flags/

Software replay of dev walks only. Not a phone result.
"""

import argparse
from collections import defaultdict
import json
from pathlib import Path

from walk_geometry import REPO

DEFAULT_LOG = REPO / "output" / "app-replay" / "replay.jsonl"
DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "approach-flags"
LOG_FORMAT = "bagdar-app-replay-log-v1"
TRACKERS = ("app", "imu", "true", "edge", "imu_edge", "true_edge")
# Trackers that use Tracker.egoMotion, so the logged static growth bound applies to them.
EGO_TRACKERS = ("imu", "true", "imu_edge", "true_edge")
KINDS = ("empty", "beside", "ahead")
MOTIONS = ("walking", "standing")
# _handleApproaching candidates carry no track id, so AlertManager._submitObjectWinner names them
# by category: action id "object-<us>-approachingVehicle:<side>".
APPROACH_SOURCE = "-approachingVehicle:"

# AlertManager._handleApproaching (lib/camera/alert_manager.dart) and lib/models/constants.dart.
MIN_ALERT_CONF = 0.50  # kMinAlertConf
LABEL_THREAT_MAX_M = 15.0  # kApproachingLabelThreatMaxDistM
KINEMATIC_MIN_CONF = 0.45
KINEMATIC_MAX_M = 8.0


def flags_of(track, tracker):
    """(approaching, dynamic) of one tracker for a logged app track, or None if it has no such track."""
    if tracker == "app":
        return track["approaching"], track["dynamic"]
    shadow = track.get("shadow")
    if shadow is None:
        raise ValueError("the log has no H-07 shadow")
    if tracker not in shadow:
        raise ValueError(f"the log has no `{tracker}` shadow tracker; rerun the replay")
    pair = shadow[tracker]
    return None if pair is None else (pair[0], pair[1])


def candidate(track, approaching, dynamic):
    """Would AlertManager._handleApproaching consider this track? (before cooldown and ranking)"""
    if track["dist"] == "very close":
        return False
    dist_m = track["dist_m"]
    if approaching:
        return track["conf"] >= MIN_ALERT_CONF and (dist_m <= 0 or dist_m <= LABEL_THREAT_MAX_M)
    return dynamic and track["conf"] >= KINEMATIC_MIN_CONF and 0 < dist_m <= KINEMATIC_MAX_M


def read_log(path):
    """(run header, {walk id: {"header": ..., "frames": [camera_frame...], "dispatch": [...]}})."""
    run, walks = None, {}
    with Path(path).open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            event = json.loads(line)
            kind = event["type"]
            if kind == "run":
                if run is not None or event.get("format") != LOG_FORMAT:
                    raise SystemExit(f"{path}:{number}: expected one {LOG_FORMAT} run header")
                run = event
            elif kind == "walk":
                if event.get("imu") is None:
                    raise SystemExit(f"{path}: {event['walk']} was replayed without its IMU sidecar; run "
                                     "tool/app_replay/export_imu.py, then the replay")
                walks[event["walk"]] = {"header": event, "frames": [], "dispatch": [], "trace": []}
            elif kind == "camera_frame":
                walks[event["walk"]]["frames"].append(event)
            elif kind in ("dispatch", "trace"):
                walks[event["walk"]][kind].append(event)
    if run is None:
        raise SystemExit(f"{path} is empty")
    return run, walks


def _new_group():
    return {
        "frames": 0, "track_frames": 0, "side_cut_track_frames": 0, "duration_us": 0, "walks": set(),
        **{tracker: {"approaching": 0, "dynamic": 0, "either": 0, "candidate": 0, "candidate_frames": 0,
                     "candidate_onsets": 0, "walks_with_candidate": set(), "fallback": 0}
           for tracker in TRACKERS},
    }


def score(walks):
    """Per (kind, motion) group counts, and per walk rows."""
    groups = defaultdict(_new_group)
    speed = {"frames": 0, "below_true": 0, "ratios": [], "still_frames": 0, "still_true_max": 0.0}
    # Heading change (degrees over the previous second) on every frame, and on frames where the
    # app tracker has a candidate, split by whether a candidate box is side-cut.
    turn = {"frames": [], "side_cut_candidates": [], "other_candidates": []}
    rows = []
    for walk_id, walk in sorted(walks.items()):
        kind = walk["header"]["kind"]
        frames = walk["frames"]
        previous = {tracker: set() for tracker in TRACKERS}
        walk_row = {"walk": walk_id, "kind": kind, **{f"{t}_candidate_frames": 0 for t in TRACKERS},
                    "approach_admissions": sum(1 for e in walk.get("trace", [])
                                               if e["stream"] == "object_sim" and e["event"] == "admitted"
                                               and APPROACH_SOURCE in e["action_id"]),
                    "approach_dispatches": sum(1 for d in walk["dispatch"]
                                               if d["stream"] == "object_sim" and APPROACH_SOURCE in d["action_id"])}
        for index, frame in enumerate(frames):
            motion = "walking" if frame["walking"] else "standing"
            group = groups[(kind, motion)]
            group["frames"] += 1
            group["walks"].add(walk_id)
            if index + 1 < len(frames):
                group["duration_us"] += frames[index + 1]["t_us"] - frame["t_us"]
            ego = frame.get("ego") or {}
            if ego.get("speed_high") is not None and ego.get("true_speed") is not None:
                if ego["speed_high"] == 0:
                    # A still phone gets no allowance (today's standing rule), not a bound.
                    speed["still_frames"] += 1
                    speed["still_true_max"] = max(speed["still_true_max"], ego["true_speed"])
                else:
                    speed["frames"] += 1
                    speed["below_true"] += ego["speed_high"] < ego["true_speed"]
                    if ego["true_speed"] > 0.3:
                        speed["ratios"].append(ego["speed_high"] / ego["true_speed"])
            group["track_frames"] += len(frame["tracks"])
            group["side_cut_track_frames"] += sum(1 for t in frame["tracks"] if t["shadow"].get("side_cut"))
            heading = ego.get("turn_1s")
            if heading is not None:
                turn["frames"].append(heading)
            for tracker in TRACKERS:
                counts = group[tracker]
                now = set()
                for track in frame["tracks"]:
                    flags = flags_of(track, tracker)
                    if flags is None:
                        continue
                    approaching, dynamic = flags
                    counts["approaching"] += approaching
                    counts["dynamic"] += dynamic
                    counts["either"] += approaching or dynamic
                    if candidate(track, approaching, dynamic):
                        counts["candidate"] += 1
                        now.add(track["id"])
                        if tracker in EGO_TRACKERS and track["shadow"]["static_rate"] is None:
                            counts["fallback"] += 1
                if tracker == "app" and now and heading is not None:
                    side_cut = any(t["id"] in now and t["shadow"].get("side_cut") for t in frame["tracks"])
                    turn["side_cut_candidates" if side_cut else "other_candidates"].append(heading)
                if now:
                    counts["candidate_frames"] += 1
                    counts["walks_with_candidate"].add(walk_id)
                    walk_row[f"{tracker}_candidate_frames"] += 1
                counts["candidate_onsets"] += len(now - previous[tracker])
                previous[tracker] = now
        rows.append(walk_row)
    return groups, speed, rows, turn


def _percentile(values, p):
    values = sorted(values)
    return round(values[min(len(values) - 1, int(p * len(values)))], 2) if values else None


def summarise(groups, speed, turn):
    out = {"groups": [], "speed_bound": None, "heading_change_1s": {
        "frames": len(turn["frames"]),
        "all_frames": {f"p{int(p * 100)}": _percentile(turn["frames"], p) for p in (0.5, 0.9, 0.95, 0.99)},
        **{key: {"frames": len(turn[key]), "values": sorted(round(v, 1) for v in turn[key])}
           for key in ("side_cut_candidates", "other_candidates")},
    }}
    for kind in KINDS:
        for motion in MOTIONS:
            group = groups.get((kind, motion))
            if group is None:
                continue
            minutes = group["duration_us"] / 60e6
            entry = {"kind": kind, "motion": motion, "walks": len(group["walks"]), "frames": group["frames"],
                     "minutes": round(minutes, 2), "track_frames": group["track_frames"],
                     "side_cut_track_frames": group["side_cut_track_frames"]}
            for tracker in TRACKERS:
                c = group[tracker]
                entry[tracker] = {
                    "approaching": c["approaching"], "dynamic": c["dynamic"], "either": c["either"],
                    "candidate_track_frames": c["candidate"],
                    "candidate_frames": c["candidate_frames"],
                    "candidate_frame_share": round(c["candidate_frames"] / group["frames"], 4) if group["frames"] else None,
                    "candidate_onsets_per_minute": round(c["candidate_onsets"] / minutes, 2) if minutes else None,
                    "walks_with_candidate": len(c["walks_with_candidate"]),
                    "candidates_without_floor_depth": c["fallback"] if tracker in EGO_TRACKERS else None,
                }
            out["groups"].append(entry)
    ratios = sorted(speed["ratios"])
    if speed["frames"] or speed["still_frames"]:
        def pct(p):
            return round(ratios[min(len(ratios) - 1, int(p * len(ratios)))], 2) if ratios else None
        out["speed_bound"] = {"frames": speed["frames"], "below_true_speed": speed["below_true"],
                              "ratio_while_walking": {"p5": pct(0.05), "p50": pct(0.5), "p95": pct(0.95)},
                              "still_frames": speed["still_frames"],
                              "still_true_speed_max": round(speed["still_true_max"], 3)}
    return out


def markdown(run, summary, rows):
    header = " | ".join(TRACKERS)
    rule = " | ".join("---" for _ in TRACKERS)
    lines = [
        "# Approach flags on static objects (H-07)",
        "",
        f"Run `{run['commit'][:7]}`" + (" with uncommitted `lib/` changes" if run.get("lib_changes") else "") + ". "
        "Software replay of the 41 dev walks; every object stands still, so every flag is false. Not a phone result.",
        "",
        "Candidate = a flag `AlertManager._handleApproaching` would consider (its confidence and distance gates, "
        "not `very close`). Cells: share of camera frames with at least one candidate (frames). Side-cut = track "
        "frames whose size window holds a box touching a side edge: the `*edge` trackers take no growth "
        "evidence from them.",
        "",
        f"| Walks | Motion | Frames | Min | Track frames | Side-cut | {header} |",
        f"| --- | --- | --- | --- | --- | --- | {rule} |",
    ]
    for g in summary["groups"]:
        lines.append(
            f"| {g['kind']} ({g['walks']}) | {g['motion']} | {g['frames']} | {g['minutes']} | {g['track_frames']} "
            f"| {g['side_cut_track_frames']} | "
            + " | ".join(f"{g[t]['candidate_frame_share']:.1%} ({g[t]['candidate_frames']})" for t in TRACKERS) + " |")
    lines += ["", "Candidate onsets per minute (a track's candidate flag switching on).", "",
              f"| Walks | Motion | {header} |", f"| --- | --- | {rule} |"]
    for g in summary["groups"]:
        lines.append(f"| {g['kind']} | {g['motion']} | "
                     + " | ".join(str(g[t]["candidate_onsets_per_minute"]) for t in TRACKERS) + " |")
    lines += ["", "Raw flags (track frames): approaching / dynamic, before the gates.", "",
              f"| Walks | Motion | {header} |", f"| --- | --- | {rule} |"]
    for g in summary["groups"]:
        lines.append(f"| {g['kind']} | {g['motion']} | "
                     + " | ".join(f"{g[t]['approaching']} / {g[t]['dynamic']}" for t in TRACKERS) + " |")
    fallback = {t: sum(g[t]["candidates_without_floor_depth"] for g in summary["groups"]) for t in EGO_TRACKERS}
    lines += ["", "Candidates without a floor depth (the fixed walking boost applied): "
              + ", ".join(f"{t} {n}" for t, n in fallback.items()) + "."]
    bound = summary["speed_bound"]
    if bound:
        lines += ["", f"IMU speed bound on frames it judged moving: below the odometry speed on "
                      f"{bound['below_true_speed']} of {bound['frames']}; bound / true speed while walking: "
                      f"p5 {bound['ratio_while_walking']['p5']}, p50 {bound['ratio_while_walking']['p50']}, "
                      f"p95 {bound['ratio_while_walking']['p95']}. Judged still (no allowance): "
                      f"{bound['still_frames']} frames, odometry speed up to {bound['still_true_speed_max']} m/s."]
    heading = summary["heading_change_1s"]
    if heading["frames"]:
        lines += ["", f"Heading change over the previous second (gyroscope about gravity), degrees. All "
                      f"{heading['frames']} frames: " + ", ".join(f"{k} {v}" for k, v in heading["all_frames"].items())
                  + f". App candidate frames with a side-cut box ({heading['side_cut_candidates']['frames']}): "
                  f"{heading['side_cut_candidates']['values']}. Other app candidate frames "
                  f"({heading['other_candidates']['frames']}): {heading['other_candidates']['values']}."]
    admitted = sum(r["approach_admissions"] for r in rows)
    dispatched = sum(r["approach_dispatches"] for r in rows)
    lines += ["", f"App tracker, `object_sim` stream: approach warnings that reached the arbiter: {admitted}; "
                  f"dispatched: {dispatched} (action ids naming `approachingVehicle`).",
              "", f"| Walk | Kind | {header} |", f"| --- | --- | {rule} |"]
    for r in rows:
        if any(r[f"{t}_candidate_frames"] for t in TRACKERS):
            lines.append(f"| `{r['walk']}` | {r['kind']} | "
                         + " | ".join(str(r[f"{t}_candidate_frames"]) for t in TRACKERS) + " |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--log", type=Path, default=DEFAULT_LOG)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    run, walks = read_log(args.log)
    if not walks:
        raise SystemExit(f"{args.log}: no walks")
    groups, speed, rows, turn = score(walks)
    summary = summarise(groups, speed, turn)
    summary["run"] = {"commit": run["commit"], "lib_changes": run.get("lib_changes"), "walks": len(walks)}
    args.output.mkdir(parents=True, exist_ok=True)
    report = markdown(run, summary, rows)
    (args.output / "report.md").write_text(report, encoding="utf-8")
    (args.output / "summary.json").write_text(json.dumps(summary, indent=1), encoding="utf-8")
    (args.output / "walks.json").write_text(json.dumps(rows, indent=1), encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()

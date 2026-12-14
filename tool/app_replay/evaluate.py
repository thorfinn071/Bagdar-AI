"""Score an app replay log: how often the app warned, about what, and whether in time.

Reads the JSONL log written by tool/app_replay/app_replay_test.dart and the walk list
(walks.json) and writes, into --output (default output/app-replay/report):

- summary.json: every number below, per stream and per warning type;
- walks.csv: one row per walk and stream;
- report.md: the same as a short report.

A warning is one delivered feedback command (the `dispatch` events): speech with its earcon and
vibration counts once. Streams are kept apart:

- `live`: what the Core app says on a phone today (depth hazards and the low-obstacle check);
- `object_sim`: YOLO object warnings, which only simulation builds speak.

Per walk kind:

- empty: warnings per minute; every one is a false warning. An empty walk that walks.json marks
  with `real_hazard` (corridor_03's window railing) is reported on its own instead.
- beside: walks with any warning. The object is beside the path, so a warning is a false one.
- ahead: a walk is caught when a warning comes while the object is CAUGHT_WITHIN_M or closer; the
  distance at the first such warning is reported. Warnings while it is farther away are counted as
  early (often walls at corridor turns).

Raw alert frames are also counted as episodes (alert frames less than EPISODE_GAP_US apart join),
before the arbiter, to compare with the 2026-12-08 camera-gap numbers
(output/camera-gap-2026-12-08/results.md).

    python -B tool/app_replay/evaluate.py [--log output/app-replay/replay.jsonl] [--partial]

With --check the run is also compared with the committed baseline (tool/app_replay/baseline.json,
see baseline.py) and the exit code is 1 on any regression or change of the live warnings.
--update-baseline rewrites that file from this run; it refuses when the live stream got worse
unless --accept-regressions is given, which records the accepted regressions in the file.
"""

import argparse
from collections import Counter, defaultdict
import csv
import json
from pathlib import Path
from statistics import median

import baseline as baseline_check
from walk_geometry import HERE, REPO, read_walks

DEFAULT_LOG = REPO / "output" / "app-replay" / "replay.jsonl"
DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "report"
DEFAULT_BASELINE = HERE / "baseline.json"
LOG_FORMAT = "bagdar-app-replay-log-v1"
STREAMS = ("live", "object_sim")
CAUGHT_WITHIN_M = 2.5
EPISODE_GAP_US = 500_000
LEAD_THRESHOLDS_M = (1.0, 1.5)


class Walk:
    """Everything the log says about one walk."""

    def __init__(self, header):
        self.id = header["walk"]
        self.kind = header["kind"]
        self.sha256 = header["sha256"]
        self.models = header["models"]
        self.inputs = header.get("inputs")
        self.duration_us = header["last_t_us"] - header["first_t_us"]
        self.frames = []  # (t_us, target_m, walking)
        self.depth_frames = []
        self.dispatches = defaultdict(list)
        self.outputs = defaultdict(Counter)

    def target_at(self, t_us):
        """Distance to the object at the latest camera frame at or before t_us."""
        found = None
        for t, target, _ in self.frames:
            if t > t_us:
                break
            found = target
        return found


def read_log(path):
    run, walks = None, {}
    with Path(path).open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            event = json.loads(line)
            kind = event["type"]
            if kind == "run":
                if run is not None or event.get("format") != LOG_FORMAT:
                    raise SystemExit(f"{path}:{number}: expected one {LOG_FORMAT} run header")
                run = event
                continue
            if run is None:
                raise SystemExit(f"{path}: the log does not start with a run header")
            if kind == "walk":
                if event["walk"] in walks:
                    raise SystemExit(f"{path}:{number}: {event['walk']} replayed twice")
                walks[event["walk"]] = Walk(event)
                continue
            walk = walks[event["walk"]]
            if kind == "camera_frame":
                walk.frames.append((event["t_us"], event["target_m"], event["walking"]))
            elif kind == "depth_frame":
                walk.depth_frames.append(event)
            elif kind == "dispatch":
                walk.dispatches[event["stream"]].append(event)
            elif kind == "output":
                walk.outputs[event["stream"]][event["channel"]] += 1
    if run is None:
        raise SystemExit(f"{path} is empty")
    return run, walks


def episodes(times_us):
    count, last = 0, None
    for t in sorted(times_us):
        if last is None or t - last > EPISODE_GAP_US:
            count += 1
        last = t
    return count


def per_minute(count, duration_us):
    return round(count / (duration_us / 60e6), 2) if duration_us else None


def ahead_result(walk, dispatches):
    first, early = None, 0
    for event in dispatches:
        target = walk.target_at(event["t_us"])
        if target is not None and target <= CAUGHT_WITHIN_M:
            if first is None:
                first = (event, target)
        else:
            early += 1
    return first, early


def evaluate(run, walks, expected, *, streams=STREAMS):
    missing = [walk["id"] for walk in expected if walk["id"] not in walks]
    unknown = sorted(set(walks) - {walk["id"] for walk in expected})
    if unknown:
        raise SystemExit(f"the log has walks walks.json does not list: {unknown}")
    by_id = {walk["id"]: walk for walk in expected}
    for walk in walks.values():
        if walk.sha256 != by_id[walk.id]["sha256"] or walk.kind != by_id[walk.id]["kind"]:
            raise SystemExit(f"{walk.id}: replayed from a different archive or kind than walks.json")
    models = {json.dumps(walk.models, sort_keys=True) for walk in walks.values()}
    if len(models) > 1:
        raise SystemExit("the walks were exported with different models")

    rows, summary = [], {
        "run": {key: run[key] for key in ("commit", "lib_changes", "only")},
        "models": walks[next(iter(walks))].models if walks else None,
        "walks_replayed": len(walks),
        "walks_missing": missing,
        "settings": {"caught_within_m": CAUGHT_WITHIN_M, "episode_gap_us": EPISODE_GAP_US},
        "streams": {},
        "raw_alert_episodes": {},
    }
    for stream in streams:
        empty_us, empty_by_key, beside_warned, caught, distances, early_total = 0, Counter(), [], [], [], 0
        counts, real_hazard = Counter(), {}
        for walk in sorted(walks.values(), key=lambda w: w.id):
            dispatches = walk.dispatches.get(stream, [])
            keys = Counter(event["speech_key"] for event in dispatches)
            if not (walk.kind == "empty" and by_id[walk.id].get("real_hazard")):
                counts[walk.kind] += 1
            row = {"walk": walk.id, "kind": walk.kind, "stream": stream,
                   "minutes": round(walk.duration_us / 60e6, 3), "warnings": len(dispatches),
                   "keys": " ".join(f"{key}x{n}" for key, n in sorted(keys.items())),
                   "caught": "", "distance_m": "", "first_key": "", "early": ""}
            if walk.kind == "empty" and by_id[walk.id].get("real_hazard"):
                counts["real_hazard"] += 1
                real_hazard[walk.id] = dict(sorted(keys.items()))
                row["kind"] = "empty, real hazard"
            elif walk.kind == "empty":
                empty_us += walk.duration_us
                empty_by_key.update(keys)
            elif walk.kind == "beside":
                if dispatches:
                    beside_warned.append(walk.id)
            else:
                first, early = ahead_result(walk, dispatches)
                early_total += early
                row["early"] = early
                row["caught"] = first is not None
                if first is not None:
                    caught.append(walk.id)
                    distances.append(first[1])
                    row["distance_m"] = round(first[1], 2)
                    row["first_key"] = first[0]["speech_key"]
            rows.append(row)
        empty_total = sum(empty_by_key.values())
        summary["streams"][stream] = {
            "empty": {
                "walks": counts["empty"],
                "minutes": round(empty_us / 60e6, 2),
                "warnings": empty_total,
                "per_minute": per_minute(empty_total, empty_us),
                "by_key": dict(sorted(empty_by_key.items())),
            },
            "real_hazard": {"walks": counts["real_hazard"], "warnings": real_hazard},
            "beside": {"walks": counts["beside"], "warned": len(beside_warned), "warned_walks": beside_warned},
            "ahead": {
                "walks": counts["ahead"],
                "caught": len(caught),
                "median_distance_m": round(median(distances), 2) if distances else None,
                **{f"warned_at_{t:g}m_or_more": sum(d >= t for d in distances) for t in LEAD_THRESHOLDS_M},
                "early_warnings": early_total,
                "missed_walks": sorted(w.id for w in walks.values() if w.kind == "ahead" and w.id not in caught),
            },
        }

    # Alert frames before the arbiter: what the analyser found and what the controller passed on.
    for source, field in (("analyser", "analyser"), ("alerts", "alerts")):
        empty_us, by_type = 0, defaultdict(list)
        for walk in walks.values():
            if walk.kind != "empty":
                continue
            empty_us += walk.duration_us
            for frame in walk.depth_frames:
                for hazard in frame[field]:
                    by_type[hazard["type"]].append((walk.id, frame["t_us"]))
                if field == "analyser" and frame["low"] and frame["low"]["confirmed"]:
                    by_type["lowObstacle"].append((walk.id, frame["t_us"]))
        result = {}
        total = 0
        for hazard, hits in sorted(by_type.items()):
            count = sum(episodes([t for w, t in hits if w == walk_id]) for walk_id in {w for w, _ in hits})
            total += count
            result[hazard] = count
        summary["raw_alert_episodes"][source] = {
            "empty_minutes": round(empty_us / 60e6, 2),
            "episodes": total,
            "per_minute": per_minute(total, empty_us),
            "by_type": result,
        }
    rejections = Counter(frame["rejection"] or "accepted" for walk in walks.values() for frame in walk.depth_frames)
    summary["depth_frames"] = dict(sorted(rejections.items()))
    return summary, rows


def markdown(summary, expected_notes):
    run = summary["run"]
    lines = [
        "# App replay report",
        "",
        f"Commit `{run['commit']}`" + (" with uncommitted changes in lib/" if run["lib_changes"] else "")
        + f". {summary['walks_replayed']} dev walks replayed"
        + (f"; **{len(summary['walks_missing'])} walks missing** (listed in summary.json)"
           if summary["walks_missing"] else "") + ".",
        "",
        "Software replay of recorded iPhone walks through the app's Dart code (laptop NCNN and TFLite,",
        "no native delays). It is not a phone result.",
        "",
    ]
    names = {"live": "Live app (Core build)", "object_sim": "YOLO object warnings (simulation builds only)"}
    for stream, result in summary["streams"].items():
        empty, beside, ahead = result["empty"], result["beside"], result["ahead"]
        lines += [
            f"## {names[stream]}",
            "",
            "| Measure | Result |",
            "| --- | --- |",
            f"| Warnings on empty walks | {empty['warnings']} in {empty['minutes']} min"
            f" ({empty['per_minute']}/min) |",
            f"| Beside walks with a warning | {beside['warned']} of {beside['walks']} |",
            f"| Ahead walks warned within {summary['settings']['caught_within_m']:g} m | {ahead['caught']} of"
            f" {ahead['walks']} |",
            f"| Median distance at first warning | {ahead['median_distance_m']} m |",
            *(f"| Warned at {t:g} m or more | {ahead[f'warned_at_{t:g}m_or_more']} of {ahead['walks']} |"
              for t in LEAD_THRESHOLDS_M),
            f"| Warnings before the object was within {summary['settings']['caught_within_m']:g} m |"
            f" {ahead['early_warnings']} |",
            "",
        ]
        if empty["by_key"]:
            lines += ["Empty-walk warnings by type: "
                      + ", ".join(f"`{key}` {n}" for key, n in empty["by_key"].items()) + ".", ""]
        for walk, keys in result["real_hazard"]["warnings"].items():
            lines += [f"Walk with a real hazard, `{walk}`: "
                      + (", ".join(f"`{key}` {n}" for key, n in keys.items()) or "no warning") + ".", ""]
        if beside["warned_walks"]:
            lines += ["Beside walks with a warning: " + ", ".join(f"`{w}`" for w in beside["warned_walks"]) + ".", ""]
        if ahead["missed_walks"]:
            lines += ["Missed ahead walks: " + ", ".join(f"`{w}`" for w in ahead["missed_walks"]) + ".", ""]
    raw = summary["raw_alert_episodes"]
    lines += [
        "## Before the arbiter (all empty walks, the railing walk included)",
        "",
        "Found: the floor analyser's hazards and confirmed low-obstacle frames. Passed on: what the",
        "depth controller hands to the alert manager after muting. Alert-frame episodes (frames under",
        f"{summary['settings']['episode_gap_us'] // 1000} ms apart join):",
        f"{raw['analyser']['episodes']} found ({raw['analyser']['per_minute']}/min),"
        f" {raw['alerts']['episodes']} passed on by the controller ({raw['alerts']['per_minute']}/min).",
        "",
        "| Hazard | Found | Passed on |",
        "| --- | --- | --- |",
        *(f"| {hazard} | {raw['analyser']['by_type'].get(hazard, 0)} | {raw['alerts']['by_type'].get(hazard, 0)} |"
          for hazard in sorted(set(raw["analyser"]["by_type"]) | set(raw["alerts"]["by_type"]))),
        "",
        "Depth frames: " + ", ".join(f"{k} {v}" for k, v in summary["depth_frames"].items()) + ".",
        "",
    ]
    if expected_notes:
        lines += ["## Walk notes", "", *(f"- `{walk}`: {note}" for walk, note in expected_notes), ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--log", type=Path, default=DEFAULT_LOG)
    parser.add_argument("--walks", type=Path, default=None)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--partial", action="store_true",
                        help="score the walks in the log even if some walks.json walks are missing")
    gate = parser.add_mutually_exclusive_group()
    gate.add_argument("--check", type=Path, nargs="?", const=DEFAULT_BASELINE, metavar="BASELINE",
                      help="compare with the baseline; exit 1 on a regression or change of live warnings")
    gate.add_argument("--update-baseline", type=Path, nargs="?", const=DEFAULT_BASELINE, metavar="BASELINE",
                      help="write the baseline from this run")
    parser.add_argument("--accept-regressions", action="store_true",
                        help="let --update-baseline record a run whose live warnings got worse")
    args = parser.parse_args()
    if (args.check or args.update_baseline) and args.partial:
        parser.error("--check and --update-baseline need every walk; drop --partial")

    expected = read_walks(args.walks)["walks"] if args.walks else read_walks()["walks"]
    run, walks = read_log(args.log)
    summary, rows = evaluate(run, walks, expected)
    if summary["walks_missing"] and not args.partial:
        raise SystemExit(f"{len(summary['walks_missing'])} walks are missing from the log; "
                         "replay them or pass --partial")
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "summary.json").write_text(json.dumps(summary, indent=1) + "\n", encoding="utf-8")
    with (args.output / "walks.csv").open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    notes = [(walk["id"], walk["note"]) for walk in expected if walk.get("note") and walk["id"] in walks]
    (args.output / "report.md").write_text(markdown(summary, notes), encoding="utf-8")
    print((args.output / "report.md").read_text(encoding="utf-8"))
    if args.check or args.update_baseline:
        gate_baseline(args, run, walks, summary, rows)


def print_section(title, lines):
    if lines:
        print(f"{title}:")
        for line in lines:
            print(f"  - {line}")


def gate_baseline(args, run, walks, summary, rows):
    if run["only"]:
        raise SystemExit("the log replayed only some walks (BAGDAR_APP_REPLAY_ONLY); replay them all")
    if any(walk.inputs is None for walk in walks.values()):
        raise SystemExit("the log has no input hashes; replay again with the current app_replay_test.dart")
    current = baseline_check.make_baseline(run, walks, summary, rows)
    path = args.check or args.update_baseline
    previous = json.loads(path.read_text(encoding="utf-8")) if path.exists() else None
    if args.check and previous is None:
        raise SystemExit(f"{path} does not exist; create it with --update-baseline")
    result = baseline_check.compare(previous, current) if previous else None
    if result:
        (args.output / "check.json").write_text(json.dumps(result, indent=1) + "\n", encoding="utf-8")
        print_section("Cannot compare", result["problems"])
        print_section("REGRESSIONS (live)", result["regressions"])
        print_section("Changes (live)", result["changes"])
        print_section("Changes (object_sim, not gated)", result["info"])
    if args.check:
        if result["problems"] or result["regressions"] or result["changes"]:
            hint = ("" if result["problems"] or result["regressions"] else
                    " The live warnings changed without getting worse: if that is intended, run with"
                    " --update-baseline and commit baseline.json with the change.")
            raise SystemExit(f"app replay check: FAIL against {path}.{hint}")
        print(f"app replay check: pass against {path}")
        return
    if result and result["regressions"] and not args.accept_regressions:
        raise SystemExit("not updating the baseline: the live warnings got worse (listed above). "
                         "Fix them, or pass --accept-regressions to record them in the baseline.")
    if result and result["regressions"]:
        current["accepted_regressions"] = result["regressions"]
    path.write_text(json.dumps(current, indent=1, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")
    print(f"wrote {path}")


if __name__ == "__main__":
    main()

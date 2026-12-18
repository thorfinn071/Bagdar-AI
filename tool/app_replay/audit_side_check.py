"""Compare stationary Research warnings and explain side abstentions. Development only."""

import argparse
from collections import Counter, defaultdict
import csv
import hashlib
from itertools import groupby
import json
from math import dist
import os
from pathlib import Path
import subprocess
import tempfile

from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest, find_stdlib, write_walk
from walk_geometry import DEFAULT_CAPTURES, HERE, REPO, WALKS, read_walks

ROOT = REPO / "output/side-check/audit"
DRIVER = HERE / "SideCheckReplay.java"
STAGE3 = REPO / "output/app-lidar-stage3/replay.jsonl"
# Pin just the input events. Re-exporting the same measurements can change tool hashes in the header.
REQUEST_HASH = "c21ad9a51fcbb8156b91df0a22869a25cef42b2699c02bb1dfdf1b22f00f1279"
# Frozen December 13 outputs, including every warning and follow-up request.
CONTROL = {"sampled": "b18fdcfbf623a727bd30793a89e756fceff586435f7de026fdd461622fe9c9cc",
           "full": "b2646957f05406af7de439b13cbf0242bd9466c339cfc4e14c0a9771d7360eaf"}
KEYS = "walk kind frame t_us state observation patches stable request".split()
EXTRA = ("lane_reason range_m comparison left_hits left_floor left_mask right_hits right_floor right_mask "
         "episode_ns heading reason support paired centred protected_depth profile_depth").split()
HYBRID = ["matched", "protected_match", "recent_match", "with_patch", "early_patch"]
ASYMMETRIC = {"OBSTRUCTION/FLOOR", "FLOOR/OBSTRUCTION"}


def support_map():
    # Read pre-arbitration requests, never object coordinates, scores or delivered outputs.
    with STAGE3.open(encoding="utf-8") as stream:
        events = [json.loads(line) for line in stream]
    requests = [e for e in events if e["type"] == "request" and e["stream"] == "aligned_chair"]
    data = json.dumps(requests, sort_keys=True, separators=(",", ":")).encode()
    if (events[-1] != {"type": "completed", "walks": 41} or hashlib.sha256(data).hexdigest() != REQUEST_HASH):
        raise ValueError("Expected the complete December 12 aligned-chair request stream")
    result = {}
    for e in requests:
        key = (e["walk"], e["frame"], e["t_us"])
        if key in result or e["repeat"]:
            raise ValueError("Ambiguous supporting cue")
        centre_stop = e["source"] == "core" and e["critical"] and e["pan"] == 0
        result[key] = "centre_stop" if centre_stop else e["source"]
    return result


def run(args, full):
    return replay(args, full, {} if full else support_map())


SPEECH_MODES = ("immediate", "hold", "selective", "finish")


def replay(args, full, cues, hold=False, timings=(), renewal=False, *, approach=None, horizons=()):
    """Run independent Research sequences with a time-keyed development cue stream.

    hold appends early_hold: early_patch with the side-unknown follow-up hold.
    timings appends one column per speech policy for each pair of durations in ms.
    renewal adds control evidence and a trial that waits during a confirmation gap.
    approach supplies current floor validity and optional camera-localized chair coordinates.
    """
    if approach is not None:
        if not horizons or not renewal:
            raise ValueError("Approach trials require the renewal control and horizons")
        approach = approach.copy()
    if renewal and not timings:
        raise ValueError("Renewal comparison requires speech timings")
    if (hold or timings) and full:
        raise ValueError("The follow-up hold needs the sampled cue stream")
    walks = read_walks()["walks"]
    control = json.loads((HERE / "baseline.json").read_text(encoding="utf-8"))
    cues = cues.copy()
    with tempfile.TemporaryDirectory() as tmp:
        cp = os.pathsep.join(map(str, (tmp, KOTLIN_CLASSES, find_stdlib())))
        javac = args.jdk / "bin/javac" if args.jdk else "javac"
        java = args.jdk / "bin/java" if args.jdk else "java"
        subprocess.run([str(javac), "-cp", cp, "-d", tmp, str(DRIVER)], check=True)
        paths, schedule = [], []
        for index, walk in enumerate(walks):
            path = Path(tmp) / f"{index}.bin"
            packet = write_walk(walk, args.captures / walk["archive"], path, control, all_frames=full)
            with Path(str(path) + ".support").open("w", encoding="ascii") as output:
                for f in packet["frames"]:
                    key = walk["id"], f["frame"], f["t_us"]
                    source = "unsampled" if full else cues.pop(key, "-")
                    line = f"{f['t_us']},{source}"
                    if approach is not None:
                        valid, chair = approach.pop(key)
                        x, z = chair if chair is not None else ("-", "-")
                        line += f",{int(valid)},{x},{z}"
                    output.write(line + "\n")
                    schedule.append((walk, f))
            paths.append(str(path))
        if cues or approach:
            raise ValueError("Unmatched camera requests")
        flags = ["-Dbagdar.audit=true"] + (["-Dbagdar.hold=true"] if hold else [])
        if timings:
            flags.append("-Dbagdar.speech=" + ",".join(f"{w}:{u}" for w, u in timings))
        if renewal:
            flags.append("-Dbagdar.renewal=true")
        if approach is not None:
            flags.append("-Dbagdar.approach=" + ",".join(f"{ms}:{m}" for ms, m in horizons.values()))
        lines = subprocess.run([str(java), *flags, "-cp", cp, DRIVER.stem, *paths],
                               check=True, stdout=subprocess.PIPE, text=True).stdout.splitlines()
    fields = (KEYS[3:] + EXTRA + ([] if full else HYBRID + ["recent_stop"]) + ["raised_patch"]
              + (["early_hold"] if hold else []))
    modes = SPEECH_MODES + (("evidence", "renewal") if renewal else ())
    fields += [f"{mode}_{w}_{u}" for w, u in timings for mode in modes]
    if approach is not None:
        fields += "motion speed_mps patch point_x point_z ttc_s low_x low_z normal_low fixed_preview preview".split()
        fields += [f"{prefix}_{rule}_{w}_{u}" for w, u in timings for rule in horizons
                   for prefix in ("speed", "early")]
    rows = []
    for (walk, frame), line in zip(schedule, lines, strict=True):
        kind = "real_hazard" if walk.get("real_hazard") else walk["kind"]
        row = dict(walk=walk["id"], kind=kind, frame=frame["frame"])
        row.update(zip(fields, line.split(","), strict=True))
        row["t_us"] = int(row["t_us"])
        if frame["t_us"] != row["t_us"]:
            raise ValueError("Unpaired timestamp")
        # Scoring only, after Kotlin has finished for all walks.
        row["target_m"] = dist(frame["pose"][12:15:2], walk["target"]["xz"]) if kind == "ahead" else None
        rows.append(row)
    return rows


def write_csv(path, rows, fields=None):
    with path.open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(file, fieldnames=fields or list(rows[0]), extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)


def patch_stats(rows):
    """Count each unmet test independently. Early vetoes have no partial counts."""
    tally = Counter()
    for row in rows:
        if row["comparison"] != "compared":
            continue
        for side in ("left", "right"):
            hits, floor, mask = (int(row[f"{side}_{k}"]) for k in ("hits", "floor", "mask"))
            if hits >= 8:
                tally["obstruction"] += 1
                continue
            if hits == 0 and floor == 16 and mask == 4095:
                tally["floor"] += 1
                continue
            tally["unknown"] += 1
            if hits:
                tally["partial_obstruction"] += 1
            if floor < 16:
                tally["incomplete_floor"] += 1
            for offset, label in enumerate(("low", "middle", "head")):
                if (mask >> (4 * offset)) & 15 != 15:
                    tally["incomplete_" + label] += 1
    runs, endings = [], Counter()
    for before, after in zip(rows, rows[1:]):
        if before["patches"] not in ASYMMETRIC or before["patches"] == after["patches"]:
            continue
        if before["walk"] != after["walk"]:
            continue
        if after["comparison"] != "compared":
            endings[after["comparison"]] += 1
            continue
        side = "left" if before["patches"].startswith("FLOOR") else "right"
        mask = int(after[side + "_mask"])
        lost = [name for name, failed in (
            ("hits", int(after[side + "_hits"]) > 0), ("floor", int(after[side + "_floor"]) < 16),
            ("low", mask & 15 != 15), ("middle", (mask >> 4) & 15 != 15), ("head", (mask >> 8) & 15 != 15))
            if failed]
        endings["+".join(lost) or "opposite_side_changed"] += 1
    for (walk, patch), group in groupby(rows, key=lambda r: (r["walk"], r["patches"])):
        if patch not in ASYMMETRIC:
            continue
        series = list(group)
        runs.append(dict(walk=walk, patches=patch, first=series[0]["frame"], last=series[-1]["frame"],
                         frames=len(series), span_us=series[-1]["t_us"] - series[0]["t_us"],
                         episodes=len({r["episode_ns"] for r in series if r["episode_ns"] != "-"})))
    return {"comparison": Counter(r["comparison"] for r in rows), "patches": tally,
            "asymmetric_at_warning": sum(r["request"] == "WARNING" and r["patches"] in ASYMMETRIC for r in rows),
            "lost_side_support": endings,
            "raw_asymmetric_frames": sum(r["frames"] for r in runs),
            "stable_samples": sum(r["stable"] in ("LEFT", "RIGHT") for r in rows),
            "runs": sorted(runs, key=lambda r: -r["span_us"])}


def score(rows, streams):
    walks, summary = [], {}
    for stream in streams:
        stats = defaultdict(Counter)
        for name, group in groupby(rows, key=lambda r: r["walk"]):
            frames = list(group)
            kind = frames[0]["kind"]
            warnings = [r for r in frames if r[stream] == "WARNING"]
            first = next((r for r in warnings if r["target_m"] is not None and r["target_m"] <= 2.5), None)
            s = stats[kind]
            s["walks"] += 1
            s["warned"] += bool(warnings)
            s["warnings"] += len(warnings)
            s["side"] += sum(r[stream].startswith("CHECK_") for r in frames)
            s["unknown"] += sum(r[stream] == "UNKNOWN" for r in frames)
            if kind == "ahead":
                s["in_range"] += first is not None
                s["at_least_1_5"] += first is not None and first["target_m"] >= 1.5
                s["beyond_2_5"] += sum(r["target_m"] > 2.5 for r in warnings)
            walks.append(dict(stream=stream, walk=name, kind=kind, warnings=len(warnings),
                              first_us=warnings[0]["t_us"] if warnings else None,
                              in_range_us=first["t_us"] if first else None,
                              in_range_m=first["target_m"] if first else None))
        summary[stream] = dict(stats)
    control = {r["walk"]: r for r in walks if r["stream"] == "request"}
    for r in walks:
        before = control[r["walk"]]
        for key in ("first_us", "in_range_us"):
            r["delta_" + key] = (r[key] - before[key] if r[key] is not None and before[key] is not None else None)
    return summary, walks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"))
    parser.add_argument("--full", action="store_true", help="Also run native depth policies on every indexed frame")
    args = parser.parse_args()
    ROOT.mkdir(parents=True, exist_ok=True)
    sampled = {}
    for mode in (["sampled", "full"] if args.full else ["sampled"]):
        full = mode == "full"
        rows = run(args, full)
        reference = ROOT / f"{mode}-control.csv"
        write_csv(reference, rows, KEYS)
        if digest(reference) != CONTROL[mode]:
            raise ValueError("Research control changed. Review the trace before comparing candidates.")
        for row in rows:
            key = row["walk"], row["frame"]
            values = tuple(row[k] for k in ("t_us", "state", "patches", "comparison"))
            if not full:
                sampled[key] = values
            elif row["frame"] % 6 == 0 and sampled.pop(key) != values:
                raise ValueError("Raw frame comparison changed across sample rates")
        if full and sampled:
            raise ValueError("Missing camera ticks in dense comparison")
        streams = ["request", "paired", "centred", "protected_depth", "profile_depth"] + ([] if full else HYBRID)
        scores, walks = score(rows, streams)
        report = dict(schedule=mode, samples=len(rows), streams=scores, sides=patch_stats(rows),
                      control=digest(reference), manifest=digest(WALKS), driver=digest(DRIVER),
                      exporter=digest(HERE / "export_lidar.py"),
                      stage3=None if full else digest(STAGE3), scorer=digest(Path(__file__)),
                      classes={k: digest(KOTLIN_CLASSES / CAPTURE_PACKAGE / (k + ".class")) for k in
                               ("ForwardWarningTrial", "RecentCentreStop", "FloorSideCheck", "SideCheckSequence", "SideInspectionTracker",
                                "LowObstacleConfirmation", "LiveDepthLane")})
        write_csv(ROOT / f"{mode}-frames.csv", rows)
        write_csv(ROOT / f"{mode}-walks.csv", walks)
        (ROOT / f"{mode}.json").write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
        for name, s in scores.items():
            print(mode, name, "ahead", s["ahead"]["in_range"], ">=1.5", s["ahead"]["at_least_1_5"],
                  "empty", s["empty"]["warned"], "beside", s["beside"]["warned"],
                  "railing", s["real_hazard"]["warned"])


if __name__ == "__main__":
    main()

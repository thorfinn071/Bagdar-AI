"""Compare post-turn supplements to the frozen first_low development replay."""

import argparse
from collections import Counter, deque
import csv
from itertools import groupby
import json
import os
from pathlib import Path
import shutil
import subprocess
from zipfile import ZipFile

import numpy as np

import stage3_features as geometry
from audit_side_check import DRIVER, replay, score, support_map, write_csv
from evaluate_lidar import SAMPLES, load_run, read
from export_lidar import INPUTS, digest, read_png
from investigate_delays import FROZEN, OUT as DELAYS, TRACE, low_probes
from turn_heading import TurnHeading, blended_direction, inside
from walk_geometry import DEFAULT_CAPTURES, HERE, load_odometry, walk_stem

OUT = DELAYS.parent / "turns"
CONTROL = DELAYS / "probe-frames.csv"
CONTROL_SHA = "0cf198a2269ad550b5754fd43583d50242d54121dde70c67e75e32ab41b2fa9d"
PAIR_DRIVER = HERE / "turn_pairs.dart"


def localize(archive, prefix, sample, size, boxes, origin, optical, direction):
    """Recompute chair centres from the unfiltered camera boxes in the new lane."""
    chairs = [b for b in boxes if b[0] == "chair" and b[1] >= .5]
    if not chairs or sample["state"] != "OBSTACLE":
        return None
    n = sample["frame"]
    depth = read_png(archive, f"{prefix}depth/{n:06d}.png", {"I;16", "I;16B"})[::2, ::2]
    confidence = read_png(archive, f"{prefix}confidence/{n:06d}.png", {"L"})[::2, ::2]
    points = geometry.project(sample, size, depth, confidence)
    selected = [p for b in chairs if
                (p := geometry.object_support(b, *points, origin, direction))
                and .75 <= p["range"] <= 2 and abs(p["lateral"]) <= .4]
    if len(selected) != 1 or abs(selected[0]["range"] - sample["range_m"]) > .4:
        return None
    chair = selected[0]
    chair["optical_side"] = float((chair["xz"] - origin) @ [-optical[1], optical[0]])
    return chair


def measure(packet, features, decisions, rows, path):
    """One causal pass. Exclude targets, route labels and future positions."""
    name = packet["walk"]
    meta = INPUTS / (walk_stem(name) + ".json")
    if digest(path) != packet["sha256"] or digest(meta) != packet["meta_sha256"]:
        raise ValueError("Capture or detections changed")
    rates = [d for d in decisions if d["type"] == "rate_decision"]
    slow = {d["frame"]: d for d in decisions if d["type"] == "decision"}
    estimator, original = TurnHeading(), deque()
    ticks, pairing = [], []
    previous_low = False
    with ZipFile(path) as archive:
        prefix, _ = load_odometry(archive)
        inputs = zip(packet["frames"], read(meta)["frames"], features, rates, rows, strict=True)
        for s, rgb, feat, rate, row in inputs:
            frame, now = s["frame"], s["t_us"]
            decision = slow.get(frame)
            if (any((d["frame"], d["t_us"]) != (frame, now) for d in (rgb, feat, rate))
                    or (int(row["frame"]), int(row["t_us"]), row["state"]) != (frame, now, s["state"])
                    or (decision and decision["t_us"] != now)):
                raise ValueError(f"Unpaired input at {name} frame {frame}")
            origin = np.array(s["pose"][12:15:2])
            optical = -np.array(s["pose"][8:11:2])
            valid = feat["heading"] != "unavailable" and not rate["unavailable"]
            estimate = estimator.observe(now, s["pose"], valid)
            prior = None
            if not valid:
                original.clear()
            else:
                optical /= np.linalg.norm(optical)
                prior, mode = geometry.heading(original, now, origin, optical)
                if mode != feat["heading"]:
                    raise ValueError("Changed Stage 3 heading")
                if mode != "travel":
                    prior = None
            travel = estimate.travel
            paused = estimate.reason == "paused_view"
            base = {k: feat[k] for k in ("frame", "t_us", "floor_cells", "heading", "chair")}
            moving = dict(base, heading="unavailable", chair=None)
            stopped = moving.copy()
            if (travel is not None or paused) and feat["floor_cells"] >= 8:
                direction = optical if paused else travel
                chair = localize(archive, prefix, s, packet["native_size"], rgb["detections"],
                                 origin, optical, direction)
                if paused:
                    stopped.update(heading="stationary", chair=chair)
                else:
                    moving.update(heading="travel", chair=chair)
            pairing.append({"rate": rate, "features": [base, moving, stopped]})

            # Require both consecutive patch centres in both lanes. The
            # faster rate gate also checks age and the 20 cm world match.
            low = False
            if travel is not None and s["low_xzr"] and feat["floor_cells"] >= 8:
                rel = s["low_xzr"][:2] - origin
                low = bool(inside(rel, optical) and inside(rel, travel))
            pair = (low and previous_low and rate["reason"] == "lowPair"
                    and rate["support_frame"] == ticks[-1]["frame"] and row["observation"] == "ahead")
            previous_low = low
            prior_low = low_probes(row, s, feat, rate, decision)
            ticks.append(dict(walk=name, frame=frame, t_us=now, support=row["support"],
                              first_low=bool({"faster_pair", "stationary_pair"} & set(prior_low)),
                              reason=estimate.reason, turn_low=pair, valid=valid,
                              origin=origin, optical=optical, prior=prior, travel=travel,
                              blended=blended_direction(travel, optical)))
    return ticks, pairing


def supports(runs, features):
    dart = shutil.which("dart")
    if not dart:
        raise ValueError("Dart SDK required for the Stage 3 ChairPair check")
    result = subprocess.run([dart, str(PAIR_DRIVER)], input=json.dumps(features, allow_nan=False),
                            text=True, stdout=subprocess.PIPE, check=True)
    base = support_map()
    extra = {"motion": {}, "paused": {}}
    for tick, (control, moving, stopped) in zip((t for run in runs for t in run),
                                               json.loads(result.stdout), strict=True):
        key = tick["walk"], tick["frame"], tick["t_us"]
        source = tick["support"]
        if source != base.get(key, "-") or (source in ("-", "chair") and control != (source == "chair")):
            raise ValueError(f"Original support changed at {key}")
        tick["supplement"] = "-"
        if source != "-":
            continue
        if tick["first_low"]:
            base[key] = "first_low"
        elif tick["turn_low"] or moving:
            extra["motion"][key] = "first_low" if tick["turn_low"] else "first_chair"
            tick["supplement"] = "moving_low" if tick["turn_low"] else "moving_chair"
        elif stopped:
            extra["paused"][key] = "first_chair"
            tick["supplement"] = "paused_chair"
    return {"first_low": base, "moving": base | extra["motion"],
            "moving_and_paused": base | extra["motion"] | extra["paused"]}


def future_direction(run, index):
    """Scoring only. Compare with subsequent phone displacement, never feed it back."""
    start = run[index]
    last = start["t_us"]
    if not start["valid"]:
        return None
    for j in range(index + 1, len(run)):
        tick = run[j]
        if not tick["valid"] or not 0 < tick["t_us"] - last <= 250_000:
            return None
        last = tick["t_us"]
        age = last - start["t_us"]
        if age >= 800_000:
            delta = tick["origin"] - start["origin"]
            length = np.linalg.norm(delta)
            return delta / length if age <= 950_000 and length >= .15 else None
    return None


def diagnostics(runs):
    for run in runs:
        for i, t in enumerate(run):
            out = {k: t[k] for k in ("walk", "frame", "t_us", "reason", "support", "supplement")}
            future = future_direction(run, i)
            for axis in ("prior", "travel", "optical", "blended"):
                vector = t[axis] if t["valid"] else None
                out[axis + "_deg"] = None if vector is None else float(np.degrees(np.arctan2(vector[0], -vector[1])))
                out[axis + "_error_deg"] = (None if future is None or vector is None else
                                           float(np.degrees(np.arccos(np.clip(vector @ future, -1, 1)))))
            yield out


def angular_errors(trace):
    """Use identical ticks for each estimator in a comparison."""
    measured = [t for t in trace if t["travel_error_deg"] is not None]
    matched = [t for t in measured if t["prior_error_deg"] is not None]
    summary = {}
    for label, group in (("all_measured", measured), ("with_stage3", matched)):
        result = {"ticks": len(group), "recordings": len({t["walk"] for t in group})}
        for axis in ("prior", "travel", "optical", "blended"):
            errors = [t[axis + "_error_deg"] for t in group]
            if errors and None not in errors:
                result[axis] = dict(zip(("median_deg", "p90_deg", "max_deg"),
                                        np.percentile(errors, [50, 90, 100]).tolist()))
        summary[label] = result
    return summary


def compare(args, streams):
    with CONTROL.open(encoding="utf-8") as file:
        reference = list(csv.DictReader(file))
    rows = []
    for label, cues in streams.items():
        trial = replay(args, False, cues)
        if not rows:
            rows = [{k: row[k] for k in ("walk", "kind", "frame", "t_us", "target_m", "request")}
                    for row in trial]
        for row, current, saved in zip(rows, trial, reference, strict=True):
            if (any(current[k] != row[k] for k in ("walk", "kind", "frame", "t_us", "target_m", "request"))
                    or any(str(row[k]) != saved[k] for k in ("walk", "frame", "t_us", "request"))
                    or (label == "first_low" and current["early_patch"] != saved[label])):
                raise ValueError("Research control or frame alignment changed")
            row[label] = current["early_patch"]
    totals, walks = score(rows, ["request", *streams])
    control = {r["walk"]: r for r in walks if r["stream"] == "first_low"}
    for r in walks:
        before = control[r["walk"]]["in_range_us"]
        r["gain_vs_first_low_us"] = (before - r["in_range_us"]
                                     if before is not None and r["in_range_us"] is not None else None)
    return rows, walks, totals


def arguments(description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"))
    return parser.parse_args()


def load_streams(args):
    """Every causal pass and the three cue streams. Also used by replay_followups.py."""
    if any(digest(path) != expected for path, expected in (FROZEN | {CONTROL: CONTROL_SHA}).items()):
        raise ValueError("Expected the frozen December 14 inputs and first_low control")
    _, _, manifest, events, samples, _ = load_run()
    features = read(geometry.FEATURES)
    if features["samples"] != digest(SAMPLES) or features["export"] != digest(Path(geometry.__file__)):
        raise ValueError("Geometry version mismatch")
    with TRACE.open(encoding="utf-8") as file:
        traces = {k: list(v) for k, v in groupby(csv.DictReader(file), key=lambda t: t["walk"])}
    runs, pairs = [], []
    for w, packet in zip(manifest, samples["walks"], strict=True):
        name = w["id"]
        if (w["split"] != "dev" or packet["walk"] != name or w["sha256"] != packet["sha256"]):
            raise ValueError("Unexpected recording")
        run, pairing = measure(packet, features["walks"][name], events[name], traces.pop(name),
                               args.captures / w["archive"])
        runs.append(run)
        pairs.append(pairing)
    if traces or len(runs) != 41:
        raise ValueError("Incomplete development run")
    return runs, supports(runs, pairs)


def main():
    args = arguments(__doc__)
    runs, streams = load_streams(args)
    rows, walks, totals = compare(args, streams)
    trace = list(diagnostics(runs))
    summary = {"recordings": len(runs), "samples": len(rows), "streams": totals,
               "estimate": Counter(r["reason"] for r in trace),
               "direction_errors": angular_errors(trace),
               "supplement": Counter(r["supplement"] for r in trace),
               "sha256": {p.name: digest(p) for p in [*FROZEN, CONTROL, DRIVER, PAIR_DRIVER,
                          HERE / "stage3_policy.dart", HERE / "turn_heading.py", Path(__file__)]}}
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "directions.csv", trace)
    write_csv(OUT / "frames.csv", rows)
    write_csv(OUT / "walks.csv", walks)
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    print(f"{len(rows)} ticks across {len(runs)} development recordings")
    for name, s in totals.items():
        print(name, "ahead", s["ahead"]["in_range"], ">=1.5", s["ahead"]["at_least_1_5"],
              "empty", s["empty"]["warned"], "beside", s["beside"]["warned"],
              "railing", s["real_hazard"]["warned"])


if __name__ == "__main__":
    main()

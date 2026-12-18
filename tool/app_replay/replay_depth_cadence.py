"""Replay only the extended low-obstacle preview at different recorded depth intervals."""

from collections import Counter
from bisect import bisect_left
import csv
from itertools import groupby, product
import json
from math import dist
import os
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory

from audit_side_check import write_csv
from evaluate_lidar import read
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest, find_stdlib, write_walk
import replay_approach_speed as speed
from replay_turns import arguments, load_streams
from walk_geometry import HERE, WALKS, read_walks

OUT = speed.OUT.parent / "cadence"
DRIVER = HERE / "DepthCadence.java"
STRIDES = (6, 3, 2, 1)
STEPS = ("original", "scaled")
FIELDS = "motion speed_mps ttc_s fixed_preview preview".split()
STABLE = "speed_stable_1500_1500"
PINNED = {
    "frames.csv": "36bbdf25b0d29f0e81d75abb4e71f1246e9688572a0dfe07473d60487d60de6e",
    "walks.csv": "debc940cfd47d176c11bd0e96bacf6df4b25001e8d45f659b11e0517c12029ea",
    "stable-sweep.csv": "d362040c75e8e0449b9f2315e62c971491e4a8a98067bb9aa45846cf3f6c8193",
}


def read_csv(path):
    with path.open(encoding="utf-8") as stream:
        return list(csv.DictReader(stream))


def measure(args, walks):
    """Read every indexed sample once. Never pass a target or camera cue to the driver."""
    baseline = read(HERE / "baseline.json")
    with TemporaryDirectory() as tmp:
        paths, index = [], []
        for i, walk in enumerate(walks):
            path = Path(tmp) / f"{i}.bin"
            packet = write_walk(walk, args.captures / walk["archive"], path, baseline, all_frames=True)
            index.extend((walk, f) for f in packet["frames"])
            paths.append(str(path))
        print("Exported", len(index), "frames from", len(paths), "recordings", flush=True)
        cp = os.pathsep.join(map(str, (tmp, KOTLIN_CLASSES, find_stdlib())))
        javac = args.jdk / "bin/javac" if args.jdk else "javac"
        java = args.jdk / "bin/java" if args.jdk else "java"
        subprocess.run([str(javac), "-cp", cp, "-d", tmp, str(DRIVER)], check=True)
        lines = subprocess.run([str(java), "-cp", cp, DRIVER.stem, ",".join(map(str, STRIDES)), *paths],
                               check=True, stdout=subprocess.PIPE, text=True).stdout.splitlines()
    fields = "frame t_us state range_m supported low_x low_z normal_low".split()
    fields += [f"{step}_{stride}_{k}" for stride in STRIDES for step in STEPS for k in FIELDS]
    rows = []
    for (walk, sample), line in zip(index, lines, strict=True):
        row = dict(zip(fields, line.split(","), strict=True))
        if any(int(row[k]) != sample[k] for k in ("frame", "t_us")):
            raise ValueError("Unpaired full-rate sample")
        kind = "real_hazard" if walk.get("real_hazard") else walk["kind"]
        target = dist(walk["target"]["xz"], sample["pose"][12:15:2]) if kind == "ahead" else None
        rows.append(dict(walk=walk["id"], kind=kind, target_m=target, **row))
    return rows


def verify(rows, controls, frozen, walks):
    """Require the original sampled geometry, low previews and speech before scoring."""
    if len(rows) != 21151 or len(frozen) != 3543 or len(walks) != 41:
        raise ValueError("Incomplete December development set")
    features = read(speed.geometry.FEATURES)["walks"]
    grouped = {}
    for walk, (name, group) in zip(walks, groupby(rows, key=lambda r: r["walk"]), strict=True):
        frames = list(group)
        if walk["id"] != name or len(frames) != walk["frames"]:
            raise ValueError("Missing or reordered walk")
        last = -1
        for i, row in enumerate(frames):
            row["frame"], row["t_us"] = int(row["frame"]), int(row["t_us"])
            if row["frame"] != i or row["t_us"] <= last:
                raise ValueError("Unexpected frame or timestamp")
            last = row["t_us"]
        grouped[name] = frames
    selected = (row for group in grouped.values() for row in group[::6])
    for row, control, old in zip(selected, controls, frozen, strict=True):
        for k in ("walk", "frame", "t_us", "state", "range_m"):
            if str(row[k]) != old[k] or str(control[k]) != old[k]:
                raise ValueError(f"Unpaired {k} at {row['walk']} {row['frame']}")
        floor = features[row["walk"]][row["frame"] // 6]
        if ((row["supported"] == "true") != (floor["floor_cells"] >= 8)
                or row["target_m"] != (float(old["target_m"]) if old["target_m"] else None)
                or control[speed.CONTROL] != old[speed.CONTROL]
                or any(row[k] != old[k] for k in ("low_x", "low_z", "normal_low"))
                or any(row["original_6_" + k] != old[k] for k in ("speed_mps", "fixed_preview", "preview"))):
            raise ValueError(f"Changed sampled preview at {row['walk']} {row['frame']}")
        row["control"] = control
        row["previous"] = old[STABLE]
    return grouped


def sample(frames, stride, offset, step, timed=True):
    """Select real frames at one phase, stopping at the old clip end."""
    if stride not in STRIDES or not 0 <= offset < stride or step not in STEPS:
        raise ValueError("Invalid depth sampling schedule")
    last = (len(frames) - 1) // 6 * 6
    prefix = f"{step}_{stride}_"
    selected = []
    for r in frames[offset:last+1:stride]:
        row = {k: r[k] for k in ("walk", "kind", "frame", "t_us", "target_m", "range_m",
                                 "normal_low", "low_x", "low_z")}
        row.update({k: r[prefix + k] for k in FIELDS})
        if not timed:
            row["preview"] = row["fixed_preview"]
        # A preview is always a low patch outside both ordinary-lane detections.
        row.update(point_x=r["low_x"], point_z=r["low_z"], control=r.get("control", {}))
        selected.append(row)
    return selected


def score(selected, frames, target, offset, warning=1500, followup=1500):
    """Move at most the first request. Off-phase runs still hear the original speech clock."""
    key = f"renewal_{warning}_{followup}"
    for r in selected:
        r[key] = r["control"].get(key, "-")
    events = selected
    if offset:
        # No sampled frame in this phase coincides with an ordinary cue. Insert
        # only actual events and the common clip end, never new preview evidence.
        ordinary = sample(frames, 6, 0, "original")
        for r in ordinary:
            r[key] = r["control"][key]
            r["preview"] = "false"
        events = sorted(selected + [r for r in ordinary if r[key] != "-" or r is ordinary[-1]],
                        key=lambda r: r["t_us"])
    speed.advance_first(events, warning, followup, stable=True)
    result = speed.review(events, f"speed_stable_{warning}_{followup}", target, key, followup, warning)
    # Use the same scoring clock for every arm, including the old 1.5 m crossing.
    crossing = next((r["t_us"] for r in frames[::6] if r["target_m"] is not None and r["target_m"] < 1.5), None)
    first = result["in_range_frame"]
    result["lead_to_1_5_us"] = crossing - frames[first]["t_us"] if first is not None and crossing is not None else None
    # Reuse the same samples for all duration pairs without retaining 176 full traces.
    if (warning, followup) != (1500, 1500):
        for r in selected:
            del r[key], r[f"speed_stable_{warning}_{followup}"], r[f"early_stable_{warning}_{followup}"]
    return result


def compare_to_previous(result, frames):
    previous = next((r for r in frames[::6] if r["previous"] == "WARNING"
                     and r["target_m"] is not None and r["target_m"] <= 2.5), None)
    first = result["in_range_frame"]
    gain = previous["t_us"] - frames[first]["t_us"] if first is not None and previous else None
    result.update(previous_in_range_frame=previous and previous["frame"], vs_previous_us=gain)


def stats(reports):
    return dict(**speed.metrics(reports),
                earlier_vs_previous=sum((r["vs_previous_us"] or 0) > 0 for r in reports),
                later_vs_previous=sum((r["vs_previous_us"] or 0) < 0 for r in reports))


def verify_reference(results, reference):
    if len(results) != len(reference):
        raise ValueError("Incomplete duration sweep")
    for actual, saved in zip(results, reference, strict=True):
        for k, value in saved.items():
            if str(actual[k]) != value:
                raise ValueError(f"Changed original duration sweep at {k}")


def timing_windows(times):
    """Ideal confirmation delays on recorded clocks, sampling entry into 2.5 m every ms.

    Start with known speed, an unchanged path and perfect depth. The first eligible
    pair ends at the second sample. Two further eligible samples and at least 200 ms
    must elapse before the request. Exclude the last second on every schedule.
    """
    if any(not 0 < b - a < 250_000 for a, b in zip(times, times[1:])):
        raise ValueError("Ideal calculation requires fresh, increasing samples")
    for entry in range(times[0], times[-1] - 1_000_000, 1000):
        pair = bisect_left(times, entry) + 1
        fire = bisect_left(times, times[pair] + 200_000, lo=pair + 2)
        yield times[fire] - entry


def ideal(rows, stride):
    delays = [us for group in rows.values() for us in timing_windows([r["t_us"] for r in group])]
    for velocity in (1.0, 1.5, 2.0):
        window = 500_000 / velocity
        leads = [window - delay for delay in delays if delay < window]
        yield dict(stride=stride, speed_mps=velocity, entries=len(delays), before_two_m=len(leads),
                   median_confirmation_us=median(delays), min_lead_us=min(leads, default=None),
                   median_lead_us=median(leads) if leads else None, max_lead_us=max(leads, default=None))


def trials(groups, targets):
    reports, phases, sweep, bounds = [], [], [], []
    reference = read_csv(speed.OUT / "stable-sweep.csv")
    for stride in STRIDES:
        for step, timed in product(STEPS, (True, False)):
            for offset in range(stride):
                arm = dict(stride=stride, step=step, timed=timed, offset=offset)
                selected = {n: sample(f, stride, offset, step, timed) for n, f in groups.items()}
                nominal = []
                for name, frames in groups.items():
                    ticks = selected[name]
                    result = score(ticks, frames, targets[name], offset)
                    compare_to_previous(result, frames)
                    if stride == 6 and not offset and any(
                            r[STABLE] != f["previous"] for r, f in zip(ticks, frames[::6], strict=True)):
                        raise ValueError("Original warning sequence changed")
                    gaps = [b["t_us"] - a["t_us"] for a, b in zip(ticks, ticks[1:])]
                    result.update(samples=len(ticks), median_gap_us=median(gaps), max_gap_us=max(gaps),
                                  insufficient=sum(r["motion"] == "insufficient_progress" for r in ticks),
                                  speed_ticks=sum(r["speed_mps"] != "null" for r in ticks),
                                  eligible=sum(r["preview"] == "true" for r in ticks))
                    nominal.append(dict(**arm, **result))
                reports.extend(nominal)
                totals = {k: sum(r[k] for r in nominal) for k in ("samples", "insufficient", "speed_ticks", "eligible")}
                phases.append(dict(**arm, **stats(nominal), **totals))
                if offset:
                    continue
                if step == "original" and timed:
                    bounds.extend(ideal(selected, stride))
                grid = []
                for w, u in speed.SWEEP:
                    outcomes = [score(selected[name], frames, targets[name], offset, w, u)
                                for name, frames in groups.items()]
                    grid.append(dict(**arm, warning_ms=w, followup_ms=u, **speed.metrics(outcomes)))
                if stride == 6:
                    verify_reference(grid, reference)
                sweep.extend(grid)
                print(arm, "earlier", phases[-1]["earlier"], "warnings", phases[-1]["warnings"], flush=True)
    return {"walks.csv": reports, "phases.csv": phases, "sweep.csv": sweep, "ideal.csv": bounds}


def main():
    args = arguments(__doc__)
    if any(digest(speed.OUT / name) != sha for name, sha in PINNED.items()):
        raise ValueError("Expected frozen December 17 speed results")
    walks = read_walks()["walks"]
    _, streams = load_streams(args)
    controls = speed.sweep_controls(args, streams[speed.COMBINED])
    rows = measure(args, walks)
    groups = verify(rows, controls, read_csv(speed.OUT / "frames.csv"), walks)
    targets = {w["id"]: w.get("target", {}).get("xz") for w in walks}
    files = trials(groups, targets)
    OUT.mkdir(parents=True, exist_ok=True)
    for name, results in files.items():
        write_csv(OUT / name, results)
    write_csv(OUT / "measurements.csv", rows, [k for k in rows[0] if k not in ("control", "previous")])
    write_csv(OUT / "controls.csv", controls, ["walk", "frame", "t_us", "state", "range_m"] +
              [f"renewal_{w}_{u}" for w, u in speed.SWEEP])
    sources = [Path(__file__), DRIVER, Path(speed.__file__), speed.DRIVER, WALKS, speed.geometry.FEATURES,
               *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class" for name in
                 ("ApproachSpeedTrial", "LiveDepthLane", "LowObstacleConfirmation", "SideInspectionTracker",
                  "SideCheckSequence"))]
    summary = dict(walks=len(groups), frames=len(rows), control_frames=len(controls),
                   source_intervals_us=dict(Counter(median(b["t_us"] - a["t_us"] for a, b in zip(f, f[1:]))
                                                    for f in groups.values())),
                   controls=PINNED, source_sha256={p.name: digest(p) for p in sources},
                   results_sha256={name: digest(OUT / name) for name in [*files, "measurements.csv", "controls.csv"]})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

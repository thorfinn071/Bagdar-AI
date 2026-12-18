"""Causal speed and straight-line time-to-contact experiment for development recordings only."""

from collections import Counter
import csv
from itertools import groupby
import json
from math import dist, isfinite
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import stage3_features as geometry
from audit_side_check import DRIVER, replay, write_csv
from evaluate_lidar import SAMPLES, read
from export_lidar import CAPTURE_PACKAGE, INPUTS, KOTLIN_CLASSES, digest, read_png
from investigate_interruptions import COMBINED, OUT as AUDIT, SWEEP, compare
from replay_speech_timing import FROZEN, REFERENCE, TIMINGS, check, followups
from replay_turns import arguments, load_streams
from stage3_results import MARKS, triangulate
from walk_geometry import WALKS, load_odometry, read_walks, walk_stem

OUT = AUDIT.parent / "speed"
CONTROL = "renewal_1500_1500"
# 1.5 s simulated warning plus 1, 1.5 or 2 s for sensitivity only.
# Zero means no time threshold on the same paired observations.
HORIZONS = {"fixed": (0, 0), **{f"ttc{ms}": (ms, 0) for ms in (2500, 3000, 3500)},
            **{f"mark{ms}": (ms, 1.5) for ms in (1000, 1500, 2000)}}
BASELINE = AUDIT / "followups.csv"
BASELINE_SHA = "1a9d35ed4c70f6163c2b5d36a6b4d8be78b39771d57adb82bd8a83223d40435c"


def inputs(runs, captures):
    """Keep only current validity and a single depth-localized chair. No targets."""
    features = read(geometry.FEATURES)["walks"]
    packets = read(SAMPLES)["walks"]
    result = {}
    for run, spec, packet in zip(runs, read_walks()["walks"], packets, strict=True):
        name = spec["id"]
        path = captures / spec["archive"]
        meta = INPUTS / (walk_stem(name) + ".json")
        if (spec["split"] != "dev" or packet["walk"] != name or spec["sha256"] != packet["sha256"]
                or digest(path) != packet["sha256"] or digest(meta) != packet["meta_sha256"]):
            raise ValueError(f"Unexpected development input for {name}")
        with ZipFile(path) as archive:
            prefix, _ = load_odometry(archive)
            for tick, sample, rgb, feat in zip(run, packet["frames"], read(meta)["frames"], features[name], strict=True):
                k = name, tick["frame"], tick["t_us"]
                if tick["walk"] != name or k in result or any(
                        (s["frame"], s["t_us"]) != k[1:] for s in (sample, rgb, feat)):
                    raise ValueError("Unpaired approach input")
                valid = tick["valid"] and feat["floor_cells"] >= 8
                chairs = [b for b in rgb["detections"] if b[0] == "chair" and b[1] >= .5]
                point = None
                if valid and len(chairs) == 1:
                    i = tick["frame"]
                    depth = read_png(archive, f"{prefix}depth/{i:06d}.png", {"I;16", "I;16B"})[::2, ::2]
                    conf = read_png(archive, f"{prefix}confidence/{i:06d}.png", {"L"})[::2, ::2]
                    points = geometry.project(sample, packet["native_size"], depth, conf)
                    chair = geometry.object_support(chairs[0], *points, tick["origin"], tick["optical"])
                    if chair is not None:
                        point = chair["xz"]
                result[k] = valid, point
    return result


def verify(rows):
    if digest(REFERENCE) != FROZEN or digest(BASELINE) != BASELINE_SHA:
        raise ValueError("Expected December 15 and 17 replay controls")
    with REFERENCE.open(encoding="utf-8") as f:
        check(rows, list(csv.DictReader(f)), COMBINED, TIMINGS)
    # All warnings must agree with the original combined turn run. Recover
    # every retained UNKNOWN from the pinned renewal experiment as well.
    with BASELINE.open(encoding="utf-8") as f:
        expected = {(r["walk"], int(r["trial_frame"]), int(r["warning_ms"]), int(r["followup_ms"]))
                    for r in csv.DictReader(f) if r["stream"] == COMBINED and r["trial_frame"]}
    compare(rows, COMBINED, TIMINGS)
    for w, u in TIMINGS:
        for r in rows:
            key = r["walk"], r["frame"], w, u
            cue = "WARNING" if r[f"immediate_{w}_{u}"] == "WARNING" else "UNKNOWN" if key in expected else "-"
            if r[f"renewal_{w}_{u}"] != cue:
                raise ValueError(f"Control request changed at {key}")


def advance_first(frames, w, u, stable=False, fixed=False):
    """One approach per recording. Move only the first speech request.

    The control detector runs on its original clock. Deduplicate its first
    request only if a fresh patch links it to the earlier low warning.
    Preserve the ordinary warning at or below 1.15 m, when the match
    breaks or expires, and on every subsequent request.
    """
    key = f"renewal_{w}_{u}"
    policy = "stable_fixed" if fixed else "stable" if stable else "first"
    eligible = "fixed_preview" if fixed else "preview"
    stream = f"speed_{policy}_{w}_{u}"
    early = f"early_{policy}_{w}_{u}"
    issued = finished = False
    anchor = None
    count = 0
    last = None
    for r in frames:
        r[stream], r[early] = r[key], "false"
        if finished:
            continue
        now = r["t_us"]
        point = None if r["low_x"] == "null" else (float(r["low_x"]), float(r["low_z"]))
        valid = (r["motion"] not in ("unavailable", "out_of_order") and point is not None
                 and all(map(isfinite, point)))
        continuous = last is not None and 0 < now - last < 250_000
        last = now
        if anchor is not None:
            if not valid or not continuous or now - sent >= 2_000_000 or dist(point, anchor) > .20:
                anchor = None
        if r[key] != "-":
            if (r[key] == "WARNING" and anchor is not None and r["normal_low"] == "true"
                    and float(r["range_m"]) > 1.15):
                r[stream] = "-"
            finished = True
        elif not issued and valid and r[eligible] == "true":
            if not count or not continuous or dist(point, candidate) > .20:
                candidate, since, count = point, now, 0
            count += 1
            if (stable or fixed) and (count < 3 or now - since < 200_000):
                continue
            r[stream], r[early] = "WARNING", "true"
            anchor, sent = point, now
            issued = True
        else:
            count = 0


def review(frames, stream, target, control_key=CONTROL, followup_ms=1500, warning_ms=1500):
    """Score after replay. Distances to saved points are development proxies only."""
    control = [r for r in frames if r[control_key] == "WARNING"]
    warnings = [r for r in frames if r[stream] == "WARNING"]
    early = [r for r in warnings if stream != control_key and r[stream.replace("speed_", "early_")] == "true"]
    start = next((r for r in warnings if r["target_m"] is not None and r["target_m"] <= 2.5), None)
    original = next((r for r in control if r["target_m"] is not None and r["target_m"] <= 2.5), None)
    crossing = next((r for r in frames if r["target_m"] is not None and r["target_m"] < 1.5), None)
    timing = Counter(r["outcome"] for r in followups(frames, stream, followup_ms))
    first = warnings[0] if warnings else None
    new = early[0] if early else None
    error = dist(target, [float(new["point_x"]), float(new["point_z"])]) if target is not None and new else None
    moved = {r["frame"] for r in control[1:]} - {r["frame"] for r in warnings}
    overlap = sum(b["t_us"] - a["t_us"] < warning_ms * 1000 for a, b in zip(warnings, warnings[1:]))
    return dict(stream=stream, walk=frames[0]["walk"], kind=frames[0]["kind"],
                warnings=len(warnings), early=len(early), first_frame=first and first["frame"],
                early_frame=new and new["frame"], changed_reminders=len(moved), warning_overlap=overlap,
                first_gain_us=(control[0]["t_us"] - first["t_us"] if first and control else None),
                first_speed_mps=first and first["speed_mps"], first_ttc_s=first and first["ttc_s"],
                first_target_m=first and first["target_m"], patch_error_m=error,
                in_range_frame=start and start["frame"], in_range_m=start and start["target_m"],
                gain_us=(original["t_us"] - start["t_us"] if original and start else None),
                lead_to_1_5_us=(crossing["t_us"] - start["t_us"] if crossing and start else None),
                beyond=sum(r["target_m"] is not None and r["target_m"] > 2.5 for r in warnings),
                lost=bool(original and not start), repeats=max(0, len(warnings) - 1),
                unknown=sum(timing.values()), replaced=timing["replaced"], cancelled=timing["cancelled"],
                time_available=timing["time_available"], clip_ended=timing["clip_ended"],
                side=sum(r[stream].startswith("CHECK_") for r in frames))


def metrics(walks):
    ahead = [w for w in walks if w["kind"] == "ahead"]
    measured = [w["in_range_m"] for w in ahead if w["in_range_m"] is not None]
    result = dict(in_range=len(measured), misses=len(ahead) - len(measured),
                  at_least_1_5=sum(x >= 1.5 for x in measured),
                  median_m=median(measured) if measured else None,
                  earlier=sum((w["gain_us"] or 0) > 0 for w in ahead),
                  later=sum((w["gain_us"] or 0) < 0 for w in ahead))
    for kind in ("empty", "beside", "real_hazard"):
        result[kind] = sum(bool(w["warnings"]) for w in walks if w["kind"] == kind)
    for key in ("warnings", "early", "repeats", "changed_reminders", "warning_overlap", "lost", "beyond", "side", "unknown",
                "time_available", "clip_ended", "replaced", "cancelled"):
        result[key] = sum(w[key] for w in walks)
    return result


def camera_check(groups, names):
    """Score the two disputed points again using the earlier RGB annotations."""
    checks = []
    for packet in read(SAMPLES)["walks"]:
        name = packet["walk"]
        if name not in MARKS:
            continue
        samples = {s["frame"]: s for s in packet["frames"]}
        point = triangulate(samples, MARKS[name], packet["native_size"])["xyz"][::2]
        frames = [dict(r, target_m=dist(point, samples[r["frame"]]["pose"][12:15:2])) for r in groups[name]]
        checks.extend(review(frames, stream, point) for stream in names)
    if len(checks) != len(names) * len(MARKS):
        raise ValueError("Incomplete sensitivity comparison")
    return checks


def cadence(speed, period_ms):
    """Ideal timing bound, not a depth simulation. Start with a reliable velocity.

    At each possible millisecond phase after entering 2.5 m, assume a point
    on every sample. The second point is the first eligible pair. Measure
    how much of the 0.5 m extension remains after the stability check.
    """
    gains = []
    for phase_ms in range(period_ms):
        rows = []
        t = phase_ms
        while speed * t < 500:  # metres/second times milliseconds gives millimetres
            eligible = bool(rows) and 1000 - speed * t <= 2000 * speed
            rows.append(dict(t_us=t * 1000, low_x="0", low_z="-2.5", motion="extended",
                             preview=str(eligible).lower(), **{CONTROL: "-"}))
            t += period_ms
        advance_first(rows, 1500, 1500, stable=True)
        gains.extend(500 / speed - r["t_us"] / 1000 for r in rows if r["early_stable_1500_1500"] == "true")
    return dict(speed_mps=speed, period_ms=period_ms, phases=period_ms, before_two_m=len(gains),
                min_lead_ms=min(gains, default=None), max_lead_ms=max(gains, default=None))


def sweep_controls(args, cues):
    """Reconstruct and verify the December 17 speech controls for all duration pairs."""
    controls = replay(args, False, cues, timings=SWEEP, renewal=True)
    with REFERENCE.open(encoding="utf-8") as f:
        check(controls, list(csv.DictReader(f)), COMBINED, SWEEP)
    counts, events = compare(controls, COMBINED, SWEEP)
    with TemporaryDirectory() as tmp:
        for data, expected in [(counts, "d228942dbfe6227c4720d96a28eab40c1c8d53e3a0335d5971a2b14b4de4bd86"),
                               (events, "8b975450ffeeb4450d2434d618077299d0b9d68199f626f40e7e58742c278f5e")]:
            path = Path(tmp) / "control.csv"
            write_csv(path, data)
            if digest(path) != expected:
                raise ValueError("The December 17 speech sweep changed")
    return controls


def sweep(args, cues, rows, specs):
    """Use the same geometry against a fresh control for every duration pair."""
    controls = sweep_controls(args, cues)
    for a, b in zip(controls, rows, strict=True):
        if any(a[k] != b[k] for k in ("walk", "frame", "t_us", "range_m", "state", "support")):
            raise ValueError("Unpaired speed and speech measurements")
        for k in ("low_x", "low_z", "normal_low", "preview", "motion", "speed_mps", "ttc_s", "point_x", "point_z"):
            a[k] = b[k]
    groups = [list(g) for _, g in groupby(controls, key=lambda r: r["walk"])]
    results = []
    for w, u in SWEEP:
        reports = []
        for group in groups:
            advance_first(group, w, u, stable=True)
            target = specs[group[0]["walk"]].get("target", {}).get("xz")
            reports.append(review(group, f"speed_stable_{w}_{u}", target, f"renewal_{w}_{u}", u, w))
        results.append(dict(warning_ms=w, followup_ms=u, **metrics(reports)))
    return results


def main():
    args = arguments(__doc__)
    runs, streams = load_streams(args)
    rows = replay(args, False, streams[COMBINED], timings=TIMINGS, renewal=True,
                  approach=inputs(runs, args.captures), horizons=HORIZONS)
    verify(rows)
    specs = {w["id"]: w for w in read_walks()["walks"]}
    groups = {name: list(g) for name, g in groupby(rows, key=lambda r: r["walk"])}
    if len(groups) != 41 or set(groups) != set(specs) or sum(map(len, groups.values())) != len(rows):
        raise ValueError("Incomplete recording set")
    walks, totals, sensitivity, cutoffs = [], {}, [], []
    trials = [*HORIZONS, "first", "stable_fixed", "stable"]
    for w, u in TIMINGS:
        control = f"renewal_{w}_{u}"
        for group in groups.values():
            advance_first(group, w, u)
            advance_first(group, w, u, stable=True, fixed=True)
            advance_first(group, w, u, stable=True)
        for policy in ["control", *trials]:
            stream = control if policy == "control" else f"speed_{policy}_{w}_{u}"
            reports = [review(group, stream, specs[name].get("target", {}).get("xz"), control, u, w)
                       for name, group in groups.items()]
            stats = metrics(reports)
            stats["changed_vs_stable_fixed"] = None
            if policy == "stable":
                stats["changed_vs_stable_fixed"] = sum(
                    r[stream] != r[f"speed_stable_fixed_{w}_{u}"] for r in rows)
            sensitivity.append(dict(policy=policy, warning_ms=w, followup_ms=u, **stats))
            cutoffs.extend(dict(policy=policy, warning_ms=w, followup_ms=u, **event)
                           for event in followups(rows, stream, u) if event["outcome"] in ("replaced", "cancelled"))
            if w == u == 1500:
                totals[policy] = stats
                walks.extend(reports)
                print(policy, *(f"{k}={stats[k]}" for k in
                                ("earlier", "later", "misses", "warnings", "early", "replaced")))
    grid = sweep(args, streams[COMBINED], rows, specs)
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "stable-sweep.csv", grid)
    write_csv(OUT / "cadence.csv", [cadence(v, p) for p in (100, 200) for v in (.5, 1., 1.5, 2.)])
    names = [CONTROL] + [f"speed_{key}_1500_1500" for key in trials]
    write_csv(OUT / "walks.csv", walks)
    write_csv(OUT / "camera-check.csv", camera_check(groups, names))
    write_csv(OUT / "timings.csv", sensitivity)
    write_csv(OUT / "cutoffs.csv", cutoffs, "policy warning_ms followup_ms walk frame t_us outcome observed_us next_frame next".split())
    fields = "walk kind frame t_us target_m state range_m motion speed_mps patch point_x point_z ttc_s".split()
    fields += ["low_x", "low_z", "normal_low", "fixed_preview", "preview"] + names
    fields += [f"early_{key}_1500_1500" for key in trials]
    write_csv(OUT / "frames.csv", rows, fields)
    files = [WALKS, SAMPLES, geometry.FEATURES, BASELINE, DRIVER,
             Path(__file__), Path(__file__).with_name("audit_side_check.py"),
             *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class" for name in
               ("LiveDepthLane", "ApproachSpeedTrial", "ApproachEstimate", "SideCheckSequence")),
             OUT / "frames.csv", OUT / "walks.csv", OUT / "camera-check.csv", OUT / "timings.csv",
             OUT / "cutoffs.csv", OUT / "stable-sweep.csv", OUT / "cadence.csv"]
    summary = dict(recordings=len(specs), ticks=len(rows), speech_ms=1500, timing_pairs=len(TIMINGS),
                   sweep_pairs=len(grid), motion=Counter(r["motion"] for r in rows),
                   speed_ticks=sum(r["speed_mps"] != "null" for r in rows),
                   ttc_ticks=sum(r["ttc_s"] != "null" for r in rows),
                   unavailable_ticks=sum(r["state"] == "UNAVAILABLE" for r in rows),
                   controls_s={kind: sum(g[-1]["t_us"] - g[0]["t_us"] for g in groups.values()
                                         if g[0]["kind"] == kind) / 1e6 for kind in ("empty", "beside")},
                   streams=totals, sha256={"control_frames.csv": digest(REFERENCE),
                                          **{f.name: digest(f) for f in files}})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

"""Stress the every-second-frame low preview and ordinary warnings. Development only."""

from collections import Counter
import csv
from dataclasses import dataclass
from itertools import groupby
import json
import os
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory

from audit_side_check import write_csv
import replay_depth_cadence as cadence
import replay_approach_speed as speed
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest, find_stdlib, write_walk
from replay_turns import arguments, load_streams
from walk_geometry import HERE, WALKS, read_walks

OUT = cadence.OUT.parent / "stress"
DRIVER = HERE / "DepthStress.java"
PINNED = {"measurements.csv": "7ffc6f724538967b42f86596192eca77d06f2788d26089b7c827ee5716b4a9d5",
          "controls.csv": "077be95de440e9472265dad4dbf5a71a3cf9595e5f04b1d05ad4c7f6fb3ad4cb",
          "walks.csv": "c2b700813fccdb4f8f7c132844f8a42d432a1aeb0fc16f4da4c7d682ddf453bb"}
CONTROL, TRIAL = speed.CONTROL, cadence.STABLE
FIELDS = "state range_m low_x low_z normal_low motion preview".split() + [CONTROL]
SKIP, INVALID, TTL_US = -2, -1, 250_000
JITTER_MS = (8, 20, 55, 14, 105, 12, 30, 18, 75, 15, 25)


@dataclass(frozen=True)
class Plan:
    mode: str
    phase: int = 0
    ordinary_only: bool = False

    def arrivals(self, times):
        """Source-indexed costs, independent of any worker's admission decisions."""
        for index, t in enumerate(times):
            pos = (t - self.phase * 500_000) % 2_000_000
            delay = 0
            if self.mode == "single" and index % 10 == self.phase:
                delay = INVALID
            elif self.mode.startswith("gap_") and pos < int(self.mode[4:]) * 1000:
                delay = INVALID
            elif self.mode == "silent_300" and pos < 300_000:
                delay = SKIP
            elif self.mode == "fixed_20":
                delay = 20_000
            elif self.mode == "jitter":
                delay = JITTER_MS[(index + self.phase) % len(JITTER_MS)] * 1000
            elif self.mode == "stall":
                delay = 275_000 if pos < 100_000 else 12_000
            elif self.mode == "combined":
                delay = INVALID if pos < 300_000 else JITTER_MS[(index + self.phase) % len(JITTER_MS)] * 1000
            yield delay

    def schedule(self, times):
        """One non-queueing worker. Source timestamps stay on the recording clock."""
        times = tuple(times)
        end = -1
        for index, (t, delay) in enumerate(zip(times, self.arrivals(times), strict=True)):
            if (self.ordinary_only and index % 3) or t < end:
                yield SKIP
                continue
            end = t + max(0, delay)
            yield delay


PRIMARY = [Plan("clean"), Plan("fixed_20")] + [
    Plan(name, phase) for name, count in (("single", 10), ("gap_100", 4), ("gap_300", 4),
                                         ("gap_600", 4), ("silent_300", 4), ("jitter", len(JITTER_MS)),
                                         ("stall", 4), ("combined", 4)) for phase in range(count)]
PLANS = PRIMARY + [Plan(p.mode, p.phase, True) for p in PRIMARY
                   if p.mode in ("clean", "jitter", "stall", "combined")]


def references():
    if any(digest(cadence.OUT / k) != v for k, v in PINNED.items()):
        raise ValueError("Expected the full December 18 cadence inputs")
    frames = cadence.read_csv(cadence.OUT / "measurements.csv")
    groups = {}
    for name, group in groupby(frames, key=lambda r: r["walk"]):
        rows = list(group)
        for r in rows:
            r["frame"], r["t_us"] = int(r["frame"]), int(r["t_us"])
            r["target_m"] = float(r["target_m"]) if r["target_m"] else None
        groups[name] = rows[:(len(rows)-1)//6*6+1:2]
    controls = cadence.read_csv(cadence.OUT / "controls.csv")
    for r, saved in zip((r for group in groups.values() for r in group[::3]), controls, strict=True):
        if any(str(r[k]) != saved[k] for k in ("walk", "frame", "t_us")):
            raise ValueError("Unpaired control frame")
        r[CONTROL] = saved[CONTROL]
    expected = {r["walk"]: r for r in cadence.read_csv(cadence.OUT / "walks.csv")
                if (r["step"], r["stride"], r["timed"], r["offset"]) == ("scaled", "2", "False", "0")}
    if set(expected) != set(groups) or len(groups) != 41 or sum(map(len, groups.values())) != 10547:
        raise ValueError("Incomplete cadence reference")
    return groups, expected


def build(args, tmp):
    cp = os.pathsep.join(map(str, (tmp, KOTLIN_CLASSES, find_stdlib())))
    javac = args.jdk / "bin/javac" if args.jdk else "javac"
    java = args.jdk / "bin/java" if args.jdk else "java"
    subprocess.run([str(javac), "-cp", cp, "-d", tmp, str(cadence.DRIVER), str(DRIVER)], check=True)
    return [str(java), "-cp", cp, DRIVER.stem]


def schedules(frames):
    times = [r["t_us"] for r in frames]
    return list(zip(*(p.schedule(times) for p in PLANS), strict=True))


def export(args, groups, folder, command, destination, *, plans=None):
    """Share stateless depth geometry only. Each run rebuilds all temporal evidence."""
    _, streams = load_streams(args)
    cues = streams[speed.COMBINED].copy()
    baseline = cadence.read(HERE / "baseline.json")
    paths = []
    for i, spec in enumerate(read_walks()["walks"]):
        name = spec["id"]
        path = Path(folder) / f"{i}.bin"
        paths.append(str(path))
        packet = write_walk(spec, args.captures / spec["archive"], path, baseline, all_frames=True)
        frames = groups[name]
        matrix = schedules(frames) if plans is None else plans[name]
        with Path(str(path) + ".plan").open("w", encoding="ascii") as file:
            print(len(matrix[0]), file=file)
            for r, ticks in zip(frames, matrix, strict=True):
                index, t = r["frame"], r["t_us"]
                if packet["frames"][index]["t_us"] != t:
                    raise ValueError("Unpaired raw measurement")
                print(index, t, cues.pop((name, index, t), "-"), *ticks, sep=",", file=file)
    if cues:
        raise ValueError("Unpaired fusion requests")
    print("Replaying", len(paths), "archives across", len(matrix[0]), "schedules", flush=True)
    with destination.open("w", encoding="ascii") as output:
        subprocess.run([*command, *paths], check=True, stdout=output)


def decode(line, source, cost):
    if (cost == SKIP) != (line == ""):
        raise ValueError("Unpaired worker result")
    if cost == SKIP:
        return None
    r = dict(zip(FIELDS, line.split(","), strict=True))
    r.update(frame=source["frame"], t_us=source["t_us"], done_us=source["t_us"] + max(0, cost),
             target_m=source.get("target_m"), walk=source.get("walk", "script"))
    if (cost == INVALID or cost >= TTL_US) and (
            r["state"] != "UNAVAILABLE" or r["preview"] == "true" or r[CONTROL] == "WARNING"):
        raise ValueError("Warning from missing or stale information")
    return r


def requests(ticks, end_us, ordinary_only=False):
    # Pairing, the 200 ms span and duplicate expiry use source time as before.
    # Compare speech starts and interruptions at decision time. Never extend a clip.
    events = [r for r in ticks if r and r["done_us"] <= end_us]
    if any(b["t_us"] <= a["t_us"] or b["t_us"] < a["done_us"] for a, b in zip(events, events[1:])):
        raise ValueError("Unexpected overlap or reversal in single-worker simulation")
    if ordinary_only:
        for r in events:
            r[TRIAL], r["early_stable_1500_1500"] = r[CONTROL], "false"
    else:
        speed.advance_first(events, 1500, 1500, stable=True)
    return [dict(r, source_us=r["t_us"], t_us=r["done_us"]) for r in events
            if r[CONTROL] != "-" or r[TRIAL] != "-"]


def score(plan, frames, costs, events, reference):
    source = frames[0]
    def inside(r):
        return r["target_m"] is not None and r["target_m"] <= 2.5
    warnings = [r for r in events if r[TRIAL] == "WARNING"]
    ordinary = [r for r in events if r[CONTROL] == "WARNING"]
    first = next((r for r in warnings if inside(r)), None)
    regular = next((r for r in ordinary if inside(r)), None)
    moved = sum(r["early_stable_1500_1500"] == "true" for r in warnings)
    delta = first["t_us"] - reference["t_us"] if first and reference else None
    crossing = next((r["t_us"] for r in frames[::3] if inside(r) and r["target_m"] < 1.5), None)
    end = dict(walk=source["walk"], t_us=frames[-1]["t_us"], **{TRIAL: "-"})
    outcomes = list(speed.followups([*events, end], TRIAL, 1500))
    speech = Counter(e["outcome"] for e in outcomes)
    gaps = {r["frame"] for r in events if r["state"] == "UNAVAILABLE"}
    scheduled = costs[::3] if plan.ordinary_only else costs
    return dict(mode=plan.mode, phase=plan.phase, ordinary_only=plan.ordinary_only,
                walk=source["walk"], kind=source["kind"],
                scheduled=len(scheduled), skipped=scheduled.count(SKIP), invalid=costs.count(INVALID),
                skipped_ordinary=costs[::3].count(SKIP),
                expired=sum(d >= TTL_US for d in costs),
                ordinary=len(ordinary), warnings=len(warnings), early=moved, extra=len(warnings)-len(ordinary),
                first_frame=warnings[0]["frame"] if warnings else None,
                in_range_frame=first and first["frame"], in_range_m=first and first["target_m"],
                decision_us=first and first["t_us"], clean_frame=reference and reference["frame"],
                change_us=delta, ordinary_in_range=regular and regular["frame"],
                ordinary_us=regular and regular["t_us"],
                lead_us=crossing-first["t_us"] if crossing is not None and first else None,
                overlap=sum(b["t_us"]-a["t_us"] < 1_500_000 for a, b in zip(warnings, warnings[1:])),
                side=sum(r[TRIAL].startswith("CHECK_") for r in events),
                unknown=sum(speech.values()), replaced=speech["replaced"], cancelled=speech["cancelled"],
                replaced_from_gap=sum(e["outcome"] == "replaced" and e["frame"] in gaps for e in outcomes),
                time_available=speech["time_available"], clip_ended=speech["clip_ended"])


def totals(rows):
    ahead = [r for r in rows if r["kind"] == "ahead"]
    changes = [r["change_us"] for r in ahead if r["change_us"] is not None]
    if len(rows) != 41 or len(ahead) != 20:
        raise ValueError("Incomplete evaluation")
    counts = {k: sum(r[k] for r in rows) for k in (
        "scheduled skipped skipped_ordinary invalid expired ordinary warnings early extra overlap side unknown "
        "replaced cancelled replaced_from_gap time_available clip_ended").split()}
    return dict(mode=rows[0]["mode"], phase=rows[0]["phase"], ordinary_only=rows[0]["ordinary_only"], **counts,
                misses=sum(r["in_range_frame"] is None for r in ahead),
                ordinary_misses=sum(r["ordinary_in_range"] is None for r in ahead),
                at_least_1_5=sum((r["in_range_m"] or 0) >= 1.5 for r in ahead),
                later=sum(x > 0 for x in changes), earlier=sum(x < 0 for x in changes),
                over_250ms=sum(x > TTL_US for x in changes),
                median_change_us=median(changes) if changes else None, worst_change_us=max(changes, default=None),
                **{kind: sum(bool(r["warnings"]) for r in rows if r["kind"] == kind)
                   for kind in ("empty", "beside", "real_hazard")})


def evaluate(groups, expected, raw):
    reports, trace = [[] for _ in PLANS], []
    with raw.open(encoding="ascii") as file:
        for name, frames in groups.items():
            results = [[] for _ in PLANS]
            matrix = schedules(frames)
            for r, delays in zip(frames, matrix, strict=True):
                head, *outputs = next(file).rstrip("\r\n").split("|")
                if head != f"{r['frame']},{r['t_us']}":
                    raise ValueError(f"Misaligned sensor tick in {name}")
                for i, (value, delay) in enumerate(zip(outputs, delays, strict=True)):
                    results[i].append(decode(value, r, delay))
                clean = results[0][-1]
                if (any(clean[k] != r[k] for k in FIELDS[:5]) or clean[CONTROL] != r.get(CONTROL, "-")
                        or clean["preview"] != r["scaled_2_fixed_preview"]
                        or clean["motion"] != r["scaled_2_motion"]):
                    raise ValueError(f"Clean control changed at {name} {r['frame']}: {clean}")
            original = expected[name]
            frame = original["in_range_frame"]
            reference = frames[int(frame)//2] if frame else None
            for i, (plan, data, costs) in enumerate(zip(PLANS, results, zip(*matrix), strict=True)):
                events = requests(data, frames[-1]["t_us"], plan.ordinary_only)
                record = score(plan, frames, costs, events, reference)
                if i == 0:
                    for k in ("warnings", "early", "first_frame", "in_range_frame", "unknown", "replaced",
                              "cancelled", "time_available", "clip_ended"):
                        actual = record[k]
                        if ("" if actual is None else str(actual)) != original[k]:
                            raise ValueError(f"Clean score changed for {name} {k}")
                reports[i].append(record)
                for event in events:
                    trace.append(dict(mode=plan.mode, phase=plan.phase, ordinary_only=plan.ordinary_only,
                                      walk=name, frame=event["frame"], state=event["state"],
                                      injected_us=costs[event["frame"]//2],
                                      source_us=event["source_us"], decision_us=event["t_us"],
                                      ordinary=event[CONTROL], candidate=event[TRIAL], target_m=event["target_m"]))
        if file.read():
            raise ValueError("Unexpected trailing measurement")
    return {"runs.csv": [totals(group) for group in reports],
            "walks.csv": [r for group in reports for r in group], "requests.csv": trace}


def scripts():
    """The scorer knows the change time. The JVM sees only pose, range and support."""
    # One selected surface hands over to another before ordinary depth reaches 2 m.
    # The same centre is a repeated-target control. Other centres are separate labels.
    for x_cm in (0, 15, 19, 21, 30):
        for gap, code in (("continuous", 0), ("missing", INVALID), ("silent", SKIP)):
            sequence = [(i, -.05*i, 0 if i < 12 else x_cm/100, -2.75, code if i == 11 else 0)
                        for i in range(27)]
            yield dict(case="handoff", shift_cm=x_cm, gap=gap, gap_ticks=int(code != 0),
                       second_tick=12, end_tick=26, second_range=2.15), sequence
    # Pause for 1.2 s after the preview. The second ordinary low sample at
    # tick 28 now falls exactly two seconds after the preview at tick 8.
    for x_cm in (0, 15, 21):
        for delta in (-1, 0, 1):
            sequence = [(i, -.05*(min(i, 8) + max(0, i-20)), 0 if i < 24 else x_cm/100, -2.75, 0)
                        for i in range(36)]
            yield dict(case="expiry", shift_cm=x_cm, gap="continuous", gap_ticks=0, adjustment_us=delta,
                       second_tick=24, end_tick=35, second_range=2.15), sequence
    # Two depth-confirmed low objects. Static pose isolates speech re-arming.
    # Each gap tick reports either observed absence, explicit error or no frame.
    for length in (0, 1, 5, 10, 11, 17, 18, 20):
        for gap, code in ([("continuous", 0)] if not length else
                          [("observed_absence", 0), ("missing", INVALID), ("silent", SKIP)]):
            for metres in (1.3, .95):
                start = 6 + length
                sequence = [(i, 0, 0, -1.65, 0) for i in range(6)]
                sequence.extend((i, 0, 0, -4., code) for i in range(6, start))
                sequence.extend((i, 0, 0, -metres, 0) for i in range(start, start+26))
                yield dict(case="ordinary", shift_cm=0, gap=gap, gap_ticks=length,
                           second_tick=start, end_tick=start+25, second_range=metres), sequence
    for length in (4, 8, 12):
        sequence = [(i, 0, 0, -1.65 if i < 6 else -.95 if i < 6+length else -4., 0) for i in range(32)]
        yield dict(case="brief", shift_cm=0, gap="continuous", gap_ticks=0,
                   second_tick=6, end_tick=5+length, second_range=.95), sequence


def scripted_runs(command, cases):
    """Pair each source tick with its detector result and optional shadow diagnostics."""
    def source_us(spec, i):
        return i*100_000 + (spec.get("adjustment_us", 0) if i == 28 else 0)

    payload = "".join(f"{i*6},{source_us(spec, i)},{pose},{x},{z},{delay}\n"
                      for spec, seq in cases for i, pose, x, z, delay in seq)
    responses = subprocess.run(command, input=payload, text=True, check=True, stdout=subprocess.PIPE)
    lines = iter(responses.stdout.splitlines())
    for spec, samples in cases:
        ticks, diagnostics = [], []
        for i, _, _, _, cost in samples:
            value, _, trace = next(lines).partition("\t")
            ticks.append(decode(value, dict(frame=i*6, t_us=source_us(spec, i)), cost))
            diagnostics.append((trace, cost))
        spec.setdefault("adjustment_us", 0)
        yield spec, ticks, diagnostics
    if next(lines, None) is not None:
        raise ValueError("Trailing script result")


def two_objects(command):
    results = []
    for spec, ticks, _ in scripted_runs(command, list(scripts())):
        start, end = spec["second_tick"] * 100_000, spec["end_tick"] * 100_000
        events = requests(ticks, ticks[-1]["t_us"])
        def times(column):
            return [r["t_us"] for r in events if r[column] == "WARNING"]
        ordinary, warnings = times(CONTROL), times(TRIAL)
        if not warnings or warnings[0] >= start:
            raise ValueError("Expected a first warning before the scripted boundary")
        ordinary_second = next((t for t in ordinary if start <= t <= end), None)
        second = next((t for t in warnings if start <= t <= end), None)
        results.append(dict(**spec, first_us=warnings[0], ordinary_second_us=ordinary_second,
                            candidate_second_us=second, suppressed=ordinary_second is not None and second is None,
                            second_delay_us=None if second is None else second-start,
                            overlap=any(b-a < 1_500_000 for a, b in zip(warnings, warnings[1:])),
                            requests_us=" ".join(map(str, warnings))))
    return results


def main():
    args = arguments(__doc__)
    groups, expected = references()
    with TemporaryDirectory() as tmp:
        cmd = build(args, tmp)
        pairs = two_objects(cmd)
        raw = Path(tmp) / "results.txt"
        export(args, groups, tmp, cmd, raw)
        files = evaluate(groups, expected, raw)
        files["pairs.csv"] = pairs
        trace_hash = digest(raw)
    OUT.mkdir(parents=True, exist_ok=True)
    for name, data in files.items():
        write_csv(OUT / name, data)
    sources = [Path(__file__), DRIVER, cadence.DRIVER, Path(speed.__file__), WALKS,
               *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class" for name in
                 ("ApproachSpeedTrial", "LiveDepthLane", "LowObstacleConfirmation", "SideInspectionTracker",
                  "ForwardWarningTrial", "RecentCentreStop", "SideCheckSequence", "LiveDepthReading"))]
    summary = dict(development_recordings=len(groups), schedules=len(PRIMARY),
                   ordinary_only=len(PLANS)-len(PRIMARY), synthetic_cases=len(pairs),
                   phrase_ms=1500, clean_inputs=PINNED, worker_trace_sha256=trace_hash,
                   sources={p.name: digest(p) for p in sources},
                   results={name: digest(OUT / name) for name in files})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    for mode, runs in groupby(files["runs.csv"][:len(PRIMARY)], key=lambda r: r["mode"]):
        runs = list(runs)
        print(mode, len(runs), "schedules", {k: sum(r[k] for r in runs) for k in
              ("misses", "real_hazard", "over_250ms", "overlap", "replaced")})


if __name__ == "__main__":
    main()

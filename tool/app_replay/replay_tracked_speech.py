"""Compare fresh second-obstacle speech requests in desktop replay. No live speech."""

from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from tempfile import TemporaryDirectory

from audit_side_check import write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
import replay_depth_priority as priority
from replay_turns import arguments
import stress_depth as stress

OUT = priority.OUT.parent / "tracked-speech"
TRACKING_HASH = "29c9a7aa1bc69d19efa75a97611d2a8994e051a59e02c26004a459a28452f01e"
POLICIES = ("wait", "near", "always")
DURATIONS_MS = (1000, 1500, 2000)


def command(worker, duration_ms):
    return [worker[0], "-Dbagdar.trackedSpeech=true", f"-Dbagdar.warningMs={duration_ms}", *worker[1:]]


def sensitivity():
    """Vary distance, visibility and delivery independently, plus repeat controls."""
    for metres in (.95, 1., 1.01, 1.30, 1.65):
        for length in (4, 8, 12):
            for gap in ("continuous", "jitter", "missing", "silent", "stale"):
                sequence = []
                for i in range(32):
                    cost = (8, 70, 15, 95)[i % 4] * 1000 if gap == "jitter" else 0
                    if gap in ("missing", "silent") and i in (15, 16):
                        cost = stress.INVALID if gap == "missing" else stress.SKIP
                    if gap == "stale" and 14 <= i <= 16:
                        cost = stress.TTL_US if i == 14 else stress.SKIP
                    z = -1.65 if i < 6 else -metres if i < 6 + length else -4.
                    sequence.append((i, 0, 0, z, cost))
                yield dict(case="repeat" if metres == 1.65 else "switch", shift_cm=0, gap=gap,
                           gap_ticks=0, second_tick=6, end_tick=5+length, second_range=metres), sequence


def timing():
    """Move the second onset across speech completion, then approach a fixed second box."""
    for metres in (.95, 1.30):
        for length in (4, 12):
            for start in (6, 10, 12, 14, 15, 16, 18):
                samples = [(i, 0, 0, -1.65 if i < start else -metres if i < start + length else -4., 0)
                           for i in range(36)]
                yield dict(case="onset", second_tick=start, end_tick=start+length-1, second_range=metres,
                           crossing_tick=None), samples
    for crossing in (16, 17, 19, 22, 26):
        samples = [(i, -.05 * min(7, max(0, i - crossing + 6)), 0, -1.65 if i < 6 else -1.30, 0)
                   for i in range(40)]
        yield dict(case="approach", second_tick=6, end_tick=39, second_range=1.30,
                   crossing_tick=crossing), samples


def parse_actions(trace, cost):
    tracking, sep, speech = trace.partition("~")
    if not sep:
        raise ValueError("Missing speech trial on ordinary tick")
    identity, *actions = speech.split(";")
    state, number = identity.split(",")
    supported = tracking.split(",")[-1] == "true"
    changes = {}
    for policy, value in zip(POLICIES, actions, strict=True):
        cue, interrupted, separate = value.split(",") if value != "-" else ("-", "-", "false")
        if cue in ("WARNING", "SHORT") and not 0 <= cost < stress.TTL_US:
            raise ValueError("Warning from expired or missing depth")
        if (separate == "true" or cue == "SHORT") and (
                cue not in ("WARNING", "SHORT") or state not in ("NEW", "SAME")
                or int(number) <= 0 or not supported):
            raise ValueError("Separate warning without fresh ordinary support")
        changes[policy] = (cue, interrupted, separate == "true")
    return changes


def timelines(worker, cases):
    for spec, ticks, diagnostics in stress.scripted_runs(worker, cases):
        timeline = []
        for tick, (trace, cost) in zip(ticks, diagnostics, strict=True):
            if tick is None:
                if trace:
                    raise ValueError("Skipped input delivered speech")
                continue
            if tick["done_us"] > ticks[-1]["t_us"]:
                continue
            actions = parse_actions(trace, cost)
            actions["ordinary"] = tick[stress.CONTROL], "-", False
            timeline.append((tick["done_us"], actions))
        yield spec, timeline, ticks[-1]["t_us"]


def scripts(worker, duration_ms, cases):
    records = []
    for index, (spec, timeline, _) in enumerate(timelines(command(worker, duration_ms), cases)):
        # Only the scorer sees the scripted boundary. The preview has no speech authority.
        start, end = spec["second_tick"] * 100_000, (spec["end_tick"] + 1) * 100_000
        for policy in ("ordinary", *POLICIES):
            warnings = []
            changes = []
            interrupted = Counter()
            playing, until = "-", 0
            for now, actions in timeline:
                cue, prior, separate = actions[policy]
                if cue == "-":
                    continue
                if now >= until:
                    playing = "-"
                if policy != "ordinary" and playing != prior:
                    raise ValueError("Speech clock mismatch")
                if playing != "-":
                    interrupted[playing] += 1
                if cue == "WARNING":
                    warnings.append(now)
                    if separate:
                        changes.append(now)
                playing = "-" if cue == "CANCEL" else cue
                until = now + (duration_ms * 1000 if cue == "WARNING" else 1_500_000)
            inside = [t for t in warnings if start <= t < end]
            records.append(dict(script=index, **spec, duration_ms=duration_ms, policy=policy,
                                first_us=warnings[0] if warnings else None, before=sum(t < start for t in warnings),
                                second_us=inside[0] if inside else None, repeat_requests=max(0, len(inside)-1),
                                after=sum(t >= end for t in warnings), separate=len(changes),
                                warning_cut=interrupted["WARNING"], neutral_cut=interrupted["UNKNOWN"],
                                warnings_us=" ".join(map(str, warnings))))
    return records


def recorded(groups, matrices, raw):
    """Check every ordinary comparison and reconstruct the prior tracking trace."""
    baseline = sha256()
    walks, events = [], []
    with raw.open(encoding="ascii") as stream:
        for name, frames in groups.items():
            totals = [Counter() for _ in priority.PRIMARY]
            for frame, costs in zip(frames, matrices[name], strict=True):
                measurement, *traces = next(stream).rstrip("\r\n").split("\t")
                without_speech = [measurement, *(trace.partition("~")[0] for trace in traces)]
                baseline.update(("\t".join(without_speech) + "\r\n").encode("ascii"))
                head, *values = measurement.split("|")
                if head != f"{frame['frame']},{frame['t_us']}":
                    raise ValueError("Unpaired measurement")
                for i, (plan, trace, result) in enumerate(zip(priority.PRIMARY, traces, values[1::3], strict=True)):
                    cost = costs[3*i+1]
                    if cost == stress.SKIP:
                        if "~" in trace or result:
                            raise ValueError("Optional job entered ordinary speech trial")
                        continue
                    changes = parse_actions(trace, cost)
                    original = result.split(",")[-1]
                    counter = totals[i]
                    counter["checked"] += 1
                    if any(cue != original or separate for cue, _, separate in changes.values()):
                        raise ValueError(f"Review changed speech on {name} {plan} at {head}")
                    done = frame["t_us"] + max(cost, 0)
                    if done > frames[-1]["t_us"] or original == "-":
                        continue
                    counter[original] += 1
                    events.append(dict(walk=name, mode=plan.mode, phase=plan.phase, frame=frame["frame"],
                                       decision_us=done, ordinary=original,
                                       **{p: v[0] for p, v in changes.items()}))
            for plan, stats in zip(priority.PRIMARY, totals, strict=True):
                walks.append(dict(walk=name, mode=plan.mode, phase=plan.phase, checked=stats["checked"],
                                  warnings=stats["WARNING"], neutral=stats["UNKNOWN"]))
        if stream.read() or baseline.hexdigest() != TRACKING_HASH:
            raise ValueError("Previous detector or tracking decisions changed")
    return {"walks.csv": walks, "events.csv": events}


def main():
    args = arguments(__doc__)
    groups, _ = stress.references()
    with TemporaryDirectory() as tmp:
        worker, scheduler = priority.build(args, tmp)
        pairs = [r for duration in DURATIONS_MS for r in scripts(worker, duration, list(stress.scripts()))]
        extra = scripts(worker, 1500, list(sensitivity()))
        offsets = scripts(worker, 1500, list(timing()))
        matrices, _ = priority.schedule(scheduler, groups)
        raw = Path(tmp) / "worker.txt"
        stress.export(args, groups, tmp, command(worker, 1500), raw, plans=matrices)
        files = recorded(groups, matrices, raw)
        raw_hash = digest(raw)
    files.update({"pairs.csv": pairs, "sensitivity.csv": extra, "timing.csv": offsets})
    OUT.mkdir(parents=True, exist_ok=True)
    for name, rows in files.items():
        write_csv(OUT / name, rows)
    sources = [Path(__file__), Path(stress.__file__), stress.DRIVER, Path(priority.__file__), priority.DRIVER,
               *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class" for name in
                 ("SideCheckSequence", "TrackedWarningTrial", "ObstacleTracker", "LiveDepthReading"))]
    summary = dict(development_recordings=len(groups), schedules=len(priority.PRIMARY), durations_ms=DURATIONS_MS,
                   recorded_warning_ms=1500, follow_up_ms=1500, tracking_trace_sha256=TRACKING_HASH,
                   worker_trace_sha256=raw_hash, sources={p.name: digest(p) for p in sources},
                   results={name: digest(OUT / name) for name in files})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("Matched ordinary speech for", len(files["walks.csv"]), "recording schedules")
    for duration in DURATIONS_MS:
        for policy in ("ordinary", *POLICIES):
            rows = [r for r in pairs if r["case"] in ("ordinary", "brief") and
                    r["duration_ms"] == duration and r["policy"] == policy]
            print(duration, policy, "missed", sum(r["second_us"] is None for r in rows),
                  "warning cuts", sum(r["warning_cut"] for r in rows),
                  "neutral cuts", sum(r["neutral_cut"] for r in rows))


if __name__ == "__main__":
    main()

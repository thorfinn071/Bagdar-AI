"""Compare short stop commands with full warnings for consecutive low obstacles in replay."""

from collections import Counter
import json
from pathlib import Path
from tempfile import TemporaryDirectory

from audit_side_check import write_csv
from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, digest
import replay_depth_priority as priority
import replay_tracked_speech as speech
from replay_turns import arguments
import stress_depth as stress

OUT = speech.OUT.parent / "short-warning"
PREVIOUS = "d860c11f3de71119eda735e899e1b60b8857984df8c2f631f13a50d50c619c37"


def command(worker, full, second, keep):
    cmd = speech.command(worker, full)
    return [cmd[0], f"-Dbagdar.secondMs={second}", f"-Dbagdar.keepFollowUp={str(keep).lower()}", *cmd[1:]]


def scenarios():
    for group, cases in (("pairs", stress.scripts()), ("sensitivity", speech.sensitivity()),
                         ("timing", speech.timing())):
        for i, (spec, samples) in enumerate(cases):
            yield dict(group=group, index=i, **spec), samples
    # A third surface, with 0.4–1.4 s between the confirmations of B and C.
    for i, start in enumerate(range(10, 21, 2)):
        for j, distance in enumerate((.95, 1.30)):
            samples = [(t, 0, .25 if t >= start else 0,
                        -1.65 if t < 6 else -.95 if t < start else -distance, 0) for t in range(42)]
            yield dict(group="three", index=2*i+j, case="three", second_tick=6, end_tick=start-1,
                       second_range=.95, third_range=distance), samples


def profiles():
    yield "fixed", 1500, 1500, False
    for short in (300, 500, 750, 1000):
        for keep in (False, True):
            yield "fixed", 1500, short, keep
    audio = OUT / "audio"
    if (audio / "durations.json").exists():
        measurements = json.loads((audio / "durations.json").read_text(encoding="utf8"))["measurements"]
        for lang in ("en", "ru", "kk"):
            row = measurements[lang]
            for label in ("full", "short"):
                if digest(audio / f"{lang}-{label}.wav") != row[label]["sha256"]:
                    raise ValueError("Rendered sample changed")
            full, short = (row[key]["duration_ms"] for key in ("full", "short"))
            if not 0 < short < full:
                raise ValueError("Expected a shorter command")
            yield lang, full, full, False
            for keep in (False, True):
                yield lang, full, short, keep


def score(spec, timeline, clip_end, policy, full, second):
    # The simulated audio clock is independent of the Kotlin follow-up clock.
    active, until = "-", 0
    counts = Counter()
    warnings, short_starts = [], []
    for now, actions in timeline:
        cue, prior, _ = actions[policy]
        if cue == "-":
            continue
        if now >= until:
            active = "-"
        expected = "WARNING" if active == "SHORT" else active
        if prior != expected:
            raise ValueError(f"Interrupted cue mismatch at {now} in {spec}")
        if active != "-":
            counts[active] += 1
            if active in ("WARNING", "SHORT") and len(warnings) == 2:
                counts["second"] += 1
        if cue in ("WARNING", "SHORT"):
            if cue == "SHORT":
                if not warnings or full <= second:
                    raise ValueError("Short first warning or invalid duration")
                short_starts.append(now)
            warnings.append(now)
        active = "-" if cue == "CANCEL" else cue
        until = now + 1000 * {"SHORT": second, "WARNING": full}.get(cue, 1500)

    start, end = spec["second_tick"] * 100_000, (spec["end_tick"] + 1) * 100_000
    inside = [t for t in warnings if start <= t < end]
    after = [t for t in warnings if t >= end]
    return dict(first_us=warnings[0] if warnings else None, second_us=inside[0] if inside else None,
                repeat_requests=max(0, len(inside)-1), after=len(after),
                third_us=after[0] if after and spec["case"] == "three" else None,
                warning_cut=counts["WARNING"]+counts["SHORT"], short_cut=counts["SHORT"],
                second_cut=counts["second"], neutral_cut=counts["UNKNOWN"],
                short_clip_end=int(active == "SHORT" and until > clip_end), short_count=len(short_starts),
                short_us=" ".join(map(str, short_starts)), warnings_us=" ".join(map(str, warnings)))


def compare(worker, profiles_to_run):
    cases = list(scenarios())
    rows, controls = [], {}
    for profile, full, second, keep in profiles_to_run:
        variant = "full" if full == second else "keep" if keep else "short"
        trial = command(worker, full, second, keep)
        for spec, timeline, end in speech.timelines(trial, cases):
            for policy in speech.POLICIES:
                data = score(spec, timeline, end, policy, full, second)
                key = profile, spec["group"], spec["index"], policy
                if variant == "full":
                    controls[key] = data
                control = controls[key]
                if data["first_us"] != control["first_us"]:
                    raise ValueError("Initial ordinary warning changed")
                if spec["case"] == "approach" and not set(control["warnings_us"].split()) <= set(data["warnings_us"].split()):
                    raise ValueError("Ordinary near escalation lost")
                if spec["case"] == "repeat" and (data["short_count"] or data["second_us"] is not None):
                    raise ValueError("Repeat treated as a new obstacle")
                rows.append(dict(profile=profile, full_ms=full, second_ms=second, variant=variant,
                                 policy=policy, group=spec["group"], index=spec["index"], case=spec["case"],
                                 second_range=spec["second_range"], third_range=spec.get("third_range"),
                                 second_tick=spec["second_tick"], end_tick=spec["end_tick"], gap=spec.get("gap"),
                                 gap_ticks=spec.get("gap_ticks"), crossing_tick=spec.get("crossing_tick"),
                                 changed=data["warnings_us"] != control["warnings_us"], **data))
    return rows


def summarize(rows):
    totals = {}
    for row in rows:
        key = (row["profile"], row["second_ms"], row["variant"], row["policy"],
               "consecutive" if row["case"] in ("ordinary", "brief") else row["case"])
        stats = totals.setdefault(key, Counter())
        stats["cases"] += 1
        stats["in_window"] += row["second_us"] is not None
        for field in ("changed", "repeat_requests", "warning_cut", "second_cut", "neutral_cut",
                      "short_count", "short_cut", "short_clip_end"):
            stats[field] += row[field]
    return [dict(profile=p, second_ms=ms, variant=v, policy=policy, case=case, **stats)
            for (p, ms, v, policy, case), stats in totals.items()]


def main():
    args = arguments(__doc__)
    groups, _ = stress.references()
    selections = list(profiles())
    with TemporaryDirectory() as tmp:
        worker, scheduler = priority.build(args, tmp)
        rows = compare(worker, selections)
        matrices, _ = priority.schedule(scheduler, groups)
        raw = Path(tmp) / "speech.txt"
        stress.export(args, groups, tmp, command(worker, 1500, 500, True), raw, plans=matrices)
        recorded = speech.recorded(groups, matrices, raw)
        raw_hash = digest(raw)
        if raw_hash != PREVIOUS:
            raise ValueError("Review changed tracking or speech events in recorded replay")
    OUT.mkdir(parents=True, exist_ok=True)
    files = dict(recorded, **{"scripts.csv": rows, "totals.csv": summarize(rows)})
    for name, values in files.items():
        write_csv(OUT / name, values)
    sources = [Path(__file__), Path(speech.__file__), Path(stress.__file__), stress.DRIVER, priority.DRIVER,
               *(KOTLIN_CLASSES / CAPTURE_PACKAGE / f"{name}.class" for name in
                 ("TrackedWarningTrial", "SideCheckSequence", "ObstacleTracker", "InspectionSpeech"))]
    if any(p != "fixed" for p, *_ in selections):
        sources.extend((OUT / "audio/durations.json", Path(__file__).with_name("render_short_warning.py")))
    summary = dict(development_recordings=len(groups), schedules=len(priority.PRIMARY),
                   scripts=len(list(scenarios())), profiles=selections, worker_trace_sha256=raw_hash,
                   sources={p.name: digest(p) for p in sources},
                   results={name: digest(OUT / name) for name in files})
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("Verified", len(recorded["walks.csv"]), "recording schedules and", len(rows), "script comparisons")


if __name__ == "__main__":
    main()

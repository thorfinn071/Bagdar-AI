"""The committed app replay baseline, and the check that compares a run with it.

baseline.json records, for the exact exported inputs (SHA-256 per file):

- the warnings every walk gave, per stream: time, speech key and priority;
- per ahead walk, the distance at the first warning within CAUGHT_WITHIN_M and the warnings that
  came earlier;
- the summary metrics of evaluate.py.

The replay is deterministic (same code and inputs give the same events), so the check is exact.
For the `live` stream, what the Core app says, it fails on:

- a regression: more false warnings on an empty or beside walk, a caught ahead walk now missed, a
  first warning more than LATER_TOLERANCE_M closer to the object, more early warnings, a real
  hazard no longer warned, or a worse summary metric;
- any other change in the warnings, even an improvement. Update the baseline in the same commit
  as the change that caused it, so the review shows the effect.

The `object_sim` stream (simulation builds only) is recorded and its changes reported, but never
fails the check.
"""

FORMAT = "bagdar-app-replay-baseline-v1"
GATED_STREAMS = ("live",)
# A first warning (per walk, or the median) may come this much closer to the object before it
# counts as later. One depth frame later is about 0.2 m at walking speed, so this only absorbs
# rounding.
LATER_TOLERANCE_M = 0.10


def _later(was, now):
    return was - now > LATER_TOLERANCE_M + 1e-9


def role(row):
    """empty, real_hazard, beside or ahead, from an evaluate.py walk row."""
    return {"empty, real hazard": "real_hazard"}.get(row["kind"], row["kind"])


def make_baseline(run, walks, summary, rows):
    """The baseline document for a scored run (evaluate.evaluate's output)."""
    streams = {}
    for stream, result in summary["streams"].items():
        ahead = result["ahead"]
        metrics = {
            "empty_warnings": result["empty"]["warnings"],
            "empty_minutes": result["empty"]["minutes"],
            "beside_warned": result["beside"]["warned"],
            "real_hazard_warned": sum(1 for keys in result["real_hazard"]["warnings"].values() if keys),
            "ahead_caught": ahead["caught"],
            "ahead_median_distance_m": ahead["median_distance_m"],
            **{key: value for key, value in ahead.items() if key.startswith("warned_at_")},
            "early_warnings": ahead["early_warnings"],
        }
        per_walk = {}
        for row in rows:
            if row["stream"] != stream:
                continue
            entry = {
                "role": role(row),
                "warnings": [[event["t_us"], event["speech_key"], event.get("priority")]
                             for event in walks[row["walk"]].dispatches.get(stream, [])],
            }
            if entry["role"] == "ahead":
                entry["first_warning_m"] = row["distance_m"] if row["distance_m"] != "" else None
                entry["early"] = row["early"]
            per_walk[row["walk"]] = entry
        streams[stream] = {"metrics": metrics, "walks": dict(sorted(per_walk.items()))}
    return {
        "format": FORMAT,
        "about": "App replay of the dev walks; see tool/app_replay/README.md. Software replay, not a phone result.",
        "measured": {"commit": run["commit"], "lib_changes": run["lib_changes"]},
        "settings": summary["settings"],
        "models": summary["models"],
        "inputs": {walk_id: walks[walk_id].inputs for walk_id in sorted(walks)},
        "streams": streams,
    }


def _walk_regressions(walk_id, before, after):
    found = []
    kind = before["role"]
    if kind in ("empty", "beside") and len(after["warnings"]) > len(before["warnings"]):
        found.append(f"{walk_id}: {len(before['warnings'])} -> {len(after['warnings'])} false warnings")
    if kind == "real_hazard" and before["warnings"] and not after["warnings"]:
        found.append(f"{walk_id}: the real hazard is no longer warned")
    if kind == "ahead":
        was, now = before.get("first_warning_m"), after.get("first_warning_m")
        if was is not None and now is None:
            found.append(f"{walk_id}: caught at {was} m before, now missed")
        elif was is not None and _later(was, now):
            found.append(f"{walk_id}: first warning at {now} m, was {was} m")
        if after.get("early", 0) > before.get("early", 0):
            found.append(f"{walk_id}: {before.get('early', 0)} -> {after['early']} warnings before the object was near")
    return found


def _metric_regressions(before, after):
    found = []
    for key in ("empty_warnings", "beside_warned", "early_warnings"):
        if after[key] > before[key]:
            found.append(f"{key}: {before[key]} -> {after[key]}")
    for key in [k for k in before if k.startswith("warned_at_")] + ["ahead_caught", "real_hazard_warned"]:
        if after.get(key, 0) < before[key]:
            found.append(f"{key}: {before[key]} -> {after.get(key, 0)}")
    was, now = before["ahead_median_distance_m"], after["ahead_median_distance_m"]
    if was is not None and (now is None or _later(was, now)):
        found.append(f"ahead_median_distance_m: {was} -> {now}")
    return found


def compare(baseline, current):
    """{"problems", "regressions", "changes", "info"}: lists of readable lines.

    problems: the run cannot be compared (another format, other settings or inputs, other walks).
    regressions and changes: the gated streams. info: changes in the other streams.
    """
    result = {"problems": [], "regressions": [], "changes": [], "info": []}
    if baseline.get("format") != FORMAT:
        result["problems"].append(f"the baseline is not {FORMAT}")
        return result
    if baseline["settings"] != current["settings"]:
        result["problems"].append(f"settings differ: {baseline['settings']} -> {current['settings']}")
    if set(baseline["inputs"]) != set(current["inputs"]):
        result["problems"].append("the replayed walks differ from the baseline's: "
                                  f"missing {sorted(set(baseline['inputs']) - set(current['inputs']))}, "
                                  f"new {sorted(set(current['inputs']) - set(baseline['inputs']))}")
    changed_inputs = sorted(walk for walk in set(baseline["inputs"]) & set(current["inputs"])
                            if baseline["inputs"][walk] != current["inputs"][walk])
    if changed_inputs:
        result["problems"].append(f"exported inputs differ from the baseline's for {len(changed_inputs)} walks, "
                                  f"for example {changed_inputs[0]}")
    for stream, before in baseline["streams"].items():
        after = current["streams"].get(stream)
        gated = stream in GATED_STREAMS
        if after is None:
            (result["problems"] if gated else result["info"]).append(f"{stream}: missing from the run")
            continue
        if gated:
            result["regressions"] += [f"{stream}: {line}" for line in _metric_regressions(before["metrics"],
                                                                                          after["metrics"])]
        for walk_id in sorted(set(before["walks"]) & set(after["walks"])):
            was, now = before["walks"][walk_id], after["walks"][walk_id]
            if gated:
                result["regressions"] += [f"{stream}: {line}" for line in _walk_regressions(walk_id, was, now)]
            if was != now:
                line = (f"{stream}: {walk_id}: warnings {_describe(was['warnings'])} -> {_describe(now['warnings'])}"
                        + (f"; first warning {was.get('first_warning_m')} -> {now.get('first_warning_m')} m"
                           if was.get("first_warning_m") != now.get("first_warning_m") else ""))
                (result["changes"] if gated else result["info"]).append(line)
    return result


def _describe(warnings):
    if not warnings:
        return "none"
    return ", ".join(f"{key}@{t / 1e6:.1f}s" for t, key, _ in warnings)

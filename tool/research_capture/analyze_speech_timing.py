"""Analyze locally exported Bagdar speech runs. Times describe Android callbacks only."""

import argparse
import csv
from collections import defaultdict
import json
from pathlib import Path
from statistics import median

LANGUAGES = ("en", "ru", "kk")
CUES = ("WARNING", "UNKNOWN", "CHECK_LEFT", "CHECK_RIGHT")
PLAN = ([("first", "WARNING", 0, 0)] +
        [("isolated", cue, i, 0) for i in range(1, 4) for cue in CUES] +
        [(phase, cue, 0, ms) for ms in (300, 500, 1000)
         for phase, cue in (("probe", "UNKNOWN"), ("replacement", "WARNING"))])
SHORT_SCHEMA = "bagdar-speech-short-v1"
WARNINGS = {"en": "Stop. Obstacle ahead.", "ru": "Стоп. Впереди препятствие.",
            "kk": "Тоқтаңыз. Алда кедергі бар."}
SHORT_PLAN = [("first", "WARNING", 0, 0)]
for n in range(1, 4):
    for cue in (("SHORT", "WARNING") if n == 2 else ("WARNING", "SHORT")):
        SHORT_PLAN.append(("isolated", cue, n, 0))
for n, gap in enumerate((100, 100, 300, 300, 600, 600, 1000, 1000, 1000), 1):
    SHORT_PLAN.extend([("lead", "WARNING", n, 600),
                       ("second", "SHORT" if n in (2, 3, 6, 7, 9) else "WARNING", n, gap),
                       ("third", "SHORT" if n == 9 else "WARNING", n, 0)])


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def ms(end, start):
    return None if end is None or start is None else round((end - start) / 1_000_000, 3)


def comparison_groups(observations):
    groups = []
    for i, lead in enumerate(observations):
        if lead["phase"] != "lead" or i + 2 >= len(observations):
            continue
        second, third = observations[i+1:i+3]
        next_ns = third["request_ns"]
        groups.append(dict(group=SHORT_PLAN[i][2], first=lead["outcome"],
                           first_gap_ms=ms(second["request_ns"], lead["request_ns"]),
                           middle=second["cue"], middle_outcome=second["outcome"],
                           planned_gap_ms=SHORT_PLAN[i+1][3], actual_gap_ms=ms(next_ns, second["request_ns"]),
                           middle_start_ms=second["start_ms"], middle_speech_ms=second["speech_ms"],
                           middle_end_relative_to_third_ms=ms(second["terminal_ns"], next_ns),
                           middle_done_by_third=(second["terminal_ns"] <= next_ns
                                                 if second["outcome"] == "done" else
                                                 False if second["outcome"] in ("stopped", "flushed") else None),
                           final=third["cue"], final_outcome=third["outcome"], final_start_ms=third["start_ms"]))
    return groups


def score_run(run, short=False):
    plan = SHORT_PLAN if short else PLAN
    language, status = run["language"], run["status"]
    start, end = run["initRequestNs"], run["endNs"]
    require(0 <= start <= end, "Reversed session clock")
    grouped = defaultdict(list)
    for e in run["events"]:
        require(type(e["id"]) is int and 0 <= e["id"] < len(plan), "Unexpected request ID")
        require(e["event"] in ("request", "start", "done", "stopped", "flushed", "error"),
                "Unknown callback")
        require(start <= e["ns"] <= end, "Callback outside language run")
        grouped[e["id"]].append(e)
    require(sorted(grouped) == list(range(len(grouped))), "Missing request ID")
    if grouped:
        require(run["locale"].split("-")[0] == language and run["voice"] == run["requestedVoice"],
                "Requested and selected voice differ")
    observations = []
    prior_request = start
    for i in range(len(grouped)):
        group = grouped[i]
        requests = [e for e in group if e["event"] == "request"]
        require(len(requests) == 1, "Missing or duplicate request")
        r = requests[0]
        require(tuple(r[k] for k in ("phase", "cue", "round", "offsetMs")) == plan[i],
                "Unexpected phrase or order")
        if short:
            phrase = WARNINGS[language]
            if r["cue"] == "SHORT":
                phrase = phrase.split(". ")[0] + "."
            require(r.get("phrase") == phrase, "Wrong warning text or language")
        require(prior_request <= r["ns"] <= r["returnedNs"] <= end, "Invalid request clock")
        prior_request = r["ns"]
        begins = [e["ns"] for e in group if e["event"] == "start"]
        terminals = [e for e in group if e["event"] not in ("request", "start")]
        require(len(begins) <= 1 and len(terminals) <= 1, "Duplicate callbacks")
        began = begins[0] if begins else None
        finished = terminals[0]["ns"] if terminals else None
        require(r["ns"] <= (began if began is not None else r["ns"]) <=
                (finished if finished is not None else end), "Reversed callback clock")
        outcome = terminals[0]["event"] if terminals else "missing_terminal"
        if not r["accepted"]:
            outcome = "rejected"
        elif began is None and outcome == "done":
            outcome = "missing_start"
        observations.append(dict(id=i, cue=r["cue"], phase=r["phase"], outcome=outcome,
                                 request_ns=r["ns"], start_ns=began, terminal_ns=finished,
                                 start_ms=ms(began, r["ns"]), request_to_end_ms=ms(finished, r["ns"]),
                                 speech_ms=ms(finished, began) if outcome == "done" else None))
    probes = []
    for old, new in zip(observations, observations[1:]):
        if new["phase"] != "replacement":
            continue
        probes.append(dict(planned_ms=PLAN[new["id"]][3],
                           actual_ms=ms(new["request_ns"], old["request_ns"]),
                           previous=old["outcome"],
                           prior_end_from_replacement_ms=ms(old["terminal_ns"], new["request_ns"]),
                           prior_start_to_replacement_ms=ms(new["request_ns"], old["start_ns"]),
                           replacement_start_ms=new["start_ms"], replacement=new["outcome"]))
    # A queue flush can legitimately happen before onStart. An interruption
    # during playback needs a start time to count as a complete observation.
    valid = (status == "completed" and len(observations) == len(plan) and all(
        o["outcome"] == "done" or (o["phase"] in ("probe", "lead", "second") and (
            (o["outcome"] == "stopped" and o["start_ns"] is not None) or
            (o["outcome"] == "flushed" and o["start_ns"] is None)))
        for o in observations))
    metrics = {}
    if valid:
        for cue in (("WARNING", "SHORT") if short else CUES):
            samples = [o for o in observations if o["cue"] == cue and o["phase"] == "isolated"]
            metrics[cue] = {key: {"median": median(o[key] for o in samples), "max": max(o[key] for o in samples)}
                            for key in ("start_ms", "speech_ms", "request_to_end_ms")}
    result = dict(language=language, status=status, complete_callbacks=valid, engine=run.get("defaultEngine"),
                voice=run.get("voice"), locale=run.get("locale"),
                init_ms=ms(run.get("initCallbackNs"), start), first=observations[0] if observations else None,
                isolated=metrics, probes=probes, requests=observations)
    if short:
        result["comparison_groups"] = comparison_groups(observations)
        result["shorter_by_ms"] = (round(metrics["WARNING"]["request_to_end_ms"]["median"] -
                                         metrics["SHORT"]["request_to_end_ms"]["median"], 3) if valid else None)
    return result


def analyze(data):
    require(data["schema"] in ("bagdar-speech-v1", SHORT_SCHEMA), "Unrecognized report")
    selected = data["selected"]
    require(selected and len(set(selected)) == len(selected) and set(selected) <= set(LANGUAGES),
            "Invalid language selection")
    runs = data["runs"]
    require([r["language"] for r in runs] == selected[:len(runs)] and
            (data["aborted"] or len(runs) == len(selected)), "Missing or reordered languages")
    results = [score_run(r, data["schema"] == SHORT_SCHEMA) for r in runs]
    return dict(session=data["id"], schema=data["schema"], model=data["model"], api=data["api"], started_utc=data["startedUtc"],
                aborted=data["aborted"], not_run=[lang for lang in LANGUAGES if lang not in selected[:len(runs)]],
                languages=results)


def attach_listener(batch, rows):
    """Attach human observations separately from TTS outcomes. No scoring of unanswered groups."""
    require(batch["schema"] == SHORT_SCHEMA, "Listener sheet requires the short warning comparison")
    groups = {(run["language"], group["group"]): group for run in batch["languages"]
              for group in run["comparison_groups"]}
    seen = set()
    for row in rows:
        middle, final = row["middle_heard"], row["final_heard"]
        require(middle in ("", "full", "stop", "cut", "silent", "unsure") and
                final in ("", "clear", "cut", "silent", "unsure"), "Unknown listener response")
        key = row["language"], int(row["group"])
        require(key[0] in LANGUAGES and 1 <= key[1] <= 9 and key not in seen, "Invalid or duplicate group")
        seen.add(key)
        if not middle and not final:
            continue
        require(key in groups, "Response without a matching phone trial")
        group = groups[key]
        expected = "stop" if group["middle"] == "SHORT" else "full"
        group["listener"] = dict(middle_heard=middle or None, final_heard=final or None,
                                 matched_form=middle == expected if middle else None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", nargs="+", type=Path)
    parser.add_argument("--listener", type=Path, help="CSV for one matching short-warning session")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    results = [analyze(json.loads(p.read_text(encoding="utf-8-sig"))) for p in args.reports]
    require(len({r["session"] for r in results}) == len(results), "Duplicate session")
    inputs = {p.resolve() for p in args.reports}
    if args.listener:
        require(len(results) == 1, "Pair a listener sheet with exactly one phone session")
        inputs.add(args.listener.resolve())
        with args.listener.open(encoding="utf-8-sig", newline="") as source:
            reader = csv.DictReader(source)
            require(reader.fieldnames == ["language", "group", "middle_heard", "final_heard"],
                    "Expected the Bagdar listener CSV")
            attach_listener(results[0], reader)
    require(args.out.resolve() not in inputs, "Keep raw reports separate")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(results, indent=2, ensure_ascii=False, allow_nan=False) + "\n", encoding="utf-8")
    for batch in results:
        for run in batch["languages"]:
            print(batch["session"], run["language"], run["status"], "complete callbacks", run["complete_callbacks"])
            if run.get("shorter_by_ms") is not None:
                print("  Median request-to-done reduction", run["shorter_by_ms"], "ms")
            for cue, metric in run["isolated"].items():
                print(" ", cue, "median request to start", metric["start_ms"]["median"],
                      "ms, median start to done", metric["speech_ms"]["median"], "ms")


if __name__ == "__main__":
    main()

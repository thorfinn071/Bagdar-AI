"""Synthetic callbacks only. No audio or Android services are used."""

import unittest

from analyze_speech_timing import PLAN, SHORT_PLAN, SHORT_SCHEMA, WARNINGS, analyze, attach_listener


def sample(lang):
    events = []
    for i, (phase, cue, n, gap) in enumerate(PLAN):
        when = (10 + i * 4) * 1_000_000_000
        if phase == "replacement":
            when = when - 4_000_000_000 + gap * 1_000_000
        events.append(dict(event="request", id=i, ns=when, returnedNs=when + 1_000_000,
                           phase=phase, cue=cue, round=n, offsetMs=gap, accepted=True))
        events.append(dict(event="start", id=i, ns=when + 50_000_000))
        if phase == "probe":
            continue
        if phase == "replacement":
            # A queued callback for the prior utterance can reach the UI later.
            events.append(dict(event="stopped", id=i - 1, ns=when + 25_000_000))
        events.append(dict(event="done", id=i, ns=when + 1_450_000_000))
    return dict(initRequestNs=1, initCallbackNs=100_000_001, language=lang, status="completed",
                endNs=90_000_000_000, events=events, locale=lang, voice=lang, requestedVoice=lang)


def batch(*langs):
    return dict(id="synthetic", model="fixture", api=30, startedUtc="fixture",
                selected=list(langs), aborted=False, schema="bagdar-speech-v1", runs=list(map(sample, langs)))


class SpeechReportTest(unittest.TestCase):
    def test_all_languages_and_interleaved_preemptions(self):
        result = analyze(batch("en", "ru", "kk"))
        self.assertEqual(result["not_run"], [])
        for run in result["languages"]:
            self.assertTrue(run["complete_callbacks"])
            self.assertEqual(run["init_ms"], 100)
            self.assertEqual(len(run["isolated"]), 4)
            self.assertEqual(run["isolated"]["WARNING"]["speech_ms"]["median"], 1400)
            self.assertEqual(run["isolated"]["UNKNOWN"]["request_to_end_ms"]["max"], 1450)
            self.assertEqual([p["actual_ms"] for p in run["probes"]], [300, 500, 1000])
            self.assertEqual([p["prior_end_from_replacement_ms"] for p in run["probes"]], [25] * 3)

    def test_queue_flush_before_start_and_missing_interruption_start(self):
        data = batch("kk")
        events = data["runs"][0]["events"]
        events.remove(next(e for e in events if e["id"] == 13 and e["event"] == "start"))
        missing = analyze(data)["languages"][0]
        self.assertFalse(missing["complete_callbacks"])
        self.assertEqual(missing["isolated"], {})
        next(e for e in events if e["id"] == 13 and e["event"] == "stopped")["event"] = "flushed"
        flushed = analyze(data)["languages"][0]
        self.assertTrue(flushed["complete_callbacks"])
        self.assertEqual(flushed["probes"][0]["previous"], "flushed")
        self.assertIsNone(flushed["probes"][0]["prior_start_to_replacement_ms"])

    def test_no_voice_and_not_run_are_distinct(self):
        data = batch("kk")
        data["runs"][0].update(events=[], status="no_offline_voice")
        result = analyze(data)
        self.assertEqual(result["not_run"], ["en", "ru"])
        self.assertEqual(result["languages"][0]["isolated"], {})

    def test_timeout_or_missing_callback_cannot_be_scored_as_full_run(self):
        for status in ("completed", "timeout", "aborted"):
            data = batch("ru")
            data["runs"][0].update(status=status)
            data["runs"][0]["events"].pop()
            run = analyze(data)["languages"][0]
            self.assertFalse(run["complete_callbacks"])
            self.assertEqual(run["isolated"], {})
            self.assertEqual(run["requests"][-1]["outcome"], "missing_terminal")

    def test_reject_fallback_or_unpaired_or_reversed_data(self):
        for fault in ("locale", "callback", "request", "clock"):
            data = batch("kk")
            run = data["runs"][0]
            if fault == "locale":
                run["locale"] = "ru-RU"
            elif fault == "callback":
                run["events"].append(run["events"][-1])
            elif fault == "request":
                run["events"].pop(0)
            else:
                run["events"][1]["ns"] = 5
            with self.assertRaises(ValueError):
                analyze(data)

    def test_stopped_session_keeps_later_languages_unmeasured(self):
        data = batch("en", "ru", "kk")
        data["aborted"] = True
        data["runs"] = data["runs"][:1]
        data["runs"][0].update(status="aborted", events=[])
        report = analyze(data)
        self.assertEqual(report["not_run"], ["ru", "kk"])
        self.assertFalse(report["languages"][0]["complete_callbacks"])


def short_batch(*languages):
    data = batch(*languages)
    data["schema"] = SHORT_SCHEMA
    for run in data["runs"]:
        events = run["events"] = []
        now = 500
        for i, (phase, cue, group, offset) in enumerate(SHORT_PLAN):
            full = WARNINGS[run["language"]]
            duration = 400 if cue == "SHORT" else 1500
            events.append(dict(event="request", id=i, ns=now * 1_000_000, returnedNs=(now + 1)*1_000_000,
                               phase=phase, cue=cue, round=group, offsetMs=offset, accepted=True,
                               phrase=full if cue == "WARNING" else full.split(". ")[0] + "."))
            events.append(dict(event="start", id=i, ns=(now + 50)*1_000_000))
            cut = bool(offset and offset < duration + 50)
            elapsed = offset + 5 if cut else duration + 50
            events.append(dict(event="stopped" if cut else "done", id=i, ns=(now + elapsed)*1_000_000))
            now += offset or elapsed + (3000 if phase == "third" else 650)
        run["endNs"] = now * 1_000_000
    return data


class ShortSpeechReportTest(unittest.TestCase):
    def test_languages_and_matched_triplets(self):
        result = analyze(short_batch("en", "ru", "kk"))
        self.assertEqual(result["schema"], SHORT_SCHEMA)
        for run in result["languages"]:
            self.assertTrue(run["complete_callbacks"])
            self.assertEqual(len(run["requests"]), 34)
            self.assertEqual(run["shorter_by_ms"], 1100)
            self.assertEqual(run["isolated"]["SHORT"]["speech_ms"]["median"], 400)
            groups = run["comparison_groups"]
            self.assertEqual([r["first_gap_ms"] for r in groups], [600]*9)
            self.assertEqual([r["actual_gap_ms"] for r in groups], [100, 100, 300, 300, 600, 600, 1000, 1000, 1000])
            self.assertEqual([r["group"] for r in groups if r["middle_done_by_third"]], [6, 7, 9])
            self.assertEqual(groups[1]["middle_end_relative_to_third_ms"], 5)
            self.assertEqual(groups[5]["middle_end_relative_to_third_ms"], -150)
            self.assertEqual(groups[-1]["final"], "SHORT")

    def test_actual_delays_and_late_terminal_are_preserved(self):
        data = short_batch("ru")
        events = data["runs"][0]["events"]
        for event in events:
            if event["id"] == 12:
                event["ns"] += 2_000_000
                if event["event"] == "request":
                    event["returnedNs"] += 2_000_000
            if event["id"] == 11 and event["event"] == "stopped":
                event["event"] = "done"
        group = analyze(data)["languages"][0]["comparison_groups"][1]
        self.assertEqual(group["planned_gap_ms"], 100)
        self.assertEqual(group["actual_gap_ms"], 102)
        self.assertFalse(group["middle_done_by_third"])

    def test_queue_flush_without_start_is_distinct_from_a_complete_command(self):
        data = short_batch("kk")
        events = data["runs"][0]["events"]
        events.remove(next(e for e in events if e["id"] == 11 and e["event"] == "start"))
        next(e for e in events if e["id"] == 11 and e["event"] == "stopped")["event"] = "flushed"
        run = analyze(data)["languages"][0]
        self.assertTrue(run["complete_callbacks"])
        group = run["comparison_groups"][1]
        self.assertEqual(group["middle_outcome"], "flushed")
        self.assertIsNone(group["middle_start_ms"])
        self.assertFalse(group["middle_done_by_third"])

    def test_partial_or_missing_voice_produces_no_duration_claim(self):
        data = short_batch("en", "kk")
        data["runs"][0].update(events=[], status="no_offline_voice")
        data["runs"][1]["events"] = [e for e in data["runs"][1]["events"] if e["id"] < 12]
        data["runs"][1]["status"] = "aborted"
        data["aborted"] = True
        runs = analyze(data)["languages"]
        for run in runs:
            self.assertFalse(run["complete_callbacks"])
            self.assertEqual(run["isolated"], {})
            self.assertIsNone(run["shorter_by_ms"])
        self.assertEqual(len(runs[1]["comparison_groups"]), 1)

    def test_wrong_language_clip_order_or_offset_is_rejected(self):
        for key, value in (("phrase", "Stop."), ("cue", "WARNING"), ("round", 8), ("offsetMs", 500)):
            data = short_batch("kk")
            next(e for e in data["runs"][0]["events"] if e["id"] == 11 and e["event"] == "request")[key] = value
            with self.assertRaises(ValueError):
                analyze(data)

    def test_listener_sheet_is_independent_of_engine_status(self):
        report = analyze(short_batch("kk"))
        row = dict(language="kk", group="2", middle_heard="stop", final_heard="clear")
        attach_listener(report, [row, dict(row, group="1", middle_heard="cut"),
                                 dict(row, group="3", middle_heard="", final_heard="")])
        groups = report["languages"][0]["comparison_groups"]
        self.assertFalse(groups[0]["listener"]["matched_form"])
        self.assertTrue(groups[1]["listener"]["matched_form"])
        self.assertEqual(groups[1]["middle_outcome"], "stopped")
        self.assertNotIn("listener", groups[2])
        for rows in ([row, row], [dict(row, language="en")], [dict(row, middle_heard="bad")]):
            with self.assertRaises(ValueError):
                attach_listener(analyze(short_batch("kk")), rows)
        with self.assertRaises(ValueError):
            attach_listener(analyze(batch("kk")), [row])

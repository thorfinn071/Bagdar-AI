from argparse import Namespace
from collections import Counter
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import unittest

import replay_tracked_speech as speech
import stress_depth as stress


class TrackedSpeechTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jdk = Path(os.environ["JAVA_HOME"]) if "JAVA_HOME" in os.environ else None
        classes = stress.KOTLIN_CLASSES / stress.CAPTURE_PACKAGE
        if not (classes / "TrackedWarningTrial.class").exists() or not (jdk or shutil.which("javac")):
            raise unittest.SkipTest("Build Research Kotlin classes and configure a JDK")
        folder = TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        worker = stress.build(Namespace(jdk=jdk), folder.name)
        cls.pairs = {duration: speech.scripts(worker, duration, list(stress.scripts()))
                     for duration in speech.DURATIONS_MS}
        cls.sensitivity = speech.scripts(worker, 1500, list(speech.sensitivity()))
        cls.timing = speech.scripts(worker, 1500, list(speech.timing()))

    def test_warning_costs_and_misses_across_durations(self):
        for duration, expected in {
            1000: [(15, 0), (1, 0), (0, 7), (0, 11)],
            1500: [(16, 0), (2, 0), (0, 10), (0, 17)],
            2000: [(18, 0), (3, 0), (0, 16), (0, 29)],
        }.items():
            for policy, metrics in zip(("ordinary", *speech.POLICIES), expected, strict=True):
                rows = [r for r in self.pairs[duration] if r["case"] in ("ordinary", "brief")
                        and r["policy"] == policy]
                self.assertEqual(len(rows), 47)
                self.assertTrue(all(r["first_us"] == 100000 and r["before"] == 1 for r in rows))
                self.assertFalse(any(r["repeat_requests"] or r["after"] for r in rows))
                self.assertEqual((sum(r["second_us"] is None for r in rows),
                                  sum(r["warning_cut"] for r in rows)), metrics)

    def test_early_preview_is_silent_and_cannot_authorize_an_extra_warning(self):
        for rows in self.pairs.values():
            for r in rows:
                if r["case"] in ("handoff", "expiry"):
                    self.assertEqual(r["before"], 0)
                    self.assertEqual(r["separate"], 0)
                    self.assertEqual(r["first_us"], r["second_us"])
                    self.assertIsNotNone(r["first_us"])

    def test_waiting_discards_brief_near_obstacles_that_have_disappeared(self):
        brief = [r for r in self.pairs[1500] if r["case"] == "brief"]
        self.assertEqual([r["second_us"] for r in brief if r["policy"] == "wait"], [None, None, 1600000])
        self.assertEqual([r["second_us"] for r in brief if r["policy"] == "near"], [700000] * 3)
        self.assertFalse(any(r["after"] for r in brief))

    def test_threshold_and_loss_at_the_end_of_the_first_phrase(self):
        self.assertEqual(len(self.sensitivity), 75 * 4)
        for r in self.sensitivity:
            self.assertFalse(r["after"] or r["repeat_requests"])
            if r["case"] == "repeat":
                self.assertEqual(r["warnings_us"], "100000" if r["gap"] != "jitter" else "170000")
            elif r["policy"] == "near":
                if r["second_range"] <= 1:
                    self.assertEqual(r["warning_cut"], 1)
                else:
                    self.assertEqual(r["warning_cut"], 0)
                    if r["gap"] in ("stale", "missing", "silent"):
                        self.assertIsNone(r["second_us"])
        failures = Counter(r["policy"] for r in self.sensitivity if r["case"] == "switch"
                           and r["second_us"] is None)
        self.assertEqual(failures, {"ordinary": 56, "wait": 52, "near": 26})

    def test_onset_and_later_near_threshold_crossing(self):
        missed = Counter()
        for r in self.timing:
            if r["case"] == "approach":
                self.assertIn(str(r["crossing_tick"] * 100000), r["warnings_us"].split())
            elif r["second_us"] is None:
                missed[r["policy"]] += 1
        self.assertEqual(missed, {"ordinary": 17, "wait": 6, "near": 3})

    def test_diagnostic_guard_rejects_stale_or_unverified_separate_requests(self):
        for state, cost in (("NEW,2,true", 250000), ("NEW,2,false", 0), ("RETURN,2,true", 0)):
            diagnostic = state + "~" + state.rsplit(",", 1)[0] + ";-;WARNING,WARNING,true;-"
            with self.assertRaises(ValueError):
                speech.parse_actions(diagnostic, cost)

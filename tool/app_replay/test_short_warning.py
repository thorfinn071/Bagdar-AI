from argparse import Namespace
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import unittest

import render_short_warning as audio
import replay_short_warning as replay
import replay_tracked_speech as speech
import stress_depth as stress


class ShortWarningTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jdk = Path(os.environ["JAVA_HOME"]) if "JAVA_HOME" in os.environ else None
        classes = stress.KOTLIN_CLASSES / stress.CAPTURE_PACKAGE
        if not (classes / "TrackedWarningTrial.class").exists() or not (jdk or shutil.which("javac")):
            raise unittest.SkipTest("Build Research Kotlin classes and configure a JDK")
        folder = TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        worker = stress.build(Namespace(jdk=jdk), folder.name)
        cls.phrases = audio.phrases(worker)
        profiles = [("fixed", 1500, 1500, False), ("fixed", 1500, 500, False), ("fixed", 1500, 500, True)]
        cls.rows = replay.compare(worker, profiles)
        cls.control = speech.scripts(worker, 1500, list(stress.scripts()))

    def selected(self, variant, *cases):
        return [r for r in self.rows if r["variant"] == variant and r["policy"] == "near" and r["case"] in cases]

    def test_full_warning_control_and_exact_phrases(self):
        self.assertEqual({lang: pair[1] for lang, pair in self.phrases.items()},
                         {"en": "Stop.", "ru": "Стоп.", "kk": "Тоқтаңыз."})
        expected = {(r["script"], r["policy"]): r for r in self.control}
        for r in self.rows:
            if r["group"] == "pairs" and r["variant"] == "full":
                for field in ("first_us", "second_us", "warning_cut", "neutral_cut", "warnings_us"):
                    self.assertEqual(r[field], expected[r["index"], r["policy"]][field])

    def test_short_audio_alone_leads_to_unwanted_repeats(self):
        for variant, repeats, cuts in (("full", 0, 8), ("short", 5, 13), ("keep", 0, 8)):
            rows = self.selected(variant, "ordinary", "brief")
            self.assertEqual(len(rows), 47)
            self.assertTrue(all(r["second_us"] is not None and r["after"] == 0 for r in rows))
            self.assertEqual(sum(r["repeat_requests"] for r in rows), repeats)
            self.assertEqual(sum(r["neutral_cut"] for r in rows), cuts)
            self.assertEqual(sum(r["warning_cut"] for r in rows), 10)
            if variant == "keep":
                self.assertEqual(sum(r["short_count"] for r in rows), 35)
                self.assertFalse(any(r["short_count"] for r in rows if r["gap_ticks"] >= 18))

    def test_first_warnings_and_repeat_controls_never_get_the_short_command(self):
        for r in self.rows:
            if r["case"] in ("handoff", "expiry", "repeat"):
                self.assertEqual(r["short_count"], 0)
        switches = self.selected("keep", "switch")
        self.assertEqual(len(switches), 60)
        self.assertEqual(sum(r["second_us"] is None for r in switches), 26)
        self.assertFalse(any(r["changed"] or r["repeat_requests"] for r in switches))

    def test_third_warning_can_move_earlier_without_cutting_off_the_second(self):
        full = self.selected("full", "three")
        kept = self.selected("keep", "three")
        self.assertEqual(len(kept), 12)
        self.assertEqual(sum(r["second_cut"] for r in full), 6)
        self.assertEqual(sum(r["second_cut"] for r in kept), 1)
        for a, b in zip(full, kept, strict=True):
            self.assertEqual(b["short_count"], 2)
            self.assertEqual(b["second_us"], a["second_us"])
            self.assertEqual(b["third_us"] < a["third_us"], b["third_range"] == 1.3)
            self.assertLessEqual(b["third_us"], a["third_us"])
            self.assertEqual(b["repeat_requests"], 0)

    def test_preserves_100ms_reminder_even_if_it_clips_the_short_command(self):
        rows = self.selected("keep", "approach")
        self.assertEqual([r["second_cut"] for r in rows], [0, 1, 1, 0, 0])
        self.assertEqual(rows[1]["warnings_us"], "100000 1600000 1700000")
        self.assertEqual(rows[1]["short_us"], "1600000")

    def test_invalid_or_unconfirmed_short_cue_is_rejected(self):
        for association, support, cost in (("FIRST", "true", 0), ("SAME", "false", 0), ("NEW", "true", 250000)):
            diag = f"NEW,2,{support}~{association},2;-;SHORT,-,false;-"
            with self.assertRaises(ValueError):
                speech.parse_actions(diag, cost)

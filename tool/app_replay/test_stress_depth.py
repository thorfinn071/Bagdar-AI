"""Characterize observed replay failures so an eventual fix has an explicit comparison."""

from argparse import Namespace
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest

import stress_depth as stress


def row(index, *, missing=False, delay=0):
    fields = ("UNAVAILABLE,null,null,null,false,unavailable,false,-" if missing else
              "NO_OBSERVATION,null,0,-2.35,false,extended,true,-")
    return stress.decode(fields, dict(frame=index, t_us=index*100_000), stress.INVALID if missing else delay)


class StressTimingTest(unittest.TestCase):
    def test_single_and_silent_loss_are_different_inputs(self):
        times = range(0, 1_100_000, 100_000)
        self.assertEqual(list(stress.Plan("single").schedule(times)), [-1]+[0]*9+[-1])
        self.assertEqual(list(stress.Plan("gap_300").schedule(times)), [-1]*3+[0]*8)
        self.assertEqual(list(stress.Plan("silent_300").schedule(times)), [-2]*3+[0]*8)

    def test_busy_worker_does_not_queue_old_frames(self):
        costs = stress.Plan("stall").schedule([0, 30_000, 100_000, 274_999, 275_000])
        self.assertEqual(list(costs), [275_000, -2, -2, -2, 12_000])

    def test_removing_previews_keeps_costs_on_source_clock(self):
        times = [i*33_344 for i in range(12)]
        shared = list(stress.Plan("jitter", 1).schedule(times))
        ordinary = list(stress.Plan("jitter", 1, True).schedule(times))
        self.assertEqual(ordinary[3], 105_000)
        self.assertEqual(ordinary[6], stress.SKIP)
        self.assertEqual(shared[3], 105_000)
        self.assertTrue(all(x == stress.SKIP for i, x in enumerate(ordinary) if i % 3))

    def test_early_request_uses_source_span_and_actual_completion(self):
        events = stress.requests([row(0), row(1), row(2, delay=80_000)], 280_000)
        self.assertEqual([(x["source_us"], x["t_us"]) for x in events], [(200_000, 280_000)])
        self.assertEqual(stress.requests([row(0), row(1), row(2, delay=80_000)], 279_999), [])
        # A long final computation cannot make the measured span sufficient.
        third = dict(row(2), t_us=190_000, done_us=260_000)
        self.assertEqual(stress.requests([row(0), row(1), third], 300_000), [])

    def test_missing_tick_discards_candidate_but_silence_uses_age(self):
        self.assertEqual(stress.requests([row(0), row(1), row(2, missing=True), row(3)], 400_000), [])
        self.assertEqual(len(stress.requests([row(0), row(1), None, row(3)], 400_000)), 1)
        self.assertEqual(stress.requests([row(0), row(1), None, row(4)], 400_000), [])

    def test_rejects_overlapping_or_stale_trace(self):
        with self.assertRaises(ValueError):
            stress.requests([row(0, delay=120_000), row(1)], 300_000)
        with self.assertRaises(ValueError):
            row(2, delay=250_000)
        with self.assertRaises(ValueError):
            stress.decode("", dict(frame=1, t_us=0), 0)


class ScriptedObstacleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jdk = Path(os.environ["JAVA_HOME"]) if "JAVA_HOME" in os.environ else None
        classes = stress.KOTLIN_CLASSES / stress.CAPTURE_PACKAGE
        if not (classes / "ApproachSpeedTrial.class").exists() or not (jdk or shutil.which("javac")):
            raise unittest.SkipTest("Build the Android Research classes and supply a JDK for JVM cases")
        folder = TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.command = stress.build(Namespace(jdk=jdk), folder.name)
        cls.cases = stress.two_objects(cls.command)

    def test_real_kotlin_freshness_excludes_exactly_250_ms(self):
        for age, expected in ((249_999, "WARNING"), (250_000, "-"), (250_001, "-")):
            payload = f"0,0,0,0,-1.6,0\n6,100000,0,0,-1.6,{age}\n"
            output = subprocess.run(self.command, input=payload, text=True, capture_output=True, check=True)
            self.assertEqual(output.stdout.splitlines()[1].split(",")[-1], expected)

    def test_first_warning_can_hide_a_different_nearby_patch(self):
        handoff = {(r["shift_cm"], r["gap"]): r for r in self.cases if r["case"] == "handoff"}
        self.assertEqual(len(handoff), 15)
        self.assertTrue(all(r["ordinary_second_us"] == 1_600_000 for r in handoff.values()))
        for shift in (15, 19):
            self.assertTrue(handoff[shift, "continuous"]["suppressed"])
            self.assertTrue(handoff[shift, "silent"]["suppressed"])
            self.assertFalse(handoff[shift, "missing"]["suppressed"])
        self.assertTrue(handoff[21, "continuous"]["overlap"])
        self.assertFalse(handoff[0, "continuous"]["overlap"])

    def test_observed_absence_and_missing_depth_rearm_differently(self):
        pairs = {(r["gap_ticks"], r["gap"]): r for r in self.cases
                 if r["case"] == "ordinary" and r["second_range"] == 1.3}
        self.assertIsNone(pairs[10, "observed_absence"]["candidate_second_us"])
        self.assertEqual(pairs[11, "observed_absence"]["candidate_second_us"], 1_800_000)
        for gap in ("silent", "missing"):
            self.assertIsNone(pairs[17, gap]["candidate_second_us"])
            self.assertEqual(pairs[18, gap]["candidate_second_us"], 2_500_000)

    def test_expiry_can_change_both_a_repeat_and_a_second_object(self):
        cases = {(r["shift_cm"], r["adjustment_us"]): r for r in self.cases if r["case"] == "expiry"}
        self.assertEqual(len(cases), 9)
        for shift in (0, 15):
            self.assertTrue(cases[shift, -1]["suppressed"])
            for offset in (0, 1):
                r = cases[shift, offset]
                self.assertEqual(r["candidate_second_us"] - r["first_us"], 2_000_000 + offset)
        self.assertEqual(cases[21, -1]["candidate_second_us"], 2_799_999)

    def test_nearer_warning_waits_until_speech_ends(self):
        sustained = [r for r in self.cases if r["case"] == "ordinary" and r["second_range"] == .95]
        self.assertEqual(len(sustained), 22)
        self.assertTrue(all(r["candidate_second_us"] is not None for r in sustained))
        brief = [r["candidate_second_us"] for r in self.cases if r["case"] == "brief"]
        self.assertEqual(brief, [None, None, 1_600_000])

from argparse import Namespace
from collections import Counter
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest

import replay_obstacle_tracking as tracking
import stress_depth as stress


class DiagnosticsTest(unittest.TestCase):
    def test_rejects_a_track_without_a_current_sample(self):
        for cost in (stress.SKIP, stress.INVALID, stress.TTL_US, 275_000):
            with self.assertRaises(ValueError):
                tracking.parse("SAME,1,true", cost)
        for trace in ("NEW,0,true", "MISSING,1,false", "INVALID,0,false", "FIRST,-1,false"):
            with self.assertRaises(ValueError):
                tracking.parse(trace, 0)
        self.assertEqual(tracking.parse("", stress.SKIP), ("SKIP", 0, False))


class ObstacleTrackingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jdk = Path(os.environ["JAVA_HOME"]) if "JAVA_HOME" in os.environ else None
        classes = stress.KOTLIN_CLASSES / stress.CAPTURE_PACKAGE
        if not (classes / "ObstacleTracker.class").exists() or not (jdk or shutil.which("javac")):
            raise unittest.SkipTest("Build Research Kotlin classes and configure a JDK")
        folder = TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        baseline = stress.build(Namespace(jdk=jdk), folder.name)
        cls.command = [baseline[0], "-Dbagdar.tracking=true", *baseline[1:]]
        cls.rows = tracking.scripted(cls.command, list(stress.scripts()))
        cls.original = stress.two_objects(baseline)

    def test_old_requests_are_preserved_even_for_duplicate_and_near_warnings(self):
        self.assertEqual(len(self.rows), 71)
        for row, old in zip(self.rows, self.original, strict=True):
            self.assertEqual(row["ordinary_second_us"], old["ordinary_second_us"])
            self.assertEqual(row["old_shadow_requests"], old["requests_us"])
            self.assertEqual(row["extra_switches"], 0)

    def test_lateral_handoff_and_repeat_controls_across_gaps_and_expiry(self):
        cases = [r for r in self.rows if r["case"] in ("handoff", "expiry")]
        self.assertEqual(Counter(r["identity"] for r in cases), {"same": 6, "new": 18})
        for row in cases:
            self.assertEqual(row["identity"], "new" if row["shift_cm"] else "same")
            self.assertEqual(row["first_id"] == row["second_id"], row["shift_cm"] == 0)
        self.assertEqual(sum(r["distinct"] and r["old_shadow_second_us"] is None for r in cases), 5)

    def test_long_gaps_do_not_prove_a_new_obstacle_or_block_ordinary_detection(self):
        cases = [r for r in self.rows if r["case"] == "ordinary"]
        self.assertEqual(Counter(r["identity"] for r in cases), {"new": 32, "unresolved": 12})
        for row in cases:
            if row["gap_ticks"] >= 18:
                self.assertEqual(row["identity"], "unresolved")
                self.assertIsNotNone(row["ordinary_second_us"])
            else:
                self.assertEqual(row["identity"], "new")
                self.assertIsNotNone(row["ordinary_support_us"])

    def test_brief_second_obstacle_is_distinguished_even_while_the_first_phrase_plays(self):
        cases = [r for r in self.rows if r["case"] == "brief"]
        self.assertEqual([r["ordinary_second_us"] for r in cases], [None, None, 1_600_000])
        for row in cases:
            self.assertTrue(row["conflict"])
            self.assertEqual(row["identity"], "new")
            self.assertEqual(row["identity_us"], 700_000)
            self.assertEqual(row["ordinary_support_us"], 700_000)

    def test_stale_or_absent_frame_cannot_complete_an_obstacle_switch(self):
        for cost in (stress.INVALID, 250_000, 275_000):
            inputs = [(0, -1.6, 0), (100000, -1.6, 0), (200000, -.95, 0),
                      (300000, -.95, cost), (600000, -.95, 0), (700000, -.95, 0)]
            payload = "".join(f"{i*6},{us},0,0,{z},{d}\n" for i, (us, z, d) in enumerate(inputs))
            output = subprocess.run(self.command, input=payload, text=True, capture_output=True, check=True)
            states = [tracking.parse(line.split("\t")[1], d)[0]
                      for line, (_, _, d) in zip(output.stdout.splitlines(), inputs, strict=True)]
            self.assertEqual(states, ["PENDING", "FIRST", "PENDING", "MISSING", "PENDING", "NEW"])

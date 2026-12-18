from argparse import Namespace
import os
from pathlib import Path
import random
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest

import replay_depth_priority as priority
import stress_depth as stress


class OrdinaryPriorityTest(unittest.TestCase):
    frame = dict(walk="box", frame=6, t_us=100_000)
    warning = "NO_OBSERVATION,1.8,0,-2.3,true,ordinary,false,WARNING"
    preview = "NO_OBSERVATION,null,0,-2.3,false,extended,true,-"

    def test_missing_preview_cannot_hold_or_cancel_a_warning(self):
        main, shadow = priority.merge(self.frame, (15, 15, -2), (self.warning, self.warning, ""))
        self.assertEqual(main[stress.CONTROL], "WARNING")
        self.assertEqual(main["done_us"], 100_015)
        self.assertEqual(shadow["motion"], "unavailable")
        self.assertEqual(shadow[stress.CONTROL], "WARNING")

    def test_preview_is_only_a_proposal_even_if_merge_would_hide_ordinary_request(self):
        main, shadow = [], []
        for i in range(4):
            event = self.warning if i == 3 else ""
            tick = dict(self.frame, frame=2*i, t_us=i*100_000)
            cost = 0 if event else -2
            extra = self.preview if not event else self.warning.replace("ordinary,false,WARNING", "inside,false,-")
            a, b = priority.merge(tick, (cost, cost, 0), (event, event, extra))
            main.append(a)
            shadow.append(b)
        alternate = stress.requests(shadow, 400_000)
        published = stress.requests(main, 400_000, ordinary_only=True)
        self.assertEqual([(r["t_us"], r[stress.TRIAL]) for r in published], [(300_000, "WARNING")])
        self.assertEqual([r["t_us"] for r in alternate if r[stress.TRIAL] == "WARNING"], [200_000])

    def test_rejects_changed_cost_measurement_or_unexpected_authority(self):
        for costs, values in [
            ((1, 2, -2), (self.warning, self.warning, "")),
            ((0, 0, -2), (self.warning, "", "")),
            ((0, 0, -2), (self.preview, self.preview, "")),
            ((-2, -2, 0), ("", "", self.warning)),
        ]:
            with self.assertRaises(ValueError):
                priority.merge(self.frame, costs, values)

    def test_original_profile_is_independent_of_busy_or_skipped_jobs(self):
        times = [i*33_344 for i in range(50)]
        for p in stress.PRIMARY:
            raw = list(p.arrivals(times))
            admitted = list(p.schedule(iter(times)))
            self.assertEqual(len(admitted), len(times))
            for a, b in zip(raw, admitted):
                self.assertIn(b, (a, stress.SKIP))


class PriorityJvmTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jdk = Path(os.environ["JAVA_HOME"]) if "JAVA_HOME" in os.environ else None
        classes = stress.KOTLIN_CLASSES / stress.CAPTURE_PACKAGE
        if not (classes / "DepthWorkPriority.class").exists() or not (jdk or shutil.which("javac")):
            raise unittest.SkipTest("Build Android Research and supply a JDK to run priority tests")
        tmp = TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        _, cls.command = priority.build(Namespace(jdk=jdk), tmp.name)

    def simulate(self, costs, period=33_344):
        payload = f"{len(costs)},1\n" + "".join(f"{i*period},{d}\n" for i, d in enumerate(costs))
        run = subprocess.run(self.command, input=payload, text=True, check=True, capture_output=True)
        nums = list(map(int, run.stdout.split(",")))
        return nums[:3], nums[3::2], nums[4::2]

    def test_preview_cannot_displace_arrival_and_retains_slot_until_done(self):
        (late, expired, busy), regular, extra = self.simulate([0, 110_000, 0, 12_000, 0, 0, 0])
        self.assertEqual(regular, [0, -2, -2, 12_000, -2, -2, 0])
        self.assertEqual(extra, [0, -2, -2, -2, -2, 0, 0])
        self.assertEqual((late, expired, busy), (1, 0, 3))

    def test_completion_tie_and_one_microsecond_overrun(self):
        for cost in (60_000, 60_001):
            counts, ordinary, extra = self.simulate([0, cost, 10_000, 15_000], period=30_000)
            self.assertEqual(ordinary[3], 15_000)
            self.assertEqual(extra[1], cost if cost == 60_000 else -2)
            self.assertEqual(counts[0], int(cost > 60_000))

    def test_expiry_cannot_publish_and_ordinary_can_still_block_itself(self):
        counts, ordinary, extra = self.simulate([250_000] + [1000]*9)
        self.assertEqual(counts[1], 1)
        self.assertEqual(extra[0], -2)
        self.assertEqual(ordinary[::3], [250_000, -2, -2, 1000])

    def test_randomized_irregular_schedules_match_independent_ordinary_clock(self):
        rng = random.Random(20261218)
        times = []
        for _ in range(300):
            times.append((times[-1] if times else 0) + rng.randrange(1, 80_000))
        frames = [{"t_us": t} for t in times]
        plans, _ = priority.schedule(self.command, {"jittered": frames})
        self.assertEqual(len(plans["jittered"]), 300)
        for row in plans["jittered"]:
            self.assertEqual(row[::3], row[1::3])

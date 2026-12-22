from dataclasses import replace
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest

from export_lidar import CAPTURE_PACKAGE, KOTLIN_CLASSES, find_stdlib
from replay_trajectory import DRIVER, compare, differences, metrics, read_patch
from stress_depth import Plan, SKIP
from trajectory_warning import Patch, TrajectoryWarning


def sample(index):
    return Patch(.03, -2.3, 2.3 - .04 * index, .05, 12, .55)


def result(data, radius=.20):
    trial = TrajectoryWarning(radius)
    return [trial.update(i*100_000, i*100_000, p, True, "-") for i, p in enumerate(data)]


class TrajectoryWarningTest(unittest.TestCase):
    def test_repeated_approach_only_once_and_symmetric(self):
        for sign in (-1, 1):
            patches = [replace(sample(i), optical=.55*sign, lateral=.20*sign) for i in range(6)]
            self.assertEqual(result(patches), ["-", "-", "WARNING", "-", "-", "-"])

    def test_adjacent_box_is_only_in_wide_trial(self):
        patches = [replace(sample(i), lateral=.28) for i in range(3)]
        self.assertEqual(result(patches), ["-"]*3)
        self.assertEqual(result(patches, .40)[2], "WARNING")

    def test_invalid_and_ambiguous_inputs_clear_history(self):
        for field, value in (("near", 1.5), ("near", 2.51), ("cells", 7), ("optical", .40),
                             ("lateral", .201), ("x", float("nan")), ("z", float("inf"))):
            with self.subTest(field=field, value=value):
                self.assertEqual(result([sample(0), replace(sample(1), **{field: value}), sample(2)]),
                                 ["-"]*3)
        self.assertEqual(result([sample(0), None, sample(2)]), ["-"]*3)

    def test_no_progress_or_incremental_drift_is_not_confirmation(self):
        self.assertEqual(result([sample(0)]*6), ["-"]*6)
        self.assertEqual(result([replace(sample(i), x=.06*i) for i in range(5)]), ["-"]*5)

    def test_expiry_clock_and_intervening_obstruction(self):
        for t, done, no_return in [(100_000, 350_000, True), (100_000, 99_999, True),
                                    (100_000, 100_000, False), (250_000, 250_000, True)]:
            trial = TrajectoryWarning()
            trial.update(0, 0, sample(0), True, "-")
            trial.update(t, done, sample(1), no_return, "-")
            self.assertEqual(trial.update(t+100_000, t+100_000, sample(2), True, "-"), "-")
            with self.assertRaises(ValueError):
                trial.update(t, t, sample(3), True, "-")

    def test_ordinary_warning_has_priority_even_if_new_object_or_stale(self):
        for first in (0, 2, 3):
            policy = TrajectoryWarning()
            cues = ["-"]*first + ["WARNING", "WARNING", "UNKNOWN", "-", "-", "-"]
            seen = [policy.update(i*100_000, i*100_000, sample(i), True, cue)
                    for i, cue in enumerate(cues)]
            self.assertEqual(seen[first:], cues[first:])
            self.assertEqual(seen.count("WARNING"), 2 + int(first == 3))
            self.assertEqual(policy.update(2_000_000, 2_300_000, None, False, "WARNING"), "WARNING")

    def test_score_uses_decision_time_and_rejects_unpaired_ticks(self):
        frames = [dict(walk="demo", frame=i*6, t_us=i*100_000, target_m=2.2,
                       state="NO_OBSERVATION", normal_low="false") for i in range(5)]
        patches = list(map(sample, range(5)))
        control = {(24, 400_000, 400_000): "WARNING"}
        events = compare(frames, Plan("clean"), [0, 0, 10_000, 0, 0], patches, control.copy(), None)
        old, new = (metrics(events, key) for key in ("ordinary", "candidate"))
        delta = differences(old, new, "ahead")
        self.assertEqual(delta["gain_us"], 190_000)
        self.assertEqual(delta["regressions"], "overlap")
        # Explicit failure breaks confirmation. A single skipped tick leaves
        # three real observations at 0, 200 and 300 ms with gaps below TTL.
        for cost in (-1, 250_000):
            missing = compare(frames, Plan("clean"), [0, cost, 0, 0, 0], patches, control.copy(), None)
            self.assertEqual([e["frame"] for e in missing], [24])
        silent = compare(frames, Plan("clean"), [0, SKIP, 0, 0, 0], patches, control.copy(), None)
        self.assertEqual([e["frame"] for e in silent], [18, 24])
        gap = compare(frames, Plan("clean"), [0, SKIP, SKIP, 0, 0], patches, control.copy(), None)
        self.assertEqual([e["frame"] for e in gap], [24])
        with self.assertRaises(ValueError):
            read_patch(iter([["6", "100000"]]), frames[0])
        with self.assertRaises(ValueError):
            compare(frames, Plan("clean"), [0]*5, patches, {(0, 0, 1): "WARNING"}, None)

    def test_scoring_labels_cannot_change_warning_times(self):
        def run(target):
            frames = [dict(walk="demo", frame=i*6, t_us=i*100_000, target_m=target,
                           state="NO_OBSERVATION", normal_low="false") for i in range(3)]
            events = compare(frames, Plan("clean"), [0]*3, list(map(sample, range(3))), {}, None)
            return metrics(events, "candidate")
        first = run(2.0)
        for other in (None, 3.0):
            self.assertEqual(first["first_us"], run(other)["first_us"])
            self.assertIsNone(run(other)["us"])
        self.assertIn("control interruption", differences(metrics([], "ordinary"), run(None),
                                                          "beside")["regressions"])


class HeadingTest(unittest.TestCase):
    def test_pose_only_straight_pan_pause_jump_gap_and_reset(self):
        jdk = os.environ.get("JAVA_HOME")
        if not (KOTLIN_CLASSES / CAPTURE_PACKAGE / "LiveDepthLane.class").exists() or not (
                jdk or shutil.which("javac")):
            self.skipTest("Build Research classes and supply a JDK for the pose test")
        with TemporaryDirectory() as folder:
            root = Path(folder)
            probe = root / "HeadingProbe.java"
            probe.write_text("""
class HeadingProbe {
    public static void main(String[] args) {
        for (int sign : new int[]{-1, 1}) {
            var fit = new TrajectoryLane();
            var paused = new TrajectoryLane();
            float[] m = new float[16];
            for (int i=0; i<=12; i++) {
                double angle = sign * Math.toRadians(15 + i/2.);
                m[8]=(float)Math.sin(angle);
                m[10]=(float)Math.cos(angle);
                m[14]=0;
                if (paused.direction(i*100000, m) != null) throw new AssertionError("pan");
                m[14]=-.05f*i;
                float[] h = fit.direction(i*100000, m);
                if (i<8 && h!=null) throw new AssertionError("too soon");
                if (i>=8 && (h==null || h[1]>-.999f)) throw new AssertionError("travel");
            }
            if (fit.direction(1300000, m)!=null) throw new AssertionError("stopped");
            m[14]-=.10f;
            if (fit.direction(1550000, m)!=null || fit.history.size()!=1) throw new AssertionError("gap");
            m[12]=1;
            if (fit.direction(1650000, m)!=null || fit.history.size()!=1) throw new AssertionError("jump");
            m[10]=Float.NaN;
            if (fit.direction(1750000, m)!=null || !fit.history.isEmpty()) throw new AssertionError("pose");
        }
    }
}
""", encoding="ascii")
            cp = os.pathsep.join(map(str, (root, KOTLIN_CLASSES, find_stdlib())))
            javac = Path(jdk)/"bin/javac" if jdk else "javac"
            java = Path(jdk)/"bin/java" if jdk else "java"
            subprocess.run([javac, "-cp", cp, "-d", root, DRIVER.with_name("DepthCadence.java"),
                            DRIVER, probe], check=True)
            subprocess.run([java, "-cp", cp, "HeadingProbe"], check=True)


if __name__ == "__main__":
    unittest.main()

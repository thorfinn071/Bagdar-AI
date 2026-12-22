"""Causal, synthetic checks independent of the recordings and scoring targets."""
from dataclasses import replace
from types import SimpleNamespace
import unittest

from replay_warning_recovery import compare, measure, readings, simulate
from stress_depth import INVALID, SKIP
from warning_recovery import Reading, Recovery, TTL_US


POSE = (1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1.)
PAN = (0., 0., -1., 0., 0., 1., 0., 0., 1., 0., 0., 0., 0., 0., 0., 1.)
HIT = Reading(sparse=True, camera_hit=True, pose=POSE)
STOP = replace(HIT, centre_stop=True, emergency=True)
FAR = Reading(metres=1.9, floor=1.2, pose=POSE)
NEAR = replace(FAR, metres=1.1, camera_hit=True, centre_stop=True)


def approach():
    p = Recovery()
    p.update(0, 0, FAR, "WARNING")
    for t in range(100_000, 1_300_000, 100_000):
        p.update(t, t, replace(FAR, metres=1.4), "-")
    return p


def start():
    p = Recovery()
    p.update(0, 0, HIT, "-")
    p.update(200_000, 200_000, STOP, "-")
    return p


class RecoveryTests(unittest.TestCase):
    def test_sparse_depth_is_never_sufficient(self):
        for current in (replace(STOP, sparse=False), replace(STOP, emergency=False),
                        replace(STOP, camera_hit=False), replace(STOP, centre_stop=False),
                        replace(STOP, pose=PAN), replace(STOP, pose=()), HIT, None):
            with self.subTest(current=current):
                p = Recovery()
                p.update(0, 0, HIT, "-")
                self.assertEqual(p.update(200_000, 200_000, current, "-")[0], "-")

    def test_two_admitted_hits_required_at_decision_time(self):
        for middle, now, expected in [(Reading(pose=POSE), TTL_US-1, "WARNING"),
                                     (None, 200_000, "-"), (HIT, 200_000+TTL_US, "-"),
                                     (Reading(pose=POSE), TTL_US, "-")]:
            p = Recovery()
            p.update(0, 0, HIT, "-")
            p.update(100_000, 100_000, middle, "-")
            self.assertEqual(p.update(200_000, now, STOP, "-")[0], expected)
        self.assertEqual(Recovery().update(0, 0, STOP, "-")[0], "-")

    def test_one_camera_start_no_restart_for_matching_confirmation(self):
        p = start()
        self.assertEqual(p.update(400_000, 400_000, STOP, "-")[0], "-")
        self.assertEqual(p.update(500_000, 500_000, FAR, "WARNING"), ("-", "already_speaking"))
        self.assertEqual(p.update(600_000, 600_000, FAR, "WARNING")[0], "WARNING")

    def test_preserve_second_warning_without_match_or_after_turn_or_timeout(self):
        for contact, t in [(HIT, 500_000), (replace(STOP, pose=PAN), 500_000),
                           (STOP, 650_000), (STOP, 800_000)]:
            p = start()
            p.update(400_000, 400_000, contact, "-")
            self.assertEqual(p.update(t, t, FAR, "WARNING")[0], "WARNING")

    def test_reacquisition_needs_outage_then_two_new_consistent_returns(self):
        for previous, current in [(None, NEAR), (replace(NEAR, floor=1.4), NEAR),
                                  (replace(NEAR, metres=1.), NEAR), (FAR, NEAR),
                                  (NEAR, replace(NEAR, pose=PAN)),
                                  (NEAR, replace(NEAR, centre_stop=False)),
                                  (NEAR, replace(NEAR, camera_hit=False)),
                                  (NEAR, replace(NEAR, metres=float("nan")))]:
            p = approach()
            p.update(1_500_000, 1_500_000, previous, "-")
            self.assertEqual(p.update(1_600_000, 1_600_000, current, "-")[0], "-")
        p = approach()
        for t in range(1_300_000, 1_800_000, 100_000):
            self.assertEqual(p.update(t, t, NEAR, "-")[0], "-")

    def test_reminder_once_inside_rearm_window(self):
        for t, expected in ((1_600_000, "WARNING"), (2_000_000, "-")):
            p = approach()
            p.update(t-100_000, t-100_000, replace(NEAR, metres=1.2), "-")
            self.assertEqual(p.update(t, t, NEAR, "-")[0], expected)
            self.assertEqual(p.update(t+100_000, t+100_000, NEAR, "-")[0], "-")

    def test_neutral_waits_for_reminder_then_accepts_timely_unavailable_tick(self):
        p = approach()
        self.assertEqual(p.update(1_500_000, 1_500_000, None, "UNKNOWN")[1], "hold_unknown")
        p.update(1_600_000, 1_600_000, NEAR, "-")
        self.assertEqual(p.update(1_700_000, 1_700_000, NEAR, "-")[1], "reacquired")
        self.assertEqual(p.update(1_800_000, 1_800_000, None, "UNKNOWN")[1], "warning_active")
        self.assertEqual(p.update(2_950_000, 3_200_000, FAR, "-")[0], "-")
        self.assertEqual(p.update(3_300_000, 3_300_000, None, "-")[1], "resume_unknown")
        self.assertEqual(p.update(3_400_000, 3_400_000, FAR, "-")[0], "-")

    def test_short_dropout_does_not_hold_neutral(self):
        p = approach()
        p.update(1_400_000, 1_400_000, NEAR, "-")
        self.assertEqual(p.update(1_500_000, 1_500_000, None, "UNKNOWN")[0], "UNKNOWN")

    def test_one_expired_result_cannot_confirm_reacquisition(self):
        p = approach()
        p.update(1_500_000, 1_750_000, NEAR, "-")
        self.assertEqual(p.update(1_800_000, 1_800_000, NEAR, "-")[0], "-")

    def test_ordinary_warning_preempts_held_neutral(self):
        p = approach()
        p.update(1_500_000, 1_500_000, None, "UNKNOWN")
        self.assertEqual(p.update(1_600_000, 1_600_000, FAR, "WARNING")[0], "WARNING")
        self.assertEqual(p.update(3_100_000, 3_100_000, FAR, "-")[0], "-")
        self.assertEqual(Recovery().update(0, 0, None, "UNKNOWN")[0], "UNKNOWN")

    def test_worker_clock(self):
        for source, now in [(-1, 0), (0, 0), (1, 1), (10, 9)]:
            p = Recovery()
            p.update(0, 5, FAR, "-")
            with self.assertRaises(ValueError):
                p.update(source, now, NEAR, "-")

    def test_missing_skipped_or_late_and_unpaired_inputs(self):
        frames = [dict(t_us=i*200_000, frame=i, target_m=None) for i in range(4)]
        data = [HIT, STOP, FAR, FAR]
        for cost in (INVALID, SKIP, TTL_US, 600_000):
            self.assertFalse(simulate(frames, data, [0, cost, SKIP, 0], {}))
        self.assertEqual(simulate(frames, data, [0]*4, {})[0]["reason"], "camera_stop")
        with self.assertRaises(ValueError):
            simulate(frames, data, [0]*4, {(1, 200_000, 200_001): "WARNING"})

    def test_camera_join_and_depth_quality(self):
        f = dict(frame=0, t_us=0, state="OBSTACLE")
        s = dict(**f, pose=POSE, range_m=1.0, floor_m=1., coverage=.8, cells=9,
                 reason="positive_depth_returns")
        c = dict(**f, plane=dict(accepted=True), low=dict(hit=True, confirmed=True),
                 alerts=[dict(type="lowObstacle", zone="center", critical=True)], rejection=None)
        core = SimpleNamespace(depth_frames=[c], dispatches={"live": []})
        r = readings([f], [s], core)[0]
        self.assertTrue(r.measured() and r.centre_stop and not r.emergency)
        for changes in (dict(coverage=.49), dict(cells=7), dict(reason="sparse_depth")):
            self.assertFalse(readings([f], [{**s, **changes}], core)[0].measured())
        c["rejection"] = "bad plane"
        self.assertFalse(readings([f], [s], core)[0].camera_hit)
        c["t_us"] = 1
        with self.assertRaises(ValueError):
            readings([f], [s], core)

    def test_regressions_include_distance_loss_railing_delay_and_controls(self):
        a = measure([dict(x="WARNING", target_m=1.6, decision_us=10)], "x", 3_000_000)
        b = measure([dict(x="WARNING", target_m=1.4, decision_us=20)], "x", 3_000_000)
        empty = measure([], "x", 3_000_000)
        self.assertIn("lost 1.5 m", compare("ahead", a, b)["warning_regressions"])
        self.assertIn("later", compare("real_hazard", a, b)["warning_regressions"])
        self.assertIn("lost", compare("real_hazard", a, empty)["warning_regressions"])
        self.assertTrue(compare("real_hazard", empty, a)["recovered"])
        self.assertIn("control", compare("beside", empty, a)["warning_regressions"])


if __name__ == "__main__":
    unittest.main()

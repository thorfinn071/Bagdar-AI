"""Synthetic depth outages and discontinuities for the motion trial."""
import unittest

import fault_labels
from fault_labels import INVALID, SKIP, TTL_US, stage3, supplement, turns
from replay_motion_history import label_diffs
from test_fault_labels import CHAIR, gates, sample
from test_turn_heading import EXIT, pose


def features(samples, costs, *, keep=True):
    return stage3(samples, [20] * len(costs), [[CHAIR]] * len(costs), costs, keep_pose=keep)


class MotionTests(unittest.TestCase):
    def test_only_motion_survives_missing_depth(self):
        costs = [0, 0, INVALID, TTL_US, SKIP, SKIP, 0]
        samples = [sample(i, z=.05) for i in range(len(costs))]
        # No hidden state, floor or range is needed during the outage.
        for i in range(2, 6):
            samples[i] = {k: samples[i][k] for k in ("frame", "t_us", "pose")}
        result = features(samples, costs)
        for f in result[2:4]:
            self.assertEqual((f["heading"], f["floor_cells"], f["chair"]), ("unavailable", 0, None))
        self.assertEqual(result[4:6], [None, None])
        self.assertEqual(result[6]["heading"], "travel")
        self.assertAlmostEqual(result[6]["chair"]["range"], 1.2)
        self.assertEqual(features(samples, costs, keep=False)[6]["heading"], "short")

    def test_depth_recovery_needs_a_new_observation(self):
        samples = [sample(i, z=.05) for i in range(7)]
        samples[-1]["state"] = "NO_OBSERVATION"
        last = features(samples, [0] * 5 + [INVALID, 0])[-1]
        self.assertEqual(last["heading"], "travel")
        self.assertIsNone(last["chair"])

    def test_no_history_through_bad_tracking_or_a_discontinuity(self):
        for fault in (dict(tracking="lost"), dict(pose=pose(0, x=float("nan"))),
                      dict(pose=pose(0, x=.6)), dict(pose=pose(60)),
                      dict(t_us=400_000), dict(t_us=300_000)):
            with self.subTest(fault=fault):
                samples = [sample(i, z=.05) for i in range(7)]
                samples[5].update(fault)
                last = features(samples, [0] * 5 + [INVALID, 0])[-1]
                self.assertEqual(last["heading"], "short")
                self.assertIsNone(last["chair"])

    def test_long_pose_gap_on_return_expires_history(self):
        samples = [sample(i, z=.05) for i in range(7)]
        samples[-1]["t_us"] = 750_001
        self.assertEqual(features(samples, [0] * 5 + [SKIP, 0])[-1]["heading"], "short")

    def test_no_bridge_through_observed_unavailability(self):
        samples = [sample(i, z=.05) for i in range(7)]
        samples[5]["state"] = "UNAVAILABLE"
        self.assertEqual(features(samples, [0] * 7)[-1]["heading"], "short")

    def test_direction_is_recomputed_after_a_turn(self):
        samples = [dict(sample(i), pose=p) for i, p in enumerate(EXIT)]
        costs = [0] * 3 + [INVALID] * (len(samples) - 5) + [0, 0]
        last = features(samples, costs)[-1]
        self.assertEqual(last["heading"], "travel")
        # The old -z chair is outside the new +x lane.
        self.assertIsNone(last["chair"])


class TurnTests(unittest.TestCase):
    def simulate(self, gap, *, keep=True, lost=False):
        samples = [dict(sample(i), pose=p, low_xzr=[1.5, 0., 1.2]) for i, p in enumerate(EXIT)]
        costs = [0] * (len(samples) - 3) + [gap, 0, 0]
        if lost:
            samples[-3]["tracking"] = "lost"
        gates = []
        for i, cost in enumerate(costs):
            reason = {INVALID: "injected_gap", TTL_US: "stale"}.get(cost, "lowPair")
            rate = dict(unavailable=cost != 0, reason=reason, support_frame=6 * (i - 1))
            gates.append(None if cost == SKIP else (rate, None))
        return turns(samples, [{"observation": "ahead"}] * len(samples),
                     features(samples, costs, keep=keep), gates, [[]] * len(samples), keep_pose=keep)

    def test_pose_alone_cannot_complete_a_post_turn_pair(self):
        for gap in (INVALID, TTL_US, SKIP):
            with self.subTest(gap=gap):
                ticks, pairs = self.simulate(gap)
                if gap != SKIP:
                    self.assertFalse(ticks[-3]["turn_low"])
                    self.assertTrue(all(f["chair"] is None and f["heading"] == "unavailable"
                                        for f in pairs[-3]["features"]))
                self.assertFalse(ticks[-2]["turn_low"])
                self.assertTrue(ticks[-1]["turn_low"])
                self.assertFalse(self.simulate(gap, lost=True)[0][-1]["turn_low"])
        self.assertFalse(self.simulate(INVALID, keep=False)[0][-1]["turn_low"])

    def test_audit_rejects_changed_camera_or_stale_depth_labels(self):
        key = ("example", "single", 0)
        for cost, before, after in ((SKIP, "-", "first_low"), (INVALID, "-", "chair"),
                                    (TTL_US, "-", "low"), (0, "core", "first_chair")):
            with self.assertRaises(ValueError):
                label_diffs({key: {0: cost}}, {key: {0: before}}, {key: {0: after}})


class SupplementTests(unittest.TestCase):
    def test_dart_gates_require_two_fresh_chair_observations_after_failure(self):
        samples = [sample(i, z=.05) for i in range(7)]
        costs = [0] * 4 + [INVALID, 0, 0]
        gate, = gates(samples, costs)
        sides = []
        for keep in (False, True):
            ticks, pairing = turns(samples, [{"observation": "ahead"}] * 7,
                                   features(samples, costs, keep=keep), gate, [[CHAIR]] * 7,
                                   keep_pose=keep)
            pairs = fault_labels.run_dart(fault_labels.PAIRS, [pairing])
            sides.append(fault_labels.labels(ticks, pairs, {}))
        self.assertEqual(sides, [{}, {36: "chair"}])
        self.assertEqual(supplement(*sides), {36: "first_chair"})

    def test_preserve_independently_confirmed_chair_and_camera_evidence(self):
        original = {0: "chair", 6: "core", 12: "centre_stop", 18: "first_low", 24: "low"}
        other = {6: "chair", 12: "first_chair", 18: "chair", 24: "first_low"}
        self.assertEqual(supplement(original, other), original)

    def test_extra_support_cannot_sustain_or_renew_a_warning(self):
        original = {}
        other = {6: "chair", 12: "first_chair", 18: "low", 24: "first_low", 30: "core"}
        self.assertEqual(supplement(original, other),
                         {6: "first_chair", 12: "first_chair", 18: "first_low", 24: "first_low"})
        self.assertEqual(original, {})


if __name__ == "__main__":
    unittest.main()

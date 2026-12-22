"""Synthetic poses, surfaces and fault schedules. No recording labels."""
import unittest

import numpy as np

import fault_labels as labels
import first_support as support
import replay_gap_recheck as preview
from test_fault_labels import CHAIR, gates, sample
from test_turn_heading import pose


class DisruptionTests(unittest.TestCase):
    def test_stays_off_on_clean_and_constant_delay(self):
        frames = [sample(i, step_us=200_000) for i in range(6)]
        for cost in (0, 20_000, 50_000):
            self.assertEqual(support.disrupted(frames, [cost] * len(frames)), set())
        self.assertEqual(support.disrupted(frames, [0, 0, 0, 0, 50_001, 0]), {24, 30})

    def test_recovery_has_no_lookahead_and_expires(self):
        frames = [sample(i, step_us=200_000) for i in range(12)]
        for gap in (labels.INVALID, labels.SKIP, labels.TTL_US):
            active = support.disrupted(frames, [0, 0, gap] + [0] * 9)
            self.assertEqual(active, {i * 6 for i in range(3, 11)})

    def test_first_stationary_pair_after_a_gap_and_end_on_absence(self):
        frames = [sample(i) for i in range(9)]
        frames[7]["state"] = "NO_OBSERVATION"
        active, still = support.recovery(frames, [0, 0, -1, -1, 0, 0, 0, 0, 0])
        self.assertEqual(active, {24, 30, 36})
        self.assertEqual(still, {(24, 30)})
        _, still = support.recovery(frames, [0, 0, -1, 0, 0, 0, 0, 0, 0])
        self.assertFalse(still)


class DirectionTests(unittest.TestCase):
    def test_straight_motion_and_still_camera_are_distinct(self):
        v = support.View()
        for i in range(10):
            _, _, axes = v.observe(sample(i, z=.05))
        np.testing.assert_allclose(axes[0], [0, -1])
        np.testing.assert_allclose(axes[1], [0, -1])
        self.assertIsNone(axes[2])
        v = support.View()
        for i in range(10):
            _, _, axes = v.observe(sample(i))
        self.assertEqual(axes[:2], (None, None))
        np.testing.assert_allclose(axes[2], [0, -1])
        self.assertIsNone(v.settled_lane())

    def test_reset_on_tracking_loss_jump_and_missing_pose(self):
        for issue in (dict(t_us=800_000), dict(t_us=1_050_000), dict(tracking="lost"),
                      dict(pose=pose(0, x=.7)), dict(pose=pose(0, x=np.nan)), dict(pose=[])):
            v = support.View()
            for i in range(9):
                v.observe(sample(i, z=.05))
            self.assertTrue(all(a is None for a in v.observe(dict(sample(9, z=.05), **issue))[2]))
            self.assertIsNone(v.settled_lane())

    def test_sideways_motion_pan_and_retreat_cannot_establish_approach(self):
        for path in (lambda i: pose(0, x=.04*i), lambda i: pose(i*5), lambda i: pose(0, z=.04*i)):
            v = support.View()
            for i in range(14):
                _, _, axes = v.observe(dict(sample(i), pose=path(i)))
            self.assertTrue(all(a is None for a in axes))
            self.assertIsNone(v.settled_lane())

    def test_long_fit_cannot_borrow_forward_progress_before_a_pause(self):
        v = support.View()
        for i in range(17):
            z = .05 * min(12, i) + .02 * max(0, i - 12)
            _, _, axes = v.observe(dict(sample(i), pose=pose(0, z=-z)))
        self.assertTrue(all(a is None for a in axes))


AXIS = np.array([0., -1.])
BOX = ["chair", .9, 0., 0., 1., 1.]


class ChairTests(unittest.TestCase):
    def points(self, centre=0., front=1.94):
        xz = np.zeros((96, 128, 2))
        xz[:, :, 0] = centre
        xz[:, :, 1] = -2.04
        xz[:, 18:27, 1] = -front
        return xz, np.full((96, 128), .5), np.ones((96, 128), dtype=bool)

    def test_requires_real_front_returns_near_the_measured_distance(self):
        result = support.chair_face([BOX], self.points(), AXIS, 1.90)
        np.testing.assert_allclose(result["xz"], [0., -1.94])
        for front in (1.40, 2.04):
            self.assertIsNone(support.chair_face([BOX], self.points(front=front), AXIS, 1.90))

    def test_rejects_ambiguous_side_and_unsupported_surfaces(self):
        self.assertIsNone(support.chair_face([BOX, BOX], self.points(), AXIS, 1.90))
        self.assertIsNone(support.chair_face([BOX], self.points(.25), AXIS, 1.90))
        points = self.points(.4)
        points[0][:, 18:27, 0] = 0.
        self.assertIsNone(support.chair_face([BOX], points, AXIS, 1.90))
        points = self.points()
        points[2][:, 18:27] = False
        self.assertIsNone(support.chair_face([BOX], points, AXIS, 1.90))

    def test_confirmation_uses_the_scheduled_dart_gates(self):
        samples = [sample(i, step_us=200_000) for i in range(5)]
        view = np.zeros(2), AXIS, (None, None, AXIS)
        data = [support.candidates(s, 20, view, CHAIR) for s in samples]
        gate, = gates(samples, [0, labels.INVALID, 0, 55_000, 0])
        run, _ = support.observations(samples, gate, data)
        pairs = labels.run_dart(labels.PAIRS, [run])
        self.assertEqual([any(x) for x in pairs], [False, False, False, False, True])
        self.assertIsNone(run[1]["features"][2]["chair"])


class LowTests(unittest.TestCase):
    def test_no_pair_from_a_single_unconfirmed_or_side_patch(self):
        rate = dict(reason="lowPair", support_frame=6, unavailable=False)
        point = np.array([0., -1.6])
        low = point, np.zeros(2), (AXIS, None), None
        self.assertTrue(support.low_pair((6, point), low, rate))
        for prev in (None, (0, point), (6, np.array([.41, -1.6]))):
            self.assertFalse(support.low_pair(prev, low, rate))
        self.assertFalse(support.low_pair((6, point), low, dict(rate, reason="awaitingConfirmation")))
        self.assertFalse(support.low_pair((6, point), low, dict(rate, unavailable=True)))

    def test_settled_fit_requires_agreement_in_both_lanes(self):
        rate = dict(reason="lowPair", support_frame=6, unavailable=False)
        point = np.array([.18, -1.6])
        for offset, expected in ((.08, True), (-.25, False)):
            low = point, np.zeros(2), (None, None), (AXIS, offset)
            self.assertEqual(support.low_pair((6, point), low, rate), expected)

    def test_skipped_frame_cannot_supply_a_point(self):
        samples = [sample(i, state="NO_OBSERVATION", low=[0, -1.6, 1.6]) for i in range(4)]
        view = np.zeros(2), AXIS, (AXIS, None, None)
        data = [support.candidates(s, 20, view, None) for s in samples]
        gate, = gates(samples, [labels.SKIP, 0, labels.INVALID, 0])
        run, lows = support.observations(samples, gate, data)
        self.assertEqual(len(run), 3)
        self.assertFalse(lows)


class PreviewTests(unittest.TestCase):
    def setUp(self):
        self.frames = [dict(frame=i*2, t_us=i*35_000, state="NO_OBSERVATION",
                            normal_low="true", supported="true", low_x="0", low_z="-1.5",
                            range_m="1.4", target_m=None) for i in range(13)]
        self.costs = [(0, 0, 0)] * 13
        self.costs[3] = self.costs[6] = (0, -1, -1)
        self.recheck = self.frames[10], 350_000
        self.event = dict(frame=24, decision_us=420_000, after="WARNING", input_status="current",
                          emergency="False", centre_stop="False")

    def test_observed_pair_only_after_interruption(self):
        self.assertEqual(preview.recheck(self.frames, self.costs, {20: 0}), self.recheck)
        self.assertIsNone(preview.recheck(self.frames, [(0, 0, 0)] * 13, {20: 0}))
        for ordinary, extra in ((0, -2), (0, -1), (0, 215_000), (36_000, 0), (-1, 0)):
            self.costs[9] = (0, ordinary, 0)
            self.costs[10] = (0, -2, extra)
            self.assertIsNone(preview.recheck(self.frames, self.costs, {20: 0}))

    def test_require_the_same_patch_before_gap_and_continuous_pose(self):
        self.assertIsNone(preview.recheck(self.frames, self.costs, {20: 35_000}))
        self.frames[0]["low_x"] = ".15"
        self.assertIsNone(preview.recheck(self.frames, self.costs, {20: 0}))
        self.frames[0].update(low_x="0", supported="false")
        self.assertIsNone(preview.recheck(self.frames, self.costs, {20: 0}))
        self.assertEqual(preview.recheck(self.frames, self.costs, {20: 0}, require_continuity=False),
                         self.recheck)

    def test_rejects_side_unsupported_and_near_patches(self):
        a, b = self.frames[9:11]
        view = np.zeros(2), AXIS
        lane = AXIS, 0.
        self.assertTrue(preview.matches(a, b, view, view, lane))
        for change in (dict(low_x=".3"), dict(supported="false"), dict(range_m="1.0"),
                       dict(state="UNAVAILABLE"), dict(normal_low="false")):
            self.assertFalse(preview.matches(a, dict(b, **change), view, view, lane))
        self.assertFalse(preview.matches(a, b, view, view, None))

    def test_never_combine_distinct_near_or_emergency_warnings(self):
        def cues(e):
            return [x["after"] for x in preview.apply([e], self.frames, self.recheck)]
        self.assertEqual(cues(self.event), ["WARNING", "-"])
        for change in (dict(emergency="True"), dict(centre_stop="True"), dict(decision_us=610_000)):
            self.assertEqual(cues(dict(self.event, **change)), ["WARNING", "WARNING"])
        self.frames[12]["range_m"] = "1.05"
        self.assertEqual(cues(self.event), ["WARNING", "WARNING"])
        self.frames[12].update(range_m="1.4", low_x=".3")
        self.assertEqual(cues(self.event), ["WARNING", "WARNING"])

    def test_prior_request_takes_precedence(self):
        earlier = [dict(self.event, decision_us=350_000)]
        self.assertEqual(preview.apply(earlier, self.frames, self.recheck), earlier)

    def test_margin_uses_decision_time_and_never_extrapolates(self):
        frames = [dict(t_us=i*100_000, target_m=d) for i, d in enumerate((1.65, 1.45, 1.4))]
        self.assertEqual(preview.margin_us(frames, 65_000), 10_000)
        self.assertEqual(preview.margin_us(frames, 80_000), -5_000)
        self.assertIsNone(preview.margin_us(frames[:1], 0))
        self.assertIsNone(preview.margin_us(frames[1:], 100_000))
        self.assertIsNone(preview.margin_us(frames, None))


if __name__ == "__main__":
    unittest.main()

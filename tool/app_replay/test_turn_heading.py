"""Synthetic poses and timing boundaries, independent of development recordings."""

import unittest

import numpy as np

from replay_turns import angular_errors, future_direction
from turn_heading import TurnHeading, blended_direction, inside


def pose(yaw, x=0., z=0.):
    c, s = np.cos(np.deg2rad(yaw)), np.sin(np.deg2rad(yaw))
    matrix = np.array([[c, 0., -s, x], [0., 1., 0., 0.], [s, 0., c, z], [0., 0., 0., 1.]])
    return matrix.flatten(order="F").tolist()


def play(poses, step=100_000):
    tracker = TurnHeading()
    results = [tracker.observe(i * step, p, True) for i, p in enumerate(poses)]
    return tracker, results


PAN = [pose(degrees) for degrees in range(0, 91, 15)]
EXIT = PAN + [pose(90, .05 * j) for j in range(1, 10)]


class TurnHeadingTest(unittest.TestCase):
    def test_left_and_right_without_old_travel(self):
        for sign in (-1, 1):
            approach = [pose(0, 0, .05 * j) for j in range(5, 0, -1)]
            pan = [pose(sign * d) for d in range(0, 91, 15)]
            exit_poses = [pose(sign * 90, sign * .05 * j) for j in range(1, 9)]
            _, results = play(approach + pan + exit_poses)
            self.assertTrue(all(e.travel is None for e in results[:-8]))
            np.testing.assert_allclose(results[-1].travel, [sign, 0], atol=1e-9)

    def test_straight_walk_and_phone_pan_supply_no_turn_supplement(self):
        for poses in ([pose(0, z=-.05 * i) for i in range(18)],
                      PAN + [pose(90)] * 12,
                      PAN + [pose(90, z=-.05 * j) for j in range(1, 13)],
                      [pose(0, z=.05 * i) for i in range(10, 0, -1)] +
                      [pose(yaw) for yaw in (0, 10, 20, 28)] + [pose(28)] * 8):
            _, results = play(poses)
            self.assertFalse(any(e.reason in ("travel", "paused_view") for e in results))

    def test_pause_after_translation_has_no_travel_vector(self):
        _, results = play(PAN + [pose(90, .04 * j) for j in range(1, 5)] + [pose(90, .16)] * 5)
        self.assertEqual(results[-1].reason, "paused_view")
        self.assertIsNone(results[-1].travel)

    def test_rotating_back_or_moving_sideways_cancels_the_estimate(self):
        for tail in ([pose(70, .5)], [pose(90, .45, -.06 * j) for j in range(1, 7)],
                     [pose(90, .45 - .05 * j) for j in range(1, 7)]):
            _, results = play(EXIT + tail)
            self.assertIsNotNone(results[len(EXIT) - 1].travel)
            self.assertIsNone(results[-1].travel)

    def test_no_turn_can_be_carried_across_data_loss_or_a_jump(self):
        last = (len(EXIT) - 1) * 100_000
        for elapsed, frame, valid in [(0, pose(90, .5), True), (-10, pose(90, .5), True),
                                      (250001, pose(90, .5), True), (100000, pose(90, .5), False),
                                      (100000, pose(90, np.nan), True), (100000, pose(90, 1.1), True),
                                      (100000, pose(180, .5), True)]:
            tracker, _ = play(EXIT)
            self.assertIsNone(tracker.observe(last + elapsed, frame, valid).travel)
            self.assertIsNone(tracker.observe(last + elapsed + 100000, pose(90, .55), True).travel)

    def test_single_position_jump_cannot_establish_motion(self):
        _, results = play(PAN + [pose(90)] * 4 + [pose(90, .25)])
        self.assertEqual(results[-1].reason, "single_step")

    def test_uses_elapsed_time_and_expires_after_straight_travel(self):
        _, results = play(PAN + [pose(90, .08 * i) for i in range(1, 15)], step=200_000)
        self.assertIsNotNone(results[len(PAN) + 2].travel)
        self.assertEqual(results[-1].reason, "no_recent_turn")

    def test_lane_and_bisector(self):
        axis = np.array([1., 0.])
        self.assertTrue(inside(np.array([.75, .4]), axis))
        self.assertFalse(inside(np.array([1.2, -.401]), axis))
        self.assertFalse(inside(np.array([2.01, 0.]), axis))
        self.assertIsNone(blended_direction(None, axis))
        self.assertIsNone(blended_direction(np.array([0., -1.]), axis))
        blended = blended_direction(np.array([np.cos(.2), np.sin(.2)]), axis)
        np.testing.assert_allclose(blended, [np.cos(.1), np.sin(.1)])


class DirectionScoreTest(unittest.TestCase):
    def test_future_check_rejects_gaps_short_displacements_and_end_of_walk(self):
        run = [dict(t_us=i * 100_000, valid=True, origin=np.array([.04 * i, 0.])) for i in range(9)]
        np.testing.assert_allclose(future_direction(run, 0), [1., 0.])
        self.assertIsNone(future_direction(run, 1))
        self.assertIsNone(future_direction(run[:1] + run[4:], 0))
        self.assertIsNone(future_direction(run[:-1] + [dict(run[-1], origin=np.array([.1, 0.]))], 0))
        run[3]["valid"] = False
        self.assertIsNone(future_direction(run, 0))

    def test_direction_comparison_uses_matched_ticks(self):
        item = dict(walk="sample", prior_error_deg=20., travel_error_deg=10.,
                    optical_error_deg=2., blended_error_deg=6.)
        result = angular_errors([item, dict(item, prior_error_deg=None, travel_error_deg=30.),
                                 dict(item, travel_error_deg=None)])
        self.assertEqual(result["all_measured"]["ticks"], 2)
        self.assertEqual(result["with_stage3"]["travel"]["median_deg"], 10.)
        self.assertNotIn("prior", result["all_measured"])

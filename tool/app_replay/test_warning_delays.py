"""Recording-independent checks for the December 14 warning investigation."""

import unittest

import numpy as np

from investigate_delays import chair_trace, describe, first_request, low_probes, target_support


class DelayTests(unittest.TestCase):
    def test_in_range_request_can_be_a_reminder(self):
        rows = [{"request": "WARNING", "target_m": "2.5001"},
                {"request": "UNKNOWN", "target_m": "2.4999"},
                {"request": "WARNING", "target_m": "2.5"}]
        self.assertEqual(first_request(rows, "request"), 2)

    def test_missing_match_and_already_close_start(self):
        tick = dict(walk="test", frame=0, t_us=0, target_m=.9, target_side_m=0,
                    near_20=False, near_30=False, near_40=False, support="-", raised_patch="false")
        ticks = [tick, dict(tick, frame=6, t_us=200000, near_40=True)]
        result = describe(ticks, ticks)
        self.assertIsNone(result["remaining_20_us"])
        self.assertEqual(result["remaining_40_us"], 0)
        self.assertEqual(result["to_below_1_5_us"], -200000)

    def test_wall_same_distance_as_target_is_insufficient(self):
        s = {"state": "OBSTACLE", "range_m": 1.8, "low_xzr": None}
        xz = np.full((3, 5, 2), [0., -1.8])
        valid = np.ones((3, 5), dtype=bool)
        points = xz, np.ones(valid.shape), valid
        forward = np.array([0., -1.])
        self.assertFalse(target_support(s, [1.8, 0.], forward, points, .3))
        self.assertTrue(target_support(s, [0., -1.8], forward, points, .3))
        self.assertFalse(target_support(dict(s, range_m=1.5), [0., -1.8], forward, points, .3))
        valid[0, 0] = False
        self.assertFalse(target_support(s, [0., -1.8], forward, points, .3))

    def test_low_patch_uses_world_coordinates(self):
        s = {"low_xzr": [3., 4., 1.5], "pose": [0.] * 12 + [3., 0., 5.5, 1.]}
        self.assertTrue(target_support(s, [0., -1.5], None, None, .2))
        self.assertFalse(target_support(s, [3., 4.], None, None, .2))

    def test_chair_centre_past_two_metres_despite_nearer_depth(self):
        points = np.full((96, 128, 2), [0., -2.05]), np.ones((96, 128)), np.ones((96, 128), bool)
        result = chair_trace([["chair", .9, 0., 0., 1., 1.]], points, np.zeros(2), np.array([0., -1.]),
                             {"state": "OBSTACLE", "range_m": 1.95}, {"floor_cells": 20, "chair": None})
        self.assertEqual(result["chair_gate"], "range")

    def test_faster_pair_needs_current_travel_and_both_confirmations(self):
        row = dict(observation="ahead", support="-")
        s = dict(low_xzr=[0, 1, 1], low_in_travel=True, heading_known=True)
        fast, slow = dict(reason="lowPair"), dict(reason="awaitingConfirmation")
        self.assertIn("faster_pair", low_probes(row, s, {}, fast, slow))
        self.assertEqual(low_probes(row, s, {}, fast, None), ["pair_only"])
        self.assertEqual(low_probes(row, dict(s, low_in_travel=False), {}, fast, slow), ["pair_only"])
        self.assertFalse(low_probes(row, s, {}, slow, slow))
        self.assertFalse(low_probes(dict(row, observation="-"), s, {}, fast, slow))
        self.assertFalse(low_probes(dict(row, support="core"), s, {}, fast, slow))

    def test_stationary_probe_never_overrides_known_direction(self):
        row = dict(observation="ahead", support="-")
        s = dict(low_xzr=[0, 1, 1], low_in_travel=False, heading_known=True)
        pair, still = dict(reason="lowPair"), dict(heading="stationary")
        self.assertEqual(low_probes(row, s, still, pair, pair), ["pair_only"])
        s["heading_known"] = False
        self.assertIn("stationary_pair", low_probes(row, s, still, pair, pair))
        self.assertEqual(low_probes(row, s, dict(heading="short"), pair, pair), ["pair_only"])

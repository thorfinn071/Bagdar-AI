"""Tests for the YOLO floor-position analysis.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import math
import unittest

import object_ground as og
import review_page as rp


class FloorPointTest(unittest.TestCase):
    def test_a_centred_box_is_on_the_lane_axis(self):
        forward, lateral = og.floor_point((0.4, 0.5, 0.6, 0.9), 70.0)
        self.assertAlmostEqual(lateral, 0.0, places=9)
        self.assertAlmostEqual(forward, rp.floor_forward(0.9, 70.0)[0], places=9)

    def test_right_of_centre_is_positive_and_grows_with_distance(self):
        _, near = og.floor_point((0.7, 0.5, 0.9, 0.95), 70.0)
        _, far = og.floor_point((0.7, 0.4, 0.9, 0.7), 70.0)
        self.assertGreater(near, 0)
        self.assertGreater(far, near)

    def test_a_box_ending_above_the_horizon_has_no_floor_point(self):
        forward, lateral = og.floor_point((0.4, 0.0, 0.6, 0.1), 89.0)
        self.assertEqual(forward, math.inf)
        self.assertTrue(math.isnan(lateral))


class WarnedBoxTest(unittest.TestCase):
    def test_takes_the_tracked_label_before_a_stronger_other_one(self):
        detections = [["couch", 0.9, 0, 0, 1, 1], ["chair", 0.6, 0, 0, 1, 1], ["chair", 0.7, 0, 0, 1, 1]]
        self.assertEqual(og.warned_box(detections, [{"label": "chair"}])[1], 0.7)

    def test_falls_back_to_the_strongest_detection(self):
        detections = [["couch", 0.9, 0, 0, 1, 1], ["chair", 0.6, 0, 0, 1, 1]]
        self.assertEqual(og.warned_box(detections, [{"label": "person"}])[0], "couch")
        self.assertIsNone(og.warned_box([], [{"label": "person"}]))


class SummaryTest(unittest.TestCase):
    def test_groups_chair_walks_apart_and_keeps_the_first_distance(self):
        table = [
            {"walk": "a", "kind": "ahead", "object": "chair", "kept": True, "forward_m": 2.0},
            {"walk": "a", "kind": "ahead", "object": "chair", "kept": True, "forward_m": 1.0},
            {"walk": "b", "kind": "ahead", "object": "box, 11 cm", "kept": False, "forward_m": 2.0},
            {"walk": "c", "kind": "empty", "object": None, "kept": False, "forward_m": 9.0},
        ]
        groups = og.summary(table)
        self.assertEqual(groups["ahead, chair"]["kept"], 2)
        self.assertEqual(groups["ahead, chair"]["first_kept"], {"a": 2.0})
        self.assertEqual(groups["ahead, other"]["warnings"], 1)
        self.assertEqual(groups["empty"]["kept"], 0)


if __name__ == "__main__":
    unittest.main()

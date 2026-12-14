"""Synthetic geometry and timing checks without private camera input."""

from collections import deque
import unittest

import numpy as np

from stage3_features import heading, head_probes, motion_probe, object_support, overhead, overhang_support, project
from stage3_fixtures import single_surface, unproject
from stage3_results import queue_check, request_geometry, triangulate


FORWARD = np.array([0., -1.])
ORIGIN = np.zeros(2)
BOX = ["chair", .5, 0., 0., 1., 1.]
SIZE = (640, 480)


def sample(x=0., height=1.6):
    pose = np.eye(4)
    pose[0, 3] = x
    return {"pose": pose.flatten(order="F"), "intrinsics": [400, 400, 319.5, 239.5], "floor_m": height}


class Stage3Geometry(unittest.TestCase):
    def setUp(self):
        self.xz = np.full((96, 128, 2), [0., -1.5])
        self.height = np.full((96, 128), .6)
        self.valid = np.ones((96, 128), dtype=bool)

    def test_straight_stationary_and_uncertain_turn(self):
        for delta, expected in [(FORWARD * .1, "travel"), (ORIGIN, "stationary"),
                                (FORWARD * .04, "short"), (np.array([.1, 0.]), "turn")]:
            history = deque()
            for i in range(3):
                direction, state = heading(history, i * 200000, i * delta, FORWARD)
            self.assertEqual(state, expected)
            if state in ("travel", "stationary"):
                np.testing.assert_allclose(direction, FORWARD)
            else:
                self.assertIsNone(direction)

    def test_nonstraight_path_gap_and_time_reversal(self):
        history = deque()
        heading(history, 0, ORIGIN, FORWARD)
        heading(history, 200000, np.array([.2, -.1]), FORWARD)
        self.assertEqual(heading(history, 400000, FORWARD * .2, FORWARD), (None, "turn"))
        for now in (650001, 600000, 600000):
            self.assertEqual(heading(history, now, ORIGIN, FORWARD), (None, "short"))
            self.assertEqual(len(history), 1)

    def test_project_native_pixel_centres_confidence_and_mm(self):
        depth = np.full_like(self.height, 1500)
        confidence = np.full_like(depth, 2)
        depth[1, 1] = 0
        confidence[1, 2] = 1
        f = dict(sample(), valid_high=depth.size - 2)
        xz, height, valid = project(f, SIZE, depth, confidence)
        self.assertFalse(valid[1, 1] or valid[1, 2])
        np.testing.assert_allclose(xz[0, 0], [(.75 - 319.5) * 1.5 / 400, -1.5])
        self.assertAlmostEqual(height[0, 0], 1.6 + (239.5 - .75) * 1.5 / 400)
        with self.assertRaises(ValueError):
            project(f, SIZE, depth, confidence + 1)

    def localize(self, box=BOX):
        return object_support(box, self.xz, self.height, self.valid, ORIGIN, FORWARD)

    def test_do_not_clip_offside_centre_into_lane(self):
        self.xz[:, :, 0] = .5
        self.xz[:, 32:48, 0] = .35
        self.assertAlmostEqual(self.localize()["lateral"], .5)
        self.xz[:, 64:, 0] = -.5
        self.assertIsNone(self.localize())

    def test_upright_box_requires_observed_raised_surface(self):
        self.valid[:] = False
        self.valid[69:75, 25:31] = True
        box = ["chair", .8, .1, .1, .4, .4]
        self.assertEqual(self.localize(box)["cells"], 25)
        self.assertIsNone(self.localize(["chair", .8, .6, .1, .9, .4]))
        for score in (.49, np.nan):
            self.assertIsNone(self.localize(["chair", score, *box[2:]]))
        self.height[:] = .04
        self.assertIsNone(self.localize(box))
        self.height[:] = .6
        self.valid[:] = False
        self.assertIsNone(self.localize(box))

    def test_probe_coverage_depends_on_height(self):
        depth = np.full_like(self.height, 1250)
        counts = head_probes(sample(), SIZE, depth, self.valid)
        self.assertEqual(counts, {"outside": 0, "unknown": 0, "nearer": 3, "within_10cm": 3, "farther": 3})
        self.assertEqual(head_probes(sample(height=.4), SIZE, depth, self.valid)["outside"], 9)
        self.valid[:] = False
        self.assertEqual(head_probes(sample(), SIZE, depth, self.valid)["unknown"], 9)

    def test_upper_only_does_not_infer_clearance_below(self):
        def status():
            return overhead(self.xz, self.height, self.valid, FORWARD)
        self.assertEqual(status(), "insufficient_upper_returns")
        self.height[:15] = 1.6
        self.assertEqual(status(), "body_and_upper")
        self.valid[15:] = False
        self.assertEqual(status(), "upper_only")
        self.assertFalse(overhang_support(self.xz, self.height, self.valid, FORWARD, 1.45))
        self.xz[:, :, 0] = np.linspace(-.4, .4, self.xz.shape[1])
        self.xz[15:, :, 1] = -3
        self.valid[:] = True
        self.assertTrue(overhang_support(self.xz, self.height, self.valid, FORWARD, 1.45))
        self.xz[15:, :, 0] += 2
        self.assertFalse(overhang_support(self.xz, self.height, self.valid, FORWARD, 1.45))
        self.valid[:] = False
        self.assertEqual(status(), "insufficient_upper_returns")

    def test_stationary_person_with_camera_motion(self):
        history = deque()
        for i in range(3):
            p = motion_probe(history, 200000 * i, {"xz": [0, -2]}, FORWARD * .2 * i, FORWARD)
        self.assertAlmostEqual(p["world_speed"], 0)
        self.assertAlmostEqual(p["closing"], 1.)
        self.assertAlmostEqual(p["plane_time"], 1.6)

    def test_relative_motion_and_track_loss(self):
        history = deque()
        for i in range(3):
            p = motion_probe(history, 200000 * i, {"xz": [-1 + .1*i, -2 + .2*i]}, ORIGIN, FORWARD)
        self.assertAlmostEqual(p["closing"], 1.)
        self.assertAlmostEqual(p["lateral_at_plane"], 0.)
        self.assertIsNone(motion_probe(history, 600000, None, ORIGIN, FORWARD))
        for t, x in [(800000, 0), (1000000, 0), (1200000, 1), (1500000, 1)]:
            self.assertIsNone(motion_probe(history, t, {"xz": [x, -2]}, ORIGIN, FORWARD))
        self.assertIsNone(motion_probe(history, 1600000, {"xz": [np.nan, -2]}, ORIGIN, FORWARD))
        self.assertFalse(history)

    def test_crossing_through_recorded_projection_and_person_box_adapter(self):
        # Clockwise phone rotation. A synthetic vertical strip moves from
        # left to right at constant depth. No real detector runs here.
        f = sample(height=1.)
        pose = np.eye(4)
        pose[:2, :2] = [[0., 1.], [-1., 0.]]
        f["pose"] = pose.flatten(order="F")
        history = deque()
        for i in range(4):
            depth = np.zeros((96, 128))
            depth[54 - 4*i:66 - 4*i, 60:84] = 2000
            confidence = np.full_like(depth, 2 if i < 3 else 1)
            f["valid_high"] = 12 * 24 if i < 3 else 0
            xz, h, valid = project(f, SIZE, depth, confidence)
            box = ["person", .8, .20 + i/24, .27, .54 + i/24, .85]
            person = object_support(box, xz, h, valid, ORIGIN, FORWARD)
            p = motion_probe(history, 200000*i, person, ORIGIN, FORWARD)
            if i == 2:
                np.testing.assert_allclose(p["world_velocity"], [.5, 0.], atol=1e-8)
                self.assertIsNone(p["plane_time"])
            else:
                self.assertIsNone(p)
        self.assertFalse(history)

    def test_rendered_radial_depth_is_distinct_from_axial_depth(self):
        points = unproject(np.full((1, 3), 2.), np.eye(3), 1, 1, 1.5, .5)
        np.testing.assert_allclose(np.linalg.norm(points, axis=-1), 2.)
        self.assertAlmostEqual(points[0, 0, 2], np.sqrt(2))
        self.assertAlmostEqual(points[0, 1, 2], 2.)

    def test_front_surface_rejects_background_and_ambiguous_or_clipped_components(self):
        points = np.zeros((20, 60, 3))
        points[:, :, 0] = np.linspace(-1., 1., 60)
        points[:, :, 1] = 1.5
        points[:, :, 2] = np.linspace(.5, 1.55, 20)[:, None]
        points[-4:, :, 1] = 2.3
        points[-4:, :, 2] = 2.
        valid = np.zeros((20, 60), dtype=bool)
        valid[:, 10:25] = True
        self.assertIsNone(single_surface(points, valid, isolate_front=False))
        self.assertAlmostEqual(single_surface(points, valid)["xz"][1], 1.5)
        valid[:, 30:45] = True
        self.assertIsNone(single_surface(points, valid))
        valid[:, :30] = True
        self.assertIsNone(single_surface(points, valid))

    def test_triangulation_from_upright_image_marks_needs_parallax(self):
        frames = {i: sample(x) for i, x in enumerate([-.2, 0, .2, .4])}
        marks = [(i, 139.5, 359.5 - 40*i) for i in range(4)]
        check = triangulate(frames, marks, SIZE)
        np.testing.assert_allclose(check["xyz"], [0, -.5, -2], atol=1e-10)
        with self.assertRaises(ValueError):
            triangulate(frames, [marks[0]] * 4, SIZE)

    def test_chair_audit_uses_fast_support_and_rejects_mixed_timestamps(self):
        request = {"source": "chair", "frame": 12, "key": "generic_obstacle_ahead", "t_us": 200000}
        feature = {"chair": {"xz": [0, -1.7]}}
        decision = {"support_frame": 6, "metric": request["key"], "t_us": request["t_us"]}
        decisions = {("rate_decision", 12): decision, ("decision", 12): dict(decision, support_frame=0)}
        self.assertEqual(request_geometry(request, feature, {}, decisions, {"xz": [0, -1.8]}),
                         {"pair_start_frame": 6, "point_to_target_m": .1})
        decision["t_us"] += 1
        with self.assertRaises(ValueError):
            request_geometry(request, feature, {}, decisions, None)

    def test_target_offset_is_blank_for_unlocalized_camera_cue(self):
        result = request_geometry({"source": "core"}, {}, {}, {}, {"xz": [0, -1.8]})
        self.assertEqual(result, {"pair_start_frame": None, "point_to_target_m": None})

    def test_promotion_excludes_later_inputs_and_does_not_bridge_gaps(self):
        cue = {"source": "core", "key": "stop", "critical": True, "pan": 0, "repeat": False, "t_us": 0}
        ticks = [0, 200000, 400000, 600000]
        history = {t: [dict(cue, t_us=t)] for t in ticks}
        self.assertEqual(queue_check(cue, 600000, ticks, history), ("recent_matching_cue", 200000))
        self.assertEqual(queue_check(cue, 900000, ticks, history), ("stale", 300000))
        self.assertEqual(queue_check(cue, 450000, [0, 400000], history), ("interrupted", None))
        for change in [{"pan": .6}, {"critical": False}, {"key": "other"}, {"repeat": True}, {"source": "low"}]:
            changed = {**history, 200000: [dict(cue, **change)]}
            self.assertEqual(queue_check(cue, 600000, ticks, changed), ("interrupted", None))
        del history[200000]
        self.assertEqual(queue_check(cue, 600000, ticks, history), ("interrupted", None))


if __name__ == "__main__":
    unittest.main()

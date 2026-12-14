"""Input and timing checks that need no recordings, Kotlin or device."""
import unittest

from export_lidar import schedule
from evaluate_lidar import unavailable_us, warnings
from evaluate import Walk
from review_lidar import mark


class LidarReplayTest(unittest.TestCase):
    def setUp(self):
        self.walk = {"split": "dev", "id": "walk", "frames": 13, "sha256": "same"}
        self.poses = [{"frame": i, "timestamp": 40 + i / 60} for i in range(13)]
        self.meta = {"walk": "walk", "sha256": "same", "sensor_rotation_deg": 90, "native_size": [640, 480],
                     "frames": [{"frame": 0, "t_us": 0, "depth": 0}, {"frame": 6, "t_us": 100000},
                                {"frame": 12, "t_us": 200000, "depth": 1}]}

    def test_matching_schedule(self):
        self.assertEqual(schedule(self.walk, self.meta, self.poses), self.meta["frames"])

    def test_split_archive_rotation_and_frame_identity(self):
        for change in ({"split": "test"}, {"sha256": "other"}, {"frames": 14}):
            with self.assertRaises(ValueError):
                schedule({**self.walk, **change}, self.meta, self.poses)
        for change in ({"sensor_rotation_deg": 0}, {"native_size": [480, 640]}, {"frames": self.meta["frames"][1:]}):
            with self.assertRaises(ValueError):
                schedule(self.walk, {**self.meta, **change}, self.poses)
        for change in ({"t_us": 200001}, {"depth": 0}, {"frame": 11}):
            frames = self.meta["frames"][:2] + [{**self.meta["frames"][2], **change}]
            with self.assertRaises(ValueError):
                schedule(self.walk, {**self.meta, "frames": frames}, self.poses)

    def test_gap_and_last_interval_are_bounded(self):
        ds = [{"t_us": 0, "unavailable": False}, {"t_us": 400000, "unavailable": True},
              {"t_us": 600000, "unavailable": False}]
        self.assertEqual(unavailable_us(ds, 650000), 350000)

    def test_delayed_dispatch_is_attributed_to_original_request(self):
        w = Walk({"walk": "example", "kind": "ahead", "sha256": "hash", "models": {},
                  "first_t_us": 0, "last_t_us": 100})
        w.frames = [(0, 2, True), (100, 1, True)]
        w.dispatches["lidar"].append({"action_id": "a", "t_us": 100, "speech_key": "low"})
        events = [{"type": "trace", "stream": "lidar", "event": "admitted", "action_id": "a", "t_us": 0},
                  {"type": "decision", "t_us": 0, "support_frame": 1, "frame": 2}]
        warning, = warnings(w, "lidar", events, {0: {"low_xzr": [0, 1, 1]}}, {"xz": [0, 1]})
        self.assertEqual((warning["decision_frame"], warning["target_distance_m"]), (2, 1))
        self.assertIsNone(warning["speech_us"])

    def test_review_projection_uses_native_pose_and_clockwise_rotation(self):
        from unittest.mock import Mock
        draw = Mock()
        pose = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2, 1, 0, 1]
        f = {"intrinsics": [100, 100, 319.5, 239.5], "pose": pose, "floor_m": 1}
        mark(draw, f, [640, 480], [2, -2], "red")
        start, end = draw.line.call_args.args[0]
        self.assertAlmostEqual(start[0], 90 - 50 * 180 / 480)
        self.assertAlmostEqual(start[1], 120)
        self.assertGreater(end[0], start[0])
        draw.reset_mock()
        mark(draw, f, [640, 480], [2, 2], "red")
        draw.line.assert_not_called()

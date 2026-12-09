import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

import demo_video as dv


def row(frame, t_ms, depth="available", cam="available", branch=None, **extra):
    return {"frame": frame, "t_ns": t_ms * 1_000_000,
            "states": {dv.DEPTH_METHOD: depth, dv.CAMERA_METHOD: cam},
            "flc_branch": branch, "camera": extra.get("camera"), "lidar": extra.get("lidar"),
            "low": extra.get("low")}


class EpisodesTest(unittest.TestCase):
    def test_joins_gaps_up_to_250_ms_and_splits_longer_ones(self):
        rows = [row(0, 0, "warning"), row(1, 250, "warning"), row(2, 400), row(3, 501, "warning"),
                row(4, 900, "warning")]
        self.assertEqual(dv.episodes(rows, dv.DEPTH_METHOD), [(0, 1), (3, 3), (4, 4)])
        self.assertEqual(dv.episodes(rows, dv.CAMERA_METHOD), [])


class EvidenceTest(unittest.TestCase):
    heading = np.array([0.0, 1.0])  # facing world +z; the lane's right is then world -x

    def test_lidar_range_points_along_the_heading(self):
        r = row(0, 0, "warning", branch="lidar", lidar={"range_p10_m": 1.5})
        np.testing.assert_allclose(dv.evidence_xz(r, dv.DEPTH_METHOD, np.array([2.0, 3.0]), self.heading), [2.0, 4.5])

    def test_low_branch_uses_its_world_point(self):
        r = row(0, 0, "warning", branch="low_depth", low={"worldXM": -1.0, "worldZM": 7.0})
        np.testing.assert_allclose(dv.evidence_xz(r, dv.DEPTH_METHOD, np.zeros(2), self.heading), [-1.0, 7.0])

    def test_camera_anchor_is_lateral_then_forward(self):
        r = row(0, 0, cam="warning", camera={"label": "chair", "groundAnchorXzM": [0.2, 1.0]})
        np.testing.assert_allclose(dv.evidence_xz(r, dv.CAMERA_METHOD, np.zeros(2), self.heading), [-0.2, 1.0])

    def test_unknown_heading_or_branch_gives_nothing(self):
        r = row(0, 0, "warning", branch="lidar", lidar={"range_p10_m": 1.5})
        self.assertIsNone(dv.evidence_xz(r, dv.DEPTH_METHOD, np.zeros(2), None))
        self.assertIsNone(dv.evidence_xz(row(0, 0, "warning"), dv.DEPTH_METHOD, np.zeros(2), self.heading))

    def test_world_to_lane_matches_the_axes(self):
        lane = dv.world_to_lane((-0.3, 2.0), (0.0, 0.5), self.heading, 1.2)
        np.testing.assert_allclose(lane, [0.3, -1.2, 1.5])


class TrackTest(unittest.TestCase):
    def test_first_warning_on_the_object_skips_a_wall_warning(self):
        target = np.array([0.0, 3.0])
        xz = np.array([[0.0, 0.0], [0.0, 0.5], [0.0, 1.0]])
        headings = [np.array([0.0, 1.0])] * 3
        rows = [row(0, 0, "warning", branch="lidar", lidar={"range_p10_m": 1.0}),  # wall, 2 m short
                row(1, 400),
                row(2, 800, "warning", branch="lidar", lidar={"range_p10_m": 1.9})]  # on the object
        distances = np.linalg.norm(xz - target, axis=1)
        track = dv.Track(rows, dv.DEPTH_METHOD, xz, headings, target, distances)
        self.assertEqual(track.on_object, [False, None, True])
        self.assertEqual(track.first, 2)
        self.assertEqual(track.off_object_episodes, 1)

    def test_no_target_means_no_first_warning(self):
        rows = [row(0, 0, "warning", branch="lidar", lidar={"range_p10_m": 1.0})]
        track = dv.Track(rows, dv.DEPTH_METHOD, np.zeros((1, 2)), [np.array([0.0, 1.0])], None, None)
        self.assertIsNone(track.first)
        self.assertEqual(track.on_object, [None])


class RowsTest(unittest.TestCase):
    def test_rejects_missing_frames_and_unknown_states(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "walk.jsonl"
            path.write_text("\n".join(json.dumps(r) for r in (row(0, 0), row(2, 33))), encoding="utf-8")
            with self.assertRaises(ValueError):
                dv.read_rows(path, 2)
            bad = row(0, 0)
            bad["states"][dv.CAMERA_METHOD] = "maybe"
            path.write_text(json.dumps(bad), encoding="utf-8")
            with self.assertRaises(ValueError):
                dv.read_rows(path, 1)


class ScheduleAndAudioTest(unittest.TestCase):
    def test_schedule_takes_the_latest_frame_at_or_before_each_output_time(self):
        times = [0.0, 1 / 60, 2 / 60, 3 / 60, 0.1]
        self.assertEqual(dv.schedule(times, fps=30), [0, 2, 3, 4])

    def test_beeps_land_at_their_segment_offsets(self):
        class Fixed:
            def __init__(self, count, beeps):
                self.count, self._beeps = count, beeps

            def beeps(self):
                return self._beeps

        rate = 8000
        samples = dv.audio_track([Fixed(30, []), Fixed(30, [(0.5, 440.0)])], sample_rate=rate)
        self.assertEqual(len(samples), 2 * rate)
        loud = np.flatnonzero(np.abs(samples) > 1e-3)
        self.assertAlmostEqual(loud[0] / rate, 1.5, delta=0.02)
        self.assertLess(loud[-1] / rate, 1.5 + dv.BEEP_S + 0.01)


class PrivacyTest(unittest.TestCase):
    def test_walks_with_people_or_without_a_scan_are_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            people = Path(folder) / "people.json"
            with self.assertRaises(SystemExit):
                dv.check_privacy(["a.zip"], people, allow=False)
            people.write_text(json.dumps([{"walk": "a.zip", "people": None},
                                          {"walk": "b.zip", "people": {"frames": 3}}]), encoding="utf-8")
            dv.check_privacy(["a.zip"], people, allow=False)
            with self.assertRaises(SystemExit):
                dv.check_privacy(["b.zip"], people, allow=False)
            with self.assertRaises(SystemExit):
                dv.check_privacy(["c.zip"], people, allow=False)
            dv.check_privacy(["b.zip"], people, allow=True)


class LeadTest(unittest.TestCase):
    def walk(self, depth_first, camera_first):
        class Stub:
            pass

        walk = Stub()
        walk.times_s = [0.0, 0.5, 1.0, 1.5]
        walk.tracks = {}
        for method, first in ((dv.DEPTH_METHOD, depth_first), (dv.CAMERA_METHOD, camera_first)):
            track = Stub()
            track.first = first
            walk.tracks[method] = track
        return walk

    def test_says_which_method_warned_first_and_by_how_much(self):
        self.assertEqual(dv.lead_line(self.walk(0, 3)), "The LiDAR method warned 1.5 s earlier on this walk.")
        self.assertEqual(dv.lead_line(self.walk(2, 1)), "Camera only warned 0.5 s earlier on this walk.")
        self.assertEqual(dv.lead_line(self.walk(1, 1)), "Both warned at the same moment on this walk.")
        self.assertEqual(dv.lead_line(self.walk(1, None)), "Camera only never warned about the object on this walk.")
        self.assertEqual(dv.lead_line(self.walk(None, 1)),
                         "The LiDAR method never warned about the object on this walk.")
        self.assertIsNone(dv.lead_line(self.walk(None, None)))


class CardTest(unittest.TestCase):
    def test_cards_render_at_the_video_size(self):
        image = dv.card_image("Title", ("one", "two"), dv.CAVEATS)
        self.assertEqual(image.size, dv.SIZE)
        self.assertEqual(dv.Card(image, 1.0).count, dv.FPS)


if __name__ == "__main__":
    unittest.main()

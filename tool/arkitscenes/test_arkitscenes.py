"""Selection, timing, pose and scoring checks. No downloaded data and no JVM needed."""
from pathlib import Path
import json
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))

import numpy as np

import compare_floor
import fetch_recordings as fetch
import replay_lane as replay
import select_recordings as select


def looking(height, down_degrees):
    """OpenGL camera-to-world pose, y up, facing -z and tilted down."""
    a = np.radians(down_degrees)
    pose = np.eye(4)
    pose[:3, :3] = [[1, 0, 0], [0, np.cos(a), np.sin(a)], [0, -np.sin(a), np.cos(a)]]
    pose[1, 3] = height
    return pose


INTRINSICS = [212., 212., 127.5, 95.5]


def render(pose, boxes, floor_y=0.):
    """Depth in mm of a level floor and axis-aligned boxes (x0, x1, y0, y1, z0, z1)."""
    fx, fy, cx, cy = INTRINSICS
    v, u = np.mgrid[0:replay.H, 0:replay.W] * 2.
    rays = np.stack(((u - cx) / fx, (cy - v) / fy, -np.ones_like(u)), axis=-1) @ pose[:3, :3].T
    origin = pose[:3, 3]
    with np.errstate(divide="ignore", invalid="ignore"):
        depth = np.where(rays[:, :, 1] < 0, (floor_y - origin[1]) / rays[:, :, 1], np.inf)
        for box in boxes:
            lo, hi = np.array(box[::2]), np.array(box[1::2])
            a, b = (lo - origin) / rays, (hi - origin) / rays
            near, far = np.minimum(a, b).max(axis=2), np.maximum(a, b).min(axis=2)
            depth = np.where((near <= far) & (near > 0), np.minimum(depth, near), depth)
    depth = np.where(depth < 8, depth * 1000, 0)
    return depth.astype(">u2").tobytes()


def tick(pose):
    return dict(pose=pose.flatten(order="F").tolist(), intrinsics=INTRINSICS)


def sample(state="NO_OBSERVATION", low=None, floor=1.3):
    return dict(state=state, low_xzr=low, floor_m=floor)


class Selection(unittest.TestCase):
    def rows(self):
        return [dict(video_id=str(40000000 + i), visit_id=str(i // 3), fold="Training", sky_direction="Left",
                     is_in_upsampling="True") for i in range(120)]

    def test_one_recording_per_home_and_no_overlap(self):
        chosen = select.choose(self.rows())
        self.assertEqual([r["split"] for r in chosen], ["dev"] * 12 + ["holdout"] * 8)
        self.assertEqual(len({r["visit_id"] for r in chosen}), 20)
        self.assertEqual(chosen, select.choose(self.rows()[::-1]))

    def test_unsuitable_recordings_are_left_out(self):
        rows = self.rows()
        for r, change in zip(rows, (dict(sky_direction="Up"), dict(is_in_upsampling="False"), dict(visit_id="NA"),
                                    dict(video_id=sorted(select.NO_PATH)[0]))):
            r.update(change)
        chosen = {r["video_id"] for r in select.choose(rows)}
        self.assertFalse(chosen & {r["video_id"] for r in rows[:4]})

    def test_saved_split_matches_the_rule(self):
        saved = json.loads(select.MANIFEST.read_text(encoding="utf-8"))["recordings"]
        self.assertEqual([r["split"] for r in saved], ["dev"] * 12 + ["holdout"] * 8)
        self.assertEqual(len({r["visit_id"] for r in saved}), 20)
        self.assertEqual(sorted(saved, key=lambda r: select.rank(r["video_id"])), saved)

    def test_replay_refuses_holdout(self):
        saved = json.loads(select.MANIFEST.read_text(encoding="utf-8"))["recordings"]
        held = next(r["video_id"] for r in saved if r["split"] == "holdout")
        run = subprocess.run([sys.executable, str(Path(replay.__file__)), "--only", held], capture_output=True, text=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("Only dev recordings", run.stderr)

    def test_final_check_needs_the_frozen_files_and_runs_once(self):
        with TemporaryDirectory() as tmp:
            frozen, final = Path(tmp) / "frozen.json", Path(tmp) / "final"
            with patch.multiple(replay, FROZEN=frozen, FINAL=final, frozen_files=lambda: {"rule": "a"}):
                for files in (None, {"rule": "b"}):
                    if files:
                        frozen.write_text(json.dumps(dict(files=files)), encoding="utf-8")
                    with self.assertRaisesRegex(ValueError, "Freeze these exact files"):
                        replay.check_final(None)
                frozen.write_text(json.dumps(dict(files={"rule": "a"})), encoding="utf-8")
                replay.check_final(None)
                with self.assertRaisesRegex(ValueError, "every holdout"):
                    replay.check_final(["1"])
                final.mkdir()
                with self.assertRaisesRegex(ValueError, "already opened"):
                    replay.check_final(None)


class Comparison(unittest.TestCase):
    def reading(self, t, error, state="NO_OBSERVATION", verdict=None, low=None):
        return dict(t_us=t, frame=t, floor_error_m=error, floor_m=None if error is None else 1.2, state=state, reason="r",
                    low_xzr=low, gate="", low_warning=False, early=False, upright=True,
                    truth=verdict and dict(verdict=verdict))

    def run_pair(self, before, after):
        return compare_floor.compare(*({"home": [self.reading(i, *r) for i, r in enumerate(rows)]}
                                       for rows in (before, after)))

    def test_a_better_floor_passes(self):
        result = self.run_pair([(None, "UNAVAILABLE"), (.5,), (.01, "OBSTACLE", "agrees")],
                               [(.01, "OBSTACLE", "agrees"), (.02, "OBSTACLE", "agrees"), (.01, "OBSTACLE", "agrees")])
        self.assertTrue(all(result["passed"].values()), result["passed"])
        self.assertEqual(result["homes"]["home"]["wrong"], [100 / 3, 0])

    def test_losing_a_report_that_had_the_right_floor_fails(self):
        for state, low in (("OBSTACLE", None), ("NO_OBSERVATION", [0, 0, 1])):
            result = self.run_pair([(.01, state, None, low)], [(None, "UNAVAILABLE")])
            self.assertFalse(result["passed"]["nothing_real_lost"])
        # On a bed taken for the floor there was nothing real to lose.
        self.assertTrue(self.run_pair([(.5, "OBSTACLE")], [(None, "UNAVAILABLE")])["passed"]["nothing_real_lost"])

    def test_more_wrong_floors_or_false_reports_fail(self):
        result = self.run_pair([(None, "UNAVAILABLE")] * 2, [(.4, "OBSTACLE", "false"), (.01, "OBSTACLE", "agrees")])
        self.assertFalse(result["passed"]["wrong_floors"])
        self.assertFalse(result["passed"]["reports_hold"])

    def test_different_readings_are_refused(self):
        with self.assertRaises(ValueError):
            self.run_pair([(.01,)], [(.01,), (.01,)])


class Frames(unittest.TestCase):
    def test_nearest_frame_per_pose(self):
        names = [f"lowres_depth/1_{t:.3f}.png" for t in (10.0, 10.017, 10.033, 10.1, 10.5)]
        chosen = fetch.at_poses(names, [10.0004, 10.0996, 10.3])
        self.assertEqual(sorted(chosen), [names[0], names[3]])

    def test_unexpected_names_stop_the_download(self):
        for name in ("../1_10.0.png", "lowres_depth/readme.txt", "a/b/1_10.0.png"):
            with self.assertRaises(ValueError):
                fetch.stamp(name)


class Poses(unittest.TestCase):
    def test_turn_vector_inverts_rodrigues(self):
        v = np.array([.2, -.4, .1])
        np.testing.assert_allclose(replay.turn_vector(replay.rodrigues(v)), v, atol=1e-9)

    def test_level_camera_stays_level(self):
        # World to camera for a z-up room: camera right = x, camera down = -z, camera forward = y.
        world_to_camera = np.array([[1, 0, 0], [0, 0, -1], [0, 1, 0]], dtype=float)
        where = np.array([1., 2., 1.4])
        row = [*replay.turn_vector(world_to_camera), *(-world_to_camera @ where)]
        pose = replay.camera_pose(row)
        np.testing.assert_allclose(pose[:3, 3], [1, 1.4, -2], atol=1e-9)
        np.testing.assert_allclose(-pose[:3, 2], [0, 0, -1], atol=1e-9)
        np.testing.assert_allclose(pose[:3, 1], [0, 1, 0], atol=1e-9)

    def test_interpolation(self):
        rows = [[0., 0, 0, 0, 0, 0, 0], [.1, 0, 0, .1, -.1, 0, 0], [.5, 0, 0, .1, -.1, 0, 0]]
        stamps = [r[0] for r in rows]
        a, b = replay.camera_pose(rows[0][1:]), replay.camera_pose(rows[1][1:])
        middle = replay.pose_between(rows, stamps, .05)
        np.testing.assert_allclose(middle[:3, 3], (a[:3, 3] + b[:3, 3]) / 2, atol=1e-9)
        half = replay.turn_vector(a[:3, :3].T @ middle[:3, :3])
        np.testing.assert_allclose(half * 2, replay.turn_vector(a[:3, :3].T @ b[:3, :3]), atol=1e-9)
        self.assertIsNone(replay.pose_between(rows, stamps, .3))  # poses 0.4 s apart
        self.assertIsNone(replay.pose_between(rows, stamps, -.1))
        np.testing.assert_allclose(replay.pose_between(rows, stamps, .1), b)


class Scoring(unittest.TestCase):
    def setUp(self):
        self.view = tick(looking(1.3, 20))
        self.laser = dict(state="NO_OBSERVATION")

    def verdict(self, boxes, ipad):
        p = replay.points(self.view, render(looking(1.3, 20), boxes), self.view)
        return replay.compare(self.view, ipad, self.laser, p, 0.)

    def test_quiet_floor_and_false_report(self):
        self.assertEqual(self.verdict([], sample())["verdict"], "quiet_clear")
        wrong = self.verdict([], sample(low=[0., -1.4, 1.4]))
        self.assertEqual((wrong["verdict"], wrong["patch"]), ("false", "flat"))

    def test_low_box_seen_and_missed(self):
        box = [(-.2, .2, 0, .12, -1.7, -1.4)]
        seen = self.verdict(box, sample(low=[0., -1.45, 1.4]))
        self.assertEqual((seen["verdict"], seen["patch"]), ("agrees", "raised"))
        missed = self.verdict(box, sample())
        self.assertEqual(missed["verdict"], "miss")
        self.assertAlmostEqual(missed["miss_top_m"], .12, delta=.02)
        self.assertEqual(self.verdict(box, sample("UNAVAILABLE", floor=None))["verdict"], "unavailable_obstacle")

    def test_box_on_the_lane_edge_counts_as_neither(self):
        box = [(.36, .60, 0, .30, -1.7, -1.4)]
        self.assertEqual(self.verdict(box, sample())["verdict"], "edge")
        self.assertEqual(self.verdict(box, sample("OBSTACLE"))["verdict"], "agrees")

    def test_a_blind_laser_judges_nothing(self):
        p = replay.points(self.view, bytes(2 * replay.W * replay.H), self.view)
        self.assertIsNone(replay.compare(self.view, sample("OBSTACLE"), self.laser, p, 0.))

    def test_floor_on_a_bed_is_flagged(self):
        result = self.verdict([], sample(floor=.8))  # reports a floor 0.5 m too high
        self.assertTrue(result["wrong_floor"])
        self.assertFalse(self.verdict([], sample(floor=1.27))["wrong_floor"])

    def test_a_possible_second_floor_level_is_not_judged(self):
        result = self.verdict([(-.2, .2, 0, .15, -1.7, -1.4)], sample(floor=1.17))
        self.assertEqual((result["verdict"], result["wrong_floor"]), ("second_level", False))

    def test_room_floor_is_the_lowest_large_surface(self):
        rng = np.random.default_rng(1)
        bed, floor = rng.normal(.5, .004, 20000), rng.normal(0, .004, 9000)
        wall, stray = rng.uniform(0, 2.4, 20000), rng.uniform(-.4, 0, 60)
        self.assertAlmostEqual(replay.room_floor([bed, floor, wall, stray]), 0, delta=.01)

    def test_depth_error_uses_matching_pixels(self):
        pose = looking(1.3, 20)
        data = render(pose, [])
        near = (np.frombuffer(data, dtype=">u2").astype(float) - 20).clip(0).astype(">u2").tobytes()
        blob = near + bytes([255]) * (replay.W * replay.H)
        p = replay.points(self.view, data, self.view)
        self.assertAlmostEqual(replay.depth_error(self.view, blob, p), -.02, delta=.002)

    def test_repeated_reports_of_one_spot_count_once(self):
        rows = [dict(low_xzr=[x, 0., 1.], truth=t) for x, t in
                ((0., dict(patch="flat")), (.1, dict(patch="flat")), (.2, None), (1., None))]
        found = replay.places(rows, lambda s: True)
        self.assertEqual([len(p["samples"]) for p in found], [3, 1])
        self.assertEqual([replay.place_truth(p) for p in found], ["flat", "not_checked"])


if __name__ == "__main__":
    unittest.main()

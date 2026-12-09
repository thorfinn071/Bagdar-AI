"""Tests for the H-07 tools: the IMU sidecar exporter and the approach-flag scorer.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

import approach_flags
import export_imu


class ExportImuTest(unittest.TestCase):
    def test_android_sign_and_replay_clock(self):
        imu = np.array([
            [100.50, 0.0, -0.9, -0.4, 0.1, -0.2, 0.3],
            [100.51, 0.1, -1.0, 0.0, 0.0, 0.0, 0.0],
        ])
        rows, dropped = export_imu.android_rows(imu, first_pose_s=100.0)
        self.assertEqual(dropped, 0)
        self.assertEqual(rows[0][0], 500_000)
        self.assertEqual(rows[1][0], 510_000)
        # An iPhone held upright reads -1 g on y; Android reads +9.81 m/s^2.
        self.assertAlmostEqual(rows[1][2], 9.81)
        self.assertAlmostEqual(rows[0][1], 0.0)
        self.assertAlmostEqual(rows[0][3], 0.4 * 9.81, places=4)
        # Gyroscope rates pass unchanged.
        self.assertEqual(rows[0][4:], [0.1, -0.2, 0.3])

    def test_a_repeated_timestamp_is_dropped_and_counted(self):
        imu = np.array([[1.0, 0, -1, 0, 0, 0, 0], [1.01, 0, -1, 0, 0, 0, 0], [1.01, 0, -0.9, 0, 0, 0, 0],
                        [1.02, 0, -1, 0, 0, 0, 0]])
        rows, dropped = export_imu.android_rows(imu, 1.0)
        self.assertEqual(dropped, 1)
        self.assertEqual([r[0] for r in rows], [0, 10_000, 20_000])
        self.assertAlmostEqual(rows[1][2], 9.81)  # the first of the pair is kept

    def test_time_going_back_is_an_error(self):
        imu = np.array([[1.02, 0, -1, 0, 0, 0, 0], [1.01, 0, -1, 0, 0, 0, 0]])
        with self.assertRaises(ValueError):
            export_imu.android_rows(imu, 1.0)

    def test_speed_per_camera_frame(self):
        times = [i * 100_000 for i in range(25)]  # 10 Hz for 2.4 s
        xz = np.array([[0.0, 0.05 * i] for i in range(25)])  # 0.5 m/s
        out = export_imu.speeds(times, xz, step=6)
        self.assertEqual([t for t, _ in out], [0, 600_000, 1_200_000, 1_800_000, 2_400_000])
        self.assertEqual(out[0][1], 0.0)  # under 0.5 s of history
        self.assertAlmostEqual(out[2][1], 0.5)

    def test_csv_rows(self):
        text = "timestamp, a_x, a_y, a_z, alpha_x, alpha_y, alpha_z\n1.0, 0, -1, 0, 0.1, 0.2, 0.3\n\n"
        self.assertEqual(export_imu.read_imu_csv(text).tolist(), [[1.0, 0, -1, 0, 0.1, 0.2, 0.3]])
        with self.assertRaises(ValueError):
            export_imu.read_imu_csv("header\n")


def track(id_, app=(False, False), imu=(False, False), true=(False, False), edge=(False, False), conf=0.9,
          dist="medium", dist_m=3.0, static_rate=0.3, side_cut=False):
    return {"label": "person", "id": id_, "conf": conf, "dist": dist, "dist_m": dist_m,
            "approaching": app[0], "dynamic": app[1],
            "shadow": {"imu": list(imu), "true": list(true), "edge": list(edge), "imu_edge": list(imu),
                       "true_edge": list(true), "static_rate": static_rate, "side_cut": side_cut}}


def frame(walk, t_us, walking, tracks, turn=None):
    return {"type": "camera_frame", "walk": walk, "t_us": t_us, "walking": walking, "tracks": tracks,
            "ego": {"speed_high": 0.9, "true_speed": 0.5 if walking else 0.0, "turn_1s": turn}}


class ScorerTest(unittest.TestCase):
    def test_candidate_follows_handle_approaching_gates(self):
        self.assertTrue(approach_flags.candidate(track(1), True, False))
        self.assertFalse(approach_flags.candidate(track(1, conf=0.45), True, False))
        self.assertTrue(approach_flags.candidate(track(1, dist_m=-1.0), True, False))
        self.assertFalse(approach_flags.candidate(track(1, dist_m=16.0), True, False))
        self.assertTrue(approach_flags.candidate(track(1, conf=0.46), False, True))
        self.assertFalse(approach_flags.candidate(track(1, dist_m=-1.0), False, True))
        self.assertFalse(approach_flags.candidate(track(1, dist_m=8.5), False, True))
        self.assertFalse(approach_flags.candidate(track(1, dist="very close"), True, True))
        self.assertFalse(approach_flags.candidate(track(1), False, False))

    def test_counts_by_kind_and_motion(self):
        walks = {"w/empty": {"header": {"kind": "empty"}, "dispatch": [], "frames": [
            frame("w/empty", 0, True, [track(1, app=(True, True), imu=(False, False))]),
            frame("w/empty", 100_000, True, [track(1, app=(True, True), imu=(False, True), static_rate=None)]),
            frame("w/empty", 200_000, True, [track(1), track(2, app=(False, True), true=(False, True))]),
            frame("w/empty", 300_000, False, [track(2, app=(True, False))]),
        ]}}
        groups, speed, rows, turn = approach_flags.score(walks)
        walking = groups[("empty", "walking")]
        self.assertEqual(walking["frames"], 3)
        self.assertEqual(walking["track_frames"], 4)
        self.assertEqual(walking["duration_us"], 300_000)
        self.assertEqual(walking["app"]["candidate_frames"], 3)
        self.assertEqual(walking["app"]["candidate_onsets"], 2)  # track 1 once, then track 2
        self.assertEqual(walking["imu"]["candidate_frames"], 1)
        self.assertEqual(walking["imu"]["fallback"], 1)
        self.assertEqual(walking["true"]["candidate_frames"], 1)
        standing = groups[("empty", "standing")]
        self.assertEqual(standing["app"]["candidate_frames"], 1)
        self.assertEqual(standing["app"]["candidate_onsets"], 0)  # track 2 stayed flagged
        self.assertEqual(speed["frames"], 4)
        self.assertEqual(rows[0]["app_candidate_frames"], 4)

        summary = approach_flags.summarise(groups, speed, turn)
        empty_walking = summary["groups"][0]
        self.assertEqual((empty_walking["kind"], empty_walking["motion"]), ("empty", "walking"))
        self.assertAlmostEqual(empty_walking["app"]["candidate_frame_share"], 1.0)
        self.assertEqual(summary["speed_bound"]["below_true_speed"], 0)

    def test_approach_warnings_are_found_by_their_action_id(self):
        approach = "object-1796688007569147-approachingVehicle:left"
        walk = {"header": {"kind": "empty"}, "frames": [], "trace": [
            {"stream": "object_sim", "event": "admitted", "action_id": approach},
            {"stream": "object_sim", "event": "admitted", "action_id": "object-1796688007569147-3"},
            {"stream": "object_sim", "event": "delivered", "action_id": approach},
        ], "dispatch": [{"stream": "object_sim", "action_id": approach},
                        {"stream": "object_sim", "action_id": "object-1-2"}]}
        _, _, rows, _ = approach_flags.score({"w": walk})
        self.assertEqual((rows[0]["approach_admissions"], rows[0]["approach_dispatches"]), (1, 1))

    def test_a_still_phone_is_not_scored_as_a_bound(self):
        still = frame("w", 0, False, [])
        still["ego"] = {"speed_high": 0.0, "true_speed": 0.2}
        moving = frame("w", 100_000, True, [])
        moving["ego"] = {"speed_high": 0.4, "true_speed": 0.5}
        _, speed, _, _ = approach_flags.score({"w": {"header": {"kind": "empty"}, "dispatch": [],
                                                     "frames": [still, moving]}})
        self.assertEqual((speed["still_frames"], speed["still_true_max"]), (1, 0.2))
        self.assertEqual((speed["frames"], speed["below_true"]), (1, 1))

    def test_side_cut_cost_and_heading_change_at_candidates(self):
        walks = {"w/ahead": {"header": {"kind": "ahead"}, "dispatch": [], "frames": [
            # A side-cut candidate the edge rule drops, while the phone barely turns.
            frame("w/ahead", 0, True, [track(1, app=(True, True), side_cut=True),
                                       track(2, side_cut=True)], turn=2.5),
            # A candidate inside the frame, which the edge rule keeps.
            frame("w/ahead", 100_000, True, [track(3, app=(True, False), edge=(True, False))], turn=30.0),
            frame("w/ahead", 200_000, True, [], turn=None),
        ]}}
        groups, speed, rows, turn = approach_flags.score(walks)
        group = groups[("ahead", "walking")]
        self.assertEqual(group["side_cut_track_frames"], 2)
        self.assertEqual(group["app"]["candidate_frames"], 2)
        self.assertEqual(group["edge"]["candidate_frames"], 1)
        self.assertEqual(turn["frames"], [2.5, 30.0])
        self.assertEqual(turn["side_cut_candidates"], [2.5])
        self.assertEqual(turn["other_candidates"], [30.0])
        summary = approach_flags.summarise(groups, speed, turn)
        self.assertEqual(summary["groups"][0]["side_cut_track_frames"], 2)
        self.assertIsNone(summary["groups"][0]["edge"]["candidates_without_floor_depth"])
        self.assertEqual(summary["heading_change_1s"]["side_cut_candidates"], {"frames": 1, "values": [2.5]})
        report = approach_flags.markdown({"commit": "abcdef0"}, summary, rows)
        self.assertIn("| app | imu | true | edge | imu_edge | true_edge |", report)

    def test_a_log_from_before_the_edge_rule_is_refused(self):
        old = track(1)
        del old["shadow"]["edge"]
        with self.assertRaises(ValueError):
            approach_flags.flags_of(old, "edge")

    def test_a_log_without_the_shadow_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "replay.jsonl"
            log.write_text("\n".join(json.dumps(e) for e in [
                {"type": "run", "format": approach_flags.LOG_FORMAT, "commit": "abc"},
                {"type": "walk", "walk": "w", "kind": "empty", "imu": None},
            ]) + "\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                approach_flags.read_log(log)


if __name__ == "__main__":
    unittest.main()

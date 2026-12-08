"""Tests for the app replay's Python side: walk geometry and the evaluator.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import json
import math
from pathlib import Path
import tempfile
import unittest

import numpy as np

import evaluate
from walk_geometry import SmoothedOrientation, crop_top_for_pitch, raw_pitch_roll, read_walks, walking_flags

G = 9.81


class GeometryTest(unittest.TestCase):
    def test_crop_matches_the_app(self):
        # OrientationService.cropTopFracForPitch: 0.20 up to 30 degrees, 0.55 from 60, linear between.
        self.assertEqual(crop_top_for_pitch(10), 0.20)
        self.assertEqual(crop_top_for_pitch(30), 0.20)
        self.assertAlmostEqual(crop_top_for_pitch(45), 0.375)
        self.assertEqual(crop_top_for_pitch(68), 0.55)
        self.assertEqual(crop_top_for_pitch(float("nan")), 0.40)

    def test_pitch_of_a_portrait_phone(self):
        pitch, roll = raw_pitch_roll(0.0, G * math.sin(math.radians(68)), G * math.cos(math.radians(68)))
        self.assertAlmostEqual(pitch, 68)
        self.assertAlmostEqual(roll, 0)
        # The app takes |y|, so a phone upside down reads the same pitch.
        self.assertAlmostEqual(raw_pitch_roll(0.0, -G * math.sin(math.radians(68)),
                                              G * math.cos(math.radians(68)))[0], 68)

    def test_smoothing_starts_at_the_first_reading(self):
        orientation = SmoothedOrientation()
        orientation.add(0.0, G * math.sin(math.radians(60)), G * math.cos(math.radians(60)))
        self.assertAlmostEqual(orientation.pitch, 60)
        orientation.add(0.0, G * math.sin(math.radians(70)), G * math.cos(math.radians(70)))
        self.assertAlmostEqual(orientation.pitch, 62)

    def test_walking_needs_speed_over_a_second(self):
        times = [i * 100_000 for i in range(21)]  # 2 s at 10 Hz
        still = np.zeros((21, 2))
        slow = np.array([[0.0, i * 0.02] for i in range(21)])  # 0.2 m/s
        brisk = np.array([[0.0, i * 0.08] for i in range(21)])  # 0.8 m/s
        self.assertFalse(any(walking_flags(times, still)))
        self.assertFalse(any(walking_flags(times, slow)))
        flags = walking_flags(times, brisk)
        self.assertFalse(any(flags[:5]), "under half a second of history is never walking")
        self.assertTrue(all(flags[5:]))

    def test_walk_list_holds_dev_walks_only(self):
        walks = read_walks()["walks"]
        self.assertEqual(len(walks), 41)
        self.assertEqual({walk["split"] for walk in walks}, {"dev"})
        self.assertTrue(all("target" in walk for walk in walks if walk["kind"] == "ahead"))
        with tempfile.TemporaryDirectory() as folder:
            bad = Path(folder) / "walks.json"
            bad.write_text(json.dumps({"walks": [{"id": "x", "split": "test", "kind": "empty"}]}))
            with self.assertRaises(ValueError):
                read_walks(bad)


def walk_events(walk_id, kind, minutes, targets=None, dispatches=(), alerts=()):
    """A replayed walk: camera frames every 100 ms, depth on every other one."""
    frames = int(minutes * 600)
    events = [{"type": "walk", "walk": walk_id, "kind": kind, "sha256": walk_id[0] * 64,
               "models": {"yolo": "y"}, "camera_frames": frames, "first_t_us": 0,
               "last_t_us": (frames - 1) * 100_000}]
    for i in range(frames):
        t = i * 100_000
        target = targets(t) if targets else None
        events.append({"walk": walk_id, "type": "camera_frame", "t_us": t, "target_m": target, "walking": True})
        if i % 2 == 0:
            events.append({"walk": walk_id, "type": "depth_frame", "t_us": t, "target_m": target,
                           "rejection": None, "low": None,
                           "analyser": [{"type": a} for at, a in alerts if at == t],
                           "alerts": []})
    for t, stream, key in dispatches:
        events.append({"walk": walk_id, "type": "dispatch", "stream": stream, "t_us": t, "speech_key": key})
    return events


class EvaluateTest(unittest.TestCase):
    def setUp(self):
        self.walks = [
            {"id": "a/empty.zip", "split": "dev", "kind": "empty", "sha256": "a" * 64},
            {"id": "b/rail.zip", "split": "dev", "kind": "empty", "sha256": "b" * 64, "real_hazard": "rail"},
            {"id": "c/beside.zip", "split": "dev", "kind": "beside", "sha256": "c" * 64},
            {"id": "d/ahead.zip", "split": "dev", "kind": "ahead", "sha256": "d" * 64},
            {"id": "e/ahead.zip", "split": "dev", "kind": "ahead", "sha256": "e" * 64},
        ]
        # The object starts 4 m away and comes 1 m closer every second.
        def approach(t):
            return round(4.0 - t / 1e6, 3)
        self.events = [{"type": "run", "format": evaluate.LOG_FORMAT, "commit": "abc", "lib_changes": "",
                        "only": ""}]
        self.events += walk_events("a/empty.zip", "empty", 0.5,
                                   dispatches=[(1_000_000, "live", "hazard_stairs_down"),
                                               (2_000_000, "object_sim", "generic_obstacle_right")],
                                   alerts=[(0, "stairsDown"), (200_000, "stairsDown"), (2_000_000, "stairsDown")])
        self.events += walk_events("b/rail.zip", "empty", 0.5, dispatches=[(5_000_000, "live", "hazard_overhead")])
        self.events += walk_events("c/beside.zip", "beside", 0.1)
        self.events += walk_events("d/ahead.zip", "ahead", 0.1, targets=approach,
                                   dispatches=[(500_000, "live", "hazard_stairs_down"),  # 3.5 m: early
                                               (2_200_000, "live", "hazard_low_obstacle")])  # 1.8 m
        self.events += walk_events("e/ahead.zip", "ahead", 0.1, targets=approach)

    def run_log(self, events, walks=None):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "replay.jsonl"
            log.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
            run, walks_seen = evaluate.read_log(log)
        return evaluate.evaluate(run, walks_seen, walks or self.walks)

    def test_streams_and_kinds(self):
        summary, rows = self.run_log(self.events)
        live = summary["streams"]["live"]
        self.assertEqual(live["empty"]["walks"], 1, "the railing walk is reported apart")
        self.assertEqual(live["empty"]["warnings"], 1)
        self.assertAlmostEqual(live["empty"]["per_minute"], 1 / (299 * 0.1 / 60), places=2)
        self.assertEqual(live["real_hazard"]["warnings"], {"b/rail.zip": {"hazard_overhead": 1}})
        self.assertEqual(live["beside"]["warned"], 0)
        self.assertEqual(live["ahead"]["caught"], 1)
        self.assertEqual(live["ahead"]["median_distance_m"], 1.8)
        self.assertEqual(live["ahead"]["warned_at_1.5m_or_more"], 1)
        self.assertEqual(live["ahead"]["early_warnings"], 1)
        self.assertEqual(live["ahead"]["missed_walks"], ["e/ahead.zip"])
        objects = summary["streams"]["object_sim"]
        self.assertEqual(objects["empty"]["by_key"], {"generic_obstacle_right": 1})
        self.assertEqual(objects["ahead"]["caught"], 0)
        self.assertEqual(len(rows), 2 * len(self.walks))

    def test_raw_episodes_join_close_frames(self):
        summary, _ = self.run_log(self.events)
        # stairsDown at 0 and 200 ms join; 2 s is a new episode.
        self.assertEqual(summary["raw_alert_episodes"]["analyser"]["by_type"], {"stairsDown": 2})

    def test_missing_walks_are_listed_not_hidden(self):
        events = [e for e in self.events if e.get("walk") != "e/ahead.zip"]
        summary, _ = self.run_log(events)
        self.assertEqual(summary["walks_missing"], ["e/ahead.zip"])

    def test_a_walk_from_another_archive_is_refused(self):
        walks = [dict(w) for w in self.walks]
        walks[0]["sha256"] = "f" * 64
        with self.assertRaises(SystemExit):
            self.run_log(self.events, walks)

    def test_a_log_without_a_run_header_is_refused(self):
        with self.assertRaises(SystemExit):
            self.run_log(self.events[1:])


if __name__ == "__main__":
    unittest.main()

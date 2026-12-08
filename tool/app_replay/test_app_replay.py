"""Tests for the app replay's Python side: walk geometry and the evaluator.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import json
import math
from pathlib import Path
import tempfile
import unittest

from types import SimpleNamespace

import numpy as np

import baseline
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
               "models": {"yolo": "y"}, "inputs": {"json": "j" * 64, "y8": "y" * 64, "f32": "f" * 64},
               "camera_frames": frames, "first_t_us": 0,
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
        events.append({"walk": walk_id, "type": "dispatch", "stream": stream, "t_us": t, "speech_key": key,
                       "priority": "p0Emergency"})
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

    def read(self, events):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "replay.jsonl"
            log.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
            return evaluate.read_log(log)

    def run_log(self, events, walks=None):
        run, walks_seen = self.read(events)
        return evaluate.evaluate(run, walks_seen, walks or self.walks)

    def baseline_of(self, events):
        run, walks_seen = self.read(events)
        summary, rows = evaluate.evaluate(run, walks_seen, self.walks)
        return baseline.make_baseline(run, walks_seen, summary, rows)

    def edited(self, walk_id, drop=(), add=()):
        """self.events with some dispatches of one walk removed (by time) or added."""
        events = [e for e in self.events
                  if not (e.get("walk") == walk_id and e["type"] == "dispatch" and e["t_us"] in drop)]
        events += [{"walk": walk_id, "type": "dispatch", "stream": stream, "t_us": t, "speech_key": key,
                    "priority": "p0Emergency"} for t, stream, key in add]
        return events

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


class BaselineTest(EvaluateTest):
    """The baseline check, on the same synthetic log as EvaluateTest."""

    def compare(self, events):
        return baseline.compare(self.baseline_of(self.events), self.baseline_of(events))

    def test_the_same_run_passes(self):
        result = self.compare(self.events)
        self.assertEqual(result, {"problems": [], "regressions": [], "changes": [], "info": []})

    def test_a_new_false_warning_is_a_regression(self):
        result = self.compare(self.edited("c/beside.zip", add=[(1_000_000, "live", "hazard_curb")]))
        self.assertIn("live: c/beside.zip: 0 -> 1 false warnings", result["regressions"])
        self.assertIn("live: beside_warned: 0 -> 1", result["regressions"])
        self.assertEqual(len(result["changes"]), 1)

    def test_a_missed_object_is_a_regression(self):
        result = self.compare(self.edited("d/ahead.zip", drop=[2_200_000]))
        self.assertIn("live: d/ahead.zip: caught at 1.8 m before, now missed", result["regressions"])
        self.assertIn("live: ahead_caught: 1 -> 0", result["regressions"])

    def test_a_later_first_warning_is_a_regression_beyond_the_tolerance(self):
        later = self.edited("d/ahead.zip", drop=[2_200_000], add=[(2_500_000, "live", "hazard_low_obstacle")])
        self.assertIn("live: d/ahead.zip: first warning at 1.5 m, was 1.8 m", self.compare(later)["regressions"])
        slightly = self.edited("d/ahead.zip", drop=[2_200_000], add=[(2_300_000, "live", "hazard_low_obstacle")])
        result = self.compare(slightly)
        self.assertEqual(result["regressions"], [], "0.1 m later is within the tolerance")
        self.assertEqual(len(result["changes"]), 1, "but it is still a change")

    def test_an_improvement_is_a_change_not_a_regression(self):
        result = self.compare(self.edited("a/empty.zip", drop=[1_000_000]))
        self.assertEqual(result["regressions"], [])
        self.assertEqual(result["changes"],
                         ["live: a/empty.zip: warnings hazard_stairs_down@1.0s -> none"])

    def test_the_real_hazard_must_stay_warned(self):
        result = self.compare(self.edited("b/rail.zip", drop=[5_000_000]))
        self.assertIn("live: b/rail.zip: the real hazard is no longer warned", result["regressions"])

    def test_simulation_object_warnings_are_reported_not_gated(self):
        result = self.compare(self.edited("c/beside.zip", add=[(1_000_000, "object_sim", "generic_obstacle_ahead")]))
        self.assertEqual(result["regressions"], [])
        self.assertEqual(result["changes"], [])
        self.assertEqual(len(result["info"]), 1)

    def test_other_inputs_cannot_be_compared(self):
        events = [dict(e, inputs={"json": "x" * 64, "y8": "y" * 64, "f32": "f" * 64})
                  if e["type"] == "walk" and e["walk"] == "a/empty.zip" else e for e in self.events]
        result = self.compare(events)
        self.assertEqual(len(result["problems"]), 1)
        self.assertIn("exported inputs differ", result["problems"][0])

    def gate(self, events, folder, **flags):
        run, walks_seen = self.read(events)
        summary, rows = evaluate.evaluate(run, walks_seen, self.walks)
        path = Path(folder) / "baseline.json"
        args = SimpleNamespace(output=Path(folder), check=None, update_baseline=None, accept_regressions=False)
        for key, value in flags.items():
            setattr(args, key, path if value is True else value)
        evaluate.gate_baseline(args, run, walks_seen, summary, rows)
        return path

    def test_update_refuses_a_regression_unless_accepted(self):
        worse = self.edited("c/beside.zip", add=[(1_000_000, "live", "hazard_curb")])
        with tempfile.TemporaryDirectory() as folder:
            path = self.gate(self.events, folder, update_baseline=True)
            self.gate(self.events, folder, check=True)
            with self.assertRaises(SystemExit):
                self.gate(worse, folder, check=True)
            with self.assertRaises(SystemExit):
                self.gate(worse, folder, update_baseline=True)
            self.assertNotIn("accepted_regressions", json.loads(path.read_text(encoding="utf-8")))
            self.gate(worse, folder, update_baseline=True, accept_regressions=True)
            accepted = json.loads(path.read_text(encoding="utf-8"))["accepted_regressions"]
            self.assertIn("live: c/beside.zip: 0 -> 1 false warnings", accepted)
            self.gate(worse, folder, check=True)

    def test_a_partial_replay_cannot_be_checked(self):
        events = [dict(e, only="corridor") if e["type"] == "run" else e for e in self.events]
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(SystemExit):
                self.gate(events, folder, update_baseline=True)


if __name__ == "__main__":
    unittest.main()

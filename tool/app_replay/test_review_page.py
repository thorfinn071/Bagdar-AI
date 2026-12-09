"""Tests for the warning review page.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import json
import math
from pathlib import Path
import tempfile
import unittest

import numpy as np

import review_page as rp


class GeometryTest(unittest.TestCase):
    def test_floor_distance_is_height_over_tangent(self):
        for pitch in (60.0, 68.0, 77.8, 89.0):
            for v in (0.6, 0.75, 0.9, 1.0):
                ty = (v - 0.5) / rp.FOCAL_PER_LONG_SIDE
                below = math.radians(90 - pitch) + math.atan(ty)
                forward, _ = rp.floor_forward(v, pitch)
                self.assertAlmostEqual(forward, rp.CAMERA_HEIGHT_M / math.tan(below), places=9)

    def test_rows_above_the_horizon_see_no_floor(self):
        forward, z = rp.floor_forward(0.2, 89.0)
        self.assertEqual(forward, math.inf)
        self.assertEqual(z, math.inf)

    def test_lane_is_centred_and_split_at_the_slices(self):
        mask = rp.lane_mask(640, 480, 60.0)
        self.assertTrue((mask == 1).any() and (mask == 2).any())
        self.assertTrue((mask == mask[:, ::-1]).all())
        rows = np.nonzero(mask.any(axis=1))[0]
        # The slice part (farther) is above the near part in the image.
        self.assertLess(np.nonzero((mask == 2).any(axis=1))[0].max(),
                        np.nonzero((mask == 1).any(axis=1))[0].min() + 1)
        for row in rows:
            forward, _ = rp.floor_forward((row + 0.5) / 640, 60.0)
            self.assertTrue(rp.LANE_NEAR_M <= forward <= rp.LANE_FAR_M)

    def test_unknown_pitch_draws_no_lane(self):
        self.assertFalse(rp.lane_mask(64, 48, math.nan).any())


def write_walk(root, walk="t/walk.zip", kind="empty", dispatch=True):
    inputs = root / "inputs"
    inputs.mkdir(exist_ok=True)
    stem = walk.replace("/", "__")
    frames = [
        {"frame": 0, "t_us": 0, "walking": False, "target_m": None, "detections": [], "depth": 0, "crop": 0.55,
         "pitch": 70.0},
        {"frame": 6, "t_us": 200_000, "walking": True, "target_m": None,
         "detections": [["person", 0.8, 0.1, 0.1, 0.3, 0.5], ["chair", 0.4, 0.5, 0.5, 0.7, 0.9]]},
    ]
    meta = {"format": rp.INPUTS_FORMAT, "walk": walk, "kind": kind, "luma_size": [64, 48], "map_size": 16,
            "frames": frames, "depth_frames": 1}
    (inputs / f"{stem}.json").write_text(json.dumps(meta), encoding="utf-8")
    (inputs / f"{stem}.y8").write_bytes(np.arange(2 * 48 * 64, dtype=np.uint32).astype(np.uint8).tobytes())
    (inputs / f"{stem}.f32").write_bytes(np.linspace(1, 500, 16 * 16, dtype="<f4").tobytes())
    events = [
        {"type": "run", "format": rp.LOG_FORMAT, "commit": "abc", "lib_changes": ""},
        {"type": "walk", "walk": walk, "kind": kind, "first_t_us": 0, "last_t_us": 200_000},
        {"type": "camera_frame", "walk": walk, "frame": 0, "t_us": 0, "walking": False, "target_m": None,
         "tracks": []},
        {"type": "depth_frame", "walk": walk, "frame": 0, "t_us": 0, "pitch": 70.0, "crop": 0.55, "rejection": None,
         "plane": {"accepted": True, "reason": "none"}, "analyser": [{"type": "overhead", "zone": "center",
                                                                       "score": 0.8}],
         "alerts": [], "low": {"lane_fraction": 0.1, "hit": False, "confirmed": False}},
        {"type": "camera_frame", "walk": walk, "frame": 6, "t_us": 200_000, "walking": True, "target_m": None,
         "tracks": [{"label": "person", "dist": "near", "conf": 0.8}]},
    ]
    if dispatch:
        events.append({"type": "dispatch", "walk": walk, "stream": "object_sim", "t_us": 200_000,
                       "speech_key": "generic_obstacle_ahead", "rule": "R", "priority": "p3", "source": "s"})
    log = root / "replay.jsonl"
    log.write_text("".join(json.dumps(e) + "\n" for e in events), encoding="utf-8")
    return log, inputs


class BuildTest(unittest.TestCase):
    def test_one_card_per_warning_with_its_images(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log, inputs = write_walk(root)
            cards = rp.build(log, inputs, root / "review")
            self.assertEqual(len(cards), 1)
            card = cards[0]
            self.assertEqual(card["id"], "t/walk.zip|object_sim|200000|generic_obstacle_ahead")
            self.assertEqual(card["tracks"], "person near 0.80")
            self.assertIn("Analyser: overhead center 0.80", card["depth_lines"])
            page = (root / "review" / "index.html").read_text(encoding="utf-8")
            self.assertIn('data-id="t/walk.zip|object_sim|200000|generic_obstacle_ahead"', page)
            self.assertIn("Nothing was placed on this walk.", page)
            for src in [card["camera_src"], card["depth_src"], *(s for s, _ in card["strip"])]:
                self.assertTrue((root / "review" / src).exists(), src)
            listed = json.loads((root / "review" / "warnings.json").read_text(encoding="utf-8"))
            self.assertEqual([w["id"] for w in listed["warnings"]], [card["id"]])
            self.assertEqual(listed["commit"], "abc")

    def test_missing_inputs_fail_instead_of_skipping(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log, inputs = write_walk(root)
            (inputs / "t__walk.zip.json").unlink()
            with self.assertRaises(SystemExit):
                rp.build(log, inputs, root / "review")

    def test_no_warnings_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log, inputs = write_walk(root, dispatch=False)
            with self.assertRaises(SystemExit):
                rp.build(log, inputs, root / "review")

    def test_log_must_start_with_a_run_header(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "replay.jsonl"
            log.write_text(json.dumps({"type": "walk", "walk": "w"}) + "\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                rp.read_log(log)


if __name__ == "__main__":
    unittest.main()

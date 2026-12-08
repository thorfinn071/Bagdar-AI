import csv
import io
from pathlib import Path
import tempfile
import unittest

from run_obstacle_warning_pilot import METHODS, planned_passes, write_pass


RGB_METHOD = "yolo_midas_measured_height"


def rgb_frame(index, camera_state):
    return {"frame": index, "detections": [{"label": "chair"}] if camera_state == "alert" else [],
            RGB_METHOD: {"state": camera_state, "reason": "test"}}


def fused_frame(index, camera_state, base_state):
    return {"frame": index, "elapsedNs": index * 100_000_000,
            "inputStates": {"rgb": camera_state, "lidar": "no_alert"},
            "rgbd": {"state": base_state, "evidenceSource": "rgb"}}


def depth_frame(index):
    quiet = {"state": "CLEAR", "lowEvidence": None}
    return {"frame": index, "captureS": index * 0.1, "corroboratedWarning": quiet,
            "continuedWarning": quiet, "lowContinuationUsed": False}


class FakeModules:
    """Stand-ins for the frozen pilot modules, driven by per-frame states."""

    RGB_METHOD = RGB_METHOD

    def __init__(self, frames):
        self.frames = frames

    def scene_replay(self, archive, entry):
        return {"frames": [rgb_frame(i, camera) for i, (camera, _, _) in enumerate(self.frames)]}

    def analyze_archive(self, archive, entry, source, fuse):
        return []

    def frame_decisions(self, frame, evidence):
        _, base, flat = self.frames[frame["frame"]]
        return {"base": base, "flat_causal": flat}, {}

    def fuse(self, report, method, gate):
        assert method == RGB_METHOD
        return {"clip": {"frames": [fused_frame(i, camera, base)
                                    for i, (camera, base, _) in enumerate(self.frames)]}}


def replay(frames):
    modules = FakeModules(frames)
    native = {"archiveSha256": "0" * 64, "frameCount": len(frames),
              "headingFrames": [depth_frame(i) for i in range(len(frames))]}
    stream = io.StringIO()
    support = write_pass("pass", Path("pass.zip"), native, (modules, modules, modules, modules.fuse),
                         csv.writer(stream))
    rows = list(csv.reader(io.StringIO(stream.getvalue())))
    return {(int(frame), method): state for _, frame, _, method, state in rows}, support


class CameraOnlyArmTest(unittest.TestCase):
    def test_camera_only_is_frozen_first_next_to_the_lidar_methods(self):
        self.assertEqual(METHODS, ("camera_only", "base", "flat_causal",
                                   "flat_plus_confirmed_low", "flat_plus_continued_low"))

    def test_camera_only_follows_yolo_midas_and_ignores_lidar(self):
        states, support = replay([
            ("alert", "alert", "alert"),
            ("no_alert", "alert", "no_alert"),
            ("unavailable", "no_alert", "no_alert"),
        ])
        self.assertEqual([states[i, "camera_only"] for i in range(3)], ["warning", "available", "unavailable"])
        self.assertEqual([states[i, "base"] for i in range(3)], ["warning", "warning", "available"])
        self.assertEqual(len(states), 3 * len(METHODS))
        first = support[0]["warnings"]["camera_only"]
        self.assertEqual(first["branch"], "rgb_midas")
        self.assertEqual(first["boxes"], [{"label": "chair"}])
        self.assertNotIn("camera_only", support[1]["warnings"])

    def test_disagreement_with_the_fused_rgb_input_is_rejected(self):
        modules = FakeModules([("alert", "alert", "alert")])
        fused = modules.fuse

        def mismatched(*args):
            result = fused(*args)
            result["clip"]["frames"][0]["inputStates"]["rgb"] = "no_alert"
            return result

        native = {"archiveSha256": "0" * 64, "frameCount": 1, "headingFrames": [depth_frame(0)]}
        with self.assertRaisesRegex(ValueError, "camera-only decision differs"):
            write_pass("pass", Path("pass.zip"), native, (modules, modules, modules, mismatched),
                       csv.writer(io.StringIO()))


class SplitTest(unittest.TestCase):
    def annotations(self, **extra):
        window = {"archive": "a.zip", "start_ns": 0, "end_ns": 10, "target_id": None, "time_source": "video"}
        return {"scope": "test", "passes": {"a": window}, **extra}

    def test_split_must_be_set_before_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            captures = Path(directory)
            (captures / "a.zip").write_bytes(b"")
            for split in ("dev", "test"):
                self.assertEqual(planned_passes(self.annotations(split=split), captures), {"a": captures / "a.zip"})
            for bad in ({}, {"split": "holdout"}, {"split": None}):
                with self.assertRaisesRegex(ValueError, "split"):
                    planned_passes(self.annotations(**bad), captures)


if __name__ == "__main__":
    unittest.main()

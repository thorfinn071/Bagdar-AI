import tempfile
import unittest
from pathlib import Path

from evaluate_obstacle_warnings import evaluate, read_journal
from replay_stray_fusion import METHODS, fuse, replay, write_journal


def frame(rgb, lidar, index=0):
    return {"frame": index, "elapsedCaptureS": index * 0.020, "yolo_midas": rgb, "lidar": lidar}


class StrayFusionTests(unittest.TestCase):
    def test_rgb_can_warn_without_lidar_and_gate_requires_known_coverage(self):
        row = frame({"state": "alert", "label": "chair"}, {"state": "unavailable"})
        gated = fuse(row, "yolo_midas", 0.50)
        self.assertEqual(gated["rgbd"]["evidenceSource"], "rgb")
        self.assertEqual(gated["rgbd_quality"]["reason"], "quality_depth_coverage_unknown")
        opened = fuse(row, "yolo_midas", 0)
        self.assertEqual(opened["rgbd"], opened["rgbd_quality"])

    def test_unlabelled_lidar_can_warn_and_gate_threshold_is_inclusive(self):
        row = frame({"state": "no_alert"}, {"state": "alert", "projectedValidDepthFraction": 0.50})
        passed = fuse(row, "yolo_midas", 0.50)
        self.assertEqual(passed["rgbd"]["evidenceSource"], "lidar")
        self.assertEqual(passed["rgbd_quality"], passed["rgbd"])
        withheld = fuse(row, "yolo_midas", 0.51)
        self.assertEqual(withheld["rgbd_quality"]["state"], "unavailable")

    def test_only_unique_overlapping_box_can_link_both_returns(self):
        rgb = {"state": "alert", "label": "chair", "yoloScore": 0.83}
        row = frame(rgb, {"state": "alert", "projectedValidDepthFraction": 0.81})
        row["lidar_yolo"] = {**row["lidar"], "label": "chair", "yoloScore": 0.83}
        detection = {"label": "chair", "score": 0.83}
        row["detections"] = [detection]
        self.assertEqual(fuse(row, "yolo_midas", 0.50)["rgbd"]["evidenceSource"], "rgb_and_lidar")
        row["detections"].append(detection)
        self.assertEqual(fuse(row, "yolo_midas", 0.50)["rgbd"]["evidenceSource"], "lidar")

    def test_paired_journal_scores_with_independent_warning_source(self):
        rows = [
            frame({"state": "no_alert"}, {"state": "no_alert", "projectedValidDepthFraction": 0.85}, 0),
            frame({"state": "alert", "label": "chair"}, {"state": "unavailable"}, 1),
            frame({"state": "no_alert"}, {"state": "unavailable"}, 2),
            frame({"state": "unavailable"}, {"state": "unavailable"}, 3),
        ]
        report = {"scenes": {"ahead": {"archive": "capture.zip", "archiveSha256": "example",
                                        "frameCount": len(rows), "frames": rows}}}
        paired = replay(report, "yolo_midas", 0.50)
        self.assertEqual(paired["ahead"]["stateCounts"]["rgbd_quality"], {"no_alert": 1, "unavailable": 3})
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "decisions.csv"
            write_journal(path, paired)
            methods, decisions = read_journal(path, {"ahead"})
            self.assertEqual(methods, list(METHODS))
            self.assertIsNone(decisions[("rgbd", "ahead")][1].source_id)
            manifest = {"passes": [{"id": "ahead"}], "methods": list(METHODS)}
            annotation = {"passes": {"ahead": {
                "start_ns": 0, "end_ns": 80_000_000, "control_ns": 30_000_000, "target_id": "target",
                "support_review": {"rgbd": [{"first_frame": 1, "last_frame": 1, "source_id": "target"}]},
            }}}
            scores = evaluate(manifest, annotation, path, 50, 250)["methods"]
            self.assertEqual(scores["rgbd"]["passes"]["ahead"]["episodes"][0]["source_id"], "target")
            self.assertTrue(scores["rgbd"]["passes"]["ahead"]["timely"])
            self.assertEqual(scores["rgbd_quality"]["passes"]["ahead"]["episodes"], [])
            self.assertFalse(scores["rgbd_quality"]["passes"]["ahead"]["timely"])


if __name__ == "__main__":
    unittest.main()

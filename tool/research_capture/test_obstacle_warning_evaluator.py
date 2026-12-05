import json
from pathlib import Path
import tempfile
import unittest

from evaluate_obstacle_warnings import ContactTiming, evaluate, read_journal
from run_obstacle_warning_pilot import contact_borderline


EXAMPLE = Path(__file__).parent / "obstacle_warning_example"
MS = 1_000_000


class ObstacleWarningEvaluatorTest(unittest.TestCase):
    def run_example(self, journal):
        return evaluate(
            json.loads((EXAMPLE / "manifest.json").read_text(encoding="utf-8")),
            json.loads((EXAMPLE / "annotations.json").read_text(encoding="utf-8")),
            journal, 50, 250,
        )["methods"]

    def run_normalized(self, rows, passes, contact=None):
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / "decisions.csv"
            journal.write_text(
                "scene,frame,elapsed_ns,method,state,source_id\n"
                + "\n".join(
                    f"{scene},{frame},{ms * MS},lidar,{state},{source}"
                    for scene, frame, ms, state, source in rows
                ),
                encoding="utf-8",
            )
            manifest = {"passes": [{"id": scene} for scene in passes]}
            return evaluate(manifest, {"passes": passes}, journal, 100, 250, contact)["methods"]["lidar"]

    def test_real_lidar_excerpt_matches_hand_count(self):
        report = self.run_example(EXAMPLE / "heading-decisions.csv")
        motion_empty = report["lidar_motion"]["passes"]["empty_corridor"]
        self.assertEqual(motion_empty["duration_ns"], 1_033_660_000)
        self.assertEqual(motion_empty["episodes"], [{
            "start_ns": 2_234_039_584, "end_ns": 2_500_790_459,
            "source_id": "left_wall", "match": "false_alarm",
        }])
        self.assertEqual(motion_empty["unavailable_ns"], 100_031_667)
        self.assertEqual(motion_empty["explicit_unavailable_ns"], 100_031_667)
        self.assertEqual(motion_empty["unlogged_ns"], 0)
        self.assertEqual(report["lidar_motion"]["summary"]["control_duration_ns"], 1_033_660_000)
        self.assertAlmostEqual(
            report["lidar_motion"]["summary"]["false_alarms_per_minute"], 58.0462, places=4,
        )

        camera_box = report["lidar_camera"]["passes"]["20_cm_box_new"]
        self.assertEqual(camera_box["episodes"], [{
            "start_ns": 4_251_385_667, "end_ns": 4_318_073_958,
            "source_id": "box", "match": "target",
        }])
        self.assertEqual(camera_box["first_target_warning_ns"], 4_251_385_667)
        self.assertIsNone(camera_box["timely"])
        self.assertEqual(report["lidar_camera"]["summary"]["timeliness_denominator"], 0)
        self.assertEqual(report["lidar_camera"]["summary"]["positive_passes_without_control_time"], 1)
        self.assertEqual(report["lidar_camera"]["summary"]["false_alarm_episodes"], 0)
        self.assertEqual(
            report["lidar_motion"]["passes"]["20_cm_box_new"]["unavailable_ns"], 183_392_875,
        )

    def test_timely_target_is_distinct_from_wrong_target_and_unavailability(self):
        # At 400 ms the box already triggered a warning. The wall at 100 ms is a wrong target.
        rows = [
            ("positive", 0, 0, "available", ""),
            ("positive", 1, 100, "warning", "wall"),
            ("positive", 2, 200, "available", ""),
            ("positive", 3, 300, "warning", "box"),
            ("positive", 4, 400, "available", ""),
            ("positive", 5, 500, "unavailable", ""),
            ("positive", 6, 600, "warning", "box"),
        ]
        annotation = {"start_ns": 0, "end_ns": 700 * MS, "target_id": "box", "control_ns": 400 * MS}
        result = self.run_normalized(rows, {"positive": annotation})
        positive = result["passes"]["positive"]
        self.assertTrue(positive["timely"])
        self.assertEqual(positive["lead_time_ns"], 100 * MS)
        self.assertEqual(positive["unavailable_ns"], 100 * MS)
        self.assertEqual(positive["covered_ns"], 600 * MS)
        self.assertEqual(positive["episodes"], [
            {"start_ns": 100 * MS, "end_ns": 200 * MS, "source_id": "wall", "match": "wrong_target"},
            {"start_ns": 300 * MS, "end_ns": 700 * MS, "source_id": "box", "match": "target"},
        ])
        self.assertEqual(positive["target_warning_continuity"], {
            "gap_count": 1, "total_gap_ns": 200 * MS,
            "longest_gap_ns": 200 * MS, "trailing_gap_ns": 0,
        })
        self.assertEqual(result["summary"]["timely_detections"], 1)
        self.assertEqual(result["summary"]["wrong_target_episodes"], 1)

    def test_target_continuity_uses_reviewed_source_expiry_and_window_end(self):
        rows = [
            ("positive", 0, 0, "warning", ""),
            ("positive", 1, 75, "warning", "wall"),
            ("positive", 2, 100, "warning", ""),
            ("positive", 3, 150, "warning", "box"),
            ("positive", 4, 300, "warning", "box"),
            ("positive", 5, 500, "warning", "box"),
        ]
        annotation = {
            "start_ns": 50 * MS, "end_ns": 500 * MS, "target_id": "box",
            "support_review": {"lidar": [{"first_frame": 0, "last_frame": 0, "source_id": "box"}]},
        }
        result = self.run_normalized(rows, {"positive": annotation})["passes"]["positive"]
        self.assertEqual(result["first_target_warning_ns"], 50 * MS)
        # Wrong and unknown sources form one gap (75 ms), followed by two expired states.
        self.assertEqual(result["target_warning_continuity"], {
            "gap_count": 3, "total_gap_ns": 225 * MS,
            "longest_gap_ns": 100 * MS, "trailing_gap_ns": 100 * MS,
        })

    def test_continuity_requires_a_verified_target_warning(self):
        rows = [
            ("control", 0, 0, "warning", "box"),
            ("unverified", 0, 0, "warning", ""),
            ("continuous", 0, 100, "warning", "box"),
            ("continuous", 1, 200, "warning", "box"),
        ]
        positive = {"start_ns": 0, "end_ns": 250 * MS, "target_id": "box"}
        passes = {
            "absent": positive, "unverified": positive, "continuous": positive,
            "control": {**positive, "target_id": None},
        }
        result = self.run_normalized(rows, passes)["passes"]
        for scene in ("control", "absent", "unverified"):
            with self.subTest(scene=scene):
                self.assertIsNone(result[scene]["target_warning_continuity"])
        self.assertEqual(result["continuous"]["target_warning_continuity"], {
            "gap_count": 0, "total_gap_ns": 0, "longest_gap_ns": 0, "trailing_gap_ns": 0,
        })

    def test_late_unknown_and_absent_decisions_are_counted_in_denominator(self):
        rows = [
            ("late", 0, 0, "warning", ""),
            ("late", 1, 150, "warning", "box"),
        ]
        annotation = {"start_ns": 0, "end_ns": 200 * MS, "target_id": "box", "control_ns": 100 * MS}
        result = self.run_normalized(rows, {"late": annotation, "absent": annotation})
        late = result["passes"]["late"]
        self.assertEqual(late["lead_time_ns"], -50 * MS)
        self.assertFalse(late["timely"])
        self.assertEqual(late["episodes"][0]["match"], "unverified")
        self.assertEqual(result["passes"]["absent"]["unlogged_ns"], 200 * MS)
        self.assertFalse(result["passes"]["absent"]["timely"])
        self.assertEqual(result["summary"]["timeliness_denominator"], 2)
        self.assertEqual(result["summary"]["timely_detections"], 0)

    def test_clipping_and_expiration_of_missing_frames(self):
        rows = [
            ("control", 0, 0, "warning", "wall"),
            ("control", 4, 400, "warning", "wall"),
        ]
        annotation = {"start_ns": 50 * MS, "end_ns": 400 * MS, "target_id": None}
        result = self.run_normalized(rows, {"control": annotation})
        scored = result["passes"]["control"]
        self.assertEqual(scored["episodes"], [
            {"start_ns": 50 * MS, "end_ns": 100 * MS, "source_id": "wall", "match": "false_alarm"},
        ])
        self.assertEqual(scored["covered_ns"], 50 * MS)
        self.assertEqual(scored["unlogged_ns"], 300 * MS)
        self.assertEqual(scored["skipped_frame_indices"], 3)

    def test_warning_at_control_mark_counts_but_warning_after_mark_is_late(self):
        rows = [
            ("at_mark", 0, 0, "unavailable", ""),
            ("at_mark", 1, 100, "warning", "box"),
            ("after_mark", 0, 0, "unavailable", ""),
            ("after_mark", 1, 101, "warning", "box"),
        ]
        annotation = {"start_ns": 0, "end_ns": 200 * MS, "target_id": "box", "control_ns": 100 * MS}
        result = self.run_normalized(rows, {"at_mark": annotation, "after_mark": annotation})
        self.assertTrue(result["passes"]["at_mark"]["timely"])
        self.assertEqual(result["passes"]["at_mark"]["lead_time_ns"], 0)
        self.assertFalse(result["passes"]["after_mark"]["timely"])
        self.assertEqual(result["passes"]["after_mark"]["lead_time_ns"], -MS)
        self.assertEqual(result["summary"]["timely_detection_rate"], 0.5)

    def test_time_to_contact_depends_on_approach_pace_not_only_on_the_control_mark(self):
        contact = ContactTiming(2.00, 1.50, 1500)
        rows = [
            # 0.5 m/s: the warning comes 200 ms after the 1.50 m mark with 2.8 s still left.
            ("slow", 0, 0, "available", ""),
            ("slow", 1, 1200, "warning", "box"),
            # 2.0 m/s: the warning precedes the mark, but only 0.9 s are left before contact.
            ("fast", 0, 0, "available", ""),
            ("fast", 1, 100, "warning", "box"),
            # 1.0 m/s: 1.7 m before the target.
            ("steady", 0, 0, "available", ""),
            ("steady", 1, 300, "warning", "box"),
        ]
        passes = {
            "slow": {"start_ns": 0, "end_ns": 2000 * MS, "target_id": "box", "control_ns": 1000 * MS},
            "fast": {"start_ns": 0, "end_ns": 500 * MS, "target_id": "box", "control_ns": 250 * MS},
            "steady": {"start_ns": 0, "end_ns": 1000 * MS, "target_id": "box", "control_ns": 500 * MS},
        }
        result = self.run_normalized(rows, passes, contact)
        slow, fast, steady = (result["passes"][name] for name in ("slow", "fast", "steady"))

        self.assertFalse(slow["timely"])
        self.assertTrue(slow["contact_timely"])
        self.assertAlmostEqual(slow["approach_speed_mps"], 0.5)
        self.assertEqual(slow["time_to_contact_ns"], 2800 * MS)
        self.assertAlmostEqual(slow["warning_distance_m"], 1.4)

        self.assertTrue(fast["timely"])
        self.assertFalse(fast["contact_timely"])
        self.assertEqual(fast["time_to_contact_ns"], 900 * MS)
        self.assertAlmostEqual(fast["warning_distance_m"], 1.8)

        self.assertTrue(steady["contact_timely"])
        self.assertEqual(steady["time_to_contact_ns"], 1700 * MS)
        self.assertFalse(steady["warning_active_at_window_start"])

        summary = result["summary"]
        self.assertEqual(summary["contact_timely_detections"], 2)
        self.assertAlmostEqual(summary["contact_timely_detection_rate"], 2 / 3)
        self.assertAlmostEqual(summary["approach_speed_mps_min"], 0.5)
        self.assertAlmostEqual(summary["approach_speed_mps_max"], 2.0)

    def test_time_to_contact_marks_clipped_warnings_and_missing_target(self):
        contact = ContactTiming(2.00, 1.50, 1500)
        rows = [
            ("clipped", 0, 0, "warning", "box"),
            ("clipped", 1, 100, "warning", "box"),
            ("missed", 0, 0, "available", ""),
            ("missed", 1, 600, "warning", "wall"),
        ]
        annotation = {"start_ns": 50 * MS, "end_ns": 1000 * MS, "target_id": "box", "control_ns": 550 * MS}
        result = self.run_normalized(rows, {"clipped": annotation, "missed": annotation}, contact)
        clipped, missed = result["passes"]["clipped"], result["passes"]["missed"]
        self.assertTrue(clipped["warning_active_at_window_start"])
        self.assertEqual(clipped["time_to_contact_ns"], 2000 * MS)
        self.assertIsNone(missed["time_to_contact_ns"])
        self.assertIsNone(missed["warning_active_at_window_start"])
        self.assertFalse(missed["contact_timely"])
        self.assertEqual(result["summary"]["contact_timely_detections"], 1)

    def test_contact_timing_is_optional_and_validated(self):
        rows = [("p", 0, 0, "warning", "box")]
        annotation = {"start_ns": 0, "end_ns": 100 * MS, "target_id": "box", "control_ns": 50 * MS}
        result = self.run_normalized(rows, {"p": annotation})
        self.assertNotIn("contact_timely", result["passes"]["p"])
        self.assertNotIn("contact_timely_detections", result["summary"])
        for arguments in ((1.5, 2.0, 1500), (2.0, 0.0, 1500), (2.0, 1.5, 0), (2.0, 1.5, 1.5), (True, 1.5, 1500)):
            with self.subTest(arguments=arguments), self.assertRaises(ValueError):
                ContactTiming(*arguments)

    def test_contact_borderline_follows_control_crossing_uncertainty(self):
        contact = ContactTiming(2.00, 1.50, 1500)
        # The margin is 4 * control - 300 ms here: 1.3 s at 400 ms, exactly 1.5 s at 450 ms, 1.7 s at 500 ms.
        row = {"start_ns": 0, "first_target_warning_ns": 300 * MS}
        self.assertTrue(contact_borderline(contact, row, [400 * MS, 500 * MS]))
        self.assertTrue(contact_borderline(contact, row, [400 * MS, 450 * MS]))
        self.assertFalse(contact_borderline(contact, row, [300 * MS, 400 * MS]))
        self.assertFalse(contact_borderline(contact, row, [450 * MS, 500 * MS]))
        self.assertIsNone(contact_borderline(contact, row, None))
        self.assertIsNone(contact_borderline(None, row, [300 * MS, 400 * MS]))

    def test_groups_keep_long_free_walks_apart_from_short_approach_controls(self):
        rows = [
            ("empty", 0, 0, "warning", "wall"),
            ("long", 0, 0, "available", ""),
            ("long", 1, 10_000, "warning", "door"),
            ("long", 2, 10_100, "available", ""),
            ("ahead", 0, 0, "warning", "box"),
        ]
        passes = {
            "empty": {"start_ns": 0, "end_ns": 1000 * MS, "target_id": None, "group": "approach"},
            "ahead": {"start_ns": 0, "end_ns": 1000 * MS, "target_id": "box", "control_ns": 500 * MS,
                      "group": "approach"},
            "long": {"start_ns": 0, "end_ns": 30_000 * MS, "target_id": None, "group": "long_control"},
        }
        summary = self.run_normalized(rows, passes)["summary"]
        self.assertEqual(summary["false_alarm_episodes"], 2)
        approach, long = summary["groups"]["approach"], summary["groups"]["long_control"]
        self.assertEqual(approach["false_alarm_episodes"], 1)
        self.assertAlmostEqual(approach["false_alarms_per_minute"], 60.0)
        self.assertEqual(approach["timely_detections"], 1)
        self.assertEqual(long["false_alarm_episodes"], 1)
        self.assertAlmostEqual(long["false_alarms_per_minute"], 2.0)
        self.assertEqual(long["positive_passes"], 0)

        ungrouped = self.run_normalized(rows[:1], {"empty": {**passes["empty"], "group": None}})
        self.assertNotIn("groups", ungrouped["summary"])
        with self.assertRaisesRegex(ValueError, "group must be"):
            self.run_normalized(rows[:1], {"empty": {**passes["empty"], "group": ""}})

    def test_declared_method_with_no_journal_rows_stays_in_comparison(self):
        manifest = {"methods": ["baseline", "gated"], "passes": [{"id": "positive"}, {"id": "control"}]}
        annotations = {"passes": {
            "positive": {"start_ns": 0, "end_ns": 100 * MS, "target_id": "box", "control_ns": 50 * MS},
            "control": {"start_ns": 0, "end_ns": 100 * MS, "target_id": None},
        }}
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / "decisions.csv"
            journal.write_text(
                "scene,frame,elapsed_ns,method,state,source_id\n"
                "positive,0,0,baseline,warning,box\n"
                "control,0,0,baseline,available,\n",
                encoding="utf-8",
            )
            methods = evaluate(manifest, annotations, journal, 100, 250)["methods"]
            self.assertEqual(methods["baseline"]["summary"]["timely_detection_rate"], 1.0)
            missing = methods["gated"]
            self.assertEqual(missing["summary"]["coverage"], 0.0)
            self.assertEqual(missing["summary"]["passes_without_journal_rows"], 2)
            self.assertEqual(missing["summary"]["timeliness_denominator"], 1)
            self.assertEqual(missing["summary"]["timely_detection_rate"], 0.0)
            self.assertEqual(missing["summary"]["control_duration_ns"], 100 * MS)
            self.assertEqual(missing["passes"]["positive"]["unlogged_ns"], 100 * MS)
            with self.assertRaisesRegex(ValueError, "undeclared methods: baseline"):
                evaluate({**manifest, "methods": ["gated"]}, annotations, journal, 100, 250)

    def test_duplicate_and_reversed_rows_are_rejected_with_line_number(self):
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / "decisions.csv"
            for invalid_row in ("p,1,100,lidar,available", "p,2,90,lidar,available"):
                with self.subTest(invalid_row=invalid_row):
                    journal.write_text(
                        "scene,frame,elapsed_ns,method,state\n"
                        "p,1,100,lidar,available\n"
                        + invalid_row + "\n",
                        encoding="utf-8",
                    )
                    with self.assertRaisesRegex(ValueError, r":3: lidar/p: duplicate or out-of-order"):
                        read_journal(journal, {"p"})


if __name__ == "__main__":
    unittest.main()

"""Small, recording-independent checks of the stationary warning comparison."""
import unittest

from audit_side_check import patch_stats, score


def sample(frame, **fields):
    return dict({"walk": "dev", "kind": "ahead", "frame": frame, "t_us": 100000 * frame,
                 "target_m": 1.5, "request": "-", "trial": "-", "stable": "null", "episode_ns": "1",
                 "patches": "FLOOR/OBSTRUCTION", "comparison": "compared",
                 "left_floor": "16", "left_hits": "0", "left_mask": "4095",
                 "right_floor": "0", "right_hits": "8", "right_mask": "0"}, **fields)


class SideCheckAuditTest(unittest.TestCase):
    def test_direction_runs_do_not_join_different_walks_or_opposite_sides(self):
        report = patch_stats([sample(1, request="WARNING"), sample(2), sample(3, walk="other"),
                              sample(4, walk="other", patches="OBSTRUCTION/FLOOR")])
        self.assertEqual([r["span_us"] for r in report["runs"]], [100000, 0, 0])
        self.assertEqual(report["asymmetric_at_warning"], 1)
        self.assertEqual(report["stable_samples"], 0)

    def test_count_missing_bands_without_double_counting_unknown_sides(self):
        report = patch_stats([sample(0), sample(1, patches="UNKNOWN/OBSTRUCTION",
                                                left_mask="15", left_floor="14")])
        self.assertEqual(report["patches"], {"obstruction": 2, "floor": 1, "unknown": 1,
                                             "incomplete_floor": 1, "incomplete_middle": 1, "incomplete_head": 1})
        self.assertEqual(report["lost_side_support"], {"floor+middle+head": 1})

    def test_veto_does_not_act_like_a_completed_comparison(self):
        report = patch_stats([sample(0), sample(1, comparison="possible_drop", patches="UNKNOWN/UNKNOWN")])
        self.assertEqual(report["lost_side_support"], {"possible_drop": 1})
        self.assertEqual(report["patches"], {"obstruction": 1, "floor": 1})

    def test_beyond_range_warning_and_followup_cannot_hide_lost_in_range_warning(self):
        stats, rows = score([sample(0, request="WARNING", trial="WARNING", target_m=2.6),
                             sample(1, request="WARNING", trial="UNKNOWN")], ["request", "trial"])
        self.assertEqual(stats["request"]["ahead"]["at_least_1_5"], 1)
        self.assertEqual(stats["trial"]["ahead"]["in_range"], 0)
        self.assertEqual(rows[1]["delta_first_us"], 0)
        self.assertIsNone(rows[1]["delta_in_range_us"])

    def test_timing_uses_first_in_range_and_separates_railing(self):
        stats, rows = score([sample(0, request="WARNING"), sample(3, trial="WARNING"),
                             sample(0, walk="railing", kind="real_hazard", target_m=None, request="WARNING")],
                            ["request", "trial"])
        self.assertEqual(rows[2]["delta_in_range_us"], 300000)
        self.assertEqual(stats["request"]["real_hazard"]["warned"], 1)
        self.assertEqual(stats["trial"]["real_hazard"]["warned"], 0)

"""Synthetic checks for the late-warning classification. No recordings needed."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from audit_side_check import write_csv
from replay_late_warnings import explain, label_partners
from stress_depth import INVALID, SKIP


def walk(targets):
    """Ordinary ticks every 100 ms, sampled as the replay does (every third row)."""
    rows = []
    for i, m in enumerate(targets):
        rows.extend(dict(frame=6*i + k, t_us=100_000*i + k, target_m=m) for k in (0, 2, 4))
    return {"w": rows}


def run(targets, fault, clean_frame, support):
    groups = walk(targets)
    costs = {("w", "gap", 0): {6*i: fault.get(i, 0) for i in range(len(targets))}}
    labels = {("w", 6*i): label for i, label in support.items()}
    row = dict(walk="w", mode="gap", phase=0)
    return explain(row, groups, labels, costs, clean_frame)


class ExplainTests(unittest.TestCase):
    def test_start_inside_comparison_distance(self):
        result = run([1.4, 1.3, 1.2], {}, 0, {0: "chair"})
        self.assertEqual(result["cause"], "inside_1_5_m_at_start")

    def test_outage_lasts_until_below_comparison_distance(self):
        for code in (INVALID, SKIP, 250_000):
            with self.subTest(code=code):
                result = run([2.0, 1.8, 1.6, 1.45, 1.4], {1: code, 2: code}, 6, {1: "chair"})
                self.assertEqual(result["cause"], "no_admitted_depth_before_1_5_m")
                self.assertEqual(result["first_admitted_frame"], 18)

    def test_label_inside_fault_with_admitted_depth_above_threshold(self):
        result = run([2.0, 1.8, 1.6, 1.45], {1: INVALID}, 6, {1: "chair"})
        self.assertEqual(result["cause"], "support_label_inside_fault")
        self.assertEqual((result["first_admitted_frame"], result["clean_support"]), (12, "chair"))

    def test_depth_only_start_reset(self):
        result = run([2.0, 1.8, 1.6, 1.45], {1: INVALID}, 6, {})
        self.assertEqual(result["cause"], "depth_only_path_reset")
        self.assertEqual(result["clean_tick_cost"], INVALID)

    def test_expired_tick_is_not_admitted(self):
        result = run([2.0, 1.8, 1.6, 1.45], {1: 249_999, 2: 250_000}, 6, {1: "low"})
        self.assertEqual(result["first_admitted_frame"], 6)


class LabelPartnerTests(unittest.TestCase):
    def test_counts_only_lidar_labels_after_a_removed_partner_tick(self):
        requests = [dict(walk="w", mode=m, phase=0, frame=12, ordinary="WARNING") for m in "abcde"]
        requests.append(dict(walk="w", mode="a", phase=0, frame=18, ordinary="UNKNOWN"))
        support = {("w", 12): "chair", ("w", 18): "chair"}
        costs = {("w", "a", 0): {6: INVALID, 12: 0, 18: INVALID},
                 ("w", "b", 0): {6: SKIP, 12: 0},
                 ("w", "c", 0): {6: 0, 12: 0},
                 ("w", "d", 0): {6: 250_000, 12: 0},
                 ("w", "e", 0): {6: INVALID, 12: 0}}
        support_e = dict(support)
        reference = {"events.csv": [dict(walk="w", mode="a", phase=0, frame=12, after="WARNING", target_m=1.6),
                                    dict(walk="w", mode="b", phase=0, frame=12, after="WARNING", target_m=1.4)]}
        with TemporaryDirectory() as folder:
            write_csv(Path(folder) / "requests.csv", requests)
            result = label_partners(Path(folder), support_e, costs, reference)
            self.assertEqual(result, {"no_result_first_at_least_1_5_m": 0, "no_result_first_in_range": 1,
                                      "no_result_warnings": 1, "unavailable_first_at_least_1_5_m": 1,
                                      "unavailable_first_in_range": 1, "unavailable_warnings": 3})
            support_e[("w", 12)] = "centre_stop"
            self.assertEqual(label_partners(Path(folder), support_e, costs, reference), {})


if __name__ == "__main__":
    unittest.main()

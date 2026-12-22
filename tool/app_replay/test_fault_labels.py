"""Synthetic checks for the per-schedule support labels. No recordings needed.
The gate tests run fault_gates.dart and need the Dart SDK."""
import unittest

import numpy as np

import fault_labels as labels
from fault_labels import INVALID, SKIP


def sample(i, step_us=100_000, z=0.0, state="OBSTACLE", low=None):
    """Camera looking along -z, moving by z per tick. Column-major pose."""
    pose = [1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1., 0., 0., 0., -z * i, 1.]
    return dict(frame=6 * i, t_us=step_us * i, state=state, reason="ok", coverage=.8, floor_m=1.2,
                cells=20, range_m=1.2, low_xzr=low, valid_high=100, pose=pose,
                heading_known=False, low_in_travel=False)


def gates(samples, *schedules):
    payload = [labels.gate_inputs(dict(rotation=90, frames=samples), list(schedules))]
    return labels.run_dart(labels.GATES, payload)[0]


def reasons(run, slow=False):
    decisions = [None if t is None else t[1 if slow else 0] for t in run]
    return [d and (d["reason"], d["support_frame"]) for d in decisions]


class GateTests(unittest.TestCase):
    def test_clean_schedule_pairs_consecutive_ticks(self):
        run, = gates([sample(i) for i in range(4)], [0, 0, 0, 0])
        self.assertEqual(reasons(run), [("awaitingConfirmation", 0), ("ordinaryPair", 0),
                                        ("ordinaryPair", 6), ("ordinaryPair", 12)])
        # The slower gate sees every second tick, 200 ms apart.
        self.assertEqual(reasons(run, slow=True), [("awaitingConfirmation", 0), None,
                                                   ("ordinaryPair", 0), None])

    def test_unavailable_tick_clears_the_pair_partner(self):
        run, = gates([sample(i) for i in range(4)], [0, INVALID, 0, 0])
        self.assertEqual(run[1][0]["reason"], "injected_gap")
        self.assertTrue(run[1][0]["unavailable"])
        self.assertEqual(reasons(run)[2], ("awaitingConfirmation", 12))
        self.assertEqual(reasons(run)[3], ("ordinaryPair", 12))

    def test_skipped_tick_reaches_no_gate(self):
        run, = gates([sample(i) for i in range(4)], [0, SKIP, 0, 0])
        self.assertIsNone(run[1])
        # The previous support is 200 ms old and still pairs.
        self.assertEqual(reasons(run)[2], ("ordinaryPair", 0))

    def test_expired_result_is_stale(self):
        # The busy worker skips the ticks that arrive during a 275 ms stall.
        run, = gates([sample(i) for i in range(5)], [0, 275_000, SKIP, SKIP, 0])
        self.assertEqual(run[1][0]["reason"], "stale")
        self.assertTrue(run[1][0]["unavailable"])
        self.assertEqual(reasons(run)[4], ("awaitingConfirmation", 24))

    def test_late_result_can_miss_the_250_ms_pair_window(self):
        slow = [sample(i, step_us=200_000) for i in range(2)]
        run, = gates(slow, [0, 55_000])
        self.assertEqual(reasons(run)[1], ("awaitingConfirmation", 6))
        run, = gates(slow, [0, 50_000])
        self.assertEqual(reasons(run)[1], ("ordinaryPair", 0))


CHAIR = {"label": "chair", "xz": [0.0, -1.2], "cells": 20, "box": [.4, .4, .6, .6]}


class Stage3Tests(unittest.TestCase):
    def run_stage3(self, costs):
        samples = [sample(i, z=.05) for i in range(len(costs))]
        return labels.stage3(samples, [20] * len(costs), [[CHAIR]] * len(costs), costs)

    def test_travel_heading_localizes_the_chair(self):
        result = self.run_stage3([0] * 6)
        self.assertEqual([f["heading"] for f in result], ["short"] * 4 + ["travel"] * 2)
        self.assertAlmostEqual(result[4]["chair"]["range"], 1.2)
        self.assertAlmostEqual(result[4]["chair"]["optical_side"], 0)
        self.assertIsNone(result[3]["chair"])

    def test_unavailable_tick_resets_the_heading(self):
        result = self.run_stage3([0, 0, INVALID, 0, 0, 0])
        self.assertEqual(result[2]["heading"], "unavailable")
        self.assertEqual(result[2]["floor_cells"], 0)
        self.assertEqual([f["heading"] for f in result[3:]], ["short"] * 3)
        self.assertTrue(all(f["chair"] is None for f in result))

    def test_skipped_tick_keeps_the_heading_history(self):
        result = self.run_stage3([0, 0, SKIP, 0, 0, 0])
        self.assertIsNone(result[2])
        self.assertEqual([f["heading"] for f in result[3:]], ["short", "travel", "travel"])

    def test_chair_needs_one_supported_chair_and_matching_range(self):
        origin, axis = np.zeros(2), np.array([0., -1.])
        s = sample(0)
        self.assertIsNotNone(labels.select([CHAIR], s, origin, axis, axis))
        self.assertIsNone(labels.select([CHAIR, CHAIR], s, origin, axis, axis))
        self.assertIsNone(labels.select([CHAIR], dict(s, range_m=1.7), origin, axis, axis))
        self.assertIsNone(labels.select([CHAIR], dict(s, state="NO_OBSERVATION"), origin, axis, axis))
        self.assertIsNone(labels.select([CHAIR], s, origin, axis, None))


def tick(frame, decision=None, low_in_travel=False, rate="noSupportedReturn"):
    s = dict(frame=frame, low_xzr=[0, -1, 1], low_in_travel=low_in_travel, heading_known=True)
    return dict(frame=frame, sample=s, row=dict(observation="ahead", support="-"),
                feature=dict(heading="travel"), rate=dict(reason=rate), decision=decision, turn_low=False)


class LabelTests(unittest.TestCase):
    def test_camera_labels_stay_on_every_tick(self):
        result = labels.labels([tick(6)], [[True, True, True]], {0: "centre_stop", 6: "core"})
        self.assertEqual(result, {0: "centre_stop", 6: "core"})

    def test_low_needs_the_slow_pair_and_the_travel_lane(self):
        hazard = dict(metric="hazard_low_obstacle", reason="lowPair")
        self.assertEqual(labels.labels([tick(0, hazard, True)], [[False] * 3], {}), {0: "low"})
        self.assertEqual(labels.labels([tick(0, hazard, False)], [[False] * 3], {}), {})

    def test_faster_pair_becomes_first_low_after_the_slow_partner_is_lost(self):
        waiting = dict(metric=None, reason="awaitingConfirmation")
        result = labels.labels([tick(0, waiting, True, rate="lowPair")], [[False] * 3], {})
        self.assertEqual(result, {0: "first_low"})

    def test_chair_sources(self):
        self.assertEqual(labels.labels([tick(0)], [[True, True, False]], {}), {0: "chair"})
        self.assertEqual(labels.labels([tick(0)], [[False, True, False]], {}), {0: "first_chair"})
        self.assertEqual(labels.labels([tick(0)], [[False, False, True]], {}), {0: "first_chair"})
        self.assertEqual(labels.labels([tick(0)], [[False] * 3], {}), {})

    def test_skipped_tick_cannot_carry_a_feature(self):
        with self.assertRaises(ValueError):
            labels.turns([sample(0)], [{}], [{"heading": "short"}], [None], [[]])


if __name__ == "__main__":
    unittest.main()

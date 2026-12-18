"""Scoring tests for the development-only speed replay."""

import unittest

from replay_approach_speed import CONTROL, advance_first, cadence, metrics, review


def tick(index, distance, before="-", after="-", early=False, kind="ahead"):
    return dict(walk="test", kind=kind, frame=index, t_us=index * 100_000, target_m=distance,
                point_x="0.1", point_z="2.0", speed_mps="0.6", ttc_s="3.5",
                speed_trial=after, early_trial=str(early).lower(), **{CONTROL: before})


def compare(rows, target=(0, 2)):
    return review(rows, "speed_trial", target)


def low(i, event="-", x="0", near=1.8):
    return dict(t_us=i * 100_000, low_x=x, low_z="-2.1", normal_low="true", preview="true",
                motion="extended", range_m=str(near), **{CONTROL: event})


def schedule(*rows):
    advance_first(rows, 1500, 1500)
    return [r["speed_first_1500_1500"] for r in rows]


class ApproachSpeedScoreTest(unittest.TestCase):
    def test_ideal_approach_is_limited_by_sample_interval(self):
        self.assertEqual(cadence(1., 100)["before_two_m"], 100)
        self.assertEqual(cadence(1., 200)["before_two_m"], 0)
        fast = cadence(1.5, 100)
        self.assertEqual(fast["before_two_m"], 34)
        self.assertAlmostEqual(fast["max_lead_ms"], 100 / 3)
        self.assertIsNone(cadence(2., 100)["max_lead_ms"])

    def test_advance_only_the_first_matching_request(self):
        events = schedule(low(0), low(1), low(2, "WARNING"), low(17, "UNKNOWN"), low(21, "WARNING"))
        self.assertEqual(events, ["WARNING", "-", "-", "UNKNOWN", "WARNING"])
        self.assertEqual(schedule(low(0, "WARNING"), low(1)), ["WARNING", "-"])

    def test_three_consecutive_eligible_frames_then_advance_only_once(self):
        rows = [low(0), low(1), low(2, x="null"), low(3), low(4), low(5), low(6, "WARNING"),
                low(21, "UNKNOWN"), low(25, "WARNING")]
        advance_first(rows, 1500, 1500, stable=True)
        self.assertEqual([r["speed_stable_1500_1500"] for r in rows],
                         ["-", "-", "-", "-", "-", "WARNING", "-", "UNKNOWN", "WARNING"])

    def test_slow_distant_patch_can_pass_fixed_but_fail_time_gate(self):
        rows = [dict(low(i), fixed_preview="true", preview="false") for i in range(4)]
        advance_first(rows, 1500, 1500, stable=True, fixed=True)
        advance_first(rows, 1500, 1500, stable=True)
        self.assertEqual(rows[2]["speed_stable_fixed_1500_1500"], "WARNING")
        self.assertTrue(all(r["speed_stable_1500_1500"] == "-" for r in rows))

    def test_short_span_clock_gap_or_patch_change_cannot_confirm(self):
        for last in (dict(low(2), t_us=199_999), low(4), low(2, x=".21"), low(2, x="nan"),
                     dict(low(2), motion="unavailable"), dict(low(2), preview="false")):
            rows = [low(0), low(1), last, low(5, "WARNING")]
            advance_first(rows, 1500, 1500, stable=True)
            self.assertEqual([r["speed_stable_1500_1500"] for r in rows], ["-", "-", "-", "WARNING"])

    def test_near_unmatched_stale_or_invalid_warning_is_kept(self):
        for final in (low(2, "WARNING", near=1), low(2, "WARNING", near=1.15),
                      low(2, "WARNING", x=".21"),
                      low(3, "WARNING"), dict(low(2, "WARNING"), normal_low="false")):
            self.assertEqual(schedule(low(0), final), ["WARNING", "WARNING"])
        for invalid in (low(1, x="null"), dict(low(1), motion="unavailable"), low(0)):
            self.assertEqual(schedule(low(0), invalid, low(2, "WARNING")), ["WARNING", "-", "WARNING"])
        self.assertEqual(schedule(*(low(i) for i in range(20)), low(20, "WARNING"))[-1], "WARNING")

    def test_overlapping_warning_is_visible_in_the_report(self):
        rows = [tick(0, 2.4, after="WARNING", early=True), tick(10, 1.5, "WARNING", "WARNING")]
        self.assertEqual(compare(rows)["warning_overlap"], 1)

    def test_earlier_beyond_evaluation_range_does_not_count(self):
        rows = [tick(0, 2.7, after="WARNING", early=True),
                tick(4, 2.6, before="WARNING"), tick(20, 1.8, "WARNING", "WARNING")]
        trial = compare(rows)
        self.assertEqual(trial["first_gain_us"], 400_000)
        self.assertEqual(trial["gain_us"], 0)
        self.assertEqual(trial["beyond"], 1)
        self.assertEqual(trial["changed_reminders"], 0)
        self.assertAlmostEqual(trial["patch_error_m"], .1)
        self.assertIsNone(trial["lead_to_1_5_us"])

    def test_first_gain_preserves_repeat_and_cutoff_costs(self):
        rows = [tick(0, 2.3, after="WARNING", early=True), tick(15, 1.9, after="UNKNOWN"),
                tick(19, 1.6, "WARNING", "WARNING"), tick(22, 1.4)]
        trial = compare(rows)
        self.assertEqual(trial["gain_us"], 1_900_000)
        self.assertEqual(trial["lead_to_1_5_us"], 2_200_000)
        self.assertEqual(trial["repeats"], 1)
        self.assertEqual(trial["replaced"], 1)
        self.assertEqual(metrics([trial])["earlier"], 1)

    def test_late_missing_and_side_alerts_are_separate(self):
        delayed = compare([tick(0, 1.9, "WARNING"), tick(10, 1.4), tick(12, 1.3, after="WARNING")])
        self.assertEqual(delayed["lead_to_1_5_us"], -200_000)
        missed = compare([tick(0, 1.8, "WARNING"), tick(10, 1.3)])
        side = compare([tick(0, None, after="WARNING", kind="beside")], None)
        total = metrics([delayed, missed, side])
        self.assertEqual([total[k] for k in ("later", "lost", "misses", "beside", "empty")], [1, 1, 1, 1, 0])

    def test_short_recording_cannot_confirm_speech(self):
        trial = compare([tick(0, 2, "WARNING", "WARNING"), tick(15, 1.7, after="UNKNOWN"), tick(16, 1.6)])
        self.assertEqual(trial["clip_ended"], 1)
        self.assertEqual(trial["time_available"], 0)

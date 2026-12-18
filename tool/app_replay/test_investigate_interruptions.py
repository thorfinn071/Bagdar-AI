"""Synthetic sequences for the paired cutoff investigation."""

import unittest

from investigate_interruptions import compare, trigger


def row(us, event="-", evidence="-", metres="1.9", trial=None, walk="a"):
    return dict(walk=walk, frame=us, t_us=us, range_m=metres, finish_1000_1500=event,
                renewal_1000_1500=event if trial is None else trial, evidence_1000_1500=evidence)


def score(*frames):
    counts, messages = compare(frames, "test", [(1000, 1500)])
    return counts[0], messages


class InterruptionAuditTest(unittest.TestCase):
    def test_warning_trigger_boundaries_and_rearm(self):
        self.assertEqual(trigger(False, 2_000_000, 1.15, 1), "renewal")
        self.assertEqual(trigger(False, 1_999_999, 1.16, 1), "near")
        self.assertEqual(trigger(False, 2_000_000, 1.16, 1), "near_and_renewal")
        self.assertEqual(trigger(True, 2_000_000, 1.16, 1), "initial_or_rearmed")
        with self.assertRaises(ValueError):
            trigger(False, 1_999_999, 1.16, 1.01)

    def test_visible_or_start_only_range_cannot_extend_confirmation(self):
        counts, events = score(row(0, "WARNING", "first"), row(200_000, evidence="accepted"),
                               row(900_000, metres="1.91"), row(1_000_000, "UNKNOWN", "start_only", trial="-"),
                               row(2_200_000, "WARNING", "accepted", "1.4"),
                               row(3_200_000, "UNKNOWN"), row(5_000_000))
        self.assertEqual(counts["control_replaced"], 1)
        self.assertEqual(counts["trial_replaced"], 0)
        self.assertEqual(counts["trial_time_available"], 1)
        self.assertEqual(events[0]["gap_at_request_us"], 800_000)
        self.assertEqual(events[0]["gap_at_warning_us"], 2_000_000)
        self.assertEqual(events[0]["trigger"], "renewal")
        self.assertEqual(events[0]["range_samples"], 2)
        self.assertAlmostEqual(events[0]["decrease_m"], .01)
        self.assertEqual(events[0]["trial"], "withheld")
        self.assertEqual(events[1]["delay_us"], 0)

    def test_evidence_can_return_before_a_nearer_warning(self):
        _, events = score(row(0, "WARNING", "first"), row(900_000, metres="null"),
                          row(1_000_000, "UNKNOWN", trial="-"), row(1_900_000, evidence="accepted"),
                          row(2_200_000, "WARNING", "accepted", ".95"))
        self.assertEqual(events[0]["trigger"], "near")
        self.assertEqual(events[0]["range_samples"], 1)
        self.assertEqual(events[0]["gap_at_warning_us"], 300_000)

    def test_delay_can_lose_a_previously_complete_interval(self):
        counts, events = score(row(0, "WARNING", "first"), row(1_000_000, "UNKNOWN", trial="-"),
                               row(1_200_000, trial="UNKNOWN"), row(2_500_487),
                               row(0, "WARNING", "first", walk="b"))
        self.assertEqual(events[0]["margin_us"], 487)
        self.assertEqual(events[0]["delay_us"], 200_000)
        self.assertEqual(events[0]["trial"], "clip_ended")
        self.assertEqual(counts["lost_available"], 1)
        self.assertEqual(counts["delayed"], 1)

    def test_reject_moved_protected_or_unpaired_message(self):
        for event in ("WARNING", "CHECK_LEFT", "CHECK_RIGHT"):
            with self.assertRaisesRegex(ValueError, "Protected cue moved"):
                score(row(0, event, trial="-"))
        with self.assertRaisesRegex(ValueError, "New or earlier"):
            score(row(0, "WARNING", "first"), row(1_000_000, trial="UNKNOWN"))
        with self.assertRaisesRegex(ValueError, "Unconfirmed"):
            score(row(0, "WARNING", "start_only"))

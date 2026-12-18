"""Recording-independent checks for the speech timing comparison."""

import unittest

from replay_speech_timing import MODES, check, followups, summarize


def tick(t_us, cue, walk="a"):
    return dict(walk=walk, frame=t_us, t_us=t_us, range_m="1.5", request="-",
                **{f"{mode}_1500_1500": cue for mode in MODES})


class SpeechTimingTest(unittest.TestCase):
    def test_counts_time_available_even_on_exact_boundary(self):
        rows = [tick(0, "UNKNOWN"), tick(1_500_000, "WARNING")]
        totals, events = summarize(rows, "test", [(1500, 1500)])
        self.assertEqual(len(events), len(MODES))
        self.assertTrue(all(t["time_available"] == 1 and not t["replaced"] for t in totals))

    def test_cancellation_is_separate_from_replacement_and_truncation(self):
        rows = [tick(0, "UNKNOWN"), tick(250_000, "CANCEL"), tick(350_000, "WARNING"),
                tick(2_000_000, "UNKNOWN"), tick(2_400_000, "WARNING"),
                tick(4_000_000, "UNKNOWN"), tick(4_100_000, "-"), tick(0, "WARNING", "b")]
        outcomes = list(followups(rows, "selective_1500_1500", 1500))
        self.assertEqual([r["outcome"] for r in outcomes], ["cancelled", "replaced", "clip_ended"])
        self.assertEqual(outcomes[-1]["observed_us"], 100_000)

    def test_unknown_can_wait_but_warning_or_side_must_not_move(self):
        row = tick(0, "UNKNOWN")
        saved = dict(walk="a", frame="0", t_us="0", request="-", range_m="1.5", base="UNKNOWN", base_hold="-")
        row["hold_1500_1500"] = "-"
        check([row], [saved], "base", [(1500, 1500)])
        for cue in ("WARNING", "CHECK_LEFT", "CHECK_RIGHT"):
            row["selective_1500_1500"] = cue
            with self.assertRaisesRegex(ValueError, "moved"):
                check([row], [saved], "base", [(1500, 1500)])

    def test_rejects_an_unpaired_reference_or_short_trace(self):
        with self.assertRaises(ValueError):
            check([tick(0, "WARNING")], [], "base")

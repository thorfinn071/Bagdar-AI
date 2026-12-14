"""Recording-independent checks for the side-unknown follow-up replay."""

import unittest

from replay_followups import interruptions, outcomes


def tick(walk, frame, **cues):
    return dict(walk=walk, frame=frame, t_us=frame * 100_000 // 6, target_m=None, range_m=None, **cues)


class FollowupTests(unittest.TestCase):
    def test_request_replaced_before_its_speech_ends_counts_once(self):
        rows = [tick("a", 0, s="WARNING"), tick("a", 90, s="UNKNOWN"), tick("a", 108, s="WARNING"),
                tick("a", 198, s="UNKNOWN"), tick("b", 0, s="WARNING")]
        cut = interruptions(rows, "s")
        self.assertEqual([(c["walk"], c["frame"], c["cue"], c["by"]) for c in cut],
                         [("a", 90, "UNKNOWN", "WARNING")])
        self.assertEqual(cut[0]["after_us"], 300_000)

    def test_exactly_one_and_a_half_seconds_is_not_an_interruption(self):
        rows = [tick("a", 0, s="WARNING"), tick("a", 90, s="UNKNOWN")]
        self.assertEqual(interruptions(rows, "s"), [])

    def test_recordings_do_not_join(self):
        rows = [tick("a", 0, s="UNKNOWN"), tick("b", 6, s="WARNING")]
        self.assertEqual(interruptions(rows, "s"), [])

    def test_outcomes_follow_the_held_stream(self):
        rows = [tick("a", 0, x="WARNING", x_hold="WARNING"), tick("a", 90, x="UNKNOWN", x_hold="-"),
                tick("a", 108, x="WARNING", x_hold="WARNING"), tick("a", 198, x="UNKNOWN", x_hold="UNKNOWN"),
                tick("b", 0, x="WARNING", x_hold="WARNING"), tick("b", 90, x="UNKNOWN", x_hold="-"),
                tick("b", 96, x="-", x_hold="UNKNOWN"), tick("c", 0, x="UNKNOWN", x_hold="-")]
        result = [(o["walk"], o["frame"], o["outcome"], o["wait_us"]) for o in outcomes(rows, "x")]
        self.assertEqual(result, [("a", 90, "warning_first", 300_000), ("a", 198, "same_tick", 0),
                                  ("b", 90, "delayed", 100_000), ("c", 0, "dropped", None)])


if __name__ == "__main__":
    unittest.main()

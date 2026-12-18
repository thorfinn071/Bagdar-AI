import unittest

from compare_java_dart import ANGLE_COLUMN, compare_cell, compare_rows, float32_bits, low_warning

HEADER = [
    "scene", "frame", "camera_state", "camera_range_m", ANGLE_COLUMN,
    "corroborated_warning_state", "corroborated_low_range_m",
    "low_continuation_used", "continued_warning_state", "continued_low_range_m",
]


def row(frame, state="NO_OBSERVATION", range_m="null", angle="null", low="null", continued="false"):
    return ["0", str(frame), state, range_m, angle, "OBSTACLE" if low != "null" else "NO_OBSERVATION",
            low, continued, "OBSTACLE" if continued == "true" else "NO_OBSERVATION",
            "1.5" if continued == "true" else "null"]


class CompareTest(unittest.TestCase):
    def test_java_and_dart_spellings_of_one_float_are_equal(self):
        # Java prints the shortest decimal for the float, Dart the double it widens to.
        self.assertEqual(float32_bits("0.1"), float32_bits("0.10000000149011612"))
        self.assertTrue(compare_cell("camera_range_m", "0.1", "0.10000000149011612")[0])
        self.assertTrue(compare_cell("camera_range_m", "3.0E-5", "0.000029999999242136255")[0])

    def test_neighbouring_floats_differ(self):
        self.assertFalse(compare_cell("camera_range_m", "0.1", "0.10000000894069672")[0])

    def test_null_matches_only_null(self):
        self.assertTrue(compare_cell("camera_range_m", "null", "null")[0])
        self.assertFalse(compare_cell("camera_range_m", "null", "0.1")[0])

    def test_text_columns_must_match_exactly(self):
        self.assertFalse(compare_cell("camera_state", "OBSTACLE", "UNAVAILABLE")[0])
        self.assertFalse(compare_cell("frame", "1", "1.0")[0])

    def test_angle_allows_last_bit_differences_only(self):
        equal, difference = compare_cell(ANGLE_COLUMN, "12.5", "12.500000000000002")
        self.assertTrue(equal)
        self.assertGreater(difference, 0)
        self.assertFalse(compare_cell(ANGLE_COLUMN, "12.5", "12.5001")[0])

    def test_rows_are_counted_per_walk(self):
        java = [row(0), row(1, "OBSTACLE", "1.25"), row(2, low="1.75"), row(3, angle="3.0")]
        dart = [row(0), row(1, "OBSTACLE", "1.25"), row(2, low="1.75"), row(3, angle="3.0000000000000004")]
        scenes, max_angle = compare_rows(HEADER, java, dart, {"0": "walk"})
        walk = scenes["walk"]
        self.assertEqual(walk["frames"], 4)
        self.assertEqual(walk["identical_frames"], 3)
        self.assertEqual(walk["mismatched_frames"], 0)
        self.assertEqual(walk["angle_not_identical"], 1)
        self.assertEqual(walk["low_warning_frames_java"], 1)
        self.assertGreater(max_angle, 0)

    def test_a_different_state_is_a_mismatch_with_an_example(self):
        java = [row(0, "OBSTACLE", "1.25")]
        dart = [row(0, "UNAVAILABLE")]
        walk = compare_rows(HEADER, java, dart, {"0": "walk"})[0]["walk"]
        self.assertEqual(walk["mismatched_frames"], 1)
        self.assertEqual(walk["mismatched_columns"], {"camera_state": 1, "camera_range_m": 1})
        self.assertEqual(walk["examples"][0]["frame"], 0)

    def test_rows_must_stay_in_step(self):
        with self.assertRaises(ValueError):
            compare_rows(HEADER, [row(0)], [row(1)], {"0": "walk"})
        with self.assertRaises(ValueError):
            compare_rows(HEADER, [row(0)], [], {"0": "walk"})

    def test_low_warning_is_a_confirmed_or_continued_patch(self):
        self.assertTrue(low_warning(dict(zip(HEADER, row(0, low="1.5")))))
        self.assertTrue(low_warning(dict(zip(HEADER, row(0, continued="true")))))
        self.assertFalse(low_warning(dict(zip(HEADER, row(0)))))


if __name__ == "__main__":
    unittest.main()

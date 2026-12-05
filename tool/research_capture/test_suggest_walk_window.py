import unittest

from suggest_walk_window import horizontal_track, walk_window


MS = 1_000_000


def rows_for(positions, period_s=0.1):
    """Odometry rows with ARKit y up; only x and z describe walking."""
    return [
        {"timestamp": f"{100 + index * period_s:.6f}", "frame": f"{index:06d}",
         "x": str(x), "y": "1.2", "z": str(z)}
        for index, (x, z) in enumerate(positions)
    ]


class SuggestWalkWindowTest(unittest.TestCase):
    def test_window_covers_steady_walking_and_ignores_vertical_motion(self):
        # 1 s standing, 3 s at 1 m/s along -z, 1 s standing.
        positions = [(0.0, 0.0)] * 10 + [(0.0, -0.1 * step) for step in range(1, 31)] + [(0.0, -3.0)] * 10
        rows = rows_for(positions)
        for index, row in enumerate(rows):
            row["y"] = str(1.2 + 0.05 * (index % 2))  # step bounce must not count as walking
        window = walk_window(horizontal_track(rows), 0.30, 500 * MS, 1000 * MS)
        # Last standing frame at 0.9 s; the thirtieth step reaches the final position at 3.9 s.
        self.assertEqual(window["start_ns"], 900 * MS)
        self.assertEqual(window["end_ns"], 3900 * MS)
        self.assertAlmostEqual(window["path_m"], 3.0)
        self.assertEqual(window["pauses_ns"], [])

    def test_long_pause_inside_the_walk_is_reported(self):
        positions = ([(0.1 * step, 0.0) for step in range(20)] + [(1.9, 0.0)] * 20
                     + [(1.9 + 0.1 * step, 0.0) for step in range(1, 20)])
        window = walk_window(horizontal_track(rows_for(positions)), 0.30, 500 * MS, 1000 * MS)
        self.assertEqual(len(window["pauses_ns"]), 1)
        start, end = window["pauses_ns"][0]
        self.assertGreater(end - start, 1000 * MS)

    def test_standing_still_and_reversed_time_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "never moved"):
            walk_window(horizontal_track(rows_for([(0.0, 0.0)] * 20)), 0.30, 500 * MS, 1000 * MS)
        rows = rows_for([(0.0, 0.0), (0.1, 0.0)])
        rows[1]["timestamp"] = rows[0]["timestamp"]
        with self.assertRaisesRegex(ValueError, "do not increase"):
            horizontal_track(rows)


if __name__ == "__main__":
    unittest.main()

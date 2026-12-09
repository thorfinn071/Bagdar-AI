"""Tests for lowobs_bands.py.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import unittest

import numpy as np

import lowobs_bands as lb


class ConfirmTest(unittest.TestCase):
    def test_three_of_four(self):
        hits = [True, False, True, True, False, False, True]
        # Frame 3 sees T F T T; frame 4 sees F T T F, only 2 of 4.
        self.assertEqual(lb.confirm(hits, 3, 4).tolist(),
                         [False, False, False, True, False, False, False])

    def test_kth_of_last_matches_confirm(self):
        rng = np.random.default_rng(7)
        values = rng.random(200)
        for k, n in [(3, 4), (3, 3), (4, 5)]:
            for th in (0.2, 0.5, 0.8):
                self.assertEqual((lb.kth_of_last(values, k, n) > th).tolist(),
                                 lb.confirm(values > th, k, n).tolist())


class WindowTest(unittest.TestCase):
    def test_window_fraction_and_pixel_floor(self):
        px = np.array([[60.0, 60.0, 30.0]])
        hits = np.array([[30.0, 6.0, 30.0]])
        # Windows of two bands: (60+60) px with 36 hits, (60+30) px is under 100 px.
        frac = lb.window_fractions(px, hits, 2, 100)
        self.assertAlmostEqual(frac[0, 0], 36 / 120)
        self.assertEqual(frac[0, 1], 0.0)


def _walk(role, group, target, lane, slice_values):
    n = len(target)
    return {
        "role": role, "group": group, "t": np.arange(n) * 200_000,
        "target": np.array(target, float), "lane_confirmed": np.array(lane, bool),
        "slice": np.array(slice_values, float),
    }


class ChooseTest(unittest.TestCase):
    def setUp(self):
        far = [2.4, 2.2, 2.0, 1.8, 1.6, 1.4, 1.2, 1.0]
        self.data = {
            # The lane check alone first warns at 1.0 m; the slice values rise from 1.8 m.
            "a/ahead": _walk("ahead", "a", far, [0] * 7 + [1], [0, 0, 0, .5, .5, .5, .5, .5]),
            "b/ahead": _walk("ahead", "b", far, [0] * 7 + [1], [0, 0, 0, .5, .5, .5, .5, .5]),
            "a/empty": _walk("empty", "a", [np.nan] * 8, [0] * 8, [.2] * 8),
            "b/beside": _walk("beside", "b", [np.nan] * 8, [0] * 8, [.3] * 8),
        }
        self.fams = [(("m", 0.1, 1.2, 1.8, 0.2, 3, 4),
                      {w: lb.kth_of_last(d["slice"], 3, 4) for w, d in self.data.items()})]

    def test_margin_keeps_the_threshold_clear_of_non_obstacle_walks(self):
        rule = lb.choose(self.data, self.fams, list(self.data), 0.7)
        # 0.3 on the beside walk needs th > 0.3 / 0.7 = 0.43; 0.45 is the lowest grid value above it.
        self.assertEqual(rule[-1], 0.45)
        res = lb.rule_results(self.data, self.fams, rule, list(self.data))
        self.assertAlmostEqual(res["a/ahead"]["first_m"], 1.4)
        self.assertFalse(res["b/beside"]["warned"])

    def test_no_rule_when_every_threshold_is_too_close(self):
        self.data["b/beside"]["slice"] = np.array([.69] * 8)
        self.fams = [(self.fams[0][0], {w: lb.kth_of_last(d["slice"], 3, 4) for w, d in self.data.items()})]
        self.assertIsNone(lb.choose(self.data, self.fams, list(self.data), 0.7))


if __name__ == "__main__":
    unittest.main()

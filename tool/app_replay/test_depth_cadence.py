import unittest

import replay_depth_cadence as cadence
from replay_approach_speed import CONTROL, cadence as uniform


def fixture(count=25, warning=18, period=20_000):
    rows = []
    for i in range(count):
        event = "WARNING" if i == warning else "-"
        row = dict(walk="box", kind="ahead", frame=i, t_us=i * period, target_m=2.4,
                   range_m="1.9", normal_low="true" if i >= warning else "false",
                   low_x="0", low_z="-2.4")
        if i % 6 == 0:
            row.update(control={CONTROL: event, "renewal_1000_2000": event}, previous=event)
        for stride in cadence.STRIDES:
            for step in cadence.STEPS:
                prefix = f"{step}_{stride}_"
                row.update({prefix + k: v for k, v in dict(
                    motion="extended", speed_mps=".5", ttc_s="4.8", fixed_preview="true",
                    preview="true").items()})
        rows.append(row)
    return rows


class DepthCadenceTest(unittest.TestCase):
    def test_uses_only_real_frames_in_phase_and_common_clip(self):
        frames = fixture(count=29)
        frames[9]["t_us"] += 401
        for stride in cadence.STRIDES:
            for phase in range(stride):
                ticks = cadence.sample(frames, stride, phase, "scaled")
                self.assertEqual([r["frame"] for r in ticks], list(range(phase, 25, stride)))
                self.assertEqual([r["t_us"] for r in ticks], [r["t_us"] for r in frames[phase:25:stride]])
                self.assertTrue(all(bool(r["control"]) == (r["frame"] % 6 == 0) for r in ticks))
        for stride, phase in ((4, 0), (2, -1), (3, 3)):
            with self.assertRaises(ValueError):
                cadence.sample(frames, stride, phase, "original")

    def test_interleaved_control_keeps_its_original_frame(self):
        frames = fixture()
        selected = cadence.sample(frames, 2, 1, "scaled")
        self.assertTrue(all(not r["control"] for r in selected))
        result = cadence.score(selected, frames, (0, -2.4), 1)
        self.assertEqual((result["warnings"], result["early_frame"], result["gain_us"]), (1, 11, 140_000))
        frames[18]["range_m"] = "1.0"
        result = cadence.score(selected, frames, (0, -2.4), 1)
        self.assertEqual((result["warnings"], result["warning_overlap"]), (2, 1))

    def test_interleaved_warning_prevents_a_later_preview(self):
        frames = fixture(warning=6)
        selected = cadence.sample(frames, 2, 1, "original")
        r = cadence.score(selected, frames, (0, -2.4), 1)
        self.assertEqual((r["first_frame"], r["early"], r["warnings"]), (6, 0, 1))

    def test_time_gate_comparison_changes_only_eligibility(self):
        frames = fixture()
        for r in frames:
            r["scaled_2_preview"] = "false"
        a = cadence.sample(frames, 2, 0, "scaled")
        b = cadence.sample(frames, 2, 0, "scaled", timed=False)
        self.assertEqual([dict(x, preview="true") for x in a], b)
        self.assertEqual(cadence.score(a, frames, (0, -2.4), 0)["first_frame"], 18)
        self.assertEqual(cadence.score(b, frames, (0, -2.4), 0)["first_frame"], 10)

    def test_sweep_preserves_nominal_control_and_common_scoring_clock(self):
        frames = fixture()
        frames[13]["target_m"] = frames[18]["target_m"] = 1.4
        ticks = cadence.sample(frames, 1, 0, "original")
        nominal = cadence.score(ticks, frames, (0, -2.4), 0)
        self.assertEqual(nominal["lead_to_1_5_us"], 160_000)
        trace = [r[cadence.STABLE] for r in ticks]
        other = cadence.score(ticks, frames, (0, -2.4), 0, 1000, 2000)
        self.assertEqual(other["first_frame"], nominal["first_frame"])
        self.assertEqual(trace, [r[cadence.STABLE] for r in ticks])
        self.assertTrue(all("speed_stable_1000_2000" not in r for r in ticks))

    def test_two_second_boundary_is_strict_even_with_continuous_match(self):
        for delta, warnings in ((-1, 1), (0, 2), (634, 2)):
            frames = fixture(count=109, warning=108)
            # A preview at frame 10. Shift the final interval to straddle the expiry.
            frames[108]["t_us"] = frames[10]["t_us"] + 2_000_000 + delta
            selected = cadence.sample(frames, 1, 0, "scaled")
            r = cadence.score(selected, frames, (0, -2.4), 0)
            self.assertEqual((r["early_frame"], r["warnings"]), (10, warnings))

    def test_ideal_delays_reproduce_uniform_simulation(self):
        for period in (50, 100, 200):
            times = range(0, 2_000_001, period * 1000)
            delays = list(cadence.timing_windows(times))
            self.assertEqual(len(delays), 1000)
            for speed in (1., 1.5, 2.):
                before = sum(d * speed < 500_000 for d in delays)
                self.assertEqual(before * period, uniform(speed, period)["before_two_m"] * len(delays))

    def test_ideal_delays_reject_stale_and_out_of_order_input(self):
        for times in ([0, 250_000], [0, 0], [1, 0]):
            with self.assertRaises(ValueError):
                list(cadence.timing_windows(times))

    def test_regression_check_rejects_a_missing_pair_or_changed_metric(self):
        expected = [dict(warning_ms="1500", earlier="5")]
        cadence.verify_reference([dict(warning_ms=1500, earlier=5)], expected)
        for actual in ([], [dict(warning_ms=1500, earlier=4)]):
            with self.assertRaises(ValueError):
                cadence.verify_reference(actual, expected)

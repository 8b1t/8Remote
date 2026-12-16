#!/usr/bin/env python3
"""Exercise the phone-clip latency analyser on synthetic footage with known delays.

Everything in this file is simulated: the two panels, the camera and the clips.
It checks the analysis only. It is not a device measurement and proves nothing
about on-glass timing.
"""
from pathlib import Path
import contextlib
import io
import json
import math
import runpy
import shutil
import subprocess
import tempfile
import unittest

import numpy as np

SCRIPT = Path(__file__).with_name("analyze-glass-video.py")
glass = runpy.run_path(str(SCRIPT))


class MarkerCode(unittest.TestCase):
    def test_gray_code_changes_one_cell_per_step(self):
        for step in range(0, 600):
            changed = glass["gray_encode"](step) ^ glass["gray_encode"](step + 1)
            self.assertEqual(bin(changed).count("1"), 1, step)

    def test_gray_code_round_trips_modulo_256(self):
        for step in range(0, 2100, 7):
            self.assertEqual(glass["gray_decode"](glass["gray_encode"](step)), step % 256)

    def test_cell_states_follow_the_layout(self):
        names = glass["CELL_NAMES"]
        self.assertEqual(len(names), 16)
        self.assertEqual(len(set(names)), 16)
        states = dict(zip(names, glass["cell_states"](step=5, label=9)))
        # Reference cells never change: the analysis normalises every frame against them.
        self.assertEqual((states["W0"], states["W1"], states["B0"], states["B1"]), (1, 1, 0, 0))
        # Step 5 is Gray 0b111; label 9 is 0b1001.
        self.assertEqual([states[f"G{bit}"] for bit in range(8)], [1, 1, 1, 0, 0, 0, 0, 0])
        self.assertEqual([states[f"L{bit}"] for bit in range(4)], [1, 0, 0, 1])

    def test_cell_states_reject_values_the_marker_cannot_show(self):
        with self.assertRaises(ValueError):
            glass["cell_states"](step=-1, label=0)
        with self.assertRaises(ValueError):
            glass["cell_states"](step=0, label=16)


REFRESH_MS = 1000.0 / 60.0
# Seconds of a simulated run from which something is to be decided: the analysis wants at least
# 300 paired frames over eight seconds, and a run has 0.8 s of stillness at each end.
DECIDING = 10.5


def simulate(seed=1, seconds=6.0, hz=57.0, extra_refreshes=0, label=3,
             camera_fps=240.0, camera_phase_ms=1.3, exposure_ms=2.0, readout_ms=0.0, rows=(0.5, 0.5),
             mac_panel=(120.0, 2.1, 5.0, 5.0), ipad_panel=(60.0, 5.7, 5.0, 5.0),
             pipeline_ms=(38.0, 6.0), outage=True, lead_in=0.8, tail=0.8, noise=0.4,
             scan_ms=(0.0, 0.0), brightness=(0.9, 0.7), ambient=0.05, drop_fraction=0.0, first_step=0,
             lag_ms=(0.0, 0.0), lose_last=False, input_jitter_ms=1.5, uplink_outage=False, input_pauses=(),
             input_stalls=(), stall_release_ms=0.5):
    """Simulate both panels and the camera. Returns frame times (s), raw cell means and the truth.

    Panels are (refresh Hz, refresh phase ms, rise tau ms, fall tau ms). The stream delay is
    base + |normal(spread)| and stalls for 95 ms every 524.288 ms like the measured link.
    The Mac applies each step at the cadence plus normal(input_jitter_ms): the steps are the
    iPad's input, which crosses the same Wi-Fi. uplink_outage holds that input back in the same
    outage: the steps due inside it reach the Mac at its end, stall_release_ms apart, so a burst can
    span two Mac refreshes, as the Host's traces of 25 Nov show.
    input_pauses, a list of (start s, length s), loses the input due in each window: the Mac's
    count pauses and does not catch up, as in runs whose input paused for 0.36-0.94 s on 23 Nov.
    input_stalls, a list of (start s, length s), holds the input due in each window and releases it
    at the window's end, stall_release_ms apart, so a long burst can span several Mac refreshes.
    The iPad shows the newest arrived frame at each refresh, extra_refreshes later.
    lag_ms adds a second, symmetric stage to each panel, so its response starts slowly
    and is no longer the single exponential the analysis assumes.
    lose_last withholds the Mac's final update from the stream, as a capture stall does.
    """
    rng = np.random.default_rng(seed)
    states_for = glass["cell_states"]
    count = int((seconds - lead_in - tail) * hz)
    applied = lead_in * 1000 + np.arange(1, count + 1) * 1000.0 / hz + rng.normal(0, input_jitter_ms, count)
    if uplink_outage:
        held = (applied - 137.0) % 524.288
        window = np.floor((applied - 137.0) / 524.288)
        late = held < 95.0
        order = np.zeros(count)
        previous, run = None, 0
        for index in np.argsort(applied, kind="stable"):
            if late[index]:
                run = run + 1 if window[index] == previous else 0
                previous = window[index]
                order[index] = run
        applied = np.where(late, applied + (95.0 - held) + order * stall_release_ms, applied)
    for start, length in input_stalls:
        held = (applied >= start * 1000) & (applied < (start + length) * 1000)
        order = np.cumsum(held) - 1
        applied = np.where(held, (start + length) * 1000 + order * stall_release_ms, applied)
    if input_pauses:
        due = lead_in * 1000 + np.arange(1, count + 1) * 1000.0 / hz
        kept = np.ones(count, bool)
        for start, length in input_pauses:
            kept &= (due < start * 1000) | (due >= (start + length) * 1000)
        applied = applied[kept]
    applied = np.maximum.accumulate(applied)
    mac_hz, mac_phase, mac_rise, mac_fall = mac_panel
    ipad_hz, ipad_phase, ipad_rise, ipad_fall = ipad_panel
    mac_period, ipad_period = 1000.0 / mac_hz, 1000.0 / ipad_hz
    glass_time = mac_phase + np.ceil((applied + 5.0 - mac_phase) / mac_period) * mac_period
    newest = {}
    for index, when in enumerate(glass_time, start=1):
        newest[round(float(when), 6)] = first_step + index
    mac_times = np.array(sorted(newest))
    mac_steps = np.array([newest[when] for when in mac_times])
    base, spread = pipeline_ms
    arrival = mac_times + base + np.abs(rng.normal(0, spread, len(mac_times)))
    if outage:
        phase = (arrival - 137.0) % 524.288
        arrival = np.where(phase < 95.0, arrival + (95.0 - phase), arrival)
    arrival = np.maximum.accumulate(arrival)
    if lose_last:
        arrival[-1] = float("inf")
    ipad_times, ipad_steps, shown = [], [], first_step
    first = math.floor((arrival[0] - ipad_phase) / ipad_period)
    last = math.ceil((seconds * 1000 - ipad_phase) / ipad_period) - extra_refreshes - 1
    for refresh in range(first, last):
        vsync = ipad_phase + refresh * ipad_period
        ready = int(np.searchsorted(arrival, vsync - 2.0, side="right"))
        if ready and mac_steps[ready - 1] > shown:
            shown = int(mac_steps[ready - 1])
            ipad_times.append(vsync + extra_refreshes * ipad_period)
            ipad_steps.append(shown)
    ipad_times, ipad_steps = np.array(ipad_times), np.array(ipad_steps)

    dt = 0.1
    samples = int(seconds * 1000 / dt)
    grid = np.arange(samples) * dt

    def panel(times, steps, rise, fall, offsets, lag):
        table = np.array([states_for(first_step, label)] + [states_for(int(step), label) for step in steps], float)
        target = np.empty((samples, 16))
        for cell in range(16):
            target[:, cell] = table[np.searchsorted(times + offsets[cell], grid, side="right"), cell]
        level = np.empty_like(target)
        current = target[0].copy()
        up, down = 1 - math.exp(-dt / rise), 1 - math.exp(-dt / fall)
        slow = target[0].copy()
        share = 1 - math.exp(-dt / lag) if lag else 1.0
        for index in range(samples):
            change = target[index] - current
            current = current + np.where(change > 0, up, down) * change
            slow = slow + share * (current - slow)
            level[index] = slow
        return level

    # Scan-out: the Mac panel scans rows, the landscape iPad scans columns.
    mac_offsets = np.array([(cell // 4) * scan_ms[0] for cell in range(16)])
    ipad_offsets = np.array([(cell % 4) * scan_ms[1] for cell in range(16)])
    levels = (panel(mac_times, mac_steps, mac_rise, mac_fall, mac_offsets, lag_ms[0]),
              panel(ipad_times, ipad_steps, ipad_rise, ipad_fall, ipad_offsets, lag_ms[1]))

    frames = int(seconds * camera_fps) - 2
    frame_ms = camera_phase_ms + np.arange(frames) * 1000.0 / camera_fps
    if drop_fraction:
        frame_ms = frame_ms[rng.random(frames) >= drop_fraction]
    raw = []
    for level, row, gain in zip(levels, rows, brightness):
        start = np.clip(np.round((frame_ms + row * readout_ms) / dt).astype(int), 0, samples - 1)
        stop = np.clip(np.round((frame_ms + row * readout_ms + exposure_ms) / dt).astype(int), 1, samples)
        stop = np.maximum(stop, start + 1)
        total = np.vstack([np.zeros((1, 16)), np.cumsum(level, axis=0)])
        seen = (total[stop] - total[start]) / (stop - start)[:, None]
        value = 255 * (ambient + gain * (0.06 + 0.94 * seen)) + rng.normal(0, noise, seen.shape)
        raw.append(np.clip(value, 0, 255))

    mac_first = {}
    previous = first_step
    for when, step in zip(mac_times, mac_steps):
        for covered in range(previous + 1, int(step) + 1):
            mac_first[covered] = float(when)
        previous = int(step)
    delays = {int(step): float(when) - mac_first[int(step)] for when, step in zip(ipad_times, ipad_steps)}
    responses = {}
    for step, when in mac_first.items():
        later = int(np.searchsorted(ipad_steps, step, side="left"))
        if later < len(ipad_steps):
            responses[step] = float(ipad_times[later]) - when
    truth = dict(delays=delays, responses=responses, mac_steps=len(mac_first), label=label,
                 ipad_times=ipad_times, ipad_steps=ipad_steps, ipad_period=ipad_period, ipad_phase=ipad_phase)
    return frame_ms / 1000.0, raw[0], raw[1], truth


def shifted_truth(truth, segment):
    """The truth of a run that began at a later step, renumbered as the clip counts it: from
    the first value the marker showed, modulo 256."""
    first = min(truth["delays"])
    offset = (first - 1) - ((first - 1) % 256)
    return dict(truth, delays={step - offset: delay for step, delay in truth["delays"].items()})


def errors(segment, truth):
    """Reported minus true delay for every transition the analysis paired."""
    return np.array([delay - truth["delays"][int(step)]
                     for step, delay in zip(segment["steps"], segment["delays_ms"])])


class KnownDelay(unittest.TestCase):
    """Level series straight from the simulator: no image, no file."""

    @classmethod
    def setUpClass(cls):
        cls.times, cls.mac, cls.ipad, cls.truth = simulate()
        cls.result = glass["analyze_series"](cls.times, {"left": cls.mac, "right": cls.ipad})

    def test_finds_one_run_with_its_label(self):
        self.assertEqual([segment["label"] for segment in self.result["segments"]], [3])

    def test_names_the_copy_that_changes_first_as_the_mac(self):
        segment = self.result["segments"][0]
        self.assertEqual((segment["mac"], segment["ipad"]), ("left", "right"))
        swapped = glass["analyze_series"](self.times, {"left": self.ipad, "right": self.mac})["segments"][0]
        self.assertEqual((swapped["mac"], swapped["ipad"]), ("right", "left"))

    def test_pairs_nearly_every_transition_the_ipad_showed(self):
        segment = self.result["segments"][0]
        self.assertGreaterEqual(len(segment["steps"]), 0.97 * len(self.truth["delays"]))
        self.assertTrue(set(int(step) for step in segment["steps"]) <= set(self.truth["delays"]))

    def test_times_each_transition_within_two_milliseconds(self):
        error = errors(self.result["segments"][0], self.truth)
        self.assertLess(np.percentile(np.abs(error), 95), 2.0)

    def test_median_delay_is_within_a_millisecond(self):
        segment = self.result["segments"][0]
        truth = np.median(list(self.truth["delays"].values()))
        self.assertAlmostEqual(float(np.median(segment["delays_ms"])), truth, delta=1.0)


class PanelResponse(unittest.TestCase):
    """A slow panel must not move the reported delay: timing refers to the start of a change."""

    def measure(self, **options):
        times, mac, ipad, truth = simulate(**options)
        segment = glass["analyze_series"](times, {"mac": mac, "ipad": ipad})["segments"][0]
        return segment, truth

    def test_slow_mac_panel_does_not_bias_the_delay(self):
        segment, truth = self.measure(mac_panel=(120.0, 2.1, 16.0, 20.0), ipad_panel=(60.0, 5.7, 5.0, 6.0))
        self.assertEqual(len(segment["steps"]), len(truth["delays"]))
        self.assertLess(abs(float(np.median(errors(segment, truth)))), 1.5)

    def test_very_slow_mac_panel_is_still_read_completely(self):
        segment, truth = self.measure(mac_panel=(120.0, 2.1, 25.0, 30.0), ipad_panel=(60.0, 5.7, 5.0, 6.0))
        self.assertEqual(segment["mac_updates"], truth["mac_steps"])
        self.assertGreaterEqual(len(segment["steps"]), 0.97 * len(truth["delays"]))
        self.assertLess(abs(float(np.median(errors(segment, truth)))), 2.5)

    def test_reports_the_time_constants_it_removed(self):
        segment, _ = self.measure(mac_panel=(120.0, 2.1, 16.0, 20.0), ipad_panel=(60.0, 5.7, 5.0, 6.0))
        self.assertAlmostEqual(segment["panel"]["mac"]["rise_ms"], 16.0, delta=3.0)
        self.assertAlmostEqual(segment["panel"]["mac"]["fall_ms"], 20.0, delta=3.0)
        self.assertAlmostEqual(segment["panel"]["ipad"]["rise_ms"], 5.0, delta=1.5)
        self.assertAlmostEqual(segment["panel"]["ipad"]["fall_ms"], 6.0, delta=1.5)

    def test_also_reports_the_delay_between_half_way_points(self):
        # What an eye sees includes both panels' responses; with a slow Mac panel that delay is shorter.
        segment, truth = self.measure(mac_panel=(120.0, 2.1, 16.0, 20.0), ipad_panel=(60.0, 5.7, 5.0, 6.0))
        seen = float(np.median(segment["halfway_delays_ms"]))
        started = float(np.median(segment["delays_ms"]))
        # A first-order change reaches half way after tau * ln 2; the Mac's is slower by this much.
        expected = math.log(2) * ((16.0 + 20.0) / 2 - (5.0 + 6.0) / 2)
        self.assertAlmostEqual(started - seen, expected, delta=2.0)


HARD = dict(mac_panel=(120.0, 2.1, 16.0, 20.0), ipad_panel=(60.0, 5.7, 5.0, 6.0), scan_ms=(0.75, 1.0),
            readout_ms=3.0, rows=(0.35, 0.6), exposure_ms=1.0, noise=1.5, lag_ms=(4.0, 2.0),
            drop_fraction=0.005, camera_fps=239.9)


class ModeDifference(unittest.TestCase):
    """The question the clip has to answer: is one Viewer mode a whole refresh later than another?"""

    @classmethod
    def setUpClass(cls):
        # Same link and same panels; the second run shows every frame one refresh later.
        cls.runs = [simulate(seed=5, extra_refreshes=extra, label=label, seconds=12.0, **HARD)
                    for extra, label in ((0, 3), (1, 1))]
        cls.segments = [glass["analyze_series"](times, {"mac": mac, "ipad": ipad})["segments"][0]
                        for times, mac, ipad, _ in cls.runs]

    def test_one_refresh_is_recovered_within_a_millisecond(self):
        reference, later = (float(np.median(segment["delays_ms"])) for segment in self.segments)
        self.assertAlmostEqual(later - reference, REFRESH_MS, delta=1.0)

    def test_the_same_holds_for_the_delay_between_half_way_points(self):
        reference, later = (float(np.median(segment["halfway_delays_ms"])) for segment in self.segments)
        self.assertAlmostEqual(later - reference, REFRESH_MS, delta=1.0)

    def test_absolute_delay_is_within_stated_bounds_when_the_panel_model_is_wrong(self):
        # Rolling shutter, scan-out and a response that is not a plain exponential all shift
        # the absolute figure by a constant. The record quotes it as good to about 5 ms.
        truth = np.median(list(self.runs[0][3]["delays"].values()))
        self.assertLess(abs(float(np.median(self.segments[0]["delays_ms"])) - truth), 5.0)

    def test_compare_reports_the_difference_with_an_interval_and_in_refreshes(self):
        result = glass["compare"](self.segments[0], self.segments[1])
        self.assertAlmostEqual(result["difference_ms"], REFRESH_MS, delta=1.0)
        low, high = result["interval_ms"]
        self.assertLess(low, result["difference_ms"])
        self.assertGreater(high, result["difference_ms"])
        self.assertLess(high - low, 8.0)
        self.assertEqual(result["refreshes"], 1)

    def test_a_difference_between_two_whole_refreshes_is_not_rounded(self):
        halfway = dict(self.segments[1])
        halfway["delays_ms"] = self.segments[1]["delays_ms"] - REFRESH_MS / 2
        self.assertIsNone(glass["compare"](self.segments[0], halfway)["refreshes"])


class Verdict(unittest.TestCase):
    """The verdict decides the renderer, so it is given only when two measurements agree."""

    def comparison(self, refreshes, difference=None, pairs=(1400, 1400)):
        difference = 16.7 * (refreshes or 0) if difference is None else difference
        return [dict(reference_label=3, label=1, refreshes=refreshes, difference_ms=difference,
                     interval_ms=(difference - 1, difference + 1), pairs=list(pairs))]

    def counted(self, refreshes, frames=1370):
        return dict(refreshes=refreshes, refreshes_median=float(refreshes if refreshes is not None else 1.4), frames=frames)

    def decided(self, comparisons, counted):
        return glass["verdict"](comparisons, counted)["flag_to_glass_refreshes"]

    def test_both_measurements_agreeing_give_the_verdict(self):
        for count in (0, 1, 2):
            result = glass["verdict"](self.comparison(count - 1), self.counted(count))
            self.assertEqual(result["flag_to_glass_refreshes"], count)
            self.assertIn("1370 AV frames", result["text"])

    def test_one_measurement_alone_gives_none(self):
        self.assertIsNone(self.decided(self.comparison(0), None))
        self.assertIn("--runs", glass["verdict"](self.comparison(0), None)["text"])
        self.assertIsNone(self.decided([], self.counted(1)))
        self.assertIsNone(self.decided(self.comparison(0), dict(refreshes=None, problem="no display-read log")))
        self.assertIn("no display-read log", glass["verdict"](self.comparison(0), dict(refreshes=None, problem="no display-read log"))["text"])

    def test_an_undecided_measurement_gives_none(self):
        self.assertIsNone(self.decided(self.comparison(None, difference=8.0), self.counted(1)))
        self.assertIsNone(self.decided(self.comparison(0), self.counted(None)))

    def test_disagreement_gives_none_also_when_one_side_is_outside_the_three_cases(self):
        self.assertIsNone(self.decided(self.comparison(1), self.counted(1)))      # glass says 2
        self.assertIsNone(self.decided(self.comparison(2), self.counted(1)))      # glass says 3
        self.assertIsNone(self.decided(self.comparison(-2), self.counted(1)))     # glass says -1
        self.assertIsNone(self.decided(self.comparison(2), self.counted(3)))      # both say 3: outside the rule
        self.assertIn("disagree", glass["verdict"](self.comparison(2), self.counted(1))["text"])


class EnoughData(unittest.TestCase):
    def run_of(self, count, seconds, delay=80.0):
        times = np.linspace(0.0, seconds * 1000.0, count)
        return dict(delays_ms=np.full(count, delay), times_ms=times, halfway_delays_ms=np.full(count, delay))

    def test_a_handful_of_frames_decides_nothing(self):
        full = self.run_of(1400, 30.0)
        for count, seconds in ((1, 0.0), (3, 0.05), (40, 0.9), (400, 2.0), (100, 30.0)):
            result = glass["compare"](full, self.run_of(count, seconds, delay=96.7))
            self.assertIsNone(result["refreshes"], f"{count} frames in {seconds} s")
            self.assertIn("too little", result["undecided_because"])

    def test_a_whole_run_does(self):
        result = glass["compare"](self.run_of(1400, 30.0), self.run_of(1400, 30.0, delay=96.7))
        self.assertEqual(result["refreshes"], 1)
        self.assertEqual(result["pairs"], [1400, 1400])


class RefreshPhase(unittest.TestCase):
    """Both panels change only at their refresh instants, so a delay sits on a lattice that
    depends on the phase between the two grids. Between two runs that phase is not the same:
    the iPad's refresh is tens of ppm off nominal and the runs are a minute apart."""

    def test_another_ipad_refresh_phase_never_turns_one_refresh_into_another_number(self):
        latch = simulate(seed=5, label=3, seconds=DECIDING)
        reference = glass["analyze_series"](latch[0], {"mac": latch[1], "ipad": latch[2]})["segments"][0]
        decided = 0
        for phase in (7.7, 11.7, 1.2):
            for seed in (6, 9):
                av = simulate(seed=seed, label=1, seconds=DECIDING, extra_refreshes=1, ipad_panel=(60.0, phase, 5.0, 5.0))
                other = glass["analyze_series"](av[0], {"mac": av[1], "ipad": av[2]})["segments"][0]
                result = glass["compare"](reference, other)
                self.assertIn(result["refreshes"], (1, None), f"phase {phase}, seed {seed}: {result['difference_ms']:.1f} ms")
                self.assertLess(abs(result["difference_ms"] - REFRESH_MS), 6.0)
                decided += result["refreshes"] == 1
        self.assertGreaterEqual(decided, 3, "most phases still decide")


class Pairing(unittest.TestCase):
    def test_counts_that_cannot_be_aligned_are_recognised(self):
        self.assertTrue(glass["plausible_pairing"](np.array([40.0, 55.0, 80.0, 61.0, 2500.0])))
        self.assertFalse(glass["plausible_pairing"](np.array([-4441.0, -4450.0, -4439.0, 60.0])))
        self.assertFalse(glass["plausible_pairing"](np.array([4491.0] * 20)))
        self.assertTrue(glass["plausible_pairing"](np.array([])), "nothing paired is not a wrong pairing")

    def test_a_mac_count_that_starts_a_turn_later_is_aligned_where_both_are_seen(self):
        # The iPad's copy was read from step 0; the Mac's kept chain begins at step 300, which its
        # own modulo-256 count calls 44. The true delay is 50 ms.
        step_ms = 1000.0 / 57.0
        ipad = [(index * step_ms + 50.0, index, True) for index in range(0, 700)]
        mac = [((300 + index) * step_ms, 44 + index, True) for index in range(0, 400)]
        paired = glass["pair_delays"](mac, ipad)
        self.assertGreater(len(paired["delays_ms"]), 350)
        self.assertAlmostEqual(float(np.median(paired["delays_ms"])), 50.0, delta=0.01)
        # And the ordinary case, both from the start.
        paired = glass["pair_delays"]([(index * step_ms, index, True) for index in range(700)], ipad)
        self.assertAlmostEqual(float(np.median(paired["delays_ms"])), 50.0, delta=0.01)


class Summary(unittest.TestCase):
    def test_summary_gives_centre_spread_and_an_interval(self):
        values = np.concatenate([np.full(300, 50.0), np.full(100, 66.0), np.full(10, 150.0)])
        summary = glass["summarize"](values, np.arange(len(values)) * 20.0)
        self.assertEqual(summary["count"], 410)
        self.assertEqual(summary["median_ms"], 50.0)
        self.assertEqual(summary["p95_ms"], 66.0)
        low, high = summary["median_interval_ms"]
        self.assertLessEqual(low, 50.0)
        self.assertGreaterEqual(high, 50.0)

    def test_summary_of_nothing_is_empty(self):
        self.assertEqual(glass["summarize"](np.array([]), np.array([]))["count"], 0)


class LastUpdate(unittest.TestCase):
    """A capture stall leaves the iPad one step behind the Mac for as long as the screen is still."""

    def test_a_delivered_last_step_is_reported_as_shown(self):
        times, mac, ipad, truth = simulate()
        segment = glass["analyze_series"](times, {"mac": mac, "ipad": ipad})["segments"][0]
        self.assertEqual(segment["final_mac_step"], truth["mac_steps"])
        self.assertEqual(segment["final_ipad_step"], truth["mac_steps"])

    def test_the_report_calls_it_withheld_only_once_the_scroll_had_ended(self):
        run = dict(final_mac_step=100, final_ipad_step=99, end_s=20.0, mac_last_change_s=19.2)
        self.assertTrue(glass["last_update_withheld"](run))
        self.assertFalse(glass["last_update_withheld"](dict(run, mac_last_change_s=19.9)), "the scroll was still running")
        self.assertFalse(glass["last_update_withheld"](dict(run, final_ipad_step=100)))
        self.assertFalse(glass["last_update_withheld"](dict(run, final_ipad_step=None)))

    def test_a_withheld_last_step_is_reported(self):
        times, mac, ipad, truth = simulate(lose_last=True)
        segment = glass["analyze_series"](times, {"mac": mac, "ipad": ipad})["segments"][0]
        self.assertEqual(segment["final_mac_step"], truth["mac_steps"])
        self.assertLess(segment["final_ipad_step"], truth["mac_steps"])

    def test_every_change_of_both_panels_is_kept_for_later_study(self):
        times, mac, ipad, truth = simulate()
        segment = glass["analyze_series"](times, {"mac": mac, "ipad": ipad})["segments"][0]
        self.assertEqual(len(segment["mac_steps"]), len(segment["mac_times_ms"]))
        self.assertEqual(int(segment["mac_steps"][-1]), truth["mac_steps"])
        self.assertEqual(list(segment["ipad_steps"]), [int(step) for step in truth["ipad_steps"]])


class ClipTiming(unittest.TestCase):
    def test_slow_motion_export_is_refused(self):
        times, mac, ipad, _ = simulate()
        with self.assertRaisesRegex(ValueError, "not real time"):
            glass["analyze_series"](times * 8, {"mac": mac, "ipad": ipad})

    def test_scroll_rate_can_be_stated(self):
        times, mac, ipad, _ = simulate(hz=50.0)
        with self.assertRaisesRegex(ValueError, "not real time"):
            glass["analyze_series"](times, {"mac": mac, "ipad": ipad})
        segment = glass["analyze_series"](times, {"mac": mac, "ipad": ipad}, scroll_hz=50.0)["segments"][0]
        self.assertGreater(len(segment["steps"]), 100)


class RealInputPace(unittest.TestCase):
    """A real-time clip of a real run: the Mac's steps arrive irregularly, and the clip is still real time.

    On a 120 Hz Mac panel, jitter turns the 57 Hz cadence into short and long intervals. The
    Host's traces of 25 Nov hold this jitter, in the outage phase input waits and then arrives in a
    burst, and on 23 Nov input paused for 0.36-0.94 s without catching up. Clips slowed down, as a
    whole or in part, must still be refused.
    """

    def run_segment(self, scroll_hz=None, **settings):
        times, mac, ipad, truth = simulate(**settings)
        (segment,) = glass["analyze_series"](times, {"mac": mac, "ipad": ipad}, scroll_hz)["segments"]
        return segment, truth

    def assert_refused(self, times, mac, ipad, scroll_hz=None):
        with self.assertRaisesRegex(ValueError, "not real time"):
            glass["analyze_series"](times, {"mac": mac, "ipad": ipad}, scroll_hz)

    def test_jittered_input_is_still_real_time(self):
        segment, _ = self.run_segment(input_jitter_ms=3.0)
        self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_input_held_back_by_the_outage_is_still_real_time(self):
        segment, _ = self.run_segment(input_jitter_ms=2.0, uplink_outage=True)
        self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_input_that_paused_without_catching_up_is_still_real_time(self):
        # Over the whole chain the count reads about 79 % of the cadence.
        for jitter in (1.5, 2.0, 3.0):
            with self.subTest(input_jitter_ms=jitter):
                segment, _ = self.run_segment(input_jitter_ms=jitter, input_pauses=[(2.0, 0.9)])
                self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_a_long_run_with_two_short_input_pauses_is_still_real_time(self):
        # The pair of 23 Nov in a 30 s scroll: over the whole chain the count reads about 95.5 %.
        segment, _ = self.run_segment(seconds=31.6, input_jitter_ms=2.0, input_pauses=[(10.0, 0.36), (20.0, 0.94)])
        self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_input_that_stopped_for_longer_than_it_moved_is_still_real_time(self):
        # 2.6 s of a 4.4 s scroll without input: the steps that remain still come at the cadence.
        segment, _ = self.run_segment(input_jitter_ms=2.0, input_pauses=[(1.5, 2.6)])
        self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_a_sixty_hz_run_with_a_pause_is_real_time_at_any_mac_refresh_phase(self):
        for phase in (2.1, 4.0, 5.0):
            with self.subTest(mac_phase_ms=phase):
                segment, _ = self.run_segment(hz=60.0, mac_panel=(120.0, phase, 5.0, 5.0), input_pauses=[(2.0, 0.9)])
                self.assertAlmostEqual(segment["scroll_hz"], 60.0, delta=60.0 * 0.02)

    def test_the_outage_with_lost_input_is_still_real_time(self):
        # Held input is shown in bursts that can span two refreshes; with lost input the plain count reads low.
        segment, _ = self.run_segment(seconds=31.6, input_jitter_ms=2.0, uplink_outage=True,
                                      input_pauses=[(10.0, 0.36), (20.0, 0.94)])
        self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_input_lost_from_inside_an_outage_hold_is_still_real_time(self):
        # A pause that begins while the outage holds input back leaves the hold before it with one step.
        for seed in (1, 2):
            with self.subTest(seed=seed):
                segment, _ = self.run_segment(seed=seed, scroll_hz=57.0, input_jitter_ms=1.5, uplink_outage=True,
                                              input_pauses=[(1.2, 0.36), (3.3, 0.94)])
                self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_a_long_stall_caught_up_over_several_refreshes_with_lost_input_is_still_real_time(self):
        # The stall is left out as a pause; the rest of its burst, shown by later refreshes, must go with it.
        for stall in (0.3, 1.0):
            with self.subTest(stall_s=stall):
                segment, _ = self.run_segment(scroll_hz=57.0, input_jitter_ms=2.0, input_stalls=[(1.5, stall)],
                                              input_pauses=[(3.5, 0.9)])
                self.assertAlmostEqual(segment["scroll_hz"], 57.0, delta=57.0 * 0.02)

    def test_slowed_clips_are_refused(self):
        # At half speed the one-refresh steps of a 120 Hz Mac, 8.3 ms apart, are 16.7 ms apart, as at 60 per second.
        variants = (dict(), dict(input_jitter_ms=3.0), dict(input_jitter_ms=2.0, uplink_outage=True),
                    dict(input_pauses=[(2.0, 0.9)]))
        for settings in variants:
            times, mac, ipad, _ = simulate(**settings)
            for scale in (1.25, 1.33, 1.5, 2.0, 3.0, 4.0, 0.5):
                with self.subTest(scale=scale, **settings):
                    self.assert_refused(times * scale, mac, ipad)

    def test_a_clip_with_one_second_at_half_speed_is_refused(self):
        # One second of a 4.4 s scroll slowed down, as the middle of a slow-motion export is.
        times, mac, ipad, _ = simulate()
        start, end = 2.0, 3.0
        warped = np.where(times < start, times, np.where(times < end, start + 2 * (times - start), times + (end - start)))
        self.assert_refused(warped, mac, ipad)

    def test_compressed_timestamps_with_a_pause_are_refused_at_the_runs_cadence(self):
        # Lost input lowers the plain count by as much as the compression raises it.
        times, mac, ipad, _ = simulate(input_pauses=[(2.0, 0.9)])
        self.assert_refused(times * 0.75, mac, ipad, scroll_hz=57.0)
        times, mac, ipad, _ = simulate(input_pauses=[(2.0, 0.36)])
        self.assert_refused(times * 0.9, mac, ipad, scroll_hz=57.0)
        times, mac, ipad, _ = simulate(seconds=31.6, input_jitter_ms=2.0, input_pauses=[(10.0, 0.36), (20.0, 0.94)])
        self.assert_refused(times * 0.95, mac, ipad, scroll_hz=57.0)

    def test_transitions_are_still_timed_when_the_outage_holds_back_input(self):
        segment, truth = self.run_segment(input_jitter_ms=2.0, uplink_outage=True)
        error = errors(segment, truth)
        self.assertGreaterEqual(len(segment["steps"]), 0.97 * len(truth["delays"]))
        self.assertLess(np.percentile(np.abs(error), 95), 2.0)
        self.assertAlmostEqual(float(np.median(segment["delays_ms"])), np.median(list(truth["delays"].values())), delta=1.0)


class RunListCadence(unittest.TestCase):
    def cadence(self, listing):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "runs.json"
            path.write_text(json.dumps(listing))
            return glass["run_list_cadence"](path)

    def test_the_host_spec_gives_the_cadence(self):
        self.assertEqual(self.cadence(dict(version=1, host="quality=native preset=120 hz=57", runs=[])), 57.0)

    def test_without_a_stated_cadence_there_is_none(self):
        self.assertIsNone(self.cadence(dict(version=1, runs=[])))
        self.assertIsNone(self.cadence(dict(version=1, host="quality=native hz=fast", runs=[])))
        self.assertIsNone(self.cadence(dict(version=1, host="quality=native hz=\u0665\u0667", runs=[])))

    def test_a_malformed_cadence_is_refused(self):
        for listing in ([], dict(version=1, host=["hz=57"], runs=[]), dict(version=1, host="hz=0", runs=[]),
                        dict(version=1, host="hz=57 hz=60", runs=[])):
            with self.subTest(listing=listing):
                with self.assertRaises(ValueError):
                    self.cadence(listing)

    def test_a_run_list_that_is_not_an_object_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "runs.json"
            path.write_text("[]")
            with self.assertRaises(ValueError):
                glass["load_run_records"](path)


class SeveralRuns(unittest.TestCase):
    """One continuous clip that covers two runs, with the marker gone in between."""

    @classmethod
    def setUpClass(cls):
        first = simulate(seed=5, extra_refreshes=0, label=3)
        second = simulate(seed=6, extra_refreshes=1, label=1)
        gap = int(3.0 * 240)
        hidden = np.full((gap, 16), np.nan)
        step = 1.0 / 240
        middle = first[0][-1] + step * np.arange(1, gap + 1)
        cls.times = np.concatenate([first[0], middle, middle[-1] + step + second[0]])
        cls.mac = np.vstack([first[1], hidden, second[1]])
        cls.ipad = np.vstack([first[2], hidden, second[2]])
        cls.truths = (first[3], second[3])
        cls.result = glass["analyze_series"](cls.times, {"mac": cls.mac, "ipad": cls.ipad})

    def test_each_run_is_a_segment_with_its_own_label(self):
        self.assertEqual([segment["label"] for segment in self.result["segments"]], [3, 1])

    def test_each_run_is_timed_against_its_own_truth(self):
        for segment, truth in zip(self.result["segments"], self.truths):
            self.assertEqual(len(segment["steps"]), len(truth["delays"]))
            self.assertLess(abs(float(np.median(errors(segment, truth)))), 1.0)

    def test_segments_carry_their_place_in_the_clip(self):
        first, second = self.result["segments"]
        self.assertLess(first["end_s"], second["start_s"])
        self.assertAlmostEqual(second["start_s"] - first["end_s"], 3.0, delta=0.2)

    def test_a_still_marker_is_not_a_run(self):
        still = np.vstack([self.mac[:100]] * 20)
        times = np.arange(len(still)) / 240.0
        self.assertEqual(glass["analyze_series"](times, {"mac": still, "ipad": still})["segments"], [])


def camera_view(copies, size=(720, 1280), blur=1.0, noise=2.0, seed=3, background=70):
    """Place marker drawings into one camera frame. copies: (marker image, four corner points)."""
    import cv2
    frame = np.full(size, float(background))
    for image, corners in copies:
        height, width = image.shape
        source = np.float32([[0, 0], [width, 0], [width, height], [0, height]])
        warp = cv2.getPerspectiveTransform(source, np.float32(corners))
        placed = cv2.warpPerspective(image.astype(np.float32), warp, (size[1], size[0]), flags=cv2.INTER_AREA)
        inside = cv2.warpPerspective(np.ones_like(image, np.float32), warp, (size[1], size[0]))
        frame = frame * (1 - inside) + placed * inside
    if blur:
        frame = cv2.GaussianBlur(frame, (0, 0), blur)
    frame = frame + np.random.default_rng(seed).normal(0, noise, frame.shape)
    return np.clip(frame, 0, 255).astype(np.uint8)


def quad(left, top, width, skew=0.0):
    """Corner points of a marker drawn width pixels wide; skew tilts it like a screen seen from the side."""
    height = width * (8.5 / 4.5)
    return [[left, top], [left + width, top + skew * width], [left + width, top + height], [left, top + height - skew * width]]


class MarkerInAFrame(unittest.TestCase):
    def read(self, frame):
        copies = glass["find_copies"](frame)
        return [glass["normalise"](np.array([glass["read_cells"](frame, copy)]))[0] for copy in copies]

    def test_two_copies_are_found_and_read_left_to_right(self):
        mac = glass["render_marker"](glass["cell_states"](step=37, label=5), 40)
        ipad = glass["render_marker"](glass["cell_states"](step=33, label=5), 40)
        frame = camera_view([(mac, quad(120, 90, 250, 0.06)), (ipad, quad(820, 150, 190, -0.04))])
        left, right = self.read(frame)
        self.assertEqual(list((left > 0.5).astype(int)), glass["cell_states"](step=37, label=5))
        self.assertEqual(list((right > 0.5).astype(int)), glass["cell_states"](step=33, label=5))

    def test_a_small_soft_copy_is_still_read(self):
        # About what an iPad marker looks like in a wide 720p shot: 18 pixels per module.
        ipad = glass["render_marker"](glass["cell_states"](step=200, label=1), 40)
        frame = camera_view([(ipad, quad(600, 300, 4.5 * 18))], blur=1.2, noise=3.0)
        (levels,) = self.read(frame)
        self.assertEqual(list((levels > 0.5).astype(int)), glass["cell_states"](step=200, label=1))

    def test_grey_levels_survive_the_camera(self):
        values = [1, 0.25, 0.75, 0] + [0.1 * index for index in range(8)] + [0, 0.5, 1.0, 1]
        frame = camera_view([(glass["render_marker"](values, 40), quad(300, 100, 260, 0.05))])
        (levels,) = self.read(frame)
        np.testing.assert_allclose(levels, values, atol=0.04)

    def test_a_frame_without_the_marker_has_no_copies(self):
        self.assertEqual(glass["find_copies"](camera_view([])), [])

    def test_a_covered_marker_is_not_read_as_data(self):
        # References that disagree mean something is in front of the marker (a hand, a reflection).
        raw = np.array([[200, 50, 50, 40, 60, 60, 60, 60, 60, 60, 60, 60, 45, 50, 50, 90.0]])
        self.assertTrue(np.isnan(glass["normalise"](raw)).all())


def write_clip(path, parts, rate=240, size=(720, 1280), module=26):
    """Encode simulated footage. parts: (mac raw, ipad raw) arrays per frame, or a frame count
    for a stretch with no marker on either screen. rate is what the file claims per second."""
    import cv2
    height, width = size
    places = (quad(150, 110, 4.5 * module, 0.05), quad(820, 170, 4.5 * (module - 6), -0.04))
    empty = glass["render_marker"]([0] * 16, 40)
    pad = int(round(glass["MARKER_MARGIN"] * 40))

    def placed(image, corners):
        source = np.float32([[0, 0], [image.shape[1], 0], [image.shape[1], image.shape[0]], [0, image.shape[0]]])
        warp = cv2.getPerspectiveTransform(source, np.float32(corners))
        return cv2.GaussianBlur(cv2.warpPerspective(image.astype(np.float32), warp, (width, height),
                                                    flags=cv2.INTER_AREA), (0, 0), 0.9)

    background = np.full(size, 70.0, np.float32)
    still, cells = background.copy(), []
    for corners in places:
        cover = placed(np.ones_like(empty, np.float32), corners)
        still = still * (1 - cover) + placed(empty, corners)
        weights = []
        for index in range(16):
            column, row = index % 4, 2 + index // 4
            only = np.zeros_like(empty, np.float32)
            only[pad + int(round((row + 0.1) * 40)):pad + int(round((row + 0.9) * 40)),
                 pad + int(round((column + 0.1) * 40)):pad + int(round((column + 0.9) * 40))] = 1
            weight = placed(only, corners)
            rows, columns = np.nonzero(weight > 1e-4)
            box = (slice(rows.min(), rows.max() + 1), slice(columns.min(), columns.max() + 1))
            weights.append((box, weight[box].copy()))
        cells.append(weights)
    generator = np.random.default_rng(11)
    grain = [generator.normal(0, 2.0, size).astype(np.float32) for _ in range(6)]
    encoder = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{width}x{height}",
         "-r", str(rate), "-i", "-", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "14",
         "-pix_fmt", "yuv420p", str(path)], stdin=subprocess.PIPE)
    count = 0
    for part in parts:
        frames = part if isinstance(part, int) else len(part[0])
        for index in range(frames):
            if isinstance(part, int):
                frame = background + grain[count % 6]
            else:
                frame = still.copy()
                for weights, raw in zip(cells, part):
                    for (box, weight), value in zip(weights, raw[index]):
                        frame[box] += weight * value
                frame += grain[count % 6]
            encoder.stdin.write(np.clip(frame, 0, 255).astype(np.uint8).tobytes())
            count += 1
    encoder.stdin.close()
    if encoder.wait() != 0:
        raise RuntimeError("ffmpeg could not encode the synthetic clip")


@unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg is needed to encode the synthetic clips")
class WholeClip(unittest.TestCase):
    """Encoded files through the command line, as the owner's clips will go."""

    @classmethod
    def setUpClass(cls):
        cls.folder = Path(tempfile.mkdtemp(prefix="glass-video-test."))
        # Late latch (label 3), then the same link with every frame one refresh later (label 1, AV).
        # The file holds evenly spaced frames, so the simulated camera is an exact 240 fps one.
        settings = dict(HARD, drop_fraction=0.0, camera_fps=240.0)
        cls.runs = [simulate(seed=5, extra_refreshes=extra, label=label, seconds=DECIDING, **settings)
                    for extra, label in ((0, 3), (1, 1))]
        parts = [(cls.runs[0][1], cls.runs[0][2]), 600, (cls.runs[1][1], cls.runs[1][2])]
        cls.clip = cls.folder / "two-runs.mov"
        write_clip(cls.clip, parts)
        # The Viewer's records of both runs, as the collector archives them. In this AV run the
        # flag flips two refreshes before the light, matching the one-refresh delay against Metal.
        starts = (0.0, (len(cls.runs[0][0]) + 600) / 240.0 * 1000.0)
        entries = []
        for (label, flag), run, start in zip(((3, None), (1, 2)), cls.runs, starts):
            archive = cls.folder / f"archive-{label}"
            archive.mkdir()
            records = viewer_traces(run[3], shift_ms=start - 1.3, flag_refreshes=flag)
            (archive / "scroll-display-trace.json").write_text(json.dumps(records["display"]))
            if records["reads"]:
                (archive / "av-display-reads.json").write_text(json.dumps(records["reads"]))
            entries.append(dict(label=label, name=f"run-{label}", archive=archive.name, status=0))
        cls.record = cls.folder / "runs.json"
        cls.record.write_text(json.dumps(dict(version=1, runs=entries)))
        cls.slow = cls.folder / "slow-motion.mov"
        write_clip(cls.slow, parts[:1], rate=30)
        cls.blank = cls.folder / "no-marker.mov"
        write_clip(cls.blank, [480])
        # Filmed in an ordinary 60 fps video mode: real time, but one camera frame per iPad refresh.
        cls.ordinary = cls.folder / "ordinary-60.mov"
        ordinary = simulate(seed=5, label=3, camera_fps=60.0)
        write_clip(cls.ordinary, [(ordinary[1], ordinary[2])], rate=60)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.folder)

    def run_tool(self, *arguments):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = glass["main"]([str(argument) for argument in arguments])
        return status, out.getvalue(), err.getvalue()

    def test_two_runs_in_one_clip_are_compared(self):
        report_path = self.folder / "report.json"
        status, out, err = self.run_tool(self.clip, "--json", report_path)
        self.assertEqual(status, 0, err)
        report = json.loads(report_path.read_text())
        self.assertEqual([run["label"] for run in report["runs"]], [3, 1])
        for run, (_, _, _, truth) in zip(report["runs"], self.runs):
            self.assertEqual(run["delay"]["count"], len(truth["delays"]))
            self.assertLess(abs(run["delay"]["median_ms"] - np.median(list(truth["delays"].values()))), 5.0)
        (comparison,) = report["comparisons"]
        self.assertEqual((comparison["reference_label"], comparison["label"]), (3, 1))
        self.assertAlmostEqual(comparison["difference_ms"], REFRESH_MS, delta=1.5)
        self.assertEqual(comparison["refreshes"], 1)
        # The clip alone gives no verdict: it needs the Viewer's records as the second measurement.
        self.assertIsNone(report["verdict"]["flag_to_glass_refreshes"])
        self.assertIn("Not decided", out)
        self.assertIn("--runs", out)

    def test_viewer_records_give_the_refresh_count_directly(self):
        report_path = self.folder / "counted.json"
        status, out, err = self.run_tool(self.clip, "--runs", self.record, "--json", report_path)
        self.assertEqual(status, 0, err)
        report = json.loads(report_path.read_text())
        self.assertEqual(report["flag_to_glass"]["refreshes"], 2)
        self.assertAlmostEqual(report["flag_to_glass"]["refreshes_median"], 2.0, delta=0.15)
        self.assertEqual(report["verdict"]["flag_to_glass_refreshes"], 2)
        self.assertIn("2 refreshes", out)

    def test_disagreeing_methods_give_no_verdict(self):
        # Records that claim the flag is the glass, against a clip in which AV is a refresh late.
        other = self.folder / "archive-1-zero"
        other.mkdir()
        start = (len(self.runs[0][0]) + 600) / 240.0 * 1000.0
        records = viewer_traces(self.runs[1][3], shift_ms=start - 1.3, flag_refreshes=0)
        (other / "scroll-display-trace.json").write_text(json.dumps(records["display"]))
        (other / "av-display-reads.json").write_text(json.dumps(records["reads"]))
        record = self.folder / "runs-zero.json"
        record.write_text(json.dumps(dict(version=1, runs=[
            dict(label=3, name="run-3", archive="archive-3", status=0),
            dict(label=1, name="run-1", archive=other.name, status=0)])))
        report_path = self.folder / "disagree.json"
        status, out, err = self.run_tool(self.clip, "--runs", record, "--json", report_path)
        self.assertEqual(status, 0, err)
        report = json.loads(report_path.read_text())
        self.assertEqual(report["flag_to_glass"]["refreshes"], 0)
        self.assertIsNone(report["verdict"]["flag_to_glass_refreshes"])
        self.assertIn("disagree", out)

    def test_the_run_lists_cadence_is_the_target(self):
        # The runner writes its Host spec with the cadence into the run list: a 57 Hz clip is no 60 Hz run.
        listing = json.loads(self.record.read_text())
        listing["host"] = "quality=native preset=120 realtime=default expectrt=0 hz=60"
        record = self.folder / "runs-60.json"
        record.write_text(json.dumps(listing))
        status, _, err = self.run_tool(self.clip, "--runs", record)
        self.assertNotEqual(status, 0)
        self.assertIn("not 60.0", err)

    def test_a_stated_scroll_rate_wins_over_the_run_list(self):
        listing = json.loads(self.record.read_text())
        listing["host"] = "quality=native preset=120 realtime=default expectrt=0 hz=60"
        record = self.folder / "runs-60-stated.json"
        record.write_text(json.dumps(listing))
        status, _, err = self.run_tool(self.clip, "--runs", record, "--scroll-hz", "57")
        self.assertEqual(status, 0, err)

    def test_slow_motion_export_is_refused_with_advice(self):
        status, _, err = self.run_tool(self.slow)
        self.assertNotEqual(status, 0)
        self.assertIn("not real time", err)
        self.assertIn("--frame-rate", err)

    def test_frame_rate_can_be_stated_for_a_slow_motion_export(self):
        report_path = self.folder / "slow.json"
        status, _, err = self.run_tool(self.slow, "--frame-rate", "240", "--json", report_path)
        self.assertEqual(status, 0, err)
        (run,) = json.loads(report_path.read_text())["runs"]
        self.assertEqual(run["delay"]["count"], len(self.runs[0][3]["delays"]))

    def test_an_ordinary_frame_rate_is_refused(self):
        status, out, err = self.run_tool(self.ordinary)
        self.assertNotEqual(status, 0)
        self.assertIn("frames per second", err)
        self.assertIn("240", err)
        self.assertNotIn("Verdict", out)

    def test_clip_without_the_marker_says_what_is_missing(self):
        status, _, err = self.run_tool(self.blank)
        self.assertNotEqual(status, 0)
        self.assertIn("marker", err)


def ipad_clock(true_ms):
    """iPad uptime in nanoseconds for a time on the camera's clock: three days ahead, 35 ppm fast."""
    return int(round((true_ms * (1 + 35e-6) + 3 * 86_400_000.0) * 1e6))


def viewer_traces(truth, shift_ms=0.0, flag_refreshes=None, seed=0, second_read_ms=8.0):
    """What the Viewer would record for one simulated run, on the iPad's own clock.

    Without flag_refreshes this is a Metal run: one display-trace row per shown step, holding the
    presented time (the refresh at which the panel started to change).
    With it this is an AV run, modelled on what the display-read log showed on the iPad: the
    displayed-buffer flag flips at a refresh instant, that many refreshes before the panel
    changes; the display-link tick reads the flag 3.5 ms before the refresh it reports, and
    again second_read_ms later; a frame is enqueued 1-15 ms before its flag flips.
    """
    times, steps, period = truth["ipad_times"] + shift_ms, truth["ipad_steps"], truth["ipad_period"]
    if flag_refreshes is None:
        rows = [dict(markerOrdinal=int(step), observedNs=ipad_clock(when)) for when, step in zip(times, steps)]
        return dict(display=dict(version=1, observations=rows), reads=None)
    generator = np.random.default_rng(seed)
    flips = times - flag_refreshes * period
    first_tick = math.floor((flips[0] - truth["ipad_phase"] - shift_ms) / period) - 3
    last_tick = math.ceil((flips[-1] - truth["ipad_phase"] - shift_ms) / period) + 4
    ticks, rows, seen = [], [], 0
    for tick in range(first_tick, last_tick):
        refresh = truth["ipad_phase"] + shift_ms + tick * period
        early = refresh - 3.5 + generator.normal(0, 0.15)
        late = early + second_read_ms + abs(generator.normal(0, 0.4))
        first = int(np.searchsorted(flips, early + 1e-6, side="right"))
        second = int(np.searchsorted(flips, late + 1e-6, side="right"))
        ticks.append([tick - first_tick + 1, ipad_clock(refresh), ipad_clock(refresh + period),
                      ipad_clock(early), first, ipad_clock(late), second])
        if first > seen:
            seen = first
            rows.append(dict(markerOrdinal=int(steps[first - 1]), observedNs=ipad_clock(early + 0.02)))
    queued = flips - generator.uniform(1.0, 15.0, len(times))
    enqueues = [[index + 1, ipad_clock(when - 2.0), ipad_clock(when)] for index, when in enumerate(queued)]
    reads = dict(version=1, secondReadDelayMs=int(second_read_ms), omittedTicks=0, omittedEnqueues=0,
                 ticks=ticks, enqueues=enqueues)
    return dict(display=dict(version=1, observations=rows), reads=reads)


class FlagToGlass(unittest.TestCase):
    """One clip holds a Metal run and an AV run; the Metal run ties the camera's clock to the iPad's."""

    def measure(self, flag_refreshes, extra_refreshes=0):
        metal = simulate(seed=5, label=3, seconds=DECIDING, **HARD)
        av = simulate(seed=6, label=1, seconds=DECIDING, extra_refreshes=extra_refreshes, **HARD)
        gap = int(3.0 * 240)
        step = 1.0 / 240
        middle = metal[0][-1] + step * np.arange(1, gap + 1)
        shift = middle[-1] + step
        times = np.concatenate([metal[0], middle, shift + av[0]])
        hidden = np.full((gap, 16), np.nan)
        series = {"mac": np.vstack([metal[1], hidden, av[1]]), "ipad": np.vstack([metal[2], hidden, av[2]])}
        segments = glass["analyze_series"](times, series)["segments"]
        traces = {3: viewer_traces(metal[3]),
                  1: viewer_traces(av[3], shift_ms=shift * 1000.0, flag_refreshes=flag_refreshes)}
        return glass["flag_to_glass"](segments, traces), av[3]

    def test_counts_the_refreshes_between_flag_and_glass(self):
        for refreshes in (0, 1, 2):
            result, _ = self.measure(refreshes)
            self.assertEqual(result["refreshes"], refreshes)
            self.assertAlmostEqual(result["refreshes_median"], refreshes, delta=0.15)

    def test_does_not_depend_on_how_late_the_frames_arrive(self):
        result, _ = self.measure(1, extra_refreshes=1)
        self.assertEqual(result["refreshes"], 1)

    def test_reports_how_well_the_metal_run_ties_the_clocks(self):
        result, _ = self.measure(1)
        self.assertGreaterEqual(result["bridge"]["pairs"], 150)
        self.assertLess(result["bridge"]["residual_p95_ms"], 1.5)
        # The simulated iPad clock runs 35 ppm fast. Over these nine seconds the fit must find that
        # rate to within 30 ppm: a bridge that ignored the rate, or had its sign wrong, would not.
        self.assertAlmostEqual(result["bridge"]["rate_ppm"], 35.0, delta=30.0)

    def test_reports_which_read_saw_each_flag_first_and_the_wait_after_enqueue(self):
        result, truth = self.measure(1)
        self.assertGreaterEqual(result["frames"], 0.9 * len(truth["ipad_steps"]))
        # The second read comes 4.5 ms after the refresh at which the flag flipped, the tick's own
        # read 3.5 ms before it: the second read is the first to see every new frame.
        self.assertGreater(result["seen_by_second_read"], 0.97)
        # Enqueued 1-15 ms before the flag's refresh, on glass one refresh after it.
        self.assertAlmostEqual(result["enqueue_to_glass_median_ms"], 8.0 + 1000.0 / 60.0, delta=2.5)

    def test_an_early_second_read_gives_the_same_count(self):
        # A second read 2 ms after the tick still precedes the refresh, so only the next tick sees
        # the new frame; the refresh at which the flag flipped is the one before that tick's read.
        metal = simulate(seed=5, label=3, seconds=DECIDING)
        av = simulate(seed=6, label=1, seconds=DECIDING)
        gap = int(3.0 * 240)
        middle = metal[0][-1] + np.arange(1, gap + 1) / 240
        shift = middle[-1] + 1.0 / 240
        hidden = np.full((gap, 16), np.nan)
        series = {"mac": np.vstack([metal[1], hidden, av[1]]), "ipad": np.vstack([metal[2], hidden, av[2]])}
        segments = glass["analyze_series"](np.concatenate([metal[0], middle, shift + av[0]]), series)["segments"]
        for refreshes in (0, 1, 2):
            traces = {3: viewer_traces(metal[3]),
                      1: viewer_traces(av[3], shift_ms=shift * 1000.0, flag_refreshes=refreshes, second_read_ms=2.0)}
            result = glass["flag_to_glass"](segments, traces)
            self.assertEqual(result["refreshes"], refreshes)
            self.assertLess(result["seen_by_second_read"], 0.1)

    def test_long_runs_are_matched_on_the_right_turn_of_the_step_counter(self):
        # More than 256 steps: a wrong turn of the counter still falls on the refresh grid and
        # must not be mistaken for a tight fit.
        metal = simulate(seed=5, label=3, seconds=14.0)
        av = simulate(seed=6, label=1, seconds=14.0)
        gap = int(3.0 * 240)
        middle = metal[0][-1] + np.arange(1, gap + 1) / 240
        shift = middle[-1] + 1.0 / 240
        hidden = np.full((gap, 16), np.nan)
        series = {"mac": np.vstack([metal[1], hidden, av[1]]), "ipad": np.vstack([metal[2], hidden, av[2]])}
        segments = glass["analyze_series"](np.concatenate([metal[0], middle, shift + av[0]]), series)["segments"]
        traces = {3: viewer_traces(metal[3]), 1: viewer_traces(av[3], shift_ms=shift * 1000.0, flag_refreshes=1)}
        result = glass["flag_to_glass"](segments, traces)
        self.assertEqual(result["refreshes"], 1)
        self.assertGreaterEqual(result["bridge"]["pairs"], 0.95 * len(metal[3]["ipad_steps"]))
        self.assertGreaterEqual(result["frames"], 0.9 * len(av[3]["ipad_steps"]))

    def joined(self, runs, gap_s=3.0):
        """One clip from several simulated runs: its segments and each run's start in seconds."""
        step = 1.0 / 240
        times, mac, ipad, starts, cursor = [], [], [], [], 0.0
        for index, run in enumerate(runs):
            if index:
                gap = int(gap_s * 240)
                times.append(cursor + step * np.arange(1, gap + 1))
                mac.append(np.full((gap, 16), np.nan))
                ipad.append(np.full((gap, 16), np.nan))
                cursor = float(times[-1][-1]) + step
            starts.append(cursor)
            times.append(cursor + run[0])
            mac.append(run[1])
            ipad.append(run[2])
            cursor = float(times[-1][-1])
        series = {"mac": np.vstack(mac), "ipad": np.vstack(ipad)}
        return glass["analyze_series"](np.concatenate(times), series)["segments"], starts

    def test_a_repeated_trial_is_told_apart_by_its_own_label(self):
        # The runner gives a repeated trial its label plus four, so the clip's two AV stretches
        # carry labels 1 and 5 and only the validated one has records.
        latch, failed = simulate(seed=5, label=3, seconds=DECIDING), simulate(seed=7, label=1, seconds=DECIDING)
        again, arrival = simulate(seed=6, label=5, seconds=DECIDING), simulate(seed=8, label=2, seconds=DECIDING)
        segments, starts = self.joined([latch, failed, again, arrival])
        self.assertEqual([segment["label"] for segment in segments], [3, 1, 5, 2])
        self.assertEqual([glass["mode_of"](label) for label in (3, 1, 5, 2, 7, 6)], [3, 1, 1, 2, 3, 2])
        traces = {3: viewer_traces(latch[3], shift_ms=starts[0] * 1000.0),
                  5: viewer_traces(again[3], shift_ms=starts[2] * 1000.0, flag_refreshes=1),
                  2: viewer_traces(arrival[3], shift_ms=starts[3] * 1000.0)}
        result = glass["flag_to_glass"](segments, traces)
        self.assertEqual(result["refreshes"], 1)
        self.assertLessEqual(result["frames"], len(again[3]["ipad_steps"]))
        self.assertGreaterEqual(result["frames"], 0.9 * len(again[3]["ipad_steps"]))

    def test_metal_runs_that_disagree_on_the_clock_do_not_tie_it(self):
        # One Metal trace 30 ms off, as when a stretch is matched with another attempt's records.
        latch, av, arrival = (simulate(seed=5, label=3, seconds=DECIDING), simulate(seed=6, label=1, seconds=DECIDING),
                              simulate(seed=8, label=2, seconds=DECIDING))
        segments, starts = self.joined([latch, av, arrival])
        traces = {3: viewer_traces(latch[3], shift_ms=starts[0] * 1000.0),
                  1: viewer_traces(av[3], shift_ms=starts[1] * 1000.0, flag_refreshes=1),
                  2: viewer_traces(arrival[3], shift_ms=starts[2] * 1000.0 + 30.0)}
        with self.assertRaisesRegex(ValueError, "do not agree on the iPad's clock"):
            glass["flag_to_glass"](segments, traces)
        traces[2] = viewer_traces(arrival[3], shift_ms=starts[2] * 1000.0)
        self.assertEqual(glass["flag_to_glass"](segments, traces)["refreshes"], 1)

    def test_an_av_run_from_another_time_is_not_counted(self):
        latch, av = simulate(seed=5, label=3, seconds=DECIDING), simulate(seed=6, label=1, seconds=DECIDING)
        segments, starts = self.joined([latch, av])
        traces = {3: viewer_traces(latch[3]), 1: viewer_traces(av[3], shift_ms=starts[1] * 1000.0 + 5_000.0, flag_refreshes=1)}
        with self.assertRaisesRegex(ValueError, "AV"):
            glass["flag_to_glass"](segments, traces)

    def test_a_few_av_frames_do_not_count(self):
        latch, av = simulate(seed=5, label=3, seconds=DECIDING), simulate(seed=6, label=1, seconds=DECIDING)
        segments, starts = self.joined([latch, av])
        short = dict(segments[1])
        short["ipad_steps"], short["ipad_times_ms"] = short["ipad_steps"][:40], short["ipad_times_ms"][:40]
        traces = {3: viewer_traces(latch[3]), 1: viewer_traces(av[3], shift_ms=starts[1] * 1000.0, flag_refreshes=1)}
        with self.assertRaisesRegex(ValueError, "[Tt]oo few"):
            glass["flag_to_glass"]([segments[0], short], traces)

    def test_a_run_seen_from_its_middle_is_put_on_the_right_turn(self):
        # The clip's counter starts at whatever the marker showed first; the trace counts from the run's start.
        latch = simulate(seed=5, label=3, first_step=600, seconds=DECIDING)
        av = simulate(seed=6, label=1, first_step=700, seconds=DECIDING)
        segments, starts = self.joined([latch, av])
        for segment, run in zip(segments, (latch, av)):
            self.assertLess(abs(float(np.median(errors(dict(segment, steps=segment["steps"]), shifted_truth(run[3], segment))))), 2.0)
        traces = {3: viewer_traces(latch[3]), 1: viewer_traces(av[3], shift_ms=starts[1] * 1000.0, flag_refreshes=1)}
        result = glass["flag_to_glass"](segments, traces)
        self.assertEqual(result["refreshes"], 1)
        self.assertGreaterEqual(result["bridge"]["pairs"], 0.9 * len(latch[3]["ipad_steps"]))

    def report_of(self, runs, traces_for, forced=False):
        segments, starts = self.joined(runs)
        for segment in segments:
            segment["clip"] = "clip.mov"
        clips = [dict(path="clip.mov", frames=1, duration_s=1.0, frame_rate=240.0, skipped_frame_share=0.0,
                      forced_frame_rate=forced)]
        return glass["build_report"](segments, clips, traces_for(starts))

    def test_a_run_the_runner_did_not_validate_is_left_out_of_everything(self):
        latch, failed = simulate(seed=5, label=3, seconds=DECIDING), simulate(seed=7, label=1, seconds=DECIDING, extra_refreshes=2)
        again = simulate(seed=6, label=5, seconds=DECIDING)
        report = self.report_of([latch, failed, again], lambda starts: {
            3: viewer_traces(latch[3], shift_ms=starts[0] * 1000.0),
            5: viewer_traces(again[3], shift_ms=starts[2] * 1000.0, flag_refreshes=1)})
        self.assertEqual([(run["label"], run["used"]) for run in report["runs"]], [(3, True), (1, False), (5, True)])
        (comparison,) = report["comparisons"]
        # Modes, not labels: Metal late latch against AV, the AV side from the repeat alone.
        self.assertEqual((comparison["reference_label"], comparison["label"], comparison["labels"]), (3, 1, [5]))
        self.assertEqual(comparison["refreshes"], 0)
        self.assertEqual(report["verdict"]["flag_to_glass_refreshes"], 1)

    def test_a_stated_frame_rate_gives_no_count_from_the_records(self):
        latch, av = simulate(seed=5, label=3, seconds=DECIDING), simulate(seed=6, label=1, seconds=DECIDING)
        report = self.report_of([latch, av], lambda starts: {
            3: viewer_traces(latch[3]), 1: viewer_traces(av[3], shift_ms=starts[1] * 1000.0, flag_refreshes=1)}, forced=True)
        self.assertIn("--frame-rate", report["flag_to_glass"]["problem"])
        self.assertIsNone(report["verdict"]["flag_to_glass_refreshes"])

    def test_needs_a_metal_run_in_the_same_clip(self):
        metal = simulate(seed=5, label=3)
        segments = glass["analyze_series"](metal[0], {"mac": metal[1], "ipad": metal[2]})["segments"]
        with self.assertRaisesRegex(ValueError, "AV run"):
            glass["flag_to_glass"](segments, {3: viewer_traces(metal[3])})


if __name__ == "__main__":
    unittest.main()

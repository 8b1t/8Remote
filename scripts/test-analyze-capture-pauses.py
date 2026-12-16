#!/usr/bin/env python3
"""Check the lost-last-update count on small invented traces. No device and no saved run is read."""
from pathlib import Path
import contextlib
import io
import json
import runpy
import tempfile
import unittest

pauses = runpy.run_path(str(Path(__file__).with_name("analyze-capture-pauses.py")))

STEP_US = 17_544  # one scroll step at 57 per second


def draws(count, pause_after=(), pause_us=100_000, start_us=1_000_000):
    """Fixture draws (step, microseconds): steady steps with a pause after the listed ones."""
    rows, when = [], start_us
    for step in range(1, count + 1):
        rows.append((step, when))
        when += pause_us if step in pause_after else STEP_US
    return rows


def confirmations(rows, late=(), missing=(), delay_us=9_000):
    """Capture time of the frame that first showed each step: 9 ms after its draw, or, for a
    late step, 9 ms after the next draw (the stream held the update back until then)."""
    shown = {}
    for index, (step, when) in enumerate(rows):
        if step in missing:
            continue
        if step in late and index + 1 < len(rows):
            shown[step] = rows[index + 1][1] + delay_us
        else:
            shown[step] = when + delay_us
    return shown


class Classification(unittest.TestCase):
    def test_only_draws_followed_by_a_pause_are_judged(self):
        rows = draws(40, pause_after={10, 20, 30})
        found = pauses["classify_pauses"](rows, confirmations(rows))
        self.assertEqual([row["step"] for row in found], [10, 20, 30])
        self.assertTrue(all(not row["lost"] for row in found))
        self.assertAlmostEqual(found[0]["pause_ms"], 100.0)
        self.assertAlmostEqual(found[0]["delay_ms"], 9.0)

    def test_an_update_first_captured_after_the_next_draw_is_lost(self):
        rows = draws(40, pause_after={10, 20, 30})
        found = pauses["classify_pauses"](rows, confirmations(rows, late={20}))
        self.assertEqual([row["lost"] for row in found], [False, True, False])
        self.assertAlmostEqual(found[1]["delay_ms"], 109.0)

    def test_a_capture_exactly_at_the_next_draw_counts_as_lost(self):
        rows = draws(12, pause_after={5})
        shown = confirmations(rows)
        shown[5] = rows[5][1]
        self.assertTrue(pauses["classify_pauses"](rows, shown)[0]["lost"])

    def test_the_pause_threshold_is_a_parameter(self):
        rows = draws(30, pause_after={10}, pause_us=45_000)
        self.assertEqual(pauses["classify_pauses"](rows, confirmations(rows)), [])
        self.assertEqual(len(pauses["classify_pauses"](rows, confirmations(rows), pause_ms=40.0)), 1)

    def test_a_step_the_viewer_never_confirmed_is_set_aside_not_counted(self):
        rows = draws(30, pause_after={10, 20})
        found = pauses["classify_pauses"](rows, confirmations(rows, missing={10}))
        self.assertEqual([row["step"] for row in found], [20])

    def test_the_last_draw_of_the_run_is_reported_separately(self):
        rows = draws(30, pause_after={10})
        self.assertEqual(pauses["final_step"](rows, confirmations(rows)), dict(step=30, shown=True))
        self.assertEqual(pauses["final_step"](rows, confirmations(rows, missing={30})), dict(step=30, shown=False))


class Totals(unittest.TestCase):
    def test_rate_comes_with_an_exact_interval(self):
        # Clopper-Pearson at 95 %, checked against an independent computation: a 90 % interval or
        # a Wilson interval would miss these values.
        result = pauses["rate"](lost=14, pauses=171)
        self.assertAlmostEqual(result["share"], 14 / 171)
        self.assertAlmostEqual(result["interval"][0], 0.0455, delta=0.0005)
        self.assertAlmostEqual(result["interval"][1], 0.1336, delta=0.0005)
        low, high = pauses["rate"](lost=9, pauses=290)["interval"]
        self.assertAlmostEqual(low, 0.0143, delta=0.0005)
        self.assertAlmostEqual(high, 0.0581, delta=0.0005)

    def test_zero_of_many_still_has_an_upper_bound(self):
        low, high = pauses["rate"](lost=0, pauses=170)["interval"]
        self.assertEqual(low, 0.0)
        self.assertAlmostEqual(high, 0.0215, delta=0.0005)

    def test_no_pauses_gives_no_rate(self):
        self.assertIsNone(pauses["rate"](lost=0, pauses=0)["share"])


class RunFolder(unittest.TestCase):
    """The same count read from files laid out like a guarded scroll run."""

    def write_run(self, root, name, late=(), missing=(), queue_depth=None, rows=None):
        rows = rows or draws(60, pause_after={10, 20, 30, 40, 50})
        run, archive = root / "runs" / name, root / "archives" / name
        run.mkdir(parents=True)
        archive.mkdir(parents=True)
        (run / "archive-path.txt").write_text(str(archive) + "\n")
        (run / "fixture-command-trace.json").write_text(json.dumps(dict(
            version=1, complete=True, finalPixels=rows[-1][0] * 3,
            drawn=[dict(pixels=step * 3, uptimeNs=when * 1000) for step, when in rows])))
        shown = confirmations(rows, late=late, missing=missing)
        (archive / "scroll-command-trace.json").write_text(json.dumps(dict(version=1, commands=[
            dict(ordinal=step, packetTimestampUs=when) for step, when in shown.items()])))
        (archive / "host-performance.json").write_text(json.dumps([dict(
            width=3024, height=1964, encoderRealTime=0, configuredCaptureIntervalSeconds=1 / 124, encoderDepth=2)]))
        if queue_depth:
            (run / "provenance.json").write_text(json.dumps(dict(captureQueueDepth=queue_depth)))
        return run

    def test_a_run_folder_is_summarised(self):
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", late={20, 40}, queue_depth=8)
            summary = pauses["analyze_run"](run)
        self.assertEqual((summary["pauses"], summary["lost"]), (5, 2))
        self.assertEqual(summary["capture_interval_fps"], 124)
        self.assertEqual(summary["queue_depth"], 8)
        self.assertTrue(summary["final_shown"])

    def test_pauses_in_seconds_where_the_host_replaced_frames_are_set_aside(self):
        # A frame the Host itself replaced before encoding is not the stream's loss. The Host
        # counts replacements per one-second sample; the frame trace places the samples in time.
        rows = draws(100, pause_after={20, 50, 80})
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", late={50, 80}, rows=rows)
            archive = Path((run / "archive-path.txt").read_text().strip())
            # One frame sent every 17.5 ms from the first draw on; quarter-second samples.
            first, last = rows[0][1], rows[-1][1] + 200_000
            sent = list(range(first, last, 17_500))
            (run / "host-frame-trace.json").write_text(json.dumps(dict(version=1, trace=dict(frames=[
                dict(timestampUs=when, capturedNs=when * 1000, localSendHandledNs=(when + 5_000) * 1000) for when in sent]))))
            samples = []
            for index in range(1, int((last - first) / 250_000) + 1):
                end = first + index * 250_000
                total = sum(1 for when in sent if when + 5_000 <= end)
                # The Host replaced frames in the sample that holds the draw of step 50.
                holds_step_50 = end - 250_000 <= rows[49][1] < end
                samples.append(dict(width=3024, height=1964, encoderRealTime=0, encoderDepth=2,
                                    configuredCaptureIntervalSeconds=1 / 124, elapsedSeconds=index * 0.25,
                                    sampleSeconds=0.25, totalSentFrames=total, rawReplacements=3 if holds_step_50 else 0))
            (archive / "host-performance.json").write_text(json.dumps(samples))
            summary = pauses["analyze_run"](run)
        self.assertEqual(summary["set_aside_for_host_replacement"], 1)
        self.assertEqual((summary["pauses"], summary["lost"]), (2, 1))
        self.assertEqual(summary["lost_steps"], [80])

    def test_samples_after_the_gesture_do_not_shift_the_host_clock(self):
        # A sample's sent count dates its end only when a frame was sent just before it. Seconds
        # with nothing sent would pull the estimate early, so the latest estimate is the one to use.
        rows = draws(100, pause_after={20, 50, 80})
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", late={50, 80}, rows=rows)
            archive = Path((run / "archive-path.txt").read_text().strip())
            first, last = rows[0][1], rows[-1][1] + 200_000
            sent = list(range(first, last, 17_500))
            (run / "host-frame-trace.json").write_text(json.dumps(dict(version=1, trace=dict(frames=[
                dict(timestampUs=when, capturedNs=when * 1000, localSendHandledNs=(when + 5_000) * 1000) for when in sent]))))
            samples = []
            still = 80                                      # twenty silent seconds after the gesture
            for index in range(1, int((last - first) / 250_000) + 1 + still):
                end = first + index * 250_000
                total = sum(1 for when in sent if when + 5_000 <= end)
                holds_step_50 = end - 250_000 <= rows[49][1] < end
                samples.append(dict(width=3024, height=1964, encoderRealTime=0, encoderDepth=2,
                                    configuredCaptureIntervalSeconds=1 / 124, elapsedSeconds=index * 0.25,
                                    sampleSeconds=0.25, totalSentFrames=total, rawReplacements=3 if holds_step_50 else 0))
            (archive / "host-performance.json").write_text(json.dumps(samples))
            summary = pauses["analyze_run"](run)
        self.assertEqual(summary["set_aside_for_host_replacement"], 1)
        self.assertEqual(summary["lost_steps"], [80])

    def test_without_a_frame_trace_nothing_is_set_aside_and_that_is_said(self):
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", late={20})
            summary = pauses["analyze_run"](run)
        self.assertIsNone(summary["set_aside_for_host_replacement"])
        self.assertEqual((summary["pauses"], summary["lost"]), (5, 1))

    def test_requests_are_matched_to_what_the_stream_did_next(self):
        # The Host's repair log lists each capture request: request and finish time (ns), outcome
        # (1 the stream was still silent when the picture came back, 2 failed, 3 superseded,
        # 4 rejected) and the scroll marker the picture showed, plus one. No picture is ever shown.
        rows = draws(100, pause_after={20, 50, 80, 95})
        times = dict(rows)
        kicked = times[20] + 51_000          # the request made the stream release step 20
        silent = times[50] + 55_000          # the stream stayed silent; step 50 came with the next draw
        spare = times[80] + 52_000           # the stream had already delivered step 80
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", rows=rows, late={50})
            archive = Path((run / "archive-path.txt").read_text().strip())
            shown = confirmations(rows, late={50})
            shown[20] = kicked + 29_000      # first shown by a stream frame made after the request
            (archive / "scroll-command-trace.json").write_text(json.dumps(dict(version=1, commands=[
                dict(ordinal=step, packetTimestampUs=when) for step, when in shown.items()])))
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=1, omitted=0, events=[
                [kicked * 1000 + 100, (kicked + 58_000) * 1000, 3, 20 * 3 + 1],
                [silent * 1000 + 400, (silent + 40_000) * 1000, 1, 50 * 3 + 1],
                [spare * 1000 + 700, (spare + 40_000) * 1000, 1, 80 * 3 + 1],
                # Step 95 had been delivered; a frame of the next draw arrived before this picture.
                [(times[95] + 53_000) * 1000, (times[95] + 110_000) * 1000, 3, 0]])))
            summary = pauses["analyze_run"](run)
        self.assertEqual(summary["repairs"], dict(requested=4, stream_still_silent=2, superseded=2, failed=0, rejected=0,
                                                 watched_only=0, unanswered=0, stream_released_a_withheld_update=1,
                                                 showed_the_step_on_screen=3, pictures=[]))
        self.assertEqual((summary["pauses"], summary["lost"], summary["lost_steps"]), (4, 1, [50]))
        self.assertAlmostEqual(sorted(summary["delays_ms"])[-2], 80.0, delta=0.01)

    def test_the_second_log_version_also_says_what_each_picture_was(self):
        # Version 2 adds the picture's width, height, pixel format code and whether its colour
        # tags matched the stream's; a request that returned no picture carries zeros.
        rows = draws(100, pause_after={20, 50, 80})
        times = dict(rows)
        video_range = int.from_bytes(b"420v", "big")
        bgra = int.from_bytes(b"BGRA", "big")
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", rows=rows)
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=2, omitted=0, events=[
                [(times[20] + 61_000) * 1000, (times[20] + 119_000) * 1000, 3, 20 * 3 + 1, 3024, 1964, video_range, 1],
                [(times[50] + 61_000) * 1000, (times[50] + 119_000) * 1000, 4, 50 * 3 + 1, 3024, 1964, bgra, 0],
                [(times[80] + 61_000) * 1000, (times[80] + 61_500) * 1000, 2, 0, 0, 0, 0, 0],
                [(times[80] + 300_000) * 1000, (times[80] + 358_000) * 1000, 3, 80 * 3 + 1, 3024, 1964, video_range, 1]])))
            summary = pauses["analyze_run"](run)["repairs"]
        self.assertEqual((summary["requested"], summary["superseded"], summary["rejected"], summary["failed"]), (4, 2, 1, 1))
        self.assertEqual(summary["pictures"], [
            dict(width=3024, height=1964, pixel_format="420v", colour_tags_match=True, count=2),
            dict(width=3024, height=1964, pixel_format="BGRA", colour_tags_match=False, count=1)])

    def test_the_first_log_version_reports_no_picture_details(self):
        rows = draws(100, pause_after={20})
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", rows=rows)
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=1, omitted=0, events=[
                [(dict(rows)[20] + 51_000) * 1000, (dict(rows)[20] + 109_000) * 1000, 3, 20 * 3 + 1]])))
            self.assertEqual(pauses["analyze_run"](run)["repairs"]["pictures"], [])

    def test_watch_only_decisions_and_unanswered_requests_are_counted_apart(self):
        rows = draws(100, pause_after={20, 50})
        times = dict(rows)
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_run(Path(folder), "one", rows=rows)
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=2, omitted=0, events=[
                [(times[20] + 61_000) * 1000, (times[20] + 61_000) * 1000, 5, 0, 0, 0, 0, 0],
                [(times[50] + 61_000) * 1000, (times[50] + 900_000) * 1000, 6, 0, 0, 0, 0, 0]])))
            done = pauses["analyze_run"](run)["repairs"]
        self.assertEqual((done["requested"], done["watched_only"], done["unanswered"]), (2, 1, 1))
        self.assertEqual((done["stream_still_silent"], done["failed"]), (0, 0))

    def test_a_truncated_or_unknown_repair_log_is_refused(self):
        rows = draws(100, pause_after={20})
        row = [(dict(rows)[20] + 61_000) * 1000, (dict(rows)[20] + 119_000) * 1000, 3, 61]
        for bad in (dict(version=2, omitted=37, events=[row]), dict(version=99, omitted=0, events=[row]),
                    dict(version=1, omitted=0, events=None), dict(version=1, events=[row]), dict(version=1, omitted=0)):
            with tempfile.TemporaryDirectory() as folder:
                run = self.write_run(Path(folder), "one", rows=rows)
                (run / "host-capture-repairs.json").write_text(json.dumps(bad))
                with self.assertRaises(ValueError, msg=str(bad)):
                    pauses["analyze_run"](run)
                # The command line reports it and goes on to the next folder.
                with contextlib.redirect_stderr(io.StringIO()) as complained, contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(pauses["main"]([str(run)]), 1)
                self.assertIn("skipped", complained.getvalue())

    def test_a_repair_log_row_of_another_shape_is_refused(self):
        rows = draws(100, pause_after={20})
        for bad in ([1, 2, 3], [1, 2, 3, 4, 5], [1, 2, 9, 0], [1, 2, 0, 0], [1, 2, 3, -1], [1.5, 2, 3, 0], [1, 2, 3, 0, 1, 1, 2 ** 32, 1],
                    [1, 2, 3, 0, 1, 1, 7, 1, 2 ** 32], [1, 2, 3, 0, 1, 1, 7, 1, 5, 6]):
            with tempfile.TemporaryDirectory() as folder:
                run = self.write_run(Path(folder), "one", rows=rows)
                (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=2, omitted=0, events=[bad])))
                with self.assertRaises(ValueError, msg=str(bad)):
                    pauses["analyze_run"](run)

    def test_a_run_without_a_repair_log_reports_none(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertIsNone(pauses["analyze_run"](self.write_run(Path(folder), "one"))["repairs"])

    def test_the_command_line_adds_runs_up(self):
        with tempfile.TemporaryDirectory() as folder:
            first = self.write_run(Path(folder), "one", late={20})
            second = self.write_run(Path(folder), "two", missing={60})
            report = Path(folder) / "report.json"
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(pauses["main"]([str(first), str(second), "--json", str(report)]), 0)
            total = json.loads(report.read_text())["total"]
        self.assertEqual((total["pauses"], total["lost"], total["runs"], total["runs_ending_short"]), (10, 1, 2, 1))


def marker_rows(rows, withheld=(), released=None, delay_us=9_000, callback_us=4_000):
    """The Host's capture marker trace for a stream that shows each draw in a frame presented
    9 ms after it and handed over 4 ms later. A withheld step first appears with the next draw.
    released: {step: (request microseconds after its draw, microseconds until the stream's own
    frame with that step arrived)}; that frame is stamped with a display time after the request.
    """
    released = released or {}
    # The capture runs before the scroll begins: one picture of the still page, marker value 0.
    out = [[rows[0][1] - 1_000_000, (rows[0][1] - 996_000) * 1000, 1, 0]]
    for index, (step, when) in enumerate(rows):
        if step in withheld or step in released:
            if step in released:
                after, wait = released[step]
                out.append([when + after + wait - 3_000, (when + after + wait) * 1000, step * 3 + 1, 0])
            continue
        out.append([when + delay_us, (when + delay_us + callback_us) * 1000, step * 3 + 1, 0])
    return sorted(out, key=lambda row: row[1])


class HostCaptureTrace(unittest.TestCase):
    def write_probe(self, folder, name, rows, markers, repairs=None, settings=None, version=1):
        run = Path(folder) / name
        run.mkdir()
        (run / "fixture-command-trace.json").write_text(json.dumps(dict(
            runID=4242, complete=True, finalPixels=rows[-1][0] * 3,
            drawn=[dict(pixels=step * 3, uptimeNs=when * 1000) for step, when in rows])))
        (run / "host-capture-markers.json").write_text(json.dumps(dict(version=version, runID=4242, omitted=0, rows=markers)))
        (run / "host-performance.json").write_text(json.dumps([dict(
            width=3024, height=1964, encoderRealTime=0, configuredCaptureIntervalSeconds=1 / 124)]))
        (run / "probe.json").write_text(json.dumps(dict(dict(version=1, run=4242, preset="120", repair=repairs is not None,
                                                              drawPause=[520, 100]), **(settings or {}))))
        if repairs is not None:
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=2, omitted=0, events=repairs)))
        return run

    def test_steps_are_dated_by_the_first_picture_that_showed_them(self):
        shown = pauses["shown_at"]([[1_000, 1_004_000, 1, 0],        # marker value 0: nothing scrolled yet
                                    [2_000, 2_004_000, 3 + 1, 0],    # step 1
                                    [3_000, 3_004_000, 0, 0],        # a picture without the marker
                                    [4_000, 4_004_000, 12 + 1, 0],   # steps 2 to 4 arrive together
                                    [5_000, 5_004_000, 15 + 1, 0],
                                    [6_000, 6_004_000, 15 + 1, 0]])
        self.assertEqual(shown, {1: dict(presented_us=2_000, arrived_us=2_004),
                                 2: dict(presented_us=4_000, arrived_us=4_004),
                                 3: dict(presented_us=4_000, arrived_us=4_004),
                                 4: dict(presented_us=4_000, arrived_us=4_004),
                                 5: dict(presented_us=5_000, arrived_us=5_004)})
        # No build encodes a repair picture; a trace that claims one is not this tool's to judge.
        with self.assertRaises(ValueError):
            pauses["shown_at"]([[2_000, 2_004_000, 4, 1]])

    def test_a_probe_run_is_judged_from_what_the_capture_handed_to_the_host(self):
        rows = draws(100, pause_after={20, 50, 80})
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_probe(folder, "one", rows, marker_rows(rows, withheld={50})))
        self.assertEqual((summary["pauses"], summary["lost"], summary["lost_steps"]), (3, 1, [50]))
        self.assertEqual(summary["source"], "host capture trace")
        self.assertEqual((summary["capture_interval_fps"], summary["width"], summary["repair"]), (124, 3024, False))
        self.assertIsNone(summary["repairs"])
        self.assertEqual(summary["draw_pause"], [520, 100])
        self.assertTrue(summary["final_shown"])
        # Draw to arrival at the Host: 13 ms normally, the whole pause and more when withheld.
        self.assertEqual([round(value) for value in summary["arrival_ms"]], [13, 113, 13])

    def test_a_request_ends_the_wait(self):
        # The request makes the stream deliver the withheld update itself, some tens of ms later.
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        times = dict(rows)
        request = (times[50] + 65_000) * 1000
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, marker_rows(rows, released={50: (65_000, 30_000)}),
                                   repairs=[[request, request + 58_000_000, 3, 50 * 3 + 1, 3024, 1964, int.from_bytes(b"420v", "big"), 1]])
            summary = pauses["analyze_run"](run)
        self.assertEqual((summary["pauses"], summary["lost"]), (3, 0))
        self.assertEqual([round(value) for value in summary["arrival_ms"]], [13, 95, 13])
        done = summary["repairs"]
        self.assertEqual((done["requested"], done["superseded"], done["stream_released_a_withheld_update"]), (1, 1, 1))
        self.assertEqual(done["at_request"], dict(update_missing=1, update_in_flight=0, nothing_missing=0))
        self.assertEqual([round(value) for value in done["request_after_draw_ms"]], [65])
        self.assertEqual([round(value) for value in done["missing_update_arrived_after_request_ms"]], [30])
        self.assertEqual(done["missing_update_arrived_in"], dict(stream_frame=1, never=0))

    def test_a_request_after_several_undelivered_draws_is_not_called_on_its_way(self):
        # The stream stalled in the middle of the motion: four draws were not delivered, the
        # oldest 53 ms before the request and the newest only 19 ms before it.
        rows = draws(100)
        times = dict(rows)
        request = (times[63] + 19_000) * 1000
        markers = marker_rows(rows, withheld={60, 61, 62, 63})
        markers.append([times[63] + 20_000, (times[63] + 20_500) * 1000, 63 * 3 + 1, 0])
        markers.sort(key=lambda row: row[1])
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, markers,
                                   repairs=[[request, request + 34_000_000, 3, 63 * 3 + 1, 3024, 1964, int.from_bytes(b"420v", "big"), 1]])
            done = pauses["analyze_run"](run)["repairs"]
        self.assertEqual(done["at_request"], dict(update_missing=1, update_in_flight=0, nothing_missing=0))
        self.assertEqual([round(value) for value in done["oldest_missing_draw_before_request_ms"]], [round(19 + 3 * 17.544)])

    def test_a_request_is_sorted_by_what_the_stream_had_delivered_when_it_was_made(self):
        rows = draws(100, pause_after={20, 50, 80})
        times = dict(rows)
        video = int.from_bytes(b"420v", "big")
        kicked = (times[20] + 62_000) * 1000      # step 20 withheld; the request made the stream release it
        idle = (times[50] + 70_000) * 1000        # step 50 had been delivered: nothing was missing
        early = (times[81] + 12_000) * 1000       # step 81 was drawn 12 ms before: still on its way
        markers = marker_rows(rows, withheld={20})
        markers.append([times[20] + 87_000, (times[20] + 90_000) * 1000, 20 * 3 + 1, 0])
        markers.sort(key=lambda row: row[1])
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, markers, repairs=[
                [kicked, kicked + 58_000_000, 3, 20 * 3 + 1, 3024, 1964, video, 1],
                [idle, idle + 58_000_000, 3, 50 * 3 + 1, 3024, 1964, video, 1],
                [early, early + 58_000_000, 3, 82 * 3 + 1, 3024, 1964, video, 1]])
            done = pauses["analyze_run"](run)["repairs"]
        self.assertEqual(done["at_request"], dict(update_missing=1, update_in_flight=1, nothing_missing=1))
        self.assertEqual(done["missing_update_arrived_in"], dict(stream_frame=1, never=0))
        self.assertEqual([round(value) for value in done["missing_update_arrived_after_request_ms"]], [28])

    def test_pictures_from_before_the_scroll_do_not_date_a_step(self):
        # The first draw is itself withheld. A picture of the still page (marker value 0) or one
        # without a marker, taken before the scroll, must not count as showing step 1.
        rows = draws(30, pause_after={1})
        stale = [[rows[0][1] - 500_000, (rows[0][1] - 496_000) * 1000, 0, 0], [rows[0][1] - 400_000, (rows[0][1] - 396_000) * 1000, 1, 0]]
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_probe(folder, "one", rows, stale + marker_rows(rows, withheld={1})))
        self.assertEqual((summary["pauses"], summary["lost"]), (1, 1))

    def test_a_picture_whose_marker_cannot_be_read_does_not_make_a_loss(self):
        # Something covered the marker in the picture that carried step 50. The step is then first
        # read in the next draw's picture, which would look like a withheld update.
        rows = draws(100, pause_after={20, 50, 80})
        times = dict(rows)
        markers = marker_rows(rows, withheld={50})
        markers.append([times[50] + 9_000, (times[50] + 13_000) * 1000, 0, 0])
        markers.sort(key=lambda row: row[1])
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_probe(folder, "one", rows, markers))
        self.assertEqual((summary["pauses"], summary["lost"]), (2, 0))
        self.assertEqual(summary["set_aside_for_unreadable_marker"], 1)
        self.assertEqual(summary["pictures_without_marker_in_scroll"], 1)

    def test_an_incomplete_fixture_trace_or_a_truncated_capture_trace_is_refused(self):
        rows = draws(30, pause_after={10})
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, marker_rows(rows))
            trace = json.loads((run / "fixture-command-trace.json").read_text())
            (run / "fixture-command-trace.json").write_text(json.dumps(dict(trace, complete=False)))
            with self.assertRaises(ValueError):
                pauses["analyze_run"](run)
            (run / "fixture-command-trace.json").write_text(json.dumps(trace))
            (run / "host-capture-markers.json").write_text(json.dumps(dict(version=1, runID=4242, omitted=3, rows=marker_rows(rows))))
            with self.assertRaises(ValueError):
                pauses["analyze_run"](run)
            (run / "host-capture-markers.json").write_text(json.dumps(dict(version=1, runID=7, omitted=0, rows=marker_rows(rows))))
            with self.assertRaises(ValueError):
                pauses["analyze_run"](run)

    def test_the_second_trace_version_tells_whether_the_picture_after_a_request_was_new(self):
        # Version 2 rows end with a checksum of the picture's content. It judges requests made
        # where no marker is on screen, such as when the fixture's window opens or closes.
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        times = dict(rows)
        video = int.from_bytes(b"420v", "big")
        markers = [row + [1000 + row[2]] for row in marker_rows(rows)]   # each scroll position is its own picture
        opened = rows[0][1] - 500_000         # the window opened: two pictures, then a request, then a new picture
        markers += [[opened, (opened + 4_000) * 1000, 1, 0, 11], [opened + 16_000, (opened + 20_000) * 1000, 1, 0, 12],
                    [opened + 110_000, (opened + 114_000) * 1000, 1, 0, 13]]
        closed = rows[-1][1] + 2_000_000      # the window closed: a request, then the same picture again
        markers += [[closed, (closed + 4_000) * 1000, 0, 0, 21], [closed + 100_000, (closed + 104_000) * 1000, 0, 0, 21]]
        silent = rows[-1][1] + 4_000_000      # a request that no picture followed
        markers.sort(key=lambda row: row[1])
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, markers, repairs=[
                [(opened + 85_000) * 1000, (opened + 143_000) * 1000, 3, 1, 3024, 1964, video, 1],
                [(closed + 70_000) * 1000, (closed + 128_000) * 1000, 3, 0, 3024, 1964, video, 1],
                [silent * 1000, (silent + 58_000) * 1000, 1, 0, 3024, 1964, video, 1]], version=2)
            done = pauses["analyze_run"](run)["repairs"]
        self.assertEqual(done["next_picture"], dict(new_content=1, same_content=1, none=1))
        self.assertEqual([round(value) for value in done["next_picture_after_request_ms"]], [29, 34])

    def test_the_first_trace_version_cannot_tell(self):
        rows = draws(100, pause_after={20}, pause_us=300_000)
        request = (dict(rows)[20] + 65_000) * 1000
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, marker_rows(rows), repairs=[
                [request, request + 58_000_000, 3, 61, 3024, 1964, int.from_bytes(b"420v", "big"), 1]])
            self.assertNotIn("next_picture", pauses["analyze_run"](run)["repairs"])

    def test_a_capture_trace_that_does_not_cover_the_scroll_is_refused(self):
        # The Host writes the trace when a capture ends. One that ended before the scroll, or
        # began in the middle of it, says nothing about most pauses.
        rows = draws(100, pause_after={20, 50, 80})
        early = [[rows[0][1] - 900_000 + index * 20_000, (rows[0][1] - 900_000 + index * 20_000 + 4_000) * 1000, 0, 0]
                 for index in range(6)]
        late_start = [row for row in marker_rows(rows) if row[0] > dict(rows)[60]]
        with tempfile.TemporaryDirectory() as folder:
            for name, markers in (("before", early), ("half", late_start), ("none", [])):
                with self.assertRaises(ValueError, msg=name) as refused:
                    pauses["analyze_run"](self.write_probe(folder, name, rows, markers))
                self.assertIn("does not cover the scroll", str(refused.exception))

    def test_the_command_line_groups_probe_runs_by_interval_and_repair(self):
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        with tempfile.TemporaryDirectory() as folder:
            first = self.write_probe(folder, "off", rows, marker_rows(rows, withheld={50}))
            request = (dict(rows)[50] + 65_000) * 1000
            second = self.write_probe(folder, "on", rows, marker_rows(rows, released={50: (65_000, 30_000)}),
                                      repairs=[[request, request + 58_000_000, 3, 151, 3024, 1964, int.from_bytes(b"420v", "big"), 1]])
            with contextlib.redirect_stdout(io.StringIO()) as said:
                self.assertEqual(pauses["main"]([str(first), str(second)]), 0)
        text = said.getvalue()
        self.assertIn("capture 1/124 s, queue depth default: 1 runs, 1 of 3 last updates before a pause lost", text)
        self.assertIn("capture 1/124 s, queue depth default, repair on: 1 runs, 0 of 3 last updates before a pause lost", text)
        self.assertIn("when asked: 1 had an update missing, 0 had one on its way, 0 had nothing missing", text)


def callback_rows(pictures, until_us, healthy_ms=5_000, stalled_after=(), idle_ms=14):
    """Stream callbacks for a capture trace: one complete callback per picture (status 1), then
    idle callbacks (status 2) every 14 ms until the next picture or for five seconds. After a
    picture listed in stalled_after (by presentation time) only one idle callback follows.
    """
    out = []
    arrivals = sorted(row[1] for row in pictures if not row[3])
    stalled = {row[1] for row in pictures if row[0] in stalled_after}
    for index, arrival in enumerate(arrivals):
        out.append([arrival, 1])
        end = arrivals[index + 1] if index + 1 < len(arrivals) else until_us * 1000
        end = min(end, arrival + healthy_ms * 1_000_000)
        tick, count = arrival + idle_ms * 1_000_000, 0
        while tick < end and not (arrival in stalled and count >= 1):
            out.append([tick, 2])
            tick += idle_ms * 1_000_000
            count += 1
    return out


class RecordedCallbacks(unittest.TestCase):
    def test_the_watch_rule_is_replayed_on_recorded_callbacks(self):
        ms = 1_000_000
        healthy = [[1_000 * ms, 1]] + [[(1_000 + 14 * tick) * ms, 2] for tick in range(1, 300)]
        self.assertEqual(pauses["watch_decisions"](healthy), [], "a full idle tail, then the resting silence")
        silent = [[1_000 * ms, 1], [2_000 * ms, 1]]
        self.assertEqual(pauses["watch_decisions"](silent), [1_060 * ms])
        one_idle = [[1_000 * ms, 1], [1_012 * ms, 2], [2_000 * ms, 1]] + [[(2_000 + 14 * tick) * ms, 2] for tick in range(1, 10)]
        self.assertEqual(pauses["watch_decisions"](one_idle), [1_072 * ms], "silence is counted from the last callback")
        # Three in cadence and silence: a decision. Four in cadence: settled, none.
        three = [[1_000 * ms, 1]] + [[(1_000 + 14 * tick) * ms, 2] for tick in range(1, 4)] + [[3_000 * ms, 1]] + \
                [[(3_000 + 14 * tick) * ms, 2] for tick in range(1, 6)]
        self.assertEqual(pauses["watch_decisions"](three), [(1_042 + 60) * ms])
        # A late idle callback restarts the count, as in the Host.
        late = [[1_000 * ms, 1], [1_014 * ms, 2], [1_028 * ms, 2], [1_042 * ms, 2], [1_090 * ms, 2], [1_104 * ms, 2],
                [1_118 * ms, 2], [1_132 * ms, 2], [5_000 * ms, 1]] + [[(5_000 + 14 * tick) * ms, 2] for tick in range(1, 6)]
        self.assertEqual(pauses["watch_decisions"](late), [(1_132 + 60) * ms])
        # Steady motion never pauses long enough.
        motion = [[(1_000 + 17 * tick) * ms, 1] for tick in range(200)] + [[(1_000 + 17 * 199 + 14 * tick) * ms, 2] for tick in range(1, 8)]
        self.assertEqual(pauses["watch_decisions"](motion), [])
        # The silence threshold is a parameter (76 ms at the 60 fps preset).
        self.assertEqual(pauses["watch_decisions"](silent, silence_ms=75.6), [1_075_600_000])
        # The trace ended: an open silence at the end of the record is not a decision.
        self.assertEqual(pauses["watch_decisions"]([[1_000 * ms, 1]]), [])

    def write_probe(self, folder, name, rows, markers, callbacks, repairs=None, dropped=()):
        run = Path(folder) / name
        run.mkdir()
        (run / "fixture-command-trace.json").write_text(json.dumps(dict(
            runID=4242, complete=True, finalPixels=rows[-1][0] * 3,
            drawn=[dict(pixels=step * 3, uptimeNs=when * 1000) for step, when in rows])))
        (run / "host-capture-markers.json").write_text(json.dumps(dict(
            version=3, runID=4242, omitted=0, rows=markers, callbacks=callbacks, omittedCallbacks=0,
            dropped=list(dropped), omittedDropped=0)))
        (run / "host-performance.json").write_text(json.dumps([dict(
            width=3024, height=1964, encoderRealTime=0, configuredCaptureIntervalSeconds=1 / 124)]))
        (run / "probe.json").write_text(json.dumps(dict(version=1, run=4242, preset="120", repair=repairs is not None,
                                                        drawPause=[700, 300])))
        if repairs is not None:
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=2, omitted=0, events=repairs)))
        return run

    def test_every_pause_is_matched_with_what_the_watch_rule_would_have_done(self):
        # No capture is needed for this: the rule is replayed on the callbacks of a run without repair.
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows, withheld={50})]
        stalled = {row[0] for row in markers if row[2] == 49 * 3 + 1}       # the picture before the withheld one
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000, stalled_after=stalled)
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_probe(folder, "one", rows, markers, callbacks))
        self.assertEqual((summary["pauses"], summary["lost"]), (3, 1))
        self.assertEqual(summary["watch_rule"], dict(silence_ms=60.0, withheld_with_a_decision=1, withheld_without=0,
                                                     delivered_with_a_decision=0, delivered_without=2,
                                                     decisions_outside_pauses=0))
        # The decision comes one idle callback (14 ms) plus the silence threshold after the last picture.
        self.assertEqual([round(value) for value in summary["watch_rule_decision_after_draw_ms"]], [round(-17.544 + 13 + 14 + 60)])

    def test_a_delivered_pause_with_a_short_tail_counts_as_a_false_alarm(self):
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows)]
        stalled = {row[0] for row in markers if row[2] == 80 * 3 + 1}       # step 80 was delivered, but no tail followed
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000, stalled_after=stalled)
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_probe(folder, "one", rows, markers, callbacks))
        self.assertEqual(summary["lost"], 0)
        self.assertEqual((summary["watch_rule"]["delivered_with_a_decision"], summary["watch_rule"]["delivered_without"]), (1, 2))

    def test_a_dropped_stream_picture_is_checked_against_what_was_accepted(self):
        # The Host drops a stream picture whose presentation time is not later than the last accepted
        # one. If such a picture showed a newer step than anything accepted, real content was lost.
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        times = dict(rows)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows)]
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000)
        same = [[times[50] + 9_000, (times[50] + 40_000) * 1000, 50 * 3 + 1, 1151]]     # the step already shown
        newer = [[times[50] + 9_000, (times[50] + 40_000) * 1000, 51 * 3 + 1, 1154]]    # must never happen
        blank = [[times[50] + 9_000, (times[50] + 40_000) * 1000, 0, 77]]               # no marker: cannot be judged
        with tempfile.TemporaryDirectory() as folder:
            results = {name: pauses["analyze_run"](self.write_probe(folder, name, rows, markers, callbacks, dropped=rows_))["dropped_pictures"]
                       for name, rows_ in (("same", same), ("newer", newer), ("blank", blank))}
        self.assertEqual(results["same"], dict(total=1, without_marker=0, newer_than_anything_accepted=0))
        self.assertEqual(results["newer"], dict(total=1, without_marker=0, newer_than_anything_accepted=1))
        self.assertEqual(results["blank"], dict(total=1, without_marker=1, newer_than_anything_accepted=0))

    def test_a_late_update_is_called_released_only_when_a_request_was_made_for_it(self):
        # Step 50 reached the Host 55 ms after its draw by itself, with a full idle tail before
        # and after. Without a capture request nothing released it: it is a delivered pause.
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows, delay_us=9_000)]
        for row in markers:
            if row[2] == 50 * 3 + 1:
                row[0] += 42_000
                row[1] += 42_000_000
        markers.sort(key=lambda row: row[1])
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000)
        with tempfile.TemporaryDirectory() as folder:
            for name, repairs, mode in (("empty-log", [], "on"), ("watch", [], "watch")):
                run = self.write_probe(folder, name, rows, markers, callbacks, repairs=repairs)
                settings = json.loads((run / "probe.json").read_text())
                (run / "probe.json").write_text(json.dumps(dict(settings, repairMode=mode)))
                rule = pauses["analyze_run"](run)["watch_rule"]
                self.assertEqual((rule["withheld_with_a_decision"], rule["withheld_without"]), (0, 0), name)
                self.assertEqual(rule["delivered_without"], 3, name)

    def test_idle_callbacks_before_each_request_are_counted(self):
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        times = dict(rows)
        video = int.from_bytes(b"420v", "big")
        markers = [row + [1000 + row[2]] for row in marker_rows(rows, withheld={50})]
        stalled = {row[0] for row in markers if row[2] == 49 * 3 + 1}
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000, stalled_after=stalled)
        last_callback = max(arrival for arrival, status in callbacks if arrival < (times[50] + 60_000) * 1000)
        request = last_callback + 60_000_000
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, markers, callbacks,
                                   repairs=[[request, request + 58_000_000, 3, 50 * 3 + 1, 3024, 1964, video, 1]])
            done = pauses["analyze_run"](run)["repairs"]
        self.assertEqual(done["idle_callbacks_before_request"], [1])
        self.assertEqual([round(value) for value in done["silence_before_request_ms"]], [60])

    def test_the_command_line_adds_the_replayed_rule_up_per_group(self):
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows, withheld={50})]
        stalled = {row[0] for row in markers if row[2] == 49 * 3 + 1}
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000, stalled_after=stalled)
        with tempfile.TemporaryDirectory() as folder:
            runs = [self.write_probe(folder, name, rows, markers, callbacks) for name in ("one", "two")]
            with contextlib.redirect_stdout(io.StringIO()) as said:
                pauses["main"]([str(run) for run in runs])
        self.assertIn("    the watch rule, replayed on the recorded callbacks (silence 60 ms): a decision in 2 of 2 withheld pauses "
                      "and in 0 of 4 delivered ones; 0 decisions outside pauses", said.getvalue())
        self.assertIn("    stream pictures dropped as older: 0", said.getvalue())

    def test_runs_with_and_without_recorded_callbacks_can_share_a_group(self):
        # Earlier probe runs have no callback record. Adding them to later ones must still add up.
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows, withheld={50})]
        stalled = {row[0] for row in markers if row[2] == 49 * 3 + 1}
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000, stalled_after=stalled)
        with tempfile.TemporaryDirectory() as folder:
            newer = self.write_probe(folder, "newer", rows, markers, callbacks)
            older = Path(folder) / "older"
            older.mkdir()
            for name in ("fixture-command-trace.json", "host-performance.json", "probe.json"):
                (older / name).write_text((newer / name).read_text())
            (older / "host-capture-markers.json").write_text(json.dumps(dict(version=2, runID=4242, omitted=0, rows=markers)))
            with contextlib.redirect_stdout(io.StringIO()) as said:
                self.assertEqual(pauses["main"]([str(newer), str(older)]), 0)
        self.assertIn("2 runs, 2 of 6 last updates before a pause lost", said.getvalue())
        self.assertIn("a decision in 1 of 1 withheld pauses and in 0 of 2 delivered ones", said.getvalue())
        self.assertIn("(1 of these 2 runs recorded its callbacks)", said.getvalue())

    def test_runs_that_only_logged_decisions_form_their_own_group(self):
        rows = draws(100, pause_after={20, 50, 80}, pause_us=300_000)
        markers = [row + [1000 + row[2]] for row in marker_rows(rows, withheld={50})]
        stalled = {row[0] for row in markers if row[2] == 49 * 3 + 1}
        callbacks = callback_rows(markers, rows[-1][1] + 6_000_000, stalled_after=stalled)
        decision = (dict(rows)[50] + 70_000) * 1000
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "logged", rows, markers, callbacks, repairs=[[decision, decision, 5, 0, 0, 0, 0, 0]])
            settings = json.loads((run / "probe.json").read_text())
            (run / "probe.json").write_text(json.dumps(dict(settings, repair=False, repairMode="watch")))
            summary = pauses["analyze_run"](run)
            with contextlib.redirect_stdout(io.StringIO()) as said:
                pauses["main"]([str(run)])
        self.assertEqual((summary["repair_mode"], summary["repair"], summary["lost"]), ("watch", False, 1))
        self.assertIn("capture 1/124 s, queue depth default, decisions logged only: 1 runs, 1 of 3 last updates", said.getvalue())
        self.assertNotIn("repair on", said.getvalue())

    def test_a_trace_that_lost_callbacks_is_refused(self):
        rows = draws(30, pause_after={10})
        markers = [row + [7] for row in marker_rows(rows)]
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_probe(folder, "one", rows, markers, callback_rows(markers, rows[-1][1] + 1_000_000))
            trace = json.loads((run / "host-capture-markers.json").read_text())
            for change in (dict(omittedCallbacks=2), dict(omittedDropped=1), dict(callbacks=[[1, 2, 3]]), dict(dropped=[[1, 2]])):
                (run / "host-capture-markers.json").write_text(json.dumps(dict(trace, **change)))
                with self.assertRaises(ValueError, msg=str(change)):
                    pauses["analyze_run"](run)


class Census(unittest.TestCase):
    """A session without the fixture: ordinary screen content, judged from callbacks and content checks alone."""

    def write_census(self, folder, name, pictures, callbacks, repairs=None, minutes=10, log_version=2):
        run = Path(folder) / name
        run.mkdir()
        (run / "host-capture-markers.json").write_text(json.dumps(dict(
            version=3, runID=4242, omitted=0, rows=pictures, callbacks=callbacks, omittedCallbacks=0, dropped=[], omittedDropped=0)))
        (run / "host-performance.json").write_text(json.dumps([dict(
            width=3024, height=1964, encoderRealTime=0, configuredCaptureIntervalSeconds=1 / 124)]))
        (run / "probe.json").write_text(json.dumps(dict(version=1, run=4242, preset="120", repair=repairs is not None,
                                                        repairMode="on" if repairs is not None else "off", censusMinutes=minutes)))
        if repairs is not None:
            (run / "host-capture-repairs.json").write_text(json.dumps(dict(version=log_version, omitted=0, events=repairs)))
        return run

    def bursts(self, count, silent=(), spacing_us=2_000_000, start_us=10_000_000):
        """`count` bursts of five pictures 17 ms apart, two seconds apart. A burst listed in `silent`
        ends without an idle tail; the others end with one."""
        pictures, stalled = [], set()
        for burst in range(count):
            for frame in range(5):
                when = start_us + burst * spacing_us + frame * 17_000
                pictures.append([when, (when + 4_000) * 1000, 0, 0, 100 * burst + frame])
            if burst in silent:
                stalled.add(pictures[-1][0])
        return pictures, callback_rows(pictures, start_us + count * spacing_us, healthy_ms=1_500, stalled_after=stalled)

    def test_burst_ends_are_sorted_into_settled_and_silent(self):
        pictures, callbacks = self.bursts(12, silent={3, 7})
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_census(folder, "census", pictures, callbacks))
        self.assertEqual(summary["source"], "host capture trace, no fixture")
        self.assertEqual(summary["burst_ends"], dict(settled=10, silent=2))
        self.assertEqual((summary["complete_callbacks"], summary["pictures"]), (60, 60))
        self.assertAlmostEqual(summary["minutes"], (callbacks[-1][0] - callbacks[0][0]) / 60e9, places=6)
        self.assertIsNone(summary["repairs"])
        self.assertEqual(summary["capture_interval_fps"], 124)

    def test_requests_are_judged_by_the_picture_that_followed(self):
        pictures, callbacks = self.bursts(12, silent={3, 7})
        video = int.from_bytes(b"420v", "big")
        ends = {burst: 10_000_000 + burst * 2_000_000 + 4 * 17_000 for burst in (3, 7)}
        # After burst 3 the request brought a new picture; after burst 7 the same picture again.
        pictures.append([ends[3] + 110_000, (ends[3] + 114_000) * 1000, 0, 0, 999])
        pictures.append([ends[7] + 110_000, (ends[7] + 114_000) * 1000, 0, 0, 704])
        pictures.sort(key=lambda row: row[1])
        events = [[(ends[burst] + 80_000) * 1000, (ends[burst] + 140_000) * 1000, 3, 0, 3024, 1964, video, 1] for burst in (3, 7)]
        with tempfile.TemporaryDirectory() as folder:
            summary = pauses["analyze_run"](self.write_census(folder, "census", pictures, callbacks, repairs=events))
        done = summary["repairs"]
        self.assertEqual((done["requested"], done["superseded"]), (2, 2))
        self.assertEqual(done["next_picture"], dict(new_content=1, same_content=1, none=0))

    def test_a_capture_checksum_in_the_log_is_accepted_and_not_compared(self):
        # Repair log version 3 ends each row with the content checksum of the returned picture.
        # A one-shot capture is not bit-identical to a stream frame of the same screen, so the
        # analysis must not read "same" or "newer" from it.
        pictures, callbacks = self.bursts(12, silent={3, 7})
        video = int.from_bytes(b"420v", "big")
        end = 10_000_000 + 3 * 2_000_000 + 4 * 17_000
        events = [[(end + 80_000) * 1000, (end + 140_000) * 1000, 3, 0, 3024, 1964, video, 1, 304]]
        with tempfile.TemporaryDirectory() as folder:
            done = pauses["analyze_run"](self.write_census(folder, "census", pictures, callbacks, repairs=events, log_version=3))["repairs"]
        self.assertEqual((done["requested"], done["superseded"]), (1, 1))
        self.assertFalse(any("capture_against" in key for key in done))

    def test_the_command_line_reports_a_census_apart_from_fixture_runs(self):
        pictures, callbacks = self.bursts(12, silent={3, 7})
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_census(folder, "census", pictures, callbacks)
            with contextlib.redirect_stdout(io.StringIO()) as said:
                self.assertEqual(pauses["main"]([str(run)]), 0)
        text = said.getvalue()
        self.assertIn("census: no fixture, 0.4 minutes, 60 pictures", text)
        self.assertIn("12 bursts of screen updates ended: 10 with an idle tail, 2 in silence (the watch rule would decide)", text)
        self.assertNotIn("last updates before a pause lost", text)

    def test_a_census_trace_that_lost_rows_is_refused(self):
        pictures, callbacks = self.bursts(4)
        with tempfile.TemporaryDirectory() as folder:
            run = self.write_census(folder, "census", pictures, callbacks)
            trace = json.loads((run / "host-capture-markers.json").read_text())
            (run / "host-capture-markers.json").write_text(json.dumps(dict(trace, omitted=4)))
            with self.assertRaises(ValueError):
                pauses["analyze_run"](run)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Validate the optional decoded-response summary without a device."""
from pathlib import Path
import runpy
import tempfile
import unittest


script = runpy.run_path(str(Path(__file__).with_name("summarize-scroll-benchmark.py")))


class ScrollResponseValidation(unittest.TestCase):
    def setUp(self):
        self.fixture = {
            "markerRunID": 7, "markerInvalid": 0, "finalMarkerPixels": 1800,
            "cumulativeScrollDX": 0, "cumulativeScrollDY": 1800,
        }
        self.response = {
            "version": 1, "runID": 7, "sessionStartUptime": 100, "active": False, "completed": True,
            "terminalReason": 0, "baselineObserved": True, "queuedIntents": 600, "observedResponses": 480,
            "unobservedIntents": 120, "lastVerticalPixels": 1800, "coverage": 0.8, "scans": 621,
            "invalidMarkerScans": 0, "unsupportedScans": 0, "rejectedResponses": 0, "meanScanMs": 0.6,
            "maximumScanMs": 1, "minLatencyMs": 30, "meanLatencyMs": 50, "p50LatencyMs": 45,
            "p95LatencyMs": 60, "maxLatencyMs": 75,
        }

    def summary(self):
        return script["summarize_response"](self.response, 100, 600, self.fixture)

    def completed_trial(self, seconds):
        # Synthetic numeric reports exercise the complete validator without files,
        # device clocks, or a saved .build archive.
        queued = seconds * 60
        driver = {"version": 1, "active": False, "completed": True, "terminalReason": 0,
                  "sessionStartUptime": 100, "startUptime": 102, "endUptime": 102 + seconds,
                  "elapsedSeconds": seconds, "attempts": queued, "queued": queued,
                  "gapsOver25Milliseconds": 0, "maximumGapMilliseconds": 17}
        if seconds == 10:
            driver["requestedSeconds"] = 10
        viewer = [{"elapsedSeconds": i, "decodedFPS": 60, "meanDecodeMs": 2, "videoMbps": 10,
                   **{key: 3 for key in ("maximumDecodeMs", "maximumDecodedACKLocalSendMs",
                                        "maximumHeaderReadMs", "maximumBodyReadMs", "maximumDecryptMs")}}
                  for i in range(1, seconds + 5)]
        counts = ("receivedInputMessages", "validatedInputMessages", "validScrollMessages",
                  "acceptedInputMessages", "acceptedScrollMessages", "postedNonzeroScrollEvents")
        host = [{"elapsedSeconds": i, "sampleSeconds": 1,
                 **{key: 60 for key in counts}, "benchmarkRejectedMessages": 0,
                 "roundedZeroScrollMessages": 0,
                 **{key: {"count": 60, "meanMilliseconds": 1, "maxMilliseconds": 2}
                    for key in ("mainWait", "handling", "benchmarkGuard")}}
                for i in range(1, seconds + 2)]
        fixture = {**self.fixture, "finalMarkerPixels": queued * 3, "cumulativeScrollDY": queued * 3,
                   "scrollStarted": 1, "firstScrollUptime": 200, "lastScrollUptime": 200 + seconds,
                   "firstDistinctDrawUptime": 200.001, "lastDistinctDrawUptime": 200.001 + seconds,
                   "finishedUptime": 201 + seconds, "receivedScrollEvents": queued,
                   "distinctDraws": queued, "scrollEventGapsOver25ms": 0,
                   "distinctDrawGapsOver25ms": 0, "maximumScrollEventGapMs": 17,
                   "maximumDistinctDrawGapMs": 17}
        response = {**self.response, "queuedIntents": queued, "observedResponses": queued * 4 // 5,
                    "unobservedIntents": queued // 5, "lastVerticalPixels": queued * 3,
                    "scans": queued + 21}
        return driver, viewer, host, fixture, None, response

    def test_explicit_45_second_duration_and_extended_marker_bound(self):
        reports = list(self.completed_trial(45))
        reports[0]['requestedSeconds'] = 45
        summary = script['summarize'](*reports, scroll_seconds=45)
        self.assertEqual(summary['driver']['queuedIntents'], 2700)
        self.assertEqual(summary['fixtureAppKit']['queuedVerticalPixels'], 8100)
        self.assertGreaterEqual(summary['viewerDriverInterior']['measuredSeconds'], 36)
        with self.assertRaises(ValueError):
            script['summarize'](*reports)
        with self.assertRaises(ValueError):
            script['summarize_response'](reports[5], 100, 2700, reports[3])
        for queued in (2801,):
            invalid = list(self.completed_trial(45))
            invalid[0].update(requestedSeconds=45, attempts=queued, queued=queued)
            with self.assertRaises(ValueError):
                script['summarize'](*invalid, scroll_seconds=45)
        for seconds in (44, 48):
            invalid = list(self.completed_trial(seconds))
            invalid[0]['requestedSeconds'] = 45
            with self.assertRaises(ValueError):
                script['summarize'](*invalid, scroll_seconds=45)

    def test_explicit_short_duration_and_legacy_default(self):
        legacy = script["summarize"](*self.completed_trial(30))
        short = script["summarize"](*self.completed_trial(10), scroll_seconds=10)
        self.assertEqual(legacy["driver"]["requestedSeconds"], 30)
        self.assertEqual(short["driver"]["requestedSeconds"], 10)
        self.assertEqual(short["driver"]["queuedIntents"], 600)
        self.assertGreaterEqual(short["viewerDriverInterior"]["measuredSeconds"], 5)
        self.assertEqual(short["fixtureAppKit"]["verticalPixelsDifferenceFromQueued"], 0)

    def test_short_duration_requires_explicit_matching_selection(self):
        with self.assertRaises(ValueError):
            script["summarize"](*self.completed_trial(10))
        for selected in (10, 11, True):
            with self.subTest(selected=selected), self.assertRaises(ValueError):
                script["summarize"](*self.completed_trial(30), scroll_seconds=selected)
        for elapsed in (9.5, 11):
            reports = self.completed_trial(10)
            reports[0].update(elapsedSeconds=elapsed, endUptime=102 + elapsed)
            with self.subTest(elapsed=elapsed), self.assertRaises(ValueError):
                script["summarize"](*reports, scroll_seconds=10)

    def test_short_duration_rejects_partial_gesture_marker_and_coverage(self):
        for fault in ("incomplete", "unqueued", "marker", "coverage"):
            reports = self.completed_trial(10)
            if fault == "incomplete":
                reports[0]["completed"] = False
            elif fault == "unqueued":
                reports[0]["queued"] -= 1
            elif fault == "marker":
                reports[3]["finalMarkerPixels"] -= 3
            else:
                reports[1][:] = reports[1][:5]
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                script["summarize"](*reports, scroll_seconds=10)

    def test_valid_match_reports_subset_and_ordered_latency(self):
        result = self.summary()
        self.assertEqual(result["observedResponses"], 480)
        self.assertEqual(result["unobservedIntents"], 120)
        self.assertEqual(result["coverage"], 0.8)
        self.assertEqual(result["p95LatencyMs"], 60)

    def cumulative_report(self):
        self.response["version"] = 2
        self.response["cumulativeCompletion"] = {
            "confirmedIntents": 600, "minLatencyMs": 30, "meanLatencyMs": 53,
            "p50LatencyMs": 48, "p95LatencyMs": 68, "maxLatencyMs": 85,
        }

    def test_cumulative_confirmation_keeps_full_cohort_separate_from_subset(self):
        self.cumulative_report()
        result = self.summary()
        self.assertEqual(result["observedResponses"], 480)
        self.assertEqual(result["meanLatencyMs"], 50)
        self.assertEqual(result["cumulativeCompletion"]["confirmedIntents"], 600)
        self.assertEqual(result["cumulativeCompletion"]["meanLatencyMs"], 53)

    def test_cumulative_confirmation_rejects_partial_cohort_and_inconsistent_statistics(self):
        for field, invalid in (
            ("confirmedIntents", 599), ("confirmedIntents", 600.0),
            ("confirmedIntents", True), ("minLatencyMs", 31),
            ("meanLatencyMs", 35), ("p95LatencyMs", 90),
            ("maxLatencyMs", 74), ("maxLatencyMs", float("nan")),
        ):
            self.cumulative_report()
            self.response["cumulativeCompletion"][field] = invalid
            with self.subTest(field=field, invalid=invalid), self.assertRaises(ValueError):
                self.summary()
        self.cumulative_report()
        del self.response["cumulativeCompletion"]["p95LatencyMs"]
        with self.assertRaises(ValueError):
            self.summary()

    def test_version_requires_exact_cumulative_schema(self):
        self.cumulative_report()
        self.response["version"] = 1
        with self.assertRaises(ValueError):
            self.summary()
        self.response["version"] = 2
        del self.response["cumulativeCompletion"]
        with self.assertRaises(ValueError):
            self.summary()
        for version in (True, 2.0, 3):
            self.response["version"] = version
            with self.subTest(version=version), self.assertRaises(ValueError):
                self.summary()

    def test_rejects_mismatched_fixture_run_driver_session_and_final_pixels(self):
        for record, field, invalid in (
            (self.fixture, "markerRunID", 8),
            (self.response, "sessionStartUptime", 101),
            (self.response, "lastVerticalPixels", 1797),
            (self.fixture, "finalMarkerPixels", 1797),
            (self.fixture, "cumulativeScrollDY", 1797),
            (self.fixture, "markerInvalid", 1),
        ):
            with self.subTest(field=field):
                original = record[field]
                record[field] = invalid
                with self.assertRaises(ValueError):
                    self.summary()
                record[field] = original

    def test_rejects_missing_reports_and_invalid_fields(self):
        with tempfile.TemporaryDirectory() as directory, self.assertRaises(FileNotFoundError):
            script["read"](Path(directory) / "missing-response.json")
        with self.assertRaises(ValueError):
            script["summarize_response"](None, 100, 600, self.fixture)
        for field, invalid in (
            ("coverage", 0.9), ("observedResponses", 255), ("maxLatencyMs", float("nan")),
            ("p50LatencyMs", 65), ("meanLatencyMs", -1), ("scans", 20001), ("active", 0),
            ("completed", False), ("rejectedResponses", 1),
        ):
            with self.subTest(field=field):
                original = self.response[field]
                self.response[field] = invalid
                with self.assertRaises(ValueError):
                    self.summary()
                self.response[field] = original
        del self.response["p95LatencyMs"]
        with self.assertRaises(ValueError):
            self.summary()


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Summarize previously collected synthetic scroll measurements offline."""

import argparse
import json
import math
from pathlib import Path


_NO_RESPONSE = object()


def read(path, *, fixture=False):
    with path.open("rb") as source:
        data = source.read(2_000_001)
    if len(data) > 2_000_000:
        raise ValueError(f"{path.name} exceeds the report size limit")
    if fixture:
        lines = [line for line in data.splitlines() if line.lstrip().startswith(b"{")]
        if not lines:
            raise ValueError("Fixture log has no JSON report")
        data = lines[-1]
    return json.loads(data)


def number(record, key, *, minimum=0, maximum=1e12, integer=False):
    value = record[key]
    if (type(value) not in (int, float) or not minimum <= value <= maximum
            or not math.isfinite(value) or (integer and value != int(value))):
        raise ValueError(f"Invalid numeric field {key}")
    return int(value) if integer else value


def windows(rows, *, explicit_interval=False):
    if not isinstance(rows, list) or not 1 <= len(rows) <= 650:
        raise ValueError("Expected a bounded nonempty array of samples")
    previous = None
    for row in rows:
        end = number(row, "elapsedSeconds", minimum=0.001)
        if previous is not None and end <= previous:
            raise ValueError("Sample clock did not increase")
        if explicit_interval:
            interval = number(row, "sampleSeconds", minimum=0.001, maximum=5)
            if previous is not None and abs(end - previous - interval) > 0.001:
                raise ValueError("Sample interval disagrees with elapsed time")
            yield end - interval, end, row
        elif previous is not None:
            if end - previous > 3:
                raise ValueError("Viewer sampling has an uncovered interval")
            yield previous, end, row
        previous = end


def summarize_response(response, origin, queued, fixture, *, scroll_seconds=30):
    maximum_commands = 2800 if scroll_seconds == 45 else 2000
    maximum_pixels = maximum_commands * 3
    latency_names = ("minLatencyMs", "meanLatencyMs", "p50LatencyMs", "p95LatencyMs", "maxLatencyMs")
    fields = {
        "version", "runID", "sessionStartUptime", "active", "completed", "terminalReason",
        "baselineObserved", "queuedIntents", "observedResponses", "unobservedIntents", "lastVerticalPixels",
        "coverage", "scans", "invalidMarkerScans", "unsupportedScans", "rejectedResponses",
        "meanScanMs", "maximumScanMs", *latency_names,
    }
    if not isinstance(response, dict):
        raise ValueError("Unexpected scroll response schema")
    version = response.get("version")
    if type(version) is not int or version not in (1, 2):
        raise ValueError("Unsupported scroll response version")
    if version == 2:
        fields.add("cumulativeCompletion")
    if set(response) != fields:
        raise ValueError("Unexpected scroll response schema")
    if (response["active"] is not False
            or response["completed"] is not True or response["baselineObserved"] is not True
            or number(response, "terminalReason", integer=True) != 0):
        raise ValueError("Scroll response report must be a completed run")
    run_id = number(response, "runID", minimum=1, maximum=65535, integer=True)
    if number(response, "sessionStartUptime", minimum=0.001) != origin:
        raise ValueError("Scroll response session does not match the driver")
    if run_id != number(fixture, "markerRunID", minimum=1, maximum=65535, integer=True):
        raise ValueError("Scroll response run ID does not match the fixture")

    response_queued = number(response, "queuedIntents", minimum=1, maximum=maximum_commands, integer=True)
    observed = number(response, "observedResponses", minimum=256, maximum=queued, integer=True)
    unobserved = number(response, "unobservedIntents", maximum=queued, integer=True)
    coverage = number(response, "coverage", minimum=0.5, maximum=1)
    if (response_queued != queued or unobserved + observed != queued
            or not math.isclose(coverage, observed / queued, rel_tol=0, abs_tol=1e-9)):
        raise ValueError("Scroll response counts or coverage disagree with the driver")
    final = queued * 3
    if (number(fixture, "markerInvalid", integer=True) != 0
            or number(fixture, "cumulativeScrollDX", minimum=-1e9) != 0
            or number(fixture, "finalMarkerPixels", maximum=maximum_pixels, integer=True) != final
            or number(fixture, "cumulativeScrollDY", maximum=maximum_pixels, integer=True) != final
            or number(response, "lastVerticalPixels", maximum=maximum_pixels, integer=True) != final):
        raise ValueError("Scroll response and fixture marker did not reach the expected final pixels")

    scans = number(response, "scans", minimum=observed + 1, maximum=20000, integer=True)
    invalid = number(response, "invalidMarkerScans", maximum=scans, integer=True)
    unsupported = number(response, "unsupportedScans", maximum=scans, integer=True)
    if observed + invalid + unsupported >= scans or number(response, "rejectedResponses", integer=True) != 0:
        raise ValueError("Scroll response has inconsistent marker scan counts")
    mean_scan = number(response, "meanScanMs", maximum=33000)
    max_scan = number(response, "maximumScanMs", minimum=mean_scan, maximum=33000)
    latencies = {key: number(response, key, maximum=33000) for key in latency_names}
    lower, mean, median, p95, upper = (latencies[key] for key in latency_names)
    if not lower <= median <= p95 <= upper or not lower <= mean <= upper:
        raise ValueError("Scroll response latency statistics are out of order")
    result = {
        "runID": run_id, "queuedIntents": queued, "observedResponses": observed, "unobservedIntents": unobserved,
        "coverage": coverage, "lastVerticalPixels": final, "scans": scans, "invalidMarkerScans": invalid,
        "unsupportedScans": unsupported, "meanScanMs": mean_scan, "maximumScanMs": max_scan, **latencies,
    }
    if version == 2:
        cumulative = response["cumulativeCompletion"]
        if (not isinstance(cumulative, dict)
                or set(cumulative) != {"confirmedIntents", *latency_names}
                or type(cumulative["confirmedIntents"]) is not int
                or number(cumulative, "confirmedIntents", maximum=maximum_commands, integer=True) != queued):
            raise ValueError("Cumulative confirmation must cover every queued intent")
        values = {key: number(cumulative, key, maximum=33000) for key in latency_names}
        lo, avg, p50, p95, hi = (values[key] for key in latency_names)
        if (not lo <= p50 <= p95 <= hi or not lo <= avg <= hi
                or lo > lower + 1e-9 or hi + 1e-9 < upper
                or avg * queued + 1e-6 < mean * observed):
            raise ValueError("Cumulative confirmation statistics disagree with the observed subset")
        result["cumulativeCompletion"] = {"confirmedIntents": queued, **values}
    return result


def summarize(driver, viewer, host, fixture, host_performance=None, viewer_response=_NO_RESPONSE, *, scroll_seconds=30):
    if (number(driver, "version", integer=True) != 1 or driver["active"] is not False
            or driver["completed"] is not True or number(driver, "terminalReason", integer=True) != 0):
        raise ValueError("Scroll report must be a completed version 1 run")
    maximum_commands = 2800 if scroll_seconds == 45 else 2000
    attempts = number(driver, "attempts", minimum=1, maximum=maximum_commands, integer=True)
    queued = number(driver, "queued", maximum=maximum_commands, integer=True)
    if attempts != queued:
        raise ValueError("Completed driver has unqueued attempts")
    origin = number(driver, "sessionStartUptime", minimum=0.001)
    start = number(driver, "startUptime", minimum=origin)
    end = number(driver, "endUptime", minimum=start)
    if type(scroll_seconds) is not int or scroll_seconds not in (10, 30, 45):
        raise ValueError("Scroll duration must be 10, 30 or 45 seconds")
    requested = driver.get("requestedSeconds", 30)
    if type(requested) is not int or requested != scroll_seconds:
        raise ValueError("Driver requested duration differs from selected trial")
    duration = number(driver, "elapsedSeconds", minimum=scroll_seconds - .1,
                      maximum={10: 10.5, 30: 32, 45: 47}[scroll_seconds])
    if scroll_seconds == 10 and not 50 <= attempts / duration <= 61:
        raise ValueError("Short diagnostic driver has insufficient 60Hz intent admission")
    if abs(end - start - duration) > 0.001:
        raise ValueError("Driver duration disagrees with its clock")
    interior = [(b - a, row) for a, b, row in windows(viewer)
                if a >= start - origin + 2 and b <= end - origin - 1]
    seconds = sum(interval for interval, _ in interior)
    if (seconds < duration - 9 if scroll_seconds in (30, 45)
            else seconds < 5 or len(interior) < 4):
        raise ValueError("Viewer report has insufficient coverage of the driver interval")
    weighted = [(number(row, "decodedFPS", maximum=500) * interval, interval, row)
                for interval, row in interior]
    frames = sum(count for count, _, _ in weighted)
    if not frames:
        raise ValueError("No decoded frames during the driver interval")
    maxima = ("maximumDecodeMs", "maximumDecodedACKLocalSendMs", "maximumHeaderReadMs",
              "maximumBodyReadMs", "maximumDecryptMs")
    viewer_result = {
        "measuredSeconds": seconds, "sampleWindows": len(interior),
        "estimatedDecodedFrames": frames, "decodedFPS": frames / seconds,
        "frameWeightedMeanDecodeMs": sum(n * number(r, "meanDecodeMs") for n, _, r in weighted) / frames,
        "meanVideoMbps": sum(dt * number(r, "videoMbps") for _, dt, r in weighted) / seconds,
        "decodedTextureGaps": None,
        "maximumDecodedTextureGapMs": None,
        "actualAVDisplayFPS": None,
        **{key: max(number(row, key) for _, row in interior) for key in maxima},
    }

    completion_keys = ("decodedCompletionFrames", "decodedCompletionGaps", "maximumDecodedCompletionGapMs")
    completion = []
    missing_completion = False
    for _, row in interior:
        present = [key for key in completion_keys if key in row]
        if not present:
            missing_completion = True
            continue
        if len(present) != len(completion_keys):
            raise ValueError("Incomplete decode completion cadence sample")
        frames = number(row, completion_keys[0], integer=True)
        gaps = number(row, completion_keys[1], maximum=frames, integer=True)
        completion.append((frames, gaps, number(row, completion_keys[2])))
    viewer_result["decoderCompletionCadence"] = None if missing_completion else {
        "decodedCompletionFrames": sum(n for n, _, _ in completion),
        "decodedCompletionGaps": sum(n for _, n, _ in completion),
        "maximumDecodedCompletionGapMs": max(gap for _, _, gap in completion),
    }

    counts = ("receivedInputMessages", "validatedInputMessages", "validScrollMessages",
              "acceptedInputMessages", "acceptedScrollMessages", "benchmarkRejectedMessages",
              "postedNonzeroScrollEvents", "roundedZeroScrollMessages")
    host_windows = [
        (b - a, {key: number(row, key, integer=True) for key in counts}, row)
        for a, b, row in windows(host, explicit_interval=True)
    ]
    accepted_windows = [window for window in host_windows if window[1]["acceptedScrollMessages"]]
    if not accepted_windows:
        rejected = sum(totals["benchmarkRejectedMessages"] for _, totals, _ in host_windows)
        raise ValueError(f"No host windows recorded accepted scroll ({rejected} benchmark rejections)")

    if scroll_seconds == 10 and any(
            totals["benchmarkRejectedMessages"] or totals["roundedZeroScrollMessages"]
            for _, totals, _ in host_windows):
        raise ValueError("Short diagnostic Host recorded rejected or zero scroll admission")

    def summarize_host(selected):
        result = {key: sum(row[key] for _, row, _ in selected) for key in counts}
        result["sampleWindows"] = len(selected)
        result["sampleSeconds"] = sum(dt for dt, _, _ in selected)
        for name in ("mainWait", "handling", "benchmarkGuard"):
            timings = [row[name] for _, _, row in selected if name in row or name != "benchmarkGuard"]
            if not timings:
                continue
            n = sum(number(t, "count", integer=True) for t in timings)
            result[name] = {
                "count": n,
                "meanMilliseconds": sum(number(t, "count", integer=True) * number(t, "meanMilliseconds")
                                        for t in timings if t["count"]) / n if n else None,
                "maximumMilliseconds": max((number(t, "maxMilliseconds") for t in timings if t["count"]),
                                           default=None),
            }
        return result

    if number(fixture, "scrollStarted", integer=True) != 1:
        raise ValueError("Fixture recorded no scroll start")
    first_event = number(fixture, "firstScrollUptime", minimum=0.001)
    last_event = number(fixture, "lastScrollUptime", minimum=first_event)
    first_draw = number(fixture, "firstDistinctDrawUptime", minimum=first_event)
    last_draw = number(fixture, "lastDistinctDrawUptime", minimum=first_draw)
    number(fixture, "finishedUptime", minimum=max(last_event, last_draw))
    fixture_numbers = ("maximumScrollEventGapMs", "maximumDistinctDrawGapMs")
    fixture_counts = ("receivedScrollEvents", "distinctDraws", "scrollEventGapsOver25ms",
                      "distinctDrawGapsOver25ms")
    fixture_result = {
        "scrollEventSpanSeconds": last_event - first_event,
        "distinctDrawSpanSeconds": last_draw - first_draw,
        "firstScrollToFirstDrawMs": (first_draw - first_event) * 1000,
        "cumulativeScrollDX": number(fixture, "cumulativeScrollDX", minimum=-1e9),
        "cumulativeScrollDY": number(fixture, "cumulativeScrollDY", minimum=-1e9),
        "queuedVerticalPixels": queued * 3,
        "verticalPixelsDifferenceFromQueued": number(fixture, "cumulativeScrollDY", minimum=-1e9) - queued * 3,
        **{key: number(fixture, key, integer=True) for key in fixture_counts},
        **{key: number(fixture, key) for key in fixture_numbers},
    }
    result = {
        "driver": {"requestedSeconds": scroll_seconds, "queuedIntents": queued, "elapsedSeconds": duration, "attemptsPerSecond": attempts / duration,
                   "gapsOver25Milliseconds": number(driver, "gapsOver25Milliseconds", integer=True),
                   "maximumGapMilliseconds": number(driver, "maximumGapMilliseconds")},
        "viewerDriverInterior": viewer_result,
        "hostAcceptedScrollWindows": summarize_host(accepted_windows),
        "hostAllInputWindows": summarize_host(host_windows),
        "fixtureAppKit": fixture_result,
        "limits": [
            "Synthetic scroll intents exercise the normal queue and transport. Physical gestures were not measured.",
            "Queue acceptance counts intents before coalescing. Host and fixture event counts may differ.",
            "Input windows use the host clock and are not synchronized to viewer uptime.",
            "The AV scroll driver does not exercise Metal texture-ready gap counters.",
            "Decoder completion gaps measure successful decode and submission cadence, not display timing.",
            "AppKit draw callbacks and viewer decode do not confirm actual display presentation.",
        ],
    }
    if viewer_response is not _NO_RESPONSE:
        result["decodedResponseLatency"] = summarize_response(viewer_response, origin, queued, fixture, scroll_seconds=scroll_seconds)
        result["limits"].append(
            "Decoded response latency uses Viewer uptime from scroll intent admission to decode completion "
            "for the newest intent represented by each matched fixture marker. "
            "Coverage describes only the observed subset; skipped responses may have different timings. "
            "This does not measure display presentation or physical input latency."
        )
        if "cumulativeCompletion" in result["decodedResponseLatency"]:
            result["limits"].append(
                "Cumulative completion covers every queued intent through the first decoded marker "
                "confirming its cumulative effect. It is an upper bound on first decode inclusion, "
                "not proof that each intermediate position was displayed or that a physical touch was measured."
            )
    if host_performance is not None:
        rows = [row for _, _, row in windows(host_performance, explicit_interval=True)]
        result["hostCaptureReportEntireSession"] = {
            "sampleWindows": len(rows),
            "rawReplacements": sum(number(row, "rawReplacements", integer=True) for row in rows),
            "maximumDecodedACKMilliseconds": max((number(row, "maxDecodedACKMilliseconds")
                                                  for row in rows if "maxDecodedACKMilliseconds" in row), default=None),
        }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("viewer-scroll", "viewer-performance", "host-input", "fixture"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    parser.add_argument("--host-performance", type=Path)
    parser.add_argument("--viewer-response", type=Path, help="Summarize the matched decoded-marker response report")
    parser.add_argument("--scroll-seconds", type=int, choices=(10, 30, 45), default=30)
    args = parser.parse_args()
    try:
        report = summarize(read(args.viewer_scroll), read(args.viewer_performance), read(args.host_input),
                           read(args.fixture, fixture=True),
                           read(args.host_performance) if args.host_performance else None,
                           read(args.viewer_response) if args.viewer_response else _NO_RESPONSE,
                           scroll_seconds=args.scroll_seconds)
        print(json.dumps(report, indent=2, allow_nan=False))
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f"Invalid benchmark report: {error}\n")


if __name__ == "__main__":
    main()

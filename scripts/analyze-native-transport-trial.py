#!/usr/bin/env python3
"""Join authenticated video identifiers across host and viewer diagnostic reports."""
import argparse
import json
import math
import runpy
from pathlib import Path

HOST_TIMES = ("capturedNs", "encodeSubmitNs", "encodeCallbackNs", "encodeHandledNs",
              "sendEnqueueNs", "localSendCompletionNs", "localSendHandledNs",
              "decodedACKEntryNs", "decodedACKValidatedNs")


def numeric(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def analyze(host, viewer, warmup=5, performance=None, extended=False):
    collector = runpy.run_path(str(Path(__file__).with_name("measure-av-viewer.py")))
    collector["validate_decode_gaps"](viewer, viewer["elapsedSeconds"],
                                      maximum_frames=2048 if extended else 128)
    window_start, window_end, duration, eligible_count = warmup, viewer["elapsedSeconds"], None, None
    if performance is not None:
        common = runpy.run_path(str(Path(__file__).with_name("measure-viewer.py")))
        # The collector's merge validator handles only rolling windows up to60.
        if not isinstance(performance, list) or not 2 <= len(performance) <= 650:
            raise ValueError("Invalid merged performance sample count")
        collected = []
        offset = 0
        while offset < len(performance):
            if offset == 0:
                chunk = performance[:60]
            else:
                # Two validated overlap rows let even a one-row final tail
                # satisfy the rolling validator's three-sample minimum.
                chunk = performance[offset - 2:offset + 58]
            common["merge_samples"](collected, chunk)
            offset = len(collected)
        if abs(performance[-1]["elapsedSeconds"] - viewer["elapsedSeconds"]) > 3:
            raise ValueError("Viewer trace does not track the measured report end")
        if any(row.get("sessionStartUptime") != viewer["sessionStartUptime"] for row in performance):
            raise ValueError("Viewer session origins disagree")
        intervals = []
        for previous, row in zip(performance, performance[1:]):
            dt = row["elapsedSeconds"] - previous["elapsedSeconds"]
            if not .999 <= dt <= 2:
                raise ValueError("Missing performance interval")
            if previous["elapsedSeconds"] >= warmup:
                count = row.get("decodedCompletionFrames")
                if type(count) is not int or count < 0:
                    raise ValueError("Exact completion counts required")
                intervals.append((previous["elapsedSeconds"], row["elapsedSeconds"], count))
        if not intervals:
            raise ValueError("No complete postwarmup performance intervals")
        window_start, window_end = intervals[0][0], intervals[-1][1]
        duration = window_end - window_start
        eligible_count = sum(item[2] for item in intervals)
        if duration <= 0 or eligible_count <= 0 or viewer["elapsedSeconds"] + 3 < window_end:
            raise ValueError("No eligible decoded cohort")
    if (host.get("version") != 1 or host.get("stopped") != 1 or not numeric(host.get("runID"))
            or host["runID"] == 0 or host.get("maximumFrames") != 45000):
        raise ValueError("Host trace must be a final version 1 snapshot")
    trace = host["trace"]
    rows = trace["frames"]
    if not isinstance(rows, list) or len(rows) > 45000:
        raise ValueError("Host frame retention exceeded")
    by_id = {}
    previous = -1
    for row in rows:
        timestamp = row["timestampUs"]
        if type(timestamp) is not int or not previous < timestamp < 2**64:
            raise ValueError("Host identifiers must increase")
        previous = timestamp
        if any(not numeric(row[k]) for k in HOST_TIMES if k in row):
            raise ValueError("Invalid host clock")
        if row["encodeSubmitNs"] < row["capturedNs"]:
            raise ValueError("Host submit predates capture")
        by_id[timestamp] = row
    if viewer.get("version") != 1 or not isinstance(viewer.get("frames"), list) or len(viewer["frames"]) > (2048 if extended else 128):
        raise ValueError("Invalid bounded viewer trace")
    if viewer["totalGaps"] != len(viewer["frames"]) + viewer["omittedGaps"]:
        raise ValueError("Viewer retained gap count mismatch")
    matches = []
    for gap in viewer["frames"]:
        if any(not numeric(gap[k]) for k in ("gapMs", "decodeMs", "completedElapsedSeconds")):
            raise ValueError("Invalid viewer timing")
        if performance is not None and not window_start < gap["completedElapsedSeconds"] <= window_end:
            continue
        row = by_id.get(gap["payloadTimestampUs"])
        if row is None:
            matches.append({"payloadTimestampUs": gap["payloadTimestampUs"], "matched": False})
            continue
        def delta(start, end):
            if start not in row or end not in row:
                return None
            if row[end] < row[start]:
                raise ValueError(f"Nonmonotonic host stage {start}/{end}")
            return (row[end] - row[start]) / 1e6
        stages = {
            "captureToEncodeMs": delta("capturedNs", "encodeSubmitNs"),
            "encodeMs": delta("encodeSubmitNs", "encodeCallbackNs"),
            "encodeDispatchMs": delta("encodeCallbackNs", "encodeHandledNs"),
            "encodeHandledToSendMs": delta("encodeHandledNs", "sendEnqueueNs"),
            "localSendMs": delta("sendEnqueueNs", "localSendCompletionNs"),
            "localSendDispatchMs": delta("localSendCompletionNs", "localSendHandledNs"),
            "decodedACKMs": delta("sendEnqueueNs", "decodedACKEntryNs"),
            "ACKValidationMs": delta("decodedACKEntryNs", "decodedACKValidatedNs"),
        }
        if row.get("encodedBytes") is not None and row["encodedBytes"] != gap["payloadBytes"]:
            raise ValueError("Matched frame payload sizes disagree")
        if row.get("keyframe") is not None and row["keyframe"] != gap["keyframe"]:
            raise ValueError("Matched frame keyframe flags disagree")
        previous_row = by_id.get(gap.get("previousPayloadTimestampUs"))
        upstream_interval = ((row["sendEnqueueNs"] - previous_row["sendEnqueueNs"]) / 1e6
                             if previous_row and "sendEnqueueNs" in previous_row and "sendEnqueueNs" in row else None)
        labels = []
        if gap.get("bodyReadMs", 0) > 25:
            labels.append("viewer full-body wait exceeded 25ms")
        if gap.get("headerReadMs", 0) > 25:
            labels.append("viewer header wait exceeded 25ms, including source idle")
        if gap["decodeMs"] > 25:
            labels.append("viewer parse/dispatch/decode exceeded 25ms")
        if stages["encodeMs"] is not None and stages["encodeMs"] > 25:
            labels.append("host encode callback exceeded 25ms")
        matches.append(dict(matched=True, startup=gap["completedElapsedSeconds"] <= window_start,
                            viewer=gap, hostStages=stages, hostEncodedBytes=row.get("encodedBytes"),
                            hostSendIntervalMs=upstream_interval, observations=labels))
    if matches and not any(item["matched"] for item in matches):
        raise ValueError("No viewer gap identifiers match this host trace")
    return {
        "measuredStartSeconds": window_start, "measuredEndSeconds": window_end,
        "measuredSeconds": duration, "eligibleDecodedCompletions": eligible_count,
        "retainedEligibleGapCount": len(matches),
        "gapIntervalBoundaryRule": "Select by completion in (start,end]; a selected gap may start before the first boundary.",
        "keyframeDenominator": None,
        "hostRunID": host["runID"], "retainedHostFrames": len(rows),
        "omittedHostFrames": trace["omittedFrames"], "viewerTotalGaps": viewer["totalGaps"],
        "viewerOmittedGaps": viewer["omittedGaps"], "retainedGapMatches": matches,
        "matchedCount": sum(m["matched"] for m in matches),
        "postwarmupMatchedCount": sum(m["matched"] and not m["startup"] for m in matches),
        "limits": [
            "Exact payload timestamps identify frames. Absolute host and iPad clocks are never subtracted.",
            "Viewer gaps retain only the first configured 128 or 2048. Host records only the first 45000 encode submissions.",
            "A gap-only viewer trace cannot identify the whole decoded cohort by payload ID; all-frame key/nonkey denominators are unavailable.",
            "Same-frame stage observations do not isolate wire transit or prove retransmission causality.",
            "Decode completion does not establish actual presentation timing.",
            "Run identity must be checked against the controlled collection record; payload IDs alone do not authenticate an archive pairing.",
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host-trace", type=Path, required=True)
    parser.add_argument("--viewer-gaps", type=Path, required=True)
    parser.add_argument("--performance", type=Path, help="Merged exact-count performance report for this viewer session")
    parser.add_argument("--extended-decode-gap-trace", action="store_true")
    parser.add_argument("--warmup", type=float, default=5)
    args = parser.parse_args()
    try:
        if not math.isfinite(args.warmup) or args.warmup < 0:
            raise ValueError("Invalid warmup")
        with args.host_trace.open("rb") as source:
            host_raw = source.read(32 * 1024 * 1024 + 1)
        if len(host_raw) > 32 * 1024 * 1024:
            raise ValueError("Host trace exceeds 32MiB")
        host = json.loads(host_raw)
        with args.viewer_gaps.open("rb") as source:
            raw = source.read(2 * 1024 * 1024 + 1)
        if len(raw) > 2 * 1024 * 1024:
            raise ValueError("Viewer trace exceeds 2MiB")
        viewer = json.loads(raw)
        performance = json.loads(args.performance.read_text()) if args.performance else None
        print(json.dumps(analyze(host, viewer, args.warmup, performance, args.extended_decode_gap_trace), indent=2, allow_nan=False))
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, f"Invalid trace: {error}\n")


if __name__ == "__main__":
    main()

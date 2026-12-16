#!/usr/bin/env python3
"""Bound application-leg delays using causal timestamps and a bounded relative clock drift."""
import argparse
import bisect
import json
import math
from pathlib import Path


def integer(record, key, minimum=0):
    value = record[key]
    if type(value) is not int or not minimum <= value < 2**64:
        raise ValueError(f"Invalid integer {key}")
    return value


def unique(rows, key, maximum):
    if not isinstance(rows, list) or not 1 <= len(rows) <= maximum:
        raise ValueError(f"Invalid bounded {key} records")
    result = {}
    for row in rows:
        identity = integer(row, key, 1)
        if identity in result:
            raise ValueError(f"Duplicate {key}")
        result[identity] = row
    return result


def analyze(viewer, host, frames, drift_ppm=200):
    if not math.isfinite(drift_ppm) or not 0 <= drift_ppm <= 10000:
        raise ValueError("Invalid drift assumption")
    if viewer.get("version") != 1 or viewer.get("completed") is not True:
        raise ValueError("Viewer trace must be complete")
    if viewer.get("invalidCorrelations", 0) != 0:
        raise ValueError("Viewer correlation was invalidated")
    if viewer.get("markerRunID", viewer["runID"]) != viewer["runID"]:
        raise ValueError("Foreign marker run identifier")
    if host.get("version", 1) != 1 or host.get("omitted", 0) != 0:
        raise ValueError("Incomplete host command trace")
    if integer(viewer, "runID", 1) != integer(host, "runID", 1):
        raise ValueError("Command run identifiers disagree")
    if frames.get("version") != 1 or frames.get("stopped") != 1:
        raise ValueError("Host frame trace must be final")
    commands = unique(viewer["commands"], "ordinal", 2000)
    inputs = unique(host["records"], "seq", 12000)
    encoded = unique(frames["trace"]["frames"], "timestampUs", 45000)
    if sorted(commands) != list(range(1, len(commands) + 1)):
        raise ValueError("Viewer command ordinals are incomplete")
    events = []
    prior_send = 0
    prior_sequence = 0
    sequence_starts = {}
    for ordinal, command in commands.items():
        seq = integer(command, "wireSequence", 1)
        sent = integer(command, "wireStartNs", 1)
        enqueued = integer(command, "enqueueNs", 1)
        decode_start = integer(command, "decodeStartNs", 1)
        decode_end = integer(command, "decodeCompletionNs", 1)
        pts = integer(command, "packetTimestampUs", 1)
        if not enqueued <= sent <= decode_start <= decode_end or sent < prior_send:
            raise ValueError("Noncausal viewer command timestamps")
        prior_send = sent
        if seq < prior_sequence or sequence_starts.get(seq, sent) != sent:
            raise ValueError("Inconsistent coalesced wire sequence")
        prior_sequence = seq
        sequence_starts[seq] = sent
        if command.get("confirmedOrdinal", ordinal) < ordinal or command.get("confirmedOrdinal", ordinal) > len(commands):
            raise ValueError("Invalid cumulative marker confirmation")
        if seq not in inputs or pts not in encoded:
            raise ValueError("Missing matched host sequence or frame")
        if inputs[seq].get("disposition") != 1:
            raise ValueError("Command was not posted by the guarded host")
        received = integer(inputs[seq], "receivedNs", 1)
        if encoded[pts].get("discarded", 0) != 0 or encoded[pts].get("localSendSucceeded", 1) != 1:
            raise ValueError("Matched response frame was discarded or send failed")
        frame_sent = integer(encoded[pts], "sendEnqueueNs", 1)
        if "startUptimeNs" in host and received < integer(host, "startUptimeNs"):
            raise ValueError("Host command predates session")
        if "endUptimeNs" in host and received > integer(host, "endUptimeNs"):
            raise ValueError("Host command exceeds session")
        if "startUptimeNs" in frames and frame_sent < integer(frames, "startUptimeNs"):
            raise ValueError("Host frame predates session")
        if "snapshotUptimeNs" in frames and frame_sent > integer(frames, "snapshotUptimeNs"):
            raise ValueError("Host frame exceeds snapshot")
        if frame_sent < received:
            raise ValueError("Matched response frame predates command receipt")
        ack = encoded[pts].get("decodedACKEntryNs")
        if ack is not None:
            validated = integer(encoded[pts], "decodedACKValidatedNs", 1)
            if type(ack) is not int or ack < frame_sent or validated < ack:
                raise ValueError("Invalid matched decoded ACK")
        events.append(dict(ordinal=ordinal, wireSequence=seq, packetTimestampUs=pts,
                           sent=sent, received=received, frameSent=frame_sent,
                           decodeStart=decode_start, decodeEnd=decode_end, ack=ack))
    anchor = min(event["sent"] for event in events)
    latest = max(event["decodeEnd"] for event in events)
    if latest - anchor > 120_000_000_000:
        raise ValueError("Expected one bounded independent scroll run")
    drift = drift_ppm / 1_000_000
    constraints = []
    for event in events:
        constraints.append((event["sent"] - anchor, None, event["received"] - event["sent"]))
        constraints.append((event["decodeStart"] - anchor, event["frameSent"] - event["decodeStart"], None))
        if event["ack"] is not None:
            constraints.append((event["decodeEnd"] - anchor, None, event["ack"] - event["decodeEnd"]))
    constraints.sort(key=lambda item: item[0])
    times = [item[0] for item in constraints]

    # At t, lower=max_i(L_i-r*abs(t-t_i)); upper=min_i(U_i+r*abs(t-t_i)).
    # Prefix/suffix transforms evaluate both neighboring halves in O(log n).
    prefix_lower, prefix_upper, suffix_lower, suffix_upper = [], [], [], []
    lo, hi = -math.inf, math.inf
    for time, lower_bound, upper_bound in constraints:
        if lower_bound is not None: lo = max(lo, lower_bound + drift * time)
        if upper_bound is not None: hi = min(hi, upper_bound - drift * time)
        prefix_lower.append(lo); prefix_upper.append(hi)
    lo, hi = -math.inf, math.inf
    for time, lower_bound, upper_bound in reversed(constraints):
        if lower_bound is not None: lo = max(lo, lower_bound - drift * time)
        if upper_bound is not None: hi = min(hi, upper_bound + drift * time)
        suffix_lower.append(lo); suffix_upper.append(hi)
    suffix_lower.reverse(); suffix_upper.reverse()

    def envelope(absolute_time):
        time = absolute_time - anchor
        left = bisect.bisect_right(times, time) - 1
        right = bisect.bisect_left(times, time)
        lower, upper = -math.inf, math.inf
        if left >= 0:
            lower = max(lower, prefix_lower[left] - drift * time)
            upper = min(upper, prefix_upper[left] + drift * time)
        if right < len(times):
            lower = max(lower, suffix_lower[right] + drift * time)
            upper = min(upper, suffix_upper[right] - drift * time)
        if lower > upper + .001:
            raise ValueError("Inconsistent causal clock-offset envelope")
        return lower, upper

    # Check every constraint timestamp, including between command endpoints.
    for time in set(times):
        envelope(anchor + time)
    lower, upper = envelope(anchor)
    results = []
    previous_event = None
    for event in events:
        forward = event["received"] - event["sent"]
        reverse = event["decodeStart"] - event["frameSent"]
        forward_lower, forward_upper = envelope(event["sent"])
        reverse_lower, reverse_upper = envelope(event["decodeStart"])
        def interval(lo, hi):
            lo, hi = max(0, lo) / 1e6, max(0, hi) / 1e6
            if lo > hi:
                raise ValueError("Inconsistent directional interval")
            width = hi - lo
            return dict(minimumMs=lo, maximumMs=hi, widthMs=width,
                        assessment="unidentifiable: width exceeds 20 ms" if width > 20 else "bounded under stated clock assumption")
        adjacent_change = None
        if previous_event is not None:
            send_delta = event["sent"] - previous_event["sent"]
            decode_delta = event["decodeStart"] - previous_event["decodeStart"]
            if decode_delta < 0:
                raise ValueError("Decoded confirmations went backwards")
            forward_change = (event["received"] - previous_event["received"]) - send_delta
            return_change = decode_delta - (event["frameSent"] - previous_event["frameSent"])
            def signed_change(value, elapsed):
                uncertainty = drift * abs(elapsed)
                return dict(estimateMs=value / 1e6, minimumMs=(value - uncertainty) / 1e6,
                            maximumMs=(value + uncertainty) / 1e6,
                            driftUncertaintyMs=uncertainty / 1e6)
            adjacent_change = dict(
                previousOrdinal=previous_event["ordinal"],
                sameWireSequence=event["wireSequence"] == previous_event["wireSequence"],
                sameResponsePacket=event["packetTimestampUs"] == previous_event["packetTimestampUs"],
                forwardApplicationLeg=signed_change(forward_change, send_delta),
                returnApplicationLeg=signed_change(return_change, decode_delta),
                provenance="Signed adjacent application-leg change; absolute clock offset cancels. Interval uses the configured relative drift bound.")
        results.append(dict(ordinal=event["ordinal"], wireSequence=event["wireSequence"],
                            packetTimestampUs=event["packetTimestampUs"],
                            forwardApplicationLeg=interval(forward - forward_upper, forward - forward_lower),
                            returnApplicationLeg=interval(reverse + reverse_lower, reverse + reverse_upper),
                            adjacentCommandChange=adjacent_change))
        previous_event = event
    return dict(version=1, runID=viewer["runID"], driftPPM=drift_ppm,
                measuredSpanSeconds=(latest - anchor) / 1e9,
                offsetAtAnchorNs=dict(minimum=lower, maximum=upper),
                commands=results, assumptions=[
                    "Mac minus iPad offset changes by at most driftPPM times the distance between any pair of iPad timestamps.",
                    "Per-event feasible bounds use all earlier and later causal constraints under that drift assumption.",
                    "Host input receive follows the matching iPad send-pump call; host frame send precedes matching decode start.",
                    "A matching host decoded ACK follows that frame's iPad decode completion.",
                    "Directional application legs include encryption, queue dispatch, parsing and scheduling. They do not isolate wire propagation.",
                    "Each archive group is one independent run. Source IDs and trusted collection provenance establish its pairing.",
                ])


def read(path, limit):
    with path.open("rb") as source:
        raw = source.read(limit + 1)
    if len(raw) > limit:
        raise ValueError("Report exceeds size bound")
    return json.loads(raw)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("viewer", "host", "frames", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--drift-ppm", type=float, default=200)
    args = parser.parse_args()
    try:
        result = analyze(read(args.viewer, 2 << 20), read(args.host, 8 << 20),
                         read(args.frames, 32 << 20), args.drift_ppm)
        args.output.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f"Invalid direction evidence: {error}\n")


if __name__ == "__main__":
    main()

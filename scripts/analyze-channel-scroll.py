#!/usr/bin/env python3
"""Join bounded authenticated channel stages to completed scroll evidence offline.

Use --viewer/--host for scroll-command reports and --viewer-channel/--host-channel
for numeric channel reports. Device uptime origins are never subtracted.
"""
import argparse
from bisect import bisect_left, bisect_right
import json
import math
import re
from pathlib import Path

MAX_BYTES = 32 * 1024 * 1024


def read(path):
    with path.open('rb') as source:
        data = source.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError('Report exceeds byte bound')
    return json.loads(data)


def integer(value, minimum=0):
    if type(value) is not int or not minimum <= value < 2**64:
        raise ValueError('Invalid bounded integer')
    return value


def distribution(values):
    ordered = sorted(values)
    return ({'count': len(values), 'mean': sum(values)/len(values),
             'p95': ordered[math.ceil(.95*len(values))-1],
             'maximum': ordered[-1]} if values else {'count': 0})


def channel(report, side):
    if not isinstance(report, dict) or report.get('schema') != 1 or report.get('side') != side:
        raise ValueError('Invalid channel schema or side')
    if not re.fullmatch(r'[0-9a-fA-F]{32}', report.get('runID', '')):
        raise ValueError('Invalid channel run identity')
    if not re.fullmatch(r'[0-9a-fA-F-]{36}', report.get('channelID', '')):
        raise ValueError('Invalid channel identity')
    if not re.fullmatch(r'[0-9a-f]{32}', report.get('sessionID', '')):
        raise ValueError('Invalid authenticated session identity')
    start, snapshot = integer(report.get('startedNs'), 1), integer(report.get('snapshotNs'), 1)
    if snapshot < start or type(report.get('closed')) is not int or report['closed'] not in (0, 1):
        raise ValueError('Invalid channel snapshot interval')
    capacity = integer(report.get('capacity'), 1)
    if capacity > 65536 or integer(report.get('dropped')):
        raise ValueError('Truncated channel evidence')
    rows = report.get('rows')
    if not isinstance(rows, list) or not 1 <= len(rows) <= capacity:
        raise ValueError('Invalid channel row bound')
    groups = {}
    for row in rows:
        if not isinstance(row, list) or len(row) != 6:
            raise ValueError('Invalid channel row')
        event, identity, kind, key, ns, value = [integer(v) for v in row]
        if event not in range(1, 11) or not identity or kind not in (0, 1, 2) or not start <= ns <= snapshot:
            raise ValueError('Invalid channel event')
        category = 'send' if event <= 4 else 'receive'
        group = groups.setdefault((category, identity), {})
        if event in group:
            raise ValueError('Duplicate channel event')
        group[event] = row
    sends, receives, pauses = {}, {}, []
    for (category, identity), group in groups.items():
        if category == 'send':
            if set(group) != {1, 2, 3, 4}:
                raise ValueError('Incomplete local send evidence')
            order = [group[e] for e in (1, 2, 3, 4)]
            keys = {(r[2], r[3]) for r in order}
            if len(keys) != 1 or order[0][2] not in (1, 2) or not order[0][3]:
                raise ValueError('Inconsistent send authentication key')
            if order[-1][5] != 1:
                raise ValueError('Failed local send')
            key = next(iter(keys))
            if key in sends:
                raise ValueError('Duplicate authenticated send key')
            sends[key] = group
        else:
            # An outstanding final header receive is expected in a live snapshot.
            if set(group) <= {5, 6, 7}:
                if 5 not in group or (7 in group and 6 not in group):
                    raise ValueError('Incomplete raw receive stages')
                raw = [group[e][4] for e in (5, 6, 7) if e in group]
                if raw != sorted(raw):
                    raise ValueError('Raw receive stages went backwards')
                continue
            if not {5, 6, 7, 8} <= set(group):
                raise ValueError('Incomplete authenticated receive evidence')
            order = [group[e] for e in (5, 6, 7, 8)]
            auth = group[8]
            if auth[2] not in (1, 2) or not auth[3]:
                raise ValueError('Unauthenticated receive key')
            if any(r[2:4] not in ([0, 0], auth[2:4]) for r in order):
                raise ValueError('Inconsistent receive authentication key')
            key = tuple(auth[2:4])
            if key in receives:
                raise ValueError('Duplicate authenticated receive key')
            receives[key] = group
            if 9 in group or 10 in group:
                if not {9, 10} <= set(group) or group[9][4] < auth[4] or group[10][4] < group[9][4]:
                    raise ValueError('Incomplete read pause')
                if auth[2] != 1:
                    raise ValueError('Read pause must belong to input')
                if any(group[e][2:4] != auth[2:4] for e in (9, 10)):
                    raise ValueError('Pause authentication key differs')
                pauses.append((group[9][4], group[10][4]))
        if any(a[4] > b[4] for a, b in zip(order, order[1:])):
            raise ValueError('Local channel stages went backwards')
    raw_reads = [g for (category, _), g in groups.items() if category == 'receive' and 5 in g]
    raw_reads.sort(key=lambda g: g[5][4])
    for previous, current in zip(raw_reads, raw_reads[1:]):
        if 7 not in previous or previous.get(8, previous[7])[4] > current[5][4]:
            raise ValueError('Overlapping or incomplete serial receives')
    request_times = [g[5][4] for g in raw_reads]
    if any((index := bisect_left(request_times, a)) < len(request_times) and request_times[index] < b
           for a, b in pauses):
        raise ValueError('Header request inside read pause')
    ordered_pauses = sorted(pauses)
    if any(a[1] > b[0] for a, b in zip(ordered_pauses, ordered_pauses[1:])):
        raise ValueError('Overlapping read pauses')
    return sends, receives, pauses, raw_reads


class IntervalIntegral:
    """Exact integer overlap queries over sorted, disjoint local-clock intervals."""

    def __init__(self, intervals):
        self.starts, self.ends, self.before = [], [], []
        total = 0
        for start, end in intervals:
            self.starts.append(start)
            self.ends.append(end)
            self.before.append(total)
            total += end - start

    def at(self, time):
        index = bisect_right(self.starts, time) - 1
        if index < 0:
            return 0
        return self.before[index] + min(time, self.ends[index]) - self.starts[index]

    def overlap(self, start, end):
        return self.at(end) - self.at(start)


def duration(group, a, b):
    return (group[b][4] - group[a][4]) / 1e6


def analyze(viewer, host, viewer_channel, host_channel, silence_ms=50):
    if not math.isfinite(silence_ms) or silence_ms <= 0:
        raise ValueError('Invalid silence threshold')
    if viewer.get('version') != 1 or host.get('version') != 1:
        raise ValueError('Invalid scroll version')
    run = integer(viewer.get('runID'), 1)
    if host.get('runID') != run or viewer.get('markerRunID') != run:
        raise ValueError('Stale scroll run identity')
    if viewer.get('completed') is not True or integer(viewer.get('invalidCorrelations')) or integer(host.get('omitted')):
        raise ValueError('Incomplete scroll evidence')
    commands, records = viewer.get('commands'), host.get('records')
    if not isinstance(commands, list) or not 1 <= len(commands) <= 2000 or not isinstance(records, list) or len(records) > 12000:
        raise ValueError('Invalid scroll record bound')
    vs, vr, vp, vraw = channel(viewer_channel, 2)
    hs, hr, hp, hraw = channel(host_channel, 1)
    if viewer_channel['sessionID'] != host_channel['sessionID']:
        raise ValueError('Stale authenticated channel session')
    if viewer_channel['runID'].lower() != host_channel['runID'].lower():
        raise ValueError('Stale channel run identity')
    host_by_seq = {}
    for record in records:
        seq = integer(record.get('seq'), 1)
        if seq in host_by_seq:
            raise ValueError('Duplicate Host sequence')
        host_by_seq[seq] = record
    joined = []
    seen = {}
    for ordinal, command in enumerate(commands, 1):
        if command.get('ordinal') != ordinal:
            raise ValueError('Invalid command ordinals')
        seq = integer(command.get('wireSequence'), 1)
        stamp = integer(command.get('packetTimestampUs'))
        enqueue, wire, decode, done = [integer(command.get(k), 1) for k in
                                      ('enqueueNs', 'wireStartNs', 'decodeStartNs', 'decodeCompletionNs')]
        if not enqueue <= wire <= decode <= done or not ordinal <= integer(command.get('confirmedOrdinal'), 1) <= len(commands):
            raise ValueError('Invalid Viewer stages')
        h = host_by_seq.get(seq)
        if h is None or h.get('disposition') != 1:
            raise ValueError('Missing posted Host command')
        v_send, h_read, v_ack, h_ack = vs.get((1, seq)), hr.get((1, seq)), vs.get((2, stamp)), hr.get((2, stamp))
        if any(g is None for g in (v_send, h_read, v_ack, h_ack)):
            raise ValueError('Missing matched authenticated input or ACK stages')
        # These same-device nesting checks reject a previous connection reusing seq.
        if not wire <= v_send[1][4] <= decode or not done <= v_ack[1][4]:
            raise ValueError('Stale Viewer channel evidence')
        received = integer(h.get('receivedNs'), 1)
        if not h_read[8][4] <= received <= integer(h.get('finishedNs'), 1) <= h_ack[8][4]:
            raise ValueError('Stale Host channel evidence')
        if not integer(host.get('startUptimeNs'), 1) <= h_read[8][4] <= integer(host.get('endUptimeNs'), 1):
            raise ValueError('Channel events outside Host report interval')
        if seq in seen and seen[seq] != wire:
            raise ValueError('Coalesced commands disagree on wire start')
        seen[seq] = wire
        segments = {}
        for prefix, group in (('viewerInput', v_send), ('viewerACK', v_ack)):
            for label, a, b in (('Queue', 1, 2), ('Submit', 2, 3), ('ContentProcessed', 3, 4), ('LocalSend', 1, 4)):
                segments[prefix + label + 'Ms'] = duration(group, a, b)
        for prefix, group in (('hostInput', h_read), ('hostACK', h_ack)):
            for label, a, b in (('HeaderPending', 5, 6), ('Body', 6, 7), ('Decrypt', 7, 8)):
                segments[prefix + label + 'Ms'] = duration(group, a, b)
        segments['viewerDecodeToACKCallMs'] = (v_ack[1][4] - done) / 1e6
        segments['hostAuthenticatedInputToACKMs'] = (h_ack[8][4] - h_read[8][4]) / 1e6
        joined.append(dict(ordinal=ordinal, wireSequence=seq, packetTimestampUs=stamp, segmentsMs=segments))
    unique = {row['wireSequence']: row for row in joined}
    # Receive events can be emitted retroactively: sort by local event time.
    read_groups = sorted((g for g in hr.values() if g[8][2] == 1), key=lambda g: g[5][4])
    header_pending = IntervalIntegral((g[5][4], g[6][4] if 6 in g else host_channel['snapshotNs']) for g in hraw)
    pause_intervals = IntervalIntegral(sorted(hp))
    request_times = [g[5][4] for g in hraw]
    silences = []
    for previous, current in zip(read_groups, read_groups[1:]):
        start, end = previous[8][4], current[8][4]
        if end < start:
            raise ValueError('Overlapping serial Host receives')
        if current[8][2] != 1 or current[8][3] not in unique:
            continue
        span = (end-start)/1e6
        armed = header_pending.overlap(start, end) / 1e6
        # After a decrypted command until the next header request the serial loop is unarmed.
        next_index = bisect_left(request_times, start)
        next_request = request_times[next_index] if next_index < len(request_times) else end
        unarmed = max(0, min(end, next_request)-start) / 1e6
        pause = pause_intervals.overlap(start, end) / 1e6
        silences.append(dict(wireSequence=current[8][3], silenceMs=span, headerPendingMs=armed,
                             nonArmedMs=unarmed, pauseOverlapMs=pause,
                             bodyAndDecryptMs=duration(current, 6, 8), large=span >= silence_ms))
    large = [row for row in silences if row['large']]
    candidates = []
    if any(row['headerPendingMs'] >= silence_ms for row in large):
        candidates.append('Host had an outstanding header receive during a large silence; peer scheduling, transport delivery and receive callback scheduling remain candidates.')
    if any(row['nonArmedMs'] >= silence_ms for row in large):
        candidates.append('Host receive loop was not armed for a large gap; compare recorded read pauses and local scheduling.')
    if any(row['pauseOverlapMs'] for row in large):
        candidates.append('Recorded Host read pauses overlap at least one large silence.')
    return dict(version=1, runID=run, channelRunID=viewer_channel['runID'],
                viewerChannelID=viewer_channel['channelID'], hostChannelID=host_channel['channelID'],
                commands=len(joined), uniqueWireGroups=len(unique),
                perCommandSegmentsMs={k: distribution([r['segmentsMs'][k] for r in joined]) for k in joined[0]['segmentsMs']},
                uniqueWireSegmentsMs={k: distribution([r['segmentsMs'][k] for r in unique.values()]) for k in joined[0]['segmentsMs']},
                configuredServiceClass={'viewer': viewer_channel.get('configuredServiceClass'), 'host': host_channel.get('configuredServiceClass')},
                silenceThresholdMs=silence_ms, hostSilences=silences,
                largeSilences={k: distribution([r[k] for r in large]) for k in
                               ('silenceMs', 'headerPendingMs', 'nonArmedMs', 'pauseOverlapMs', 'bodyAndDecryptMs')},
                rows=joined, candidates=candidates,
                limits=['All subtractions use a single device uptime clock; no one-way network latency is inferred.',
                        'Authenticated input sequence and decoded ACK timestamp identify joins; local nesting rejects stale sessions.',
                        'ContentProcessed is a local Network.framework completion, not remote receipt.',
                        'Pending header time includes peer inactivity, network delivery and callback scheduling; it does not prove a network stall.',
                        'Silence intervals run from the preceding authenticated input decrypt to the matched input decrypt; intervening ACKs do not erase input gaps.',
                        'Non-armed duration measures the initial gap after the preceding authenticated input decrypt until the next header request. Unclassified receive completion work is not assigned to that gap.',
                        'Read pauses overlap silence intervals; overlapping durations must not be added.',
                        'Independent segment p95 values must not be summed. Coalesced commands share wire stages.',
                        'Unmatched final outstanding header receive is allowed; matched sends and receives must be complete with zero dropped rows.',
                        'Decoded ACK is not physical panel presentation. No live capture or device clock synchronization is required.'])


def analyze_echo(viewer, host, frames, echo, threshold_ms):
    """Separate exact message-order proofs from conditional clock-rate bounds."""
    if not math.isfinite(threshold_ms) or threshold_ms <= 0:
        raise ValueError('Invalid echo gap threshold')
    vs, _, _, _ = channel(viewer, 2)
    _, hr, _, _ = channel(host, 1)
    if viewer['runID'] != host['runID'] or viewer['sessionID'] != host['sessionID']:
        raise ValueError('Echo channel run/session differs')
    fields = {'schema', 'runID', 'startedNs', 'stoppedNs', 'stopReason', 'interfaceVerified',
              'configuredIntervalNs', 'maximumDurationNs', 'samples'}
    if not isinstance(echo, dict) or set(echo) != fields or type(echo['schema']) is not int or echo['schema'] != 1:
        raise ValueError('Invalid echo report schema')
    if echo['runID'] != viewer['runID'] or integer(echo['interfaceVerified']) != 1 or integer(echo['stopReason']) != 0:
        raise ValueError('Echo run/interface differs or probe did not complete')
    started, stopped = integer(echo['startedNs'], 1), integer(echo['stoppedNs'], 1)
    interval, maximum = integer(echo['configuredIntervalNs'], 1), integer(echo['maximumDurationNs'], 1)
    if interval != 200_000_000 or maximum != 38_000_000_000 or not started + maximum <= stopped < started + 120_000_000_000:
        raise ValueError('Invalid complete bounded echo interval')
    if not viewer['startedNs'] <= started <= viewer['snapshotNs'] or stopped < viewer['snapshotNs']:
        raise ValueError('Echo does not overlap the current channel session interval')
    samples = echo['samples']
    if not isinstance(samples, list) or not 1 <= len(samples) <= 256:
        raise ValueError('Invalid echo sample bound')
    previous_return = None
    for sequence, sample in enumerate(samples):
        if not isinstance(sample, dict) or set(sample) != {'sequence', 'scheduledNs', 'sendEntryNs', 'sendReturnNs', 'sendErrno', 'replyNs', 'replyCount'}:
            raise ValueError('Invalid echo sample schema')
        values = {k: integer(v) for k, v in sample.items()}
        scheduled, sent, returned, reply = [values[k] for k in ('scheduledNs', 'sendEntryNs', 'sendReturnNs', 'replyNs')]
        if values['sequence'] != sequence or not started <= scheduled <= sent <= returned <= stopped:
            raise ValueError('Invalid echo sample order')
        if scheduled != (started if previous_return is None else previous_return + interval):
            raise ValueError('Echo schedule is not the bounded one-shot sequence')
        if bool(reply) != bool(values['replyCount']) or (reply and not returned <= reply <= stopped) or (values['sendErrno'] and reply):
            raise ValueError('Invalid echo reply evidence')
        previous_return = returned
    if not isinstance(frames, dict) or type(frames.get('version')) is not int or frames['version'] != 1:
        raise ValueError('Invalid Host frame report version')
    integer(frames.get('runID'), 1)  # Frame trace has its own independently allocated run ID.
    frame_start, frame_end = integer(frames.get('startUptimeNs'), 1), integer(frames.get('snapshotUptimeNs'), 1)
    trace = frames.get('trace')
    if not isinstance(trace, dict) or integer(trace.get('omittedFrames')) or frame_end < frame_start:
        raise ValueError('Incomplete Host frame trace')
    frame_rows = trace.get('frames')
    if not isinstance(frame_rows, list) or not 1 <= len(frame_rows) <= 45000:
        raise ValueError('Invalid Host frame bound')
    ack_calls = {key: group[1][4] for (kind, key), group in vs.items() if kind == 2}
    submits = {key: group[3][4] for key, group in vs.items()}
    received = sorted(hr.items(), key=lambda item: item[1][8][4])
    upper = [(group[8][4] - submits[key], submits[key], key) for key, group in received if key in submits]
    lower, causal_frames, seen = [], [], set()
    for frame in frame_rows:
        if not isinstance(frame, dict):
            raise ValueError('Invalid Host frame row')
        stamp = integer(frame.get('timestampUs'))
        if stamp in seen:
            raise ValueError('Duplicate Host frame timestamp')
        seen.add(stamp)
        if stamp not in ack_calls:
            continue
        sent = integer(frame.get('sendEnqueueNs'), 1)
        ack = hr.get((2, stamp))
        entry, validated = integer(frame.get('decodedACKEntryNs'), 1), integer(frame.get('decodedACKValidatedNs'), 1)
        if integer(frame.get('localSendSucceeded')) != 1 or integer(frame.get('discarded', 0)) != 0 or ack is None:
            raise ValueError('Missing matched successful Host frame/ACK')
        if not frame_start <= sent <= entry <= validated <= frame_end or not host['startedNs'] <= sent <= ack[8][4] <= entry <= host['snapshotNs']:
            raise ValueError('Stale Host frame/ACK interval')
        lower.append((sent - ack_calls[stamp], ack_calls[stamp], stamp))
        causal_frames.append((sent, ack_calls[stamp]))
    if not lower or not upper:
        raise ValueError('Need matched messages in both directions for echo bounds')
    constant_lower = max(lower, key=lambda x: x[0])
    constant_upper = min(upper, key=lambda x: x[0])
    span_start, span_end = viewer['startedNs'], max(viewer['snapshotNs'], stopped)
    # |delta offset| <= 200ppm * distance from each actual anchor. Integer
    # ceiling prevents fractional-nanosecond rounding from shrinking the bound.
    def margin(anchor):
        return (max(abs(anchor-span_start), abs(span_end-anchor)) * 200 + 999_999) // 1_000_000
    drift_lower = max(((value-margin(at), margin(at), at, key) for value, at, key in lower), key=lambda x:x[0])
    drift_upper = min(((value+margin(at), margin(at), at, key) for value, at, key in upper), key=lambda x:x[0])
    lo, hi = drift_lower[0], drift_upper[0]
    if lo > hi:
        raise ValueError('Causal bounds inconsistent even with specified clock drift')
    causal_frames.sort()
    frame_times = [x[0] for x in causal_frames]
    suffix_min = [0] * len(causal_frames)
    for index in range(len(causal_frames)-1, -1, -1):
        suffix_min[index] = min(causal_frames[index][1], suffix_min[index+1] if index+1 < len(suffix_min) else 2**64)
    received_times, prefix_max, best = [], [], None
    for key, group in received:
        received_times.append(group[8][4])
        if key in submits:
            best = max(best or 0, submits[key])
        prefix_max.append(best)
    inputs = [(key[1], group[8][4]) for key, group in received if key[0] == 1]
    gaps = []
    for (previous, begin), (current, end) in zip(inputs, inputs[1:]):
        if end-begin < threshold_ms*1e6:
            continue
        index = bisect_left(frame_times, begin)
        causal_start = suffix_min[index] if index < len(suffix_min) else None
        index = bisect_right(received_times, end)-1
        causal_end = prefix_max[index] if index >= 0 else None
        guaranteed_start, guaranteed_end = max(span_start, begin-lo), min(span_end, end-hi)
        possible_start, possible_end = begin-hi, end-lo
        complete, causal, partial, uncertain, unobserved = [], [], [], [], []
        for sample in samples:
            sent, reply = sample['sendEntryNs'], sample['replyNs']
            if sample['sendErrno']:
                continue
            item = dict(sequence=sample['sequence'], sendRelativeToGuaranteedStartMs=(sent-guaranteed_start)/1e6,
                        scheduleDelayMs=(sent-sample['scheduledNs'])/1e6)
            if reply:
                item['applicationEchoMs'] = (reply-sent)/1e6
                if causal_start is not None and causal_end is not None and causal_start <= sent <= reply <= causal_end:
                    causal.append(sample['sequence'])
                if guaranteed_start <= sent <= reply <= guaranteed_end:
                    complete.append(item)
                elif guaranteed_end > guaranteed_start and sent < guaranteed_end and reply > guaranteed_start:
                    partial.append(item)
                elif sent < possible_end and reply > possible_start:
                    uncertain.append(item)
            elif possible_start <= sent <= possible_end:
                unobserved.append(item)
        gaps.append(dict(previousSequence=previous, recoveredSequence=current, hostGapMs=(end-begin)/1e6,
                         pureCausalViewerInteriorNs=[causal_start, causal_end], pureCausalCompleteEchoSequences=causal,
                         guaranteedViewerInteriorNs=[guaranteed_start, guaranteed_end], guaranteedInteriorMs=max(0,guaranteed_end-guaranteed_start)/1e6,
                         echoProbeCoversEntirePossibleGap=started <= possible_start and stopped >= possible_end,
                         completeEchoExchangesInsideGuaranteedGap=complete, echoExchangesIntersectGuaranteedGap=partial,
                         overlapUncertain=uncertain, nearbyUnobservedReplies=unobserved))
    return dict(schema=1, runID=viewer['runID'], sessionID=viewer['sessionID'],
                clockBounds=dict(constantOffsetFeasible=constant_lower[0] <= constant_upper[0],
                    constantHostMinusViewerLowerNs=constant_lower[0], constantHostMinusViewerUpperNs=constant_upper[0],
                    relativeClockRateBoundPPM=200, evaluatedViewerSpanNs=[span_start, span_end],
                    driftConservativeHostMinusViewerLowerNs=lo, driftConservativeHostMinusViewerUpperNs=hi,
                    lowerAnchorViewerNs=drift_lower[2], lowerAnchorVideoTimestampUs=drift_lower[3], lowerAnchorMarginNs=drift_lower[1],
                    upperAnchorViewerNs=drift_upper[2], upperAnchorKind=drift_upper[3][0], upperAnchorKey=drift_upper[3][1], upperAnchorMarginNs=drift_upper[1],
                    matchedLowerAnchors=len(lower), matchedUpperAnchors=len(upper)),
                echo=dict(samples=len(samples), repliesObserved=sum(bool(s['replyNs']) for s in samples),
                          sendErrors=sum(bool(s['sendErrno']) for s in samples), stopReason=echo['stopReason'],
                          configuredIntervalNs=interval, interfaceVerified=echo['interfaceVerified']),
                gaps=sorted(gaps, key=lambda g:g['hostGapMs'], reverse=True),
                limits=['Pure causal complete exchanges use message ordering only and require no clock-rate assumption.',
                        'Other guaranteed interiors are conditional on relative clock-rate error staying within +/-200ppm throughout the evaluated span; this bound is assumed, not measured.',
                        'Each offset anchor is widened by its maximum 200ppm drift distance over the observed span. Bounds are not clock synchronization or one-way latency.',
                        'Echo has no authenticated session field: fresh matching run ID, start within the Viewer channel interval, matching authenticated peer-session traces and local frame/ACK intervals establish the association.',
                        'The completed echo report may extend past the channel snapshot; only bounded classified exchanges are used.',
                        'Independent ICMP progress does not establish authenticated stream health or physical display latency.',
                        'Application echo duration includes local socket and scheduling work; absent replies are not proven packet loss.'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('viewer', 'host', 'viewer-channel', 'host-channel', 'output'):
        parser.add_argument('--'+name, type=Path, required=True)
    parser.add_argument('--rows', type=Path)
    parser.add_argument('--viewer-echo', type=Path, help='Complete independent Viewer echo report (requires --host-frames)')
    parser.add_argument('--host-frames', type=Path, help='Host frame trace for causal echo anchors (requires --viewer-echo)')
    parser.add_argument('--silence-ms', type=float, default=50)
    args = parser.parse_args()
    try:
        if bool(args.viewer_echo) != bool(args.host_frames):
            raise ValueError('--viewer-echo and --host-frames must be provided together')
        viewer_channel, host_channel = read(args.viewer_channel), read(args.host_channel)
        result = analyze(read(args.viewer), read(args.host), viewer_channel, host_channel, args.silence_ms)
        if args.viewer_echo:
            result['independentEcho'] = analyze_echo(viewer_channel, host_channel, read(args.host_frames), read(args.viewer_echo), args.silence_ms)
        rows = result.pop('rows')
        if args.rows:
            if args.rows.resolve() == args.output.resolve():
                raise ValueError('Output paths must differ')
            args.rows.write_text(json.dumps({'version': 1, 'rows': rows}, indent=2, allow_nan=False)+'\n')
        args.output.write_text(json.dumps(result, indent=2, allow_nan=False)+'\n')
        print(f"{result['commands']} commands / {result['uniqueWireGroups']} wire groups; {args.output}")
    except (OSError, ValueError, TypeError, KeyError, RecursionError) as error:
        parser.exit(1, f'Invalid channel scroll evidence: {error}\n')


if __name__ == '__main__':
    main()

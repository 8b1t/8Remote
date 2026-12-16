#!/usr/bin/env python3
"""Join numeric command, AppKit and video traces without subtracting device clocks."""
import argparse
from bisect import bisect_left
import json
import math
from pathlib import Path


def read(path):
    with path.open('rb') as source:
        data = source.read(32 * 1024 * 1024 + 1)
    if len(data) > 32 * 1024 * 1024:
        raise ValueError('Trace exceeds byte bound')
    try:
        return json.loads(data)
    except RecursionError as error:
        raise ValueError('Trace JSON is too deeply nested') from error


def integer(value, minimum=0):
    if type(value) is not int or not minimum <= value < 2**64:
        raise ValueError('Invalid trace integer')
    return value


def distribution(values):
    ordered = sorted(values)
    if not ordered:
        return {'count': 0}
    return dict(count=len(values), mean=sum(values)/len(values),
                p95=ordered[math.ceil(.95*len(values))-1], minimum=ordered[0], maximum=ordered[-1])


def fixture_rows(rows):
    if not isinstance(rows, list) or not 1 <= len(rows) <= 4000:
        raise ValueError('Invalid fixture trace bound')
    previous_pixels = previous_time = 0
    for row in rows:
        if not isinstance(row, dict) or set(row) != {'pixels', 'uptimeNs'}:
            raise ValueError('Invalid fixture row')
        pixels, time = integer(row['pixels'], 3), integer(row['uptimeNs'], 1)
        if pixels % 3 or pixels <= previous_pixels or time < previous_time:
            raise ValueError('Fixture trace is not cumulative and monotonic')
        previous_pixels, previous_time = pixels, time
    return [row['pixels'] for row in rows]


def analyze(viewer, host, frames, fixture, *, joined_rows=None):
    if any(not isinstance(report, dict) or type(report.get('version')) is not int or report['version'] != 1
           for report in (viewer, host, fixture)):
        raise ValueError('Invalid trace version')
    run = integer(viewer.get('runID'), 1)
    if integer(host.get('runID'), 1) != run or integer(fixture.get('runID'), 1) != run:
        raise ValueError('Trace run identifiers differ')
    if viewer.get('completed') is not True or fixture.get('complete') is not True:
        raise ValueError('Command or fixture trace is incomplete')
    integer(viewer.get('markerRunID'), 1)
    if viewer['markerRunID'] > 65535:
        raise ValueError('Invalid marker identity')
    if integer(viewer.get('invalidCorrelations')) != 0 or viewer['markerRunID'] != run:
        raise ValueError('Invalid Viewer correlations or mismatched marker run')
    if not isinstance(viewer.get('commands'), list) or not 1 <= len(viewer['commands']) <= 2800:
        raise ValueError('Invalid Viewer command bound')
    records = host.get('records')
    if not isinstance(records, list) or len(records) > 12000:
        raise ValueError('Invalid Host command bound')
    integer(host.get('omitted'))
    host_start, host_end = integer(host.get('startUptimeNs'), 1), integer(host.get('endUptimeNs'), 1)
    if host_end < host_start:
        raise ValueError('Invalid Host trace interval')
    commands_by_seq = {}
    cumulative = 0
    for record in records:
        seq = integer(record.get('seq'), 1)
        if seq in commands_by_seq:
            raise ValueError('Duplicate Host wire sequence')
        times = [integer(record.get(key), 1) for key in ('receivedNs', 'mainEntryNs', 'validatedNs', 'finishedNs')]
        if not host_start <= times[0] <= times[1] <= times[2] <= times[3] <= host_end:
            raise ValueError('Invalid Host command order')
        if integer(record.get('disposition')) not in (0, 1, 2):
            raise ValueError('Invalid disposition')
        dy = integer(record.get('dyPixels'), 3)
        total_posted = integer(record.get('cumulativePostedPixels'))
        if dy > 999 or dy % 3 or total_posted < cumulative:
            raise ValueError('Invalid synthetic scroll amount')
        if record['disposition'] == 1:
            posted_pixels = integer(record.get('postedPixels'), 3)
            if posted_pixels != dy or total_posted != cumulative + posted_pixels:
                raise ValueError('Posted pixel totals do not reconcile')
            post = [integer(record.get(key), 1) for key in ('guardPassedNs', 'postStartNs', 'postEndNs')]
            if not times[2] <= post[0] <= post[1] <= post[2] <= times[3]:
                raise ValueError('Invalid posting order')
        if record['disposition'] != 1 and total_posted != cumulative:
            raise ValueError('Unposted scroll changed cumulative pixels')
        cumulative = total_posted
        commands_by_seq[seq] = record

    # HostFrameTrace allocates its own random run ID; it is not the marker ID.
    if 'runID' in frames:
        integer(frames['runID'], 1)
        frame_start = integer(frames.get('startUptimeNs'), 1)
        frame_end = integer(frames.get('snapshotUptimeNs'), 1)
        if frame_end < frame_start or frame_end < host_start or frame_start > host_end:
            raise ValueError('Host frame trace does not overlap the command session')

    trace = frames.get('trace', frames)
    video = trace.get('frames')
    if not isinstance(video, list) or len(video) > 45000:
        raise ValueError('Invalid Host frame bound')
    integer(trace.get('omittedFrames'))
    by_timestamp = {}
    for frame in video:
        timestamp = integer(frame.get('timestampUs'))
        if timestamp in by_timestamp:
            raise ValueError('Duplicate video timestamp')
        by_timestamp[timestamp] = frame
    applied = fixture_rows(fixture.get('applied'))
    drawn = fixture_rows(fixture.get('drawn'))
    final = integer(fixture.get('finalPixels'), 3)
    if final != applied[-1] or final != drawn[-1] or final != 3 * len(viewer['commands']):
        raise ValueError('Fixture final pixels disagree with command count')

    joined, missing = [], {}
    last_enqueue = 0
    seen_wire = {}
    for ordinal, command in enumerate(viewer['commands'], 1):
        if command.get('ordinal') != ordinal:
            raise ValueError('Command ordinals are not contiguous')
        enqueue = integer(command.get('enqueueNs'), 1)
        if enqueue < last_enqueue:
            raise ValueError('Command intent time went backwards')
        last_enqueue = enqueue
        needed = {'wireSequence', 'wireStartNs', 'confirmedOrdinal', 'packetTimestampUs', 'decodeStartNs', 'decodeCompletionNs'}
        if not needed <= set(command):
            missing['missingViewerStages'] = missing.get('missingViewerStages', 0) + 1
            continue
        seq, send = integer(command['wireSequence'], 1), integer(command['wireStartNs'], 1)
        confirmed = integer(command['confirmedOrdinal'], ordinal)
        timestamp = integer(command['packetTimestampUs'])
        decode_start = integer(command['decodeStartNs'], 1)
        decoded = integer(command['decodeCompletionNs'], 1)
        if confirmed > len(viewer['commands']) or not enqueue <= send <= decode_start <= decoded:
            raise ValueError('Invalid Viewer command stages')
        if seq in seen_wire and seen_wire[seq] != send:
            raise ValueError('Coalesced wire group disagrees on send time')
        seen_wire[seq] = send
        h, frame = commands_by_seq.get(seq), by_timestamp.get(timestamp)
        if h is None or h['disposition'] != 1 or frame is None:
            missing['missingPostedCommandOrFrame'] = missing.get('missingPostedCommandOrFrame', 0) + 1
            continue
        if frame.get('discarded', 0) != 0 or frame.get('localSendSucceeded') != 1:
            missing['frameNotSent'] = missing.get('frameNotSent', 0) + 1
            continue
        if not h['cumulativePostedPixels'] - h['postedPixels'] < ordinal * 3 <= h['cumulativePostedPixels']:
            raise ValueError('Wire group does not cover the command target pixels')
        app = fixture['applied'][bisect_left(applied, ordinal * 3)]['uptimeNs']
        first_draw = fixture['drawn'][bisect_left(drawn, ordinal * 3)]['uptimeNs']
        represented_index = bisect_left(drawn, confirmed * 3)
        if represented_index >= len(drawn) or drawn[represented_index] != confirmed * 3:
            raise ValueError('Decoded marker has no exact AppKit draw record')
        draw = fixture['drawn'][represented_index]['uptimeNs']
        captured, submitted, encoded, video_sent = [integer(frame.get(key), 1) for key in
                                                   ('capturedNs', 'encodeSubmitNs', 'encodeCallbackNs', 'sendEnqueueNs')]
        if ('runID' in frames and not frame_start <= captured <= video_sent <= frame_end):
            raise ValueError('Matched frame lies outside the Host frame report interval')
        if not captured <= submitted <= encoded <= video_sent:
            raise ValueError('Invalid matched frame stage order')
        received, posted = h['receivedNs'], h['postStartNs']
        phases = {
            'viewerIntentToSendMs': (send-enqueue)/1e6,
            'combinedUploadAndReturnResidualMs': ((decode_start-send)-(video_sent-received))/1e6,
            'hostReceiveToMainMs': (h['mainEntryNs']-received)/1e6,
            'hostMainToValidatedMs': (h['validatedNs']-h['mainEntryNs'])/1e6,
            'hostValidatedToGuardMs': (h['guardPassedNs']-h['validatedNs'])/1e6,
            'hostGuardToPostMs': (posted-h['guardPassedNs'])/1e6,
            'postToAppKitApplyMs': (app-posted)/1e6,
            'appKitApplyToFirstCoveringDrawMs': (first_draw-app)/1e6,
            'firstCoveringDrawToRepresentedDrawMs': (draw-first_draw)/1e6,
            'representedDrawToCaptureCallbackMs': (captured-draw)/1e6,
            'captureCallbackToEncodeSubmitMs': (submitted-captured)/1e6,
            'encodeSubmitToCallbackMs': (encoded-submitted)/1e6,
            'encodeCallbackToSendMs': (video_sent-encoded)/1e6,
            'viewerDecodeMs': (decoded-decode_start)/1e6,
        }
        total = (decoded-enqueue)/1e6
        if abs(sum(phases.values())-total) > .00001:
            raise ValueError('Command phases do not partition total duration')
        supplemental = {}
        for source, target in [('localSendCompletionNs', 'hostLocalSendMs'),
                               ('decodedACKEntryNs', 'hostDecodedACKMs')]:
            if source in frame:
                completion = integer(frame[source], video_sent)
                supplemental[target] = (completion-video_sent)/1e6
        if 'keyframe' in frame:
            if type(frame['keyframe']) is not int or frame['keyframe'] not in (0, 1):
                raise ValueError('Invalid matched frame keyframe flag')
            supplemental['isKeyframe'] = frame['keyframe']
        if 'encodedBytes' in frame:
            supplemental['encodedBytes'] = integer(frame['encodedBytes'], 1)
        joined.append(dict(ordinal=ordinal, wireSequence=seq, confirmedOrdinal=confirmed,
                           packetTimestampUs=timestamp, totalMs=total, phases=phases,
                           **supplemental,
                           postCallMs=(h['postEndNs']-h['postStartNs'])/1e6,
                           representedMarkerOrdinal=confirmed,
                           firstDrawOrdinal=drawn[bisect_left(drawn, ordinal * 3)] // 3,
                           negativePhases=[key for key,value in phases.items() if value < 0]))

    if joined_rows is not None:
        joined_rows.extend(joined)

    def cohort(rows):
        ordered = sorted(rows, key=lambda row: row['totalMs'])
        return {
            'commands': len(rows), 'wholeCommandMs': distribution([row['totalMs'] for row in rows]),
            'phasesMs': {key: distribution([row['phases'][key] for row in rows]) for key in joined[0]['phases']} if rows else {},
            'p95WholeCommandExample': ordered[math.ceil(.95*len(rows))-1] if rows else None,
            'negativePhaseCommands': sum(bool(row['negativePhases']) for row in rows),
        }
    return dict(version=1, runID=run, commands=len(viewer['commands']), matchedCommands=len(joined),
                matchedFraction=len(joined)/len(viewer['commands']), missing=missing,
                invalidViewerCorrelations=viewer['invalidCorrelations'], omittedHostCommands=host['omitted'],
                omittedHostFrames=trace['omittedFrames'], uniqueWireGroups=len({row['wireSequence'] for row in joined}),
                allFirstCover=cohort(joined),
                exactOrdinalInclusion=cohort([row for row in joined if row['confirmedOrdinal'] == row['ordinal']]),
                limits=['Each command uses its first decoded cumulative marker coverage; coalesced wire groups share Host stages.',
                        'The upload-and-return residual subtracts durations, never absolute clocks across devices. It includes uninstrumented work.',
                        'Signed negative phases remain visible and indicate overlap or timestamp/association limits.',
                        'AppKit draw completion and capture callback timing bound only those observed events.',
                        'Phase means share a cohort. Whole-command p95 example is one command; independent phase p95 values must not be summed.',
                        'Decoded inclusion does not establish panel presentation or physical touch latency.'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('viewer', 'host', 'frames', 'fixture', 'output'):
        parser.add_argument('--'+name, type=Path, required=True)
    parser.add_argument('--rows', type=Path, help='Write bounded per-command joined records separately')
    args = parser.parse_args()
    try:
        joined_rows = []
        result = analyze(read(args.viewer), read(args.host), read(args.frames), read(args.fixture), joined_rows=joined_rows)
        if args.rows is not None:
            if args.rows.resolve() == args.output.resolve():
                raise ValueError('Rows and summary paths must differ')
            args.rows.write_text(json.dumps({'version': 1, 'runID': result['runID'], 'rows': joined_rows},
                                           indent=2, allow_nan=False)+'\n')
        args.output.write_text(json.dumps(result, indent=2, allow_nan=False)+'\n')
        print(f"{result['matchedCommands']}/{result['commands']} commands matched; output {args.output}")
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f'Invalid command trace: {type(error).__name__}\n')


if __name__ == '__main__':
    main()

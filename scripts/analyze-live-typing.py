#!/usr/bin/env python3
"""Offline guarded typing comparison. Example:
python3 scripts/analyze-live-typing.py --trial tcp=.build/live-quic-typing/T2 \
  --trial quic=.build/live-quic-typing/Q1 --trial loss=.build/live-quic-typing/L1 \
  --output .build/live-quic-typing/analysis.json
Incomplete/invalid archives remain listed as excluded, never as successful trials.
No endpoint addresses, fixture text, credentials, or raw connection rows are emitted.
"""
import argparse
import csv
import io
import json
import math
from pathlib import Path
import re
import runpy

HERE = Path(__file__).resolve().parent


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read(folder, name, bound=2 * 1024 * 1024):
    with (folder / name).open('rb') as source:
        raw = source.read(bound + 1)
    require(len(raw) <= bound, 'Archive byte bound exceeded: ' + name)
    return json.loads(raw)


def number(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def integer(value):
    return type(value) is int and 0 <= value < 2**64


def flow_proof(folder, mode, port):
    raw = (folder / 'flow.csv').read_bytes()
    require(len(raw) <= 256 * 1024, 'Flow archive exceeds bound')
    found = set()
    for row in csv.reader(io.StringIO(raw.decode('utf-8'))):
        if len(row) < 5 or row[1] != 'en0' or '<->' not in row[0]:
            continue
        protocol, _, endpoints = row[0].partition(' ')
        local, _, remote = endpoints.partition('<->')
        if remote.startswith('*'):
            continue
        match = re.search(r'\.(\d+)$', local)
        if not match:
            continue
        local_port = int(match[1])
        traffic = sum(int(v) for v in row[3:5] if v.isdigit())
        if traffic <= 0:
            continue
        if mode == 'tcp':
            if protocol.startswith('tcp') and row[2] == 'Established' and local_port == port:
                found.add(port)
        elif protocol.startswith(('udp', 'quic')) and local_port in (port, port + 1, port + 2):
            found.add(local_port)
    expected = {port} if mode == 'tcp' else {port, port + 1, port + 2}
    require(expected <= found, 'Missing active en0 control/media port flow evidence')
    return {'interface': 'en0', 'activeControlFlow': True,
            'separateMediaPorts': mode != 'tcp', 'distinctPortCount': len(expected)}


def media_proof(folder, mode, viewer_completed_capacity=3):
    require(type(viewer_completed_capacity) is int and viewer_completed_capacity in (3, 4),
            'Unsupported receiver capacity')
    host = read(folder, 'live-media-host.json', 128 * 1024)
    viewer = read(folder, 'live-media.json', 128 * 1024)
    require(host.get('version') == viewer.get('version') == 4, 'Live media schema mismatch')
    run = host.get('runID')
    require(isinstance(run, str) and re.fullmatch('[0-9a-f]{32}', run) and int(run, 16) > 0
            and viewer.get('runID') == run, 'Live media run IDs differ')
    for report, capacity in ((host, 3), (viewer, viewer_completed_capacity)):
        require(report.get('liveMode') is True and report.get('authenticated') is True,
                'Live media was not authenticated live mode')
        require(report.get('active') is True and report.get('complete') is False and report.get('endReason') == 0,
                'Live media snapshot was not active and healthy')
        require(report.get('quicConnections') == 2 and report.get('maximumCompletedObjects') == capacity,
                'Unexpected media bounds/connections')
        require(report.get('injectLoss') is (mode == 'loss'), 'Loss opt-in differs from requested mode')
        require(report.get('decodeErrors') == 0 and report.get('localSendFailures') == 0,
                'Live media decode/send failure')
    require(host.get('liveSource') is True and viewer.get('liveSource') is False, 'Media roles differ')
    require(host.get('keyframesSent', 0) > 0 and host.get('keyframeACKs', 0) > 0
            and viewer.get('keyframesDecoded', 0) > 0 and viewer.get('dependentDecoded', 0) > 0,
            'Missing decoded keyframe/dependent delivery proof')
    require(host.get('injectedLosses') == (1 if mode == 'loss' else 0), 'Exact injected loss count differs')
    require(viewer.get('injectedLosses') == 0, 'Unexpected receiver injection')
    if mode == 'loss':
        require(host.get('recoveryRequestsReceived', 0) > 0 and viewer.get('recoveryRequestsSent', 0) > 0
                and viewer.get('dependentAfterRecovery', 0) > 0 and viewer.get('keyframesDecoded', 0) >= 2,
                'Injected loss lacks recovered IDR and dependent delivery proof')
    exact = exact_loss_detail(folder, host, viewer) if mode == 'loss' else None
    return {'exactLossRecovery': exact, 'matchingRunID': True, 'activeAuthenticated': True,
            'keyframesDecoded': viewer['keyframesDecoded'], 'dependentDecoded': viewer['dependentDecoded'],
            'injectedLosses': host['injectedLosses'],
            'dependentAfterRecovery': viewer.get('dependentAfterRecovery', 0)}


def exact_loss_detail(folder, host, viewer):
    fields = ('injectedEpoch', 'injectedOrdinal', 'injectionHostUptimeNs')
    if not all(field in host for field in fields) or 'recoveryRecords' not in viewer:
        return {'available': False, 'proof': 'Unknown: archive lacks exact injection/recovery records; aggregate recovery counts do not prove exact causality'}
    require(all(integer(host[field]) and host[field] > 0 for field in fields), 'Invalid exact injection identity/time')
    records = viewer['recoveryRecords']
    require(isinstance(records, list) and len(records) <= 64 and viewer.get('omittedRecoveryRecords') == 0,
            'Invalid recovery record retention')
    for row in records:
        require(isinstance(row, dict) and all(integer(row.get(field)) for field in
                ('requestEpoch', 'missingOrdinal', 'requestUptimeNs', 'replacementEpoch', 'replacementDecodedUptimeNs')),
                'Invalid exact recovery record')
    matches = [row for row in records if row['requestEpoch'] == host['injectedEpoch']
               and row['missingOrdinal'] == host['injectedOrdinal']]
    require(len(matches) == 1, 'Injected frame lacks exactly matching recovery request')
    row = matches[0]
    require(row['replacementEpoch'] > row['requestEpoch']
            and row['replacementDecodedUptimeNs'] > row['requestUptimeNs'] > 0,
            'Exact recovery lacks later decoded replacement IDR')
    result = {'available': True, 'injectedEpoch': host['injectedEpoch'], 'injectedOrdinal': host['injectedOrdinal'],
              'matchingRequestAndReplacement': True, 'replacementEpoch': row['replacementEpoch'],
              'requestToReplacementMs': (row['replacementDecodedUptimeNs'] - row['requestUptimeNs']) / 1e6,
              'injectionInsideHostTypingReceiptInterval': None,
              'commandsAroundRequest': None,
              'limits': 'Injection/receipt interval uses Mac clock. Request/replacement and optical command offsets use iPad clock. Absolute cross-device timestamps are never subtracted.'}
    fixture = read(folder, 'fixture.json', 256 * 1024)
    down = [edge for edge in fixture.get('edges', []) if edge.get('down') is True]
    if len(down) == 96 and all(integer(e.get('receivedNs')) for e in down):
        result['injectionInsideHostTypingReceiptInterval'] = down[0]['receivedNs'] <= host['injectionHostUptimeNs'] <= down[-1]['receivedNs']
    typing = read(folder, 'typing-benchmark.json', 256 * 1024)
    enqueues = typing.get('enqueues')
    if isinstance(enqueues, list) and len(enqueues) <= 96 and enqueues:
        require(all(integer(e.get('ordinal')) and integer(e.get('enqueueNs')) for e in enqueues), 'Invalid recovery-adjacent admissions')
        before = [e for e in enqueues if e['enqueueNs'] <= row['requestUptimeNs']][-2:]
        after = [e for e in enqueues if e['enqueueNs'] > row['requestUptimeNs']][:2]
        by_ordinal = {e['ordinal']: e for e in typing.get('edges', [])}
        adjacent = []
        for enqueue in before + after:
            edge = by_ordinal.get(enqueue['ordinal'])
            value = {'ordinal': enqueue['ordinal'],
                     'enqueueRelativeToRequestMs': (enqueue['enqueueNs'] - row['requestUptimeNs']) / 1e6,
                     'opticalObserved': edge is not None}
            if edge is not None:
                require(integer(edge.get('observedNs')) and edge['observedNs'] >= enqueue['enqueueNs'], 'Invalid recovery-adjacent optical edge')
                value.update(latencyMs=(edge['observedNs'] - enqueue['enqueueNs']) / 1e6,
                             observedRelativeToRequestMs=(edge['observedNs'] - row['requestUptimeNs']) / 1e6,
                             coverage='exact ordinal' if edge.get('coveringOrdinal') == enqueue['ordinal'] else 'cumulative upper bound')
            adjacent.append(value)
        result['commandsAroundRequest'] = adjacent
    return result


def input_delivery(folder, fixture):
    result = {'available': False}
    expected_start = fixture.get('firstInputSequence')
    require(integer(expected_start) and expected_start > 0, 'Invalid fixture sequence origin')
    expected = list(range(expected_start, expected_start + 192))
    stages = {}
    host_path = folder / 'typing-host.json'
    if host_path.exists():
        host = read(folder, 'typing-host.json', 512 * 1024)
        require(host.get('version') == 1 and host.get('runID') == fixture.get('runID'), 'Host typing diagnostic run mismatch')
        rows = host.get('rows')
        require(isinstance(rows, list) and len(rows) <= 1024 and integer(host.get('omittedRows')), 'Invalid Host typing retention')
        previous = 0
        for row in rows:
            require(all(integer(row.get(k)) for k in ('sequence', 'phase', 'reason', 'timeNs', 'tag', 'edge'))
                    and 1 <= row['phase'] <= 4 and row['reason'] <= 8 and row['edge'] <= 3
                    and row['timeNs'] >= previous, 'Invalid Host typing row')
            previous = row['timeNs']
        validated_keys = [r for r in rows if r['phase'] == 1 and r['edge'] in (1, 2)]
        if validated_keys:
            expected_start = validated_keys[0]['sequence']
            expected = list(range(expected_start, expected_start + 192))
        for phase, name in ((1, 'hostValidated'), (2, 'hostExecuted'), (4, 'hostPostToPidCalled')):
            selected = [r for r in rows if r['phase'] == phase and r['edge'] in (1, 2)]
            for r in selected:
                if phase == 4:
                    require(r['tag'] == (r['sequence'] << 32 | 0x38520000 | fixture['runID']), 'Host typing tag/sequence mismatch')
            stages[name] = [r['sequence'] for r in selected]
        result['hostOmittedRows'] = host['omittedRows']
        result['hostDenials'] = [{'sequence': r['sequence'], 'reason': r['reason']} for r in rows if r['phase'] == 3][:192]
    if 'applicationArrivals' in fixture:
        arrivals = fixture['applicationArrivals']
        require(isinstance(arrivals, list) and len(arrivals) <= 256
                and integer(fixture.get('omittedApplicationArrivals')), 'Invalid application arrival retention')
        previous = 0
        for r in arrivals:
            require(all(integer(r.get(k)) for k in ('sequence', 'arrivalNs', 'keyCode', 'tag'))
                    and type(r.get('down')) is bool and r.get('repeated') is False and r['keyCode'] == 0
                    and r['arrivalNs'] >= previous
                    and r['tag'] == (r['sequence'] << 32 | 0x38520000 | fixture['runID']), 'Invalid tagged application arrival')
            previous = r['arrivalNs']
        stages['fixtureApplicationArrival'] = [r['sequence'] for r in arrivals]
        result['applicationOmittedArrivals'] = fixture['omittedApplicationArrivals']
        result['applicationDownUpOrder'] = all(r['down'] is (i % 2 == 0) for i, r in enumerate(arrivals))
    if 'edges' in fixture:
        stages['fixtureTextResponder'] = [r['sequence'] for r in fixture['edges']]
    if host_path.exists() or 'applicationArrivals' in fixture:
        result.update(available=True, expectedFirstSequence=expected_start, stages={name: {'count': len(values), 'complete192Ordered': values == expected,
                       'firstMissingSequence': next((seq for seq in expected if seq not in values), None),
                       'duplicates': len(values) - len(set(values))} for name, values in stages.items()})
        result['firstIncompleteStage'] = next((name for name, values in stages.items() if values != expected), None)
        result['limit'] = 'postToPid called is a local API call, not process delivery. Missing first stage locates the earliest retained evidence gap; omitted traces weaken that conclusion.'
    return result


def distribution(values):
    values = sorted(values)
    return {'count': len(values), 'p50Ms': values[(len(values) - 1) // 2] if values else None,
            'p95Ms': values[max(0, math.ceil(len(values) * .95) - 1)] if values else None,
            'maximumMs': values[-1] if values else None}


def displayed_buffer_detail(typing):
    if 'displayEdges' not in typing and 'displayedBuffer' not in typing:
        return {'available': False, 'coverageStatus': 'unknown',
                'limit': 'Archive lacks displayed AV buffer evidence; decoded optical latency does not establish observed display latency'}
    edges, summary = typing.get('displayEdges'), typing.get('displayedBuffer')
    admitted = typing.get('admitted')
    require(integer(admitted) and admitted <= 96 and isinstance(edges, list) and len(edges) <= admitted
            and isinstance(summary, dict), 'Invalid displayed-buffer edge bound')
    baseline, complete = typing.get('displayBaselineObserved'), typing.get('displayCoverageComplete')
    invalid, unknown = typing.get('displayInvalidObservations'), typing.get('displayUnknownObservations')
    require(type(baseline) is bool and type(complete) is bool and integer(invalid) and integer(unknown)
            and typing.get('displayed') == len(edges) and typing.get('displayPending') == admitted - len(edges)
            and summary.get('count') == len(edges)
            and complete == (baseline and len(edges) == 96 and invalid == 0)
            and (baseline or not edges), 'Displayed-buffer coverage counters disagree')
    enqueues = {e['ordinal']: e['enqueueNs'] for e in typing.get('enqueues', [])}
    previous_enqueue, previous_observed, previous_cover = 0, 0, 0
    exact, cumulative, values = [], [], []
    groups = {}
    for i, edge in enumerate(edges, 1):
        enqueue, observed, cover = edge.get('enqueueNs'), edge.get('observedNs'), edge.get('coveringOrdinal')
        require(edge.get('ordinal') == i and integer(enqueue) and integer(observed) and integer(cover)
                and previous_enqueue <= enqueue <= observed and observed >= previous_observed
                and previous_cover <= cover and i <= cover <= len(edges), 'Invalid displayed-buffer prefix edge')
        if enqueues:
            require(enqueues.get(i) == enqueue, 'Displayed-buffer admission differs')
        if i > 1 and cover == previous_cover:
            require(observed == previous_observed, 'Coalesced displayed-buffer poll times differ')
        if i > 1 and cover != previous_cover:
            require(i - 1 == previous_cover, 'Displayed-buffer cumulative coverage is not contiguous')
        previous_enqueue, previous_observed, previous_cover = enqueue, observed, cover
        ms = (observed - enqueue) / 1e6
        values.append(ms)
        (exact if cover == i else cumulative).append(ms)
        groups[cover] = groups.get(cover, 0) + 1
    for key in ('meanMs', 'p50Ms', 'p95Ms', 'maximumMs'):
        require(number(summary.get(key)), 'Invalid displayed-buffer latency summary')
    if values:
        expected = distribution(values)
        expected['meanMs'] = sum(values) / len(values)
        if 'p99Ms' in summary:
            expected['p99Ms'] = sorted(values)[math.ceil(len(values) * .99) - 1]
        require(all(abs(summary[k] - v) <= 1e-5 for k, v in expected.items() if k in summary),
                'Displayed-buffer edges differ from latency summary')
    else:
        require(all(summary[k] == 0 for k in ('meanMs', 'p50Ms', 'p95Ms', 'maximumMs')),
                'Empty displayed-buffer summary is nonzero')
    return {'available': True, 'coverageStatus': 'complete' if complete else 'prefix' if edges else 'unknown',
            'baselineObserved': baseline, 'coveredPrefix': len(edges), 'pending': admitted - len(edges),
            'unknownMarkerObservations': unknown, 'invalidMarkerObservations': invalid,
            'exactOrdinalFirstMatches': len(exact), 'cumulativeUpperBoundEdges': len(cumulative),
            'largestCoalescedGroup': max(groups.values(), default=0),
            'latencyMs': {k: summary[k] for k in ('count', 'meanMs', 'p50Ms', 'p95Ms', 'p99Ms', 'maximumMs') if k in summary},
            'limit': 'First observation of a distinct AV displayed buffer by iPad polling, on the same clock as key enqueue. Polling can miss intermediate images. Partial coverage describes only the retained ordinal prefix; remaining values are unknown. Excludes physical acquisition and panel scanout.'}


def optical_detail(typing, fixture):
    result = {'available': False, 'coverage': 'Legacy v1 summary only; exact ordinal/coalescence coverage unknown'}
    if 'edges' in typing or 'observations' in typing:
        edges, observations = typing.get('edges'), typing.get('observations')
        require(isinstance(edges, list) and len(edges) == 96 and isinstance(observations, list)
                and 2 <= len(observations) <= 97, 'Invalid optical edge retention')
        previous_ordinal, previous_time = -1, 0
        by_ordinal = {}
        largest_group = 0
        for row in observations:
            ordinal, time = row.get('ordinal'), row.get('observedNs')
            require(integer(ordinal) and previous_ordinal < ordinal <= 96 and integer(time)
                    and time >= previous_time and integer(row.get('packetTimestampUs')),
                    'Invalid ordered optical observation')
            if previous_ordinal >= 0:
                largest_group = max(largest_group, ordinal - previous_ordinal)
            by_ordinal[ordinal] = row
            previous_ordinal, previous_time = ordinal, time
        require(observations[0]['ordinal'] == 0 and observations[-1]['ordinal'] == 96,
                'Missing optical baseline/final ordinal')
        exact, cumulative, all_latencies = [], [], []
        previous_enqueue = 0
        for ordinal, edge in enumerate(edges, 1):
            enqueue, observed, covering = edge.get('enqueueNs'), edge.get('observedNs'), edge.get('coveringOrdinal')
            require(edge.get('ordinal') == ordinal and integer(enqueue) and integer(observed)
                    and enqueue >= previous_enqueue and observed >= enqueue
                    and integer(covering) and ordinal <= covering <= 96,
                    'Invalid optical edge timing/coverage')
            match = by_ordinal.get(covering)
            require(match is not None and match['observedNs'] == observed
                    and match['packetTimestampUs'] == edge.get('packetTimestampUs'), 'Edge/optical observation differs')
            first_cover = next(row for row in observations if row['ordinal'] >= ordinal)
            require(first_cover['ordinal'] == covering, 'Edge skipped first optical coverage')
            ms = (observed - enqueue) / 1e6
            all_latencies.append(ms)
            (exact if covering == ordinal else cumulative).append(ms)
            previous_enqueue = enqueue
        summary = typing['firstPress']
        computed = distribution(all_latencies)
        for key in ('p50Ms', 'p95Ms', 'maximumMs'):
            require(abs(computed[key] - summary[key]) <= 1e-5, 'Optical edges differ from latency summary')
        if 'enqueues' in typing:
            enqueues = typing['enqueues']
            require(isinstance(enqueues, list) and len(enqueues) == 96
                    and all(e.get('ordinal') == i + 1 and e.get('enqueueNs') == edges[i]['enqueueNs']
                            for i, e in enumerate(enqueues)), 'Admission/edge timing differs')
        sampled, failed = typing.get('sampledFrames'), typing.get('undecodableMarkers')
        require(integer(sampled) and integer(failed) and failed <= sampled
                and typing.get('distinctMarkerCount') == len(observations) <= sampled - failed,
                'Invalid marker parse counts')
        result = {'available': True, 'exactOrdinalFirstMatches': len(exact),
                  'cumulativeUpperBoundEdges': len(cumulative), 'largestCoalescedGroup': largest_group,
                  'exactOrdinalLatencyMs': distribution(exact), 'cumulativeUpperBoundLatencyMs': distribution(cumulative),
                  'sampledFrames': sampled, 'undecodableMarkers': failed,
                  'markerParseFailureFraction': failed / sampled if sampled else None,
                  'distinctMarkerCount': len(observations)}
    mac = {'available': False, 'limit': 'Legacy fixture lacks receipt and marker draw traces'}
    if 'edges' in fixture or 'draws' in fixture:
        edges, draws = fixture.get('edges'), fixture.get('draws')
        require(isinstance(edges, list) and len(edges) == 192 and fixture.get('omittedEdges') == 0
                and isinstance(draws, list) and 1 <= len(draws) <= 97, 'Invalid fixture timing retention')
        previous_ordinal, previous_time = -1, 0
        draw_by_ordinal = {}
        for draw in draws:
            ordinal, time = draw.get('ordinal'), draw.get('drawNs')
            require(integer(ordinal) and previous_ordinal < ordinal <= 96 and integer(time) and time >= previous_time,
                    'Invalid marker draw ordering')
            draw_by_ordinal[ordinal] = time
            previous_ordinal, previous_time = ordinal, time
        values, handled_values, handler_values = [], [], []
        previous_time = 0
        for i, edge in enumerate(edges):
            down = i % 2 == 0
            require(edge.get('sequence') == fixture['firstInputSequence'] + i
                    and edge.get('down') is down and edge.get('valid') is True
                    and edge.get('changed') is down and edge.get('changedOrdinal') == i // 2 + 1
                    and integer(edge.get('receivedNs')) and edge['receivedNs'] >= previous_time,
                    'Invalid fixture timing edge')
            previous_time = edge['receivedNs']
            if 'handledNs' in edge:
                require(integer(edge['handledNs']) and edge['handledNs'] >= edge['receivedNs'], 'Invalid fixture handler completion')
                if down:
                    handler_values.append((edge['handledNs'] - edge['receivedNs']) / 1e6)
            if down and edge['changedOrdinal'] in draw_by_ordinal:
                draw = draw_by_ordinal[edge['changedOrdinal']]
                require(draw >= edge['receivedNs'], 'Marker draw predates changed-text receipt callback')
                values.append((draw - edge['receivedNs']) / 1e6)
                if 'handledNs' in edge:
                    require(draw >= edge['handledNs'], 'Marker draw predates text handler completion')
                    handled_values.append((draw - edge['handledNs']) / 1e6)
        mac = {'available': True, 'receiptToExactOrdinalDrawMs': distribution(values),
               'keyHandlerMs': distribution(handler_values), 'handlerCompletionToExactOrdinalDrawMs': distribution(handled_values),
               'missingExactOrdinalDraws': 96 - len(values),
               'limit': 'Mac monotonic clock only. With handledNs, receivedNs is tagged handler entry; older edge archives use a post-handler callback. Endpoint is AppKit marker draw, excluding compositor, capture, network and display.'}
    result['macMarkerDraw'] = mac
    return result


def validate_startup_performance(folder, perf, common):
    startup = []
    startup_path = folder / 'viewer-startup-exclusion.json'
    if startup_path.exists():
        exclusion = read(folder, 'viewer-startup-exclusion.json', 64 * 1024)
        startup = exclusion.get('samples')
        require(exclusion.get('version') == 1 and isinstance(startup, list) and 1 <= len(startup) <= 5
                and exclusion.get('count') == len(startup)
                and exclusion.get('firstElapsedSeconds') == startup[0].get('elapsedSeconds')
                and exclusion.get('lastElapsedSeconds') == startup[-1].get('elapsedSeconds')
                and all(row.get('sessionStartUptime') == exclusion.get('sessionStartUptime') for row in startup)
                and all(row.get('width') == row.get('height') == 0 for row in startup),
                'Invalid startup exclusion evidence')
    complete_input = startup + perf
    validated = []
    for start in range(0, len(complete_input), 58):
        chunk = complete_input[max(0, start - 2):start + 58]
        if len(chunk) < 3:
            chunk = complete_input[-3:]
        common['merge_samples'](validated, chunk)
    require(validated == perf, 'Retained performance differs from validated startup exclusion')
    return len(startup)


def analyze(folder, mode, port, width, height):
    status = read(folder, 'run-status.json', 4096)
    require(status.get('version') == 1 and status.get('complete') is True, 'Collector incomplete')
    fixture = read(folder, 'fixture.json', 256 * 1024)
    typing = read(folder, 'typing-benchmark.json', 256 * 1024)
    run = fixture.get('runID')
    require(integer(run) and 0 < run < 65536 and typing.get('runID') == run, 'Typing/fixture run mismatch')
    require(fixture.get('version') == typing.get('version') == 1, 'Typing schema mismatch')
    for key in ('receivedKeyDownCount', 'receivedKeyUpCount', 'eventsChangingText', 'remainingCharacterCount'):
        require(fixture.get(key) == 96, 'Fixture exact count failed: ' + key)
    require(fixture.get('initialCharacterCount') == 0 and fixture.get('orderErrors') == 0,
            'Fixture order/text baseline failed')
    first, last = fixture.get('firstInputSequence'), fixture.get('lastInputSequence')
    require(integer(first) and first > 0 and integer(last) and last - first + 1 == 192,
            'Fixture authenticated FIFO/exactly-once sequence failed')
    require(typing.get('hostAuthorized') is True and typing.get('baselineObserved') is True
            and typing.get('active') is False, 'Typing authorization/baseline/completion failed')
    for key in ('admitted', 'observed', 'admittedKeyUpCount', 'expectedKeyPairs'):
        require(typing.get(key) == 96, 'Viewer exact count failed: ' + key)
    require(typing.get('pending') == typing.get('rejected') == 0, 'Typing has outstanding/rejected events')
    require(typing.get('admittedRepeats', {}).get('count') == 0, 'Unexpected repeat latency cohort')
    latency = typing['firstPress']
    require(latency.get('count') == 96, 'Latency cohort differs')
    fields = ('meanMs', 'p50Ms', 'p95Ms', 'maximumMs')
    require(all(number(latency.get(k)) for k in fields), 'Invalid key latency summary')
    require(latency['p50Ms'] <= latency['p95Ms'] <= latency['maximumMs'], 'Unordered latency percentiles')
    if 'p99Ms' in latency:
        require(number(latency['p99Ms']) and latency['p95Ms'] <= latency['p99Ms'] <= latency['maximumMs'],
                'Invalid p99 key latency')
    display = displayed_buffer_detail(typing)
    optical = optical_detail(typing, fixture)
    delivery = input_delivery(folder, fixture)
    if delivery.get('available'):
        require(delivery.get('firstIncompleteStage') is None and delivery.get('hostOmittedRows', 0) == 0
                and delivery.get('applicationOmittedArrivals', 0) == 0
                and delivery.get('applicationDownUpOrder', True), 'Optional input delivery trace is incomplete or contradictory')
    perf = read(folder, 'performance.json')
    common = runpy.run_path(str(HERE / 'measure-viewer.py'))
    common['validate_progress'](read(folder, 'connection.json', 65536))
    require(isinstance(perf, list) and 3 <= len(perf) <= 650, 'Performance retention bound failed')
    excluded_startup_count = validate_startup_performance(folder, perf, common)
    require(status.get('viewerSamples') == len(perf)
            and status.get('viewerValidatedThroughSeconds') == perf[-1]['elapsedSeconds'], 'Collector sample status differs')
    transport = 0 if mode == 'tcp' else 1
    require(all(p.get('transportKind') == transport and p.get('directLANTrial') == 1
                and p.get('width') == width and p.get('height') == height for p in perf),
            'Transport/direct route/decoded dimensions differ')
    intervals = [(b, b['elapsedSeconds'] - a['elapsedSeconds']) for a, b in zip(perf, perf[1:])
                 if a['elapsedSeconds'] >= 5]
    require(intervals and all(.999 <= dt <= 2 for _, dt in intervals), 'Missing post-warmup interval')
    seconds = sum(dt for _, dt in intervals)
    frames = sum(p['decodedCompletionFrames'] for p, _ in intervals)
    gaps = sum(p['decodedCompletionGaps'] for p, _ in intervals)
    require(frames > 0 and gaps <= frames, 'No decoded completion cohort')
    gap_trace = read(folder, 'decode-gaps.json')
    collector = runpy.run_path(str(HERE / 'measure-av-viewer.py'))
    collector['validate_decode_gaps'](gap_trace, perf[-1]['elapsedSeconds'], maximum_frames=2048)
    require(all(p.get('sessionStartUptime') == gap_trace.get('sessionStartUptime') for p in perf), 'Decode session mismatch')
    flow = flow_proof(folder, mode, port)
    media = media_proof(folder, mode) if mode != 'tcp' else None
    tcp_idr = 'unknown: no matching retained ACK keyframe proof'
    if mode == 'tcp' and (folder / 'host-frame-trace.json').exists():
        trace = read(folder, 'host-frame-trace.json', 32 * 1024 * 1024)
        rows = trace.get('trace', {}).get('frames', [])
        require(isinstance(rows, list) and len(rows) <= 45000, 'Host frame bound exceeded')
        ids = {r['payloadTimestampUs'] for r in gap_trace['frames']}
        if any(r.get('timestampUs') in ids for r in rows):
            count = sum(r.get('keyframe') == 1 and number(r.get('decodedACKValidatedNs'))
                        and r.get('decodedACKValidatedNs', 0) > 0 for r in rows)
            if count:
                tcp_idr = {'ACKedKeyframes': count, 'scope': 'retained session-matched Host trace'}
    return {'label': folder.name, 'mode': mode, 'status': 'complete', 'runID': run,
            'keyPairs': 96, 'excludedStartupSamples': excluded_startup_count, 'displayedBuffer': display, 'inputDelivery': delivery, 'opticalCoverage': optical, 'keyLatencyMs': {k: latency[k] for k in (*fields, 'p99Ms') if k in latency},
            'decodedSize': [width, height], 'measuredDecoderSeconds': seconds,
            'decodedCompletions': frames, 'decodedFPS': frames / seconds,
            'completionGapsOver25Ms': gaps, 'gapRatePerSecond': gaps / seconds,
            'gapFractionOfCompletions': gaps / frames,
            'maximumCompletionGapMs': max(p['maximumDecodedCompletionGapMs'] for p, _ in intervals),
            'flow': flow, 'media': media, 'tcpKeyframeProof': tcp_idr if mode == 'tcp' else None}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--trial', action='append', required=True, metavar='MODE=FOLDER')
    parser.add_argument('--port', type=int, default=48732)
    parser.add_argument('--width', type=int, default=1662)
    parser.add_argument('--height', type=int, default=1080)
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    require(0 < args.port < 65533 and 0 < args.width <= 8192 and 0 < args.height <= 8192, 'Invalid expected bounds')
    results = []
    for item in args.trial:
        mode, sep, name = item.partition('=')
        if not sep or mode not in ('tcp', 'quic', 'loss'):
            parser.error('--trial requires tcp=FOLDER, quic=FOLDER, or loss=FOLDER')
        folder = Path(name)
        try:
            results.append(analyze(folder, mode, args.port, args.width, args.height))
        except (OSError, ValueError, KeyError, TypeError, RecursionError):
            # Reasons below are intentionally limited to locally generated validation text.
            import sys
            error = sys.exc_info()[1]
            reason = str(error) if type(error) is ValueError and not isinstance(error, json.JSONDecodeError) else type(error).__name__
            excluded = {'label': folder.name, 'mode': mode, 'status': 'excluded', 'reason': reason}
            try:
                excluded['inputDelivery'] = input_delivery(folder, read(folder, 'fixture.json', 256 * 1024))
            except (OSError, ValueError, KeyError, TypeError, RecursionError):
                excluded['inputDelivery'] = {'available': False, 'reason': 'Missing or malformed optional delivery evidence'}
            try:
                excluded['displayedBuffer'] = displayed_buffer_detail(read(folder, 'typing-benchmark.json', 256 * 1024))
            except (OSError, ValueError, KeyError, TypeError, RecursionError):
                excluded['displayedBuffer'] = {'available': False, 'coverageStatus': 'unknown', 'reason': 'Missing or malformed optional displayed-buffer evidence'}
            results.append(excluded)
    report = {'version': 1, 'trials': results, 'limits': [
        'Key latency uses one iPad clock: normal key admission to first decoded run-specific cumulative text marker. Physical acquisition and panel presentation are excluded.',
        'A cumulative image can cover several changes; each interval ends at first observed decoded coverage. FIFO/count evidence comes from the guarded fixture.',
        'Decoder completion FPS and gaps do not establish uniquely displayed FPS or panel scanout.',
        'Decoder metrics cover post-warmup sample intervals, not necessarily the typing cohort alone.',
        'Active media reports are snapshots of an ongoing live session, not terminal 310-second media completions.',
        'en0 flow evidence is a scoped snapshot, not continuous route proof. Sequential Wi-Fi trials do not isolate causality.',
        'Excluded/incomplete archives are retained in the comparison and must not be counted as successes.'
    ]}
    rendered = json.dumps(report, indent=2, allow_nan=False) + '\n'
    if args.output:
        args.output.write_text(rendered)
    print(rendered, end='')


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Collect one guarded scroll trial from an already prepared Host and fixture."""
import argparse
import base64
import ipaddress
import json
import math
from pathlib import Path
import runpy
import subprocess
import tempfile
import time
import uuid

HERE = Path(__file__).parent
av = runpy.run_path(str(HERE / 'measure-av-viewer.py'))
common = runpy.run_path(str(HERE / 'measure-viewer.py'))
analysis = runpy.run_path(str(HERE / 'analyze-encoder-depth-scroll.py'))


def validate_command_trace(report, run_id, driver, response, performance):
    maximum_commands = 2800 if driver.get('requestedSeconds') == 45 else 2000
    fields = {'version', 'runID', 'markerRunID', 'sessionStartUptime', 'completed', 'invalidCorrelations', 'commands'}
    if (not isinstance(report, dict) or set(report) != fields
            or type(report['version']) is not int or report['version'] != 1
            or type(report['runID']) is not int or report['runID'] != run_id
            or type(report['markerRunID']) is not int or report['markerRunID'] != run_id
            or report['completed'] is not True or type(report['invalidCorrelations']) is not int
            or report['invalidCorrelations'] != 0
            or not isinstance(report['commands'], list) or not 1 <= len(report['commands']) <= maximum_commands
            or len(report['commands']) != response['queuedIntents']
            or len(report['commands']) != driver['queued']):
        raise ValueError('Command trace is incomplete or belongs to a different marker run')
    session = report['sessionStartUptime']
    if (type(session) not in (int, float) or session != driver['sessionStartUptime']
            or session != response['sessionStartUptime']
            or any(sample.get('sessionStartUptime') != session for sample in performance)):
        raise ValueError('Command trace session does not match current performance')
    for ordinal, row in enumerate(report['commands'], 1):
        if not isinstance(row, dict) or type(row.get('ordinal')) is not int or row['ordinal'] != ordinal:
            raise ValueError('Command trace ordinals do not match the queued commands')


def validate_scroll_decode_gaps(report, performance):
    if not isinstance(performance, list) or not performance:
        raise ValueError('Decode-gap validation requires current performance samples')
    overlapping_receive = all(sample.get('videoPrefetchEnabled') == 1 for sample in performance)
    report = av['validate_decode_gaps'](report, performance[-1]['elapsedSeconds'], maximum_frames=2048,
                                        overlapping_receive=overlapping_receive)
    if any(sample.get('sessionStartUptime') != report['sessionStartUptime'] for sample in performance):
        raise ValueError('Decode-gap origin does not match the performance session')
    counts = [sample.get('decodedCompletionFrames') for sample in performance]
    if any(type(count) is not int or count < 0 for count in counts):
        raise ValueError('Decode-gap validation requires exact completion counts')
    if sum(counts) > report['completedFrames']:
        raise ValueError('Performance completion counts exceed the decode-gap frame budget')
    summary = av['summarize_decode_gaps'](report, maximum_frames=2048)
    summary.update(archiveFile='decode-gaps.json', maximumRetainedGaps=2048,
                   reportedPerformanceFrames=sum(counts),
                   limits=summary['limits'] + ' Final cumulative trace may include startup frames preceding the performance prefix; counts are not restricted to the scroll interior.')
    if overlapping_receive:
        summary['limits'] += ' The current read can overlap the preceding decode; these intervals are not additive.'
    return summary


def validate_display_trace(report, run_id, driver, commands, *, renderer=None):
    fields = {'version', 'runID', 'markerRunID', 'sessionId', 'sessionStartUptime', 'active',
              'driverCompleted', 'completed', 'queuedIntents', 'observedThroughOrdinal',
              'omittedObservations', 'rejectedObservations', 'invalidMarkerObservations', 'observations'}
    if not isinstance(report, dict) or set(report) != fields:
        raise ValueError('Unexpected scroll display trace schema')
    integer_fields = {'version': 1, 'runID': run_id, 'markerRunID': run_id,
                      'queuedIntents': driver['queued'], 'observedThroughOrdinal': driver['queued'],
                      'omittedObservations': 0, 'rejectedObservations': 0}
    if (any(type(report[k]) is not int or report[k] != v for k, v in integer_fields.items())
            or report['active'] is not False or report['completed'] is not True
            or report['driverCompleted'] is not True
            or report['sessionStartUptime'] != driver['sessionStartUptime']
            or report['sessionStartUptime'] != commands['sessionStartUptime']
            or type(report['invalidMarkerObservations']) is not int
            or not 0 <= report['invalidMarkerObservations'] <= 90000):
        raise ValueError('Display trace is partial or differs from the authenticated command session')
    try:
        if str(uuid.UUID(report['sessionId'])).upper() != report['sessionId']:
            raise ValueError('Noncanonical display session identity')
    except (ValueError, TypeError, AttributeError):
        raise ValueError('Invalid display session identity') from None
    maximum_commands = 2800 if driver.get('requestedSeconds') == 45 else 2000
    queued = driver['queued']
    command_rows = commands.get('commands')
    if (type(queued) is not int or not 1 <= queued <= maximum_commands
            or not isinstance(command_rows, list) or len(command_rows) != queued):
        raise ValueError('Invalid admitted display command cohort')
    previous_enqueue = 0
    for command in command_rows:
        if not isinstance(command, dict):
            raise ValueError('Invalid display command timestamp record')
        enqueue, decoded = command.get('enqueueNs'), command.get('decodeCompletionNs')
        if (type(enqueue) is not int or type(decoded) is not int
                or not 0 < enqueue <= decoded < 2**64 or enqueue < previous_enqueue):
            raise ValueError('Display command timestamps are not ordered bounded integers')
        previous_enqueue = enqueue
    rows = report['observations']
    if not isinstance(rows, list) or not 1 <= len(rows) <= maximum_commands + 1:
        raise ValueError('Invalid display observation bound')
    if not isinstance(rows[0], dict) or rows[0].get('markerOrdinal') != 0:
        raise ValueError('Display trace is missing its pre-intent optical baseline')
    previous_ordinal, previous_time = -1, 0
    intent_latencies, decode_latencies = [], []
    for row in rows:
        if not isinstance(row, dict) or set(row) != {'markerOrdinal', 'observedNs'}:
            raise ValueError('Unexpected display observation schema')
        ordinal, now = row['markerOrdinal'], row['observedNs']
        if (type(ordinal) is not int or not previous_ordinal < ordinal <= driver['queued']
                or type(now) is not int or not previous_time <= now < 2**64 or now <= 0):
            raise ValueError('Display observations are not monotonic bounded marker coverage')
        if ordinal == 0:
            if now > commands['commands'][0]['enqueueNs']:
                raise ValueError('Display baseline follows the first intent')
        elif any(command['enqueueNs'] > now or command['decodeCompletionNs'] > now
                 for command in commands['commands'][max(0, previous_ordinal):ordinal]):
            raise ValueError('Display marker precedes its intent or decoded confirmation')
        if ordinal > 0:
            # Each intent takes the first cumulative observation covering it;
            # skipped intermediate markers share this observed upper bound.
            for command in commands['commands'][max(0, previous_ordinal):ordinal]:
                intent_latencies.append((now - command['enqueueNs']) / 1e6)
                decode_latencies.append((now - command['decodeCompletionNs']) / 1e6)
        previous_ordinal, previous_time = ordinal, now
    if previous_ordinal != driver['queued']:
        raise ValueError('Display marker did not cover the final admitted intent')
    def percentiles(values):
        ordered = sorted(values)
        return {'count': len(ordered), 'p50': ordered[math.ceil(.50 * len(ordered)) - 1],
                'p95': ordered[math.ceil(.95 * len(ordered)) - 1],
                'p99': ordered[math.ceil(.99 * len(ordered)) - 1], 'maximum': ordered[-1]}
    if len(intent_latencies) != driver['queued'] or not intent_latencies:
        raise ValueError('Display observations do not cover all admitted intents')
    observation_limit = ('First cumulative marker coverage at the Metal drawable presentation timestamp.'
                         if renderer == 'metal' else
                         'First cumulative marker coverage at a display-link poll of the AV displayed buffer; intermediate surfaces may be missed.')
    result = {'runID': run_id, 'sessionId': report['sessionId'],
            'sessionStartUptime': report['sessionStartUptime'],
            'intentToFirstDisplayObservationMs': percentiles(intent_latencies),
            'decodeToFirstDisplayObservationMs': percentiles(decode_latencies),
            'observationRecords': len(rows), 'invalidMarkerObservations': report['invalidMarkerObservations'],
            'limits': [observation_limit,
                       'Decode-to-observed is observedNs minus the same intent decodeCompletionNs. These are same-iPad monotonic timestamps, not scanout or physical input latency.']}
    if renderer is not None:
        result['renderer'] = renderer
        result['markerCadence'] = scroll_marker_cadence(rows, command_rows)
    return result


def scroll_marker_cadence(observations, commands):
    # Use the interior of the measured input interval on the same iPad clock.
    start = commands[0]['enqueueNs'] + 1_000_000_000
    end = commands[-1]['enqueueNs'] - 1_000_000_000
    timestamps = [row['observedNs'] for row in observations if start <= row['observedNs'] <= end]
    if len(timestamps) < 2:
        raise ValueError('Insufficient distinct scroll markers in the driver interior')
    gaps = [b - a for a, b in zip(timestamps, timestamps[1:])]
    seconds = (end - start) / 1e9
    return {'measuredSeconds': seconds, 'distinctPositions': len(timestamps),
            'distinctPositionsPerSecond': len(timestamps) / seconds,
            'gapsOver25Ms': sum(gap > 25_000_000 for gap in gaps), 'maximumGapMs': max(gaps) / 1e6,
            'limits': 'Distinct scroll positions may coalesce and do not count every rendered frame.'}


def validate_metal_cadence(performance, driver, *, gpu_inflight=2, display_link=False, main_arrival=False,
                           direct_main_arrival=False, late_latch=False, deadline_fill=False):
    if direct_main_arrival and not main_arrival:
        raise ValueError('Direct main arrival requires Metal main arrival')
    if display_link and main_arrival:
        raise ValueError('Metal main arrival and display link are mutually exclusive')
    windows = analysis['scroll']['windows'](performance)
    start = driver['startUptime'] - driver['sessionStartUptime'] + 1
    end = driver['endUptime'] - driver['sessionStartUptime'] - 1
    selected = [(sample, b - a) for a, b, sample in windows if start <= a < b <= end]
    if any(type(sample.get('metalDirectMainArrival', 0)) is not int
           or sample.get('metalDirectMainArrival', 0) != int(direct_main_arrival)
           for sample, _ in selected):
        raise ValueError('Metal direct main arrival runtime mode differs from the trial')
    if any(sample.get('metalLateLatch', 0) != int(late_latch) for sample, _ in selected):
        raise ValueError('Metal late latch runtime mode differs from the trial')
    if any(sample.get('metalDeadlineFill', 0) != int(deadline_fill) for sample, _ in selected):
        raise ValueError('Metal deadline-fill mode differs from the trial')
    scheduler = ('metalDisplayLinkDrawCallsPerSecond' if display_link else
                 'arrivalDrawCallsPerSecond' if main_arrival else 'backgroundDrawCallsPerSecond')
    if (len(selected) < 3
            or any(sample.get('maximumDrawableCount') != 3 or sample.get('gpuInflightLimit') != gpu_inflight
                   for sample, _ in selected)
            or not any(sample.get(scheduler, 0) > 0 and sample.get('shownFPS', 0) > 0
                       for sample, _ in selected)):
        raise ValueError('Metal renderer settings or presented-frame evidence do not match the trial')
    frames = common['viewer_frame_summary'](selected)
    seconds = sum(duration for _, duration in selected)
    result = {'measuredSeconds': seconds, 'distinctPresentedFramesPerSecond': frames['shownFrames'] / seconds,
            'presentationGapsOver25Ms': sum(sample['presentationGaps'] for sample, _ in selected),
            'frameWeightedMeanPresentationMs': frames['frameWeightedMeanPresentationMs'],
            'gpuInflightLimit': gpu_inflight, 'metalDisplayLink': display_link,
            'metalMainArrival': main_arrival, 'metalDirectMainArrival': direct_main_arrival, 'metalLateLatch': late_latch,
            'metalDeadlineFill': deadline_fill,
            'metalDeadlineFillSubmissions': sum(sample.get('metalDeadlineFillSubmissions', 0) for sample, _ in selected)}
    if all('gpuBusySkips' in sample for sample, _ in selected):
        result['gpuBusySkips'] = sum(sample['gpuBusySkips'] for sample, _ in selected)
    if any('peakGPUCommandsInFlight' in sample for sample in performance):
        peaks = [sample.get('peakGPUCommandsInFlight') for sample in performance]
        if (any(type(peak) is not int or not 0 <= peak <= gpu_inflight for peak in peaks)
                or max(peaks) == 0):
            raise ValueError('Metal session GPU command peak does not match the trial')
        result['sessionPeakGPUCommandsInFlight'] = max(peaks)
    return result


def validate_av_scroll_cadence(report, driver):
    samples, _ = av['validate_report'](report)
    # A ready AV surface is attached after the connection starts and before the
    # first scroll. Keep windows inside the gesture for every possible attach time.
    start = driver['startUptime'] - driver['sessionStartUptime'] + 1
    end = driver['endUptime'] - driver['startUptime'] - 1
    selected = [sample for sample in samples if start <= sample['elapsedSeconds'] <= end]
    if len(selected) < 4:
        raise ValueError('Insufficient AV observation intervals inside the scroll')
    first, last = selected[0], selected[-1]
    seconds = last['elapsedSeconds'] - first['elapsedSeconds']
    observed = last['observedBuffers'] - first['observedBuffers']
    return {'measuredSeconds': seconds, 'distinctBuffersObservedPerSecond': observed / seconds,
            'observationGapsOver25Ms': int(last['observedGapsOver25Ms'] - first['observedGapsOver25Ms']),
            'limits': 'Display-link polls may miss actual displayed buffers. The AV attachment origin is bounded, so edge intervals are excluded.'}


def validate_display_reads(report):
    """Bounded per-tick log of displayed-buffer reads; software times only, never on-glass timing."""
    ticks, enqueues = report.get('ticks'), report.get('enqueues')
    if (report.get('version') != 1 or report.get('secondReadDelayMs') != 8
            or not isinstance(ticks, list) or not 600 <= len(ticks) <= 7200
            or not isinstance(enqueues, list) or not 256 <= len(enqueues) <= 7200):
        raise ValueError('Viewer display-read log is missing, unbounded or from another setting')
    for rows, width in ((ticks, 7), (enqueues, 3)):
        for row in rows:
            if (not isinstance(row, list) or len(row) != width
                    or any(isinstance(value, bool) or not isinstance(value, int) or value < 0 for value in row)):
                raise ValueError('Viewer display-read log has a malformed row')
    if any(later[0] <= earlier[0] for earlier, later in zip(ticks, ticks[1:])):
        raise ValueError('Viewer display-read ticks are not in order')
    if sum(1 for row in ticks if row[5]) < 0.9 * len(ticks):
        raise ValueError('Viewer display-read log lacks second reads')


def copy_completed_report(device, folder, name):
    """Retry a read-only device copy once after a transient CoreDevice interruption."""
    try:
        return common['copy_report'](device, folder, name)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        time.sleep(0.4)
        return common['copy_report'](device, folder, name)


def live_media_environment(args):
    if getattr(args, 'quic_dependent_repair_adjacent', False) and not getattr(args, 'quic_dependent_repair', False):
        raise ValueError('Adjacent dependent repair requires --quic-dependent-repair')
    if not getattr(args, 'live_media', False):
        if getattr(args, 'quic_dependent_repair', False):
            raise ValueError('QUIC dependent repair requires --live-media')
        if getattr(args, 'quic_scroll_shadow', False):
            raise ValueError('QUIC scroll shadow requires --live-media')
        if getattr(args, 'accept_arrived_predecessor', False):
            raise ValueError('Arrived predecessor handling requires --live-media')
        if getattr(args, 'quic_decoded_credits', False):
            raise ValueError('QUIC decoded credits require --live-media')
        if getattr(args, 'quic_xor_parity', False):
            raise ValueError('QUIC XOR parity requires --live-media')
        if getattr(args, 'quic_keep_late_predecessor', False):
            raise ValueError('QUIC late predecessor retention requires --live-media')
        if getattr(args, 'quic_idr_hedge', False):
            raise ValueError('QUIC IDR hedge requires --live-media')
        if getattr(args, 'quic_idr_incremental_read', False):
            raise ValueError('QUIC IDR incremental read requires --live-media')
        if getattr(args, 'quic_idr_receive_credit', False):
            raise ValueError('QUIC IDR receive credit requires --live-media')
        if getattr(args, 'inject_live_media_loss', False):
            raise ValueError('Injected media loss requires --live-media')
        return {}
    port = getattr(args, 'lan_trial_port', None) or args.host_port
    try:
        saved = ipaddress.IPv4Address(args.host_address)
        exact = str(saved) == args.host_address and saved in ipaddress.IPv4Network('100.64.0.0/10')
    except ValueError:
        exact = False
    if (args.quic_cert is None or not args.lan_connect or not exact
            or not av['is_private_lan_literal'](args.lan_connect)
            or not 1 <= port <= 65533 or args.renderer != 'metal'
            or not args.command_trace or not args.display_trace):
        raise ValueError('Live media requires pinned private QUIC, exact saved target, adjacent ports and Metal command/display traces')
    environment = {'EIGHTREMOTE_LIVE_MEDIA': '1', 'EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA': '1',
            'EIGHTREMOTE_MEDIA_INJECT_LOSS': str(int(getattr(args, 'inject_live_media_loss', False))),
            'EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY': '4'}
    if getattr(args, 'quic_idr_receive_credit', False):
        environment['EIGHTREMOTE_QUIC_IDR_RECEIVE_CREDIT'] = '1'
    if getattr(args, 'quic_idr_incremental_read', False):
        environment['EIGHTREMOTE_QUIC_IDR_INCREMENTAL_READ'] = '1'
    if getattr(args, 'quic_idr_hedge', False):
        environment['EIGHTREMOTE_QUIC_IDR_HEDGE'] = '1'
    if getattr(args, 'quic_keep_late_predecessor', False):
        environment['EIGHTREMOTE_QUIC_LIVE_REORDER_BURST'] = '1'
        environment['EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY'] = '8'
    if getattr(args, 'quic_xor_parity', False):
        environment['EIGHTREMOTE_QUIC_LIVE_XOR_PARITY'] = '1'
    if getattr(args, 'quic_decoded_credits', False):
        if environment['EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY'] != '4' or not getattr(args, 'quic_xor_parity', False):
            raise ValueError('QUIC decoded credits require the four-object live XOR receiver')
        environment['EIGHTREMOTE_QUIC_DECODED_CREDITS'] = '1'
    if getattr(args, 'accept_arrived_predecessor', False):
        if 'EIGHTREMOTE_QUIC_DECODED_CREDITS' not in environment:
            raise ValueError('Arrived predecessor handling requires decoded credits')
        environment['EIGHTREMOTE_QUIC_ACCEPT_ARRIVED_PREDECESSOR'] = '1'
    if getattr(args, 'quic_scroll_shadow', False):
        if (args.scroll_seconds != 45 or not getattr(args, 'floating_fixture', False)
                or not getattr(args, 'metal_deadline_fill', False)
                or not getattr(args, 'metal_display_link', False)
                or not getattr(args, 'quic_decoded_credits', False)
                or not getattr(args, 'quic_xor_parity', False)):
            raise ValueError('QUIC scroll shadow requires the guarded 45-second floating Metal deadline-fill decoded-credit XOR trial')
        environment['EIGHTREMOTE_QUIC_SCROLL_SHADOW'] = '1'
    if getattr(args, 'quic_dependent_repair', False):
        if (args.scroll_seconds != 45 or not getattr(args, 'floating_fixture', False)
                or not getattr(args, 'metal_deadline_fill', False)
                or not getattr(args, 'metal_display_link', False)
                or not getattr(args, 'inject_live_media_loss', False)
                or not getattr(args, 'quic_decoded_credits', False)
                or not getattr(args, 'quic_xor_parity', False)):
            raise ValueError('QUIC dependent repair requires the guarded 45-second floating Metal deadline-fill decoded-credit XOR loss trial')
        environment['EIGHTREMOTE_QUIC_DEPENDENT_REPAIR'] = '1'
        if getattr(args, 'quic_dependent_repair_adjacent', False):
            environment['EIGHTREMOTE_QUIC_DEPENDENT_REPAIR_ADJACENT'] = '1'
    return environment


def validate_dependent_repair(report, enabled, adjacent=False):
    mode = report.get('dependentRepairEnabled', False)
    if type(mode) is not bool or mode is not enabled:
        raise ValueError('Live media dependent-repair mode differs from the request')
    adjacent_mode = report.get('dependentRepairAdjacentEnabled', False)
    adjacent_requests = report.get('dependentRepairAdjacentRequestsSent', 0 if not adjacent else None)
    if (type(adjacent_mode) is not bool or adjacent_mode is not adjacent
            or (adjacent and not enabled)
            or type(adjacent_requests) is not int or adjacent_requests < 0
            or (not adjacent and adjacent_requests != 0)):
        raise ValueError('Invalid live media adjacent dependent-repair mode or counter')
    result = {'dependentRepairEnabled': mode,
              'dependentRepairAdjacentEnabled': adjacent_mode,
              'dependentRepairAdjacentRequestsSent': adjacent_requests}
    for key in ('dependentRepairRequestsSent', 'dependentRepairResponsesSent', 'dependentRepairAdmitted'):
        value = report.get(key, 0 if not enabled else None)
        if type(value) is not int or value < 0 or (not enabled and value != 0):
            raise ValueError('Invalid live media dependent-repair counter: ' + key)
        result[key] = value
    records = report.get('dependentRepairRecords', [] if not enabled else None)
    if (not isinstance(records, list) or len(records) > 128
            or (not enabled and records)
            or any(not isinstance(row, dict)
                      or any(type(value) is not int or value < 0 for value in row.values())
                      for row in records)):
        raise ValueError('Invalid live media dependent-repair records')
    result['dependentRepairRecords'] = records
    return result


def validate_scroll_shadow(report, run_id, side, minimum_received_ns=None):
    """Validate optional authenticated diagnostic receipts without requiring delivery."""
    shadow = report.get('scrollShadow')
    session = report.get('runID')
    if (not isinstance(session, str) or len(session) != 32
            or any(c not in '0123456789abcdef' for c in session) or int(session, 16) == 0
            or not isinstance(shadow, dict) or type(shadow.get('version')) is not int
            or shadow['version'] != 1 or type(shadow.get('runID')) is not int
            or shadow['runID'] != run_id or shadow.get('sessionID') != session
            or report.get('authenticated') is not True or report.get('liveMode') is not True
            or report.get('liveSource') is not (side == 'host')):
        raise ValueError('Scroll shadow differs from the requested run, session or side')
    records = shadow.get('records')
    if not isinstance(records, list) or len(records) > 12000:
        raise ValueError('Invalid bounded scroll shadow records')
    for key in ('duplicates', 'omitted', 'skipped', 'sendFailures'):
        if type(shadow.get(key)) is not int or shadow[key] < 0:
            raise ValueError('Invalid scroll shadow counter')
    seen = set()
    for record in records:
        if not isinstance(record, dict) or type(record.get('sequence')) is not int or record['sequence'] <= 0:
            raise ValueError('Invalid scroll shadow sequence')
        sequence = record['sequence']
        if sequence in seen:
            raise ValueError('Duplicate retained scroll shadow sequence')
        seen.add(sequence)
        fields = ('receivedNs',) if side == 'host' else ('enqueuedNs', 'sentNs')
        for key in fields:
            minimum = 0 if side == 'viewer' and key == 'sentNs' else 1
            if type(record.get(key)) is not int or record[key] < minimum:
                raise ValueError('Invalid scroll shadow monotonic timestamp')
        if side == 'host' and minimum_received_ns is not None and record['receivedNs'] < minimum_received_ns:
            raise ValueError('Stale Host scroll shadow receipt')
        if side == 'viewer' and record['sentNs'] != 0 and record['sentNs'] < record['enqueuedNs']:
            raise ValueError('Scroll shadow send precedes enqueue')
    return shadow


def validate_live_media_report(report, performance, inject_loss=False, idr_receive_credit=False, idr_incremental_read=False, idr_hedge=False, keep_late_predecessor=False, xor_parity=False, decoded_credits=False, accept_arrived_predecessor=False, dependent_repair=False, dependent_repair_adjacent=False):
    if not isinstance(report, dict):
        raise ValueError('Invalid live media report')
    if report.get('decodedCreditsEnabled', False) is not decoded_credits:
        raise ValueError('Live media decoded-credit mode differs from the request')
    repair_summary = validate_dependent_repair(report, dependent_repair, dependent_repair_adjacent)
    admitted_late = report.get('latePredecessorAdmissions', 0)
    if (report.get('acceptsArrivedPredecessor', False) is not accept_arrived_predecessor
            or type(admitted_late) is not int or admitted_late < 0
            or (not accept_arrived_predecessor and admitted_late != 0)):
        raise ValueError('Live media arrived-predecessor mode differs from the request')
    if decoded_credits and (type(report.get('decodedCreditsSent')) is not int or report['decodedCreditsSent'] <= 0
                            or report.get('decodedCreditsReceived') != 0):
        raise ValueError('Live media receiver did not return validated dependent credits')
    parity_enabled = report.get('xorParityEnabled', False)
    if type(parity_enabled) is not bool or parity_enabled is not xor_parity:
        raise ValueError('Live media XOR parity differs from the requested mode')
    parity_summary = {'xorParityEnabled': parity_enabled}
    if xor_parity:
        recovered = report.get('parityRecoveredObjects')
        records = report.get('parityRecoveryRecords')
        if (type(recovered) is not int or recovered < 0
                or not isinstance(records, list) or len(records) > 128
                or any(not isinstance(row, dict) or set(row) != {'epoch', 'ordinal'}
                       or any(type(row[key]) is not int or row[key] <= 0
                              for key in ('epoch', 'ordinal')) for row in records)):
            raise ValueError('Invalid live media XOR parity recovery report')
        parity_summary.update(parityRecoveredObjects=recovered, parityRecoveryRecords=records)
    completed_capacity = 8 if keep_late_predecessor else 4
    peak_completed = report.get('peakCompletedObjects')
    if (keep_late_predecessor or 'peakCompletedObjects' in report) and (
            type(peak_completed) is not int or not 1 <= peak_completed <= completed_capacity):
        raise ValueError('Live media completed-object peak differs from the requested bound')
    hedge_enabled = report.get('idrHedgeEnabled', False)
    if type(hedge_enabled) is not bool or hedge_enabled is not idr_hedge:
        raise ValueError('Live media IDR hedge differs from the requested mode')
    hedge_counts = {}
    if idr_hedge:
        for key in ('idrHedgeAccepted', 'idrHedgeDuplicates'):
            count = report.get(key)
            if type(count) is not int or count < 0:
                raise ValueError('Invalid live media IDR hedge counter')
            hedge_counts[key] = count
    incremental_read = report.get('idrIncrementalRead', False)
    if type(incremental_read) is not bool or incremental_read is not idr_incremental_read:
        raise ValueError('Live media IDR incremental read differs from the requested mode')
    credit_bytes = report.get('idrReceiveCreditBytes', 0)
    if (type(credit_bytes) is not int
            or credit_bytes != (4194304 if idr_receive_credit else 0)):
        raise ValueError('Live media IDR receive credit differs from the requested mode')
    run = report.get('runID')
    if (report.get('version') != 4 or not isinstance(run, str) or len(run) != 32
            or any(c not in '0123456789abcdef' for c in run) or int(run, 16) == 0
            or report.get('liveMode') is not True or report.get('liveSource') is not False
            or report.get('authenticated') is not True or report.get('active') is not True
            or report.get('complete') is not False or report.get('endReason') != 0
            or report.get('injectLoss') is not inject_loss or report.get('injectedLosses') != 0
            or report.get('quicConnections') != 2 or report.get('maximumCompletedObjects') != completed_capacity
            or report.get('decodeErrors') != 0 or report.get('localSendFailures') != 0
            or type(report.get('elapsedSeconds')) not in (int, float)
            or not math.isfinite(report['elapsedSeconds'])
            or abs(report['elapsedSeconds'] - performance[-1]['elapsedSeconds']) > 7
            or any(type(report.get(key)) is not int or report[key] <= 0
                   for key in ('keyframesDecoded', 'dependentDecoded'))):
        raise ValueError('Live media report differs from the requested active receiver mode')
    return {'runID': run, 'maximumCompletedObjects': completed_capacity,
            **({'peakCompletedObjects': peak_completed} if peak_completed is not None else {}), 'idrReceiveCreditBytes': credit_bytes,
            'idrIncrementalRead': incremental_read,
            'idrHedgeEnabled': hedge_enabled, **hedge_counts, **parity_summary, **repair_summary,
            'keyframesDecoded': report['keyframesDecoded'], 'dependentDecoded': report['dependentDecoded'],
            'decodedCreditsEnabled': decoded_credits,
            'latePredecessorAdmissions': admitted_late,
            'decodedCreditsSent': report.get('decodedCreditsSent', 0)}


def validate_floating_fixture(fixture):
    if 'fixtureWindowAreaFraction' in fixture:
        fraction = fixture['fixtureWindowAreaFraction']
        # Workspace's foreground PID can change even with a non-key, click-through
        # panel. Validate the properties that protect the Mac's usable window.
        if (type(fraction) not in (int, float) or not 0 < fraction <= .15
                or fixture.get('fixtureWindowTakesKeyboard') != 0
                or fixture.get('fixtureWindowPassesPointer') != 1
                or fixture.get('activationRequests') != 0):
            raise ValueError('The floating fixture differs from its bounded click-through panel')
    elif (fixture.get('fixtureFrontmostAtFirstScroll', fixture.get('appIsActiveAtFinish')) != 0
            or fixture.get('fixtureFrontmostAtFinish', fixture.get('appIsActiveAtFinish')) != 0
            or fixture.get('activationRequests') != 0):
        raise ValueError('The floating fixture unexpectedly took focus')


def collect(args):
    if (not args.device.strip() or not args.host_address.strip() or not 1 <= args.host_port <= 65535
            or not 1 <= args.run_id <= 65535 or args.encoder_depth not in range(1, 7)
            or type(args.scroll_seconds) is not int or args.scroll_seconds not in (10, 30, 45)):
        raise ValueError('Invalid exact target, run identifier or requested depth')
    if args.channel_trace_id is not None:
        if (not args.command_trace or not args.lan_connect or len(args.channel_trace_id) != 32
                or any(c not in '0123456789abcdef' for c in args.channel_trace_id)):
            raise ValueError('Channel tracing requires a fresh 32-character lowercase hex ID, a LAN route and --command-trace')
    if args.channel_echo and (not args.channel_trace_id or not args.lan_connect
            or ipaddress.ip_address(args.lan_connect) not in ipaddress.ip_network('fc00::/7')
            or args.scroll_seconds not in (30, 45)):
        raise ValueError('The independent echo requires a 30/45-second traced local IPv6 ULA test')
    if args.service_class and not args.channel_trace_id:
        raise ValueError('Service class trials require runtime channel tracing')
    more_acks = getattr(args, 'tcp_more_acks', None)
    if more_acks is not None and (not args.lan_connect or args.quic_cert is not None):
        raise ValueError('TCP ACK trials require an explicit private LAN TCP trial')
    prefetch = getattr(args, 'tcp_video_prefetch', None)
    if prefetch is not None and (not args.lan_connect or args.quic_cert is not None):
        raise ValueError('TCP video prefetch requires an explicit private LAN TCP trial')
    if args.display_trace and not args.command_trace:
        raise ValueError('Display tracing requires --command-trace')
    renderer = getattr(args, 'renderer', None)
    if renderer is not None and not args.display_trace:
        raise ValueError('Explicit renderer comparisons require --display-trace and --command-trace')
    metal_gpu_inflight = getattr(args, 'metal_gpu_inflight', 2)
    metal_display_link = getattr(args, 'metal_display_link', False)
    metal_main_arrival = getattr(args, 'metal_main_arrival', False)
    metal_direct_main_arrival = getattr(args, 'metal_direct_main_arrival', False)
    if metal_direct_main_arrival and not metal_main_arrival:
        raise ValueError('Direct main arrival requires --metal-main-arrival')
    if metal_main_arrival and metal_display_link:
        raise ValueError('Metal main arrival and display link are mutually exclusive')
    if renderer != 'metal' and (metal_gpu_inflight != 2 or metal_display_link or metal_main_arrival):
        raise ValueError('Metal scheduling options require --renderer metal')
    media_environment = live_media_environment(args)
    if args.scroll_seconds == 45 and not media_environment:
        raise ValueError('45-second scroll requires guarded live media with Metal command/display traces')
    floating_fixture = getattr(args, 'floating_fixture', False)
    late_latch = getattr(args, 'metal_late_latch', False)
    deadline_fill = getattr(args, 'metal_deadline_fill', False)
    # Explicit TCP comparison of the display-link schedulers, which the Viewer supports on any transport.
    tcp_link_variants = getattr(args, 'tcp_display_link_variants', False)
    if tcp_link_variants and (not metal_display_link or floating_fixture or media_environment or args.quic_cert is not None):
        raise ValueError('TCP display-link variants require an ordinary TCP display-link trial')
    if late_latch and not ((floating_fixture or tcp_link_variants) and metal_display_link):
        raise ValueError('Late latch requires the floating fixture and the display link')
    if deadline_fill and (late_latch or not metal_display_link
                          or not (tcp_link_variants or (floating_fixture and getattr(args, 'quic_decoded_credits', False)))):
        raise ValueError('Deadline fill requires the floating display-link trial with decoded credits')
    if floating_fixture and (args.scroll_seconds != 45 or not args.display_trace or not media_environment):
        raise ValueError('The floating fixture requires a 45-second guarded live-media display trace')
    lan_trial_port = getattr(args, 'lan_trial_port', None)
    if lan_trial_port is not None and (not args.lan_connect or not args.command_trace or (args.quic_cert is not None and not media_environment)
                                       or not 49_152 <= lan_trial_port <= (65_533 if media_environment else 65_535)):
        raise ValueError('An alternate test port requires a guarded private TCP or live-media route and a dynamic-range port')
    if args.lan_connect and not av['is_private_lan_literal'](args.lan_connect):
        raise ValueError('LAN endpoint must be a private canonical literal')
    certificate = None
    if args.quic_cert is not None:
        if not args.lan_connect:
            raise ValueError('QUIC scroll trial requires an explicit private LAN endpoint')
        with args.quic_cert.open('rb') as source:
            certificate = source.read(8193)
        if not 64 <= len(certificate) <= 8192:
            raise ValueError('Invalid bounded QUIC public certificate size')
    if not args.source_log.is_file():
        raise ValueError('The prepared fixture log must already exist')
    root = HERE.resolve().parents[0]
    runs = root / '.build/profiles'
    runs.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix='encoder-depth-scroll.', dir=runs))
    (folder / 'run-status.json').write_text(json.dumps({'version': 1, 'complete': False}) + '\n')
    print(f'Report: {folder}', flush=True)
    environment = {
        'EIGHTREMOTE_DIAGNOSTICS': '1', 'EIGHTREMOTE_SCROLL_BENCHMARK': '1',
        'EIGHTREMOTE_SCROLL_RESPONSE_RUN': str(args.run_id),
        'EIGHTREMOTE_TEST_HOST_ADDRESS': args.host_address, 'EIGHTREMOTE_TEST_HOST_PORT': str(args.host_port),
    }
    environment.update(media_environment)
    if floating_fixture:
        environment['EIGHTREMOTE_SCROLL_FLOATING_FIXTURE'] = '1'
    if (floating_fixture or tcp_link_variants) and metal_display_link:
        environment['EIGHTREMOTE_SKIP_PENDING_REDRAW'] = '1'
    if metal_direct_main_arrival:
        environment['EIGHTREMOTE_METAL_DIRECT_MAIN_ARRIVAL'] = '1'
    if late_latch:
        environment['EIGHTREMOTE_METAL_LATE_LATCH'] = '1'
    if deadline_fill:
        environment['EIGHTREMOTE_METAL_DEADLINE_FILL'] = '1'
    if renderer is not None:
        environment.update(EIGHTREMOTE_AV_RENDER='0' if renderer == 'metal' else '1',
                           EIGHTREMOTE_NV12_DECODE='1')
        if renderer == 'metal':
            environment.update(EIGHTREMOTE_DRAW_ON_ARRIVAL='0' if metal_display_link else '1',
                               EIGHTREMOTE_BACKGROUND_RENDER='0' if metal_display_link or metal_main_arrival else '1',
                               EIGHTREMOTE_METAL_DISPLAY_LINK=str(int(metal_display_link)),
                               EIGHTREMOTE_DRAWABLE_COUNT='3', EIGHTREMOTE_GPU_INFLIGHT=str(metal_gpu_inflight))
        else:
            environment.update(EIGHTREMOTE_AV_DISPLAY_LINK_PACED=str(int(renderer == 'av-paced')),
                               EIGHTREMOTE_AV_DISPLAY_LINK_DELAY_MS='8' if renderer == 'av-paced' else '0')
    display_reads = getattr(args, 'av_display_reads', False)
    if display_reads:
        if renderer != 'av':
            raise ValueError('--av-display-reads needs --renderer av')
        # The tick runs about 3.5 ms before the refresh it reports and the flag flips at that refresh,
        # so a read 8 ms after the tick is the first that can see the new buffer.
        environment['EIGHTREMOTE_AV_SECOND_READ'] = '8'
    if prefetch is not None:
        environment['EIGHTREMOTE_TCP_VIDEO_PREFETCH'] = '1' if prefetch == 'on' else '0'
    if getattr(args, 'decode_gap_trace', False):
        environment['EIGHTREMOTE_EXTENDED_DECODE_GAP_TRACE'] = '1'
    if args.display_trace:
        environment["EIGHTREMOTE_SCROLL_DISPLAY_TRACE"] = "1"
    if more_acks is not None:
        environment['EIGHTREMOTE_TCP_MORE_ACKS'] = str(int(more_acks == 'on'))
    if args.channel_trace_id:
        environment.update(EIGHTREMOTE_CHANNEL_TRACE='1', EIGHTREMOTE_CHANNEL_TRACE_RUN_ID=args.channel_trace_id)
    if args.channel_echo:
        environment['EIGHTREMOTE_CHANNEL_ECHO'] = '1'
    if args.service_class:
        environment['EIGHTREMOTE_TRIAL_SERVICE_CLASS'] = args.service_class
    if args.scroll_seconds in (10, 45):
        environment["EIGHTREMOTE_SCROLL_BENCHMARK_SECONDS"] = str(args.scroll_seconds)
    if getattr(args, 'scroll_hz', 60) == 57:
        if args.scroll_seconds != 30:
            raise ValueError('The 57 Hz phase-sweeping cadence is limited to the 30-second trial')
        environment['EIGHTREMOTE_SCROLL_BENCHMARK_HZ'] = '57'
    if args.command_trace:
        environment.update(EIGHTREMOTE_SCROLL_COMMAND_TRACE='1', EIGHTREMOTE_SCROLL_COMMAND_RUN=str(args.run_id))
    if certificate is not None:
        environment.update(EIGHTREMOTE_TEST_QUIC='1', EIGHTREMOTE_TEST_QUIC_LIVE='1',
                           EIGHTREMOTE_TEST_QUIC_CERT_DER=base64.b64encode(certificate).decode('ascii'))
    if args.lan_connect:
        environment['EIGHTREMOTE_TEST_LAN_CONNECT'] = args.lan_connect
    if lan_trial_port is not None:
        environment['EIGHTREMOTE_TEST_LAN_PORT'] = str(lan_trial_port)
    origin = time.monotonic()
    av['launch_viewer'](args, environment)
    # One final copy avoids device-copy work during the gesture. The optional
    # 10-second diagnostic requires prompt readiness and a prepared 16-second
    # fixture; guarded45s live Metal trials use a prepared58–60s fixture.
    # Late or partial runs still fail the ordinary completion checks.
    time.sleep({10: 15, 30: 43, 45: 53}[args.scroll_seconds])
    live_media_path = None
    if args.scroll_seconds == 45:
        # Snapshot connection and live media before the guarded fixture exits.
        copy_completed_report(args.device, folder, 'connection.json')
        live_media_path = copy_completed_report(args.device, folder, 'live-media.json')
    for name in ('scroll-benchmark.json', 'scroll-response.json', 'performance.json', 'connection.json'):
        if name == 'connection.json' and args.scroll_seconds == 45:
            continue
        copy_completed_report(args.device, folder, name)
    if getattr(args, 'decode_gap_trace', False):
        copy_completed_report(args.device, folder, 'decode-gaps.json')
    if args.command_trace:
        copy_completed_report(args.device, folder, 'scroll-command-trace.json')
    if args.channel_trace_id:
        path = copy_completed_report(args.device, folder, 'channel-trace-viewer.json')
        if path.stat().st_size > 16 * 1024 * 1024:
            raise ValueError('Viewer channel trace exceeds the size limit')
        snapshot = json.loads(path.read_text())
        default_class = 'responsiveData' if certificate is not None else 'bestEffort'
        expected_class = {'bestEffort': 0, 'responsiveData': 1, 'interactiveVideo': 2}[args.service_class or default_class]
        if (snapshot['runID'] != args.channel_trace_id or snapshot['side'] != 2
                or snapshot['dropped'] != 0 or snapshot['configuredServiceClass'] != expected_class):
            raise ValueError('Viewer channel trace differs from the requested run or service class')
    if args.channel_echo:
        path = copy_completed_report(args.device, folder, 'channel-echo-viewer.json')
        if path.stat().st_size > 128 * 1024:
            raise ValueError('Viewer echo report exceeds its size limit')
        echo = json.loads(path.read_text())
        if (echo.get('schema') != 1 or echo.get('runID') != args.channel_trace_id
                or echo.get('interfaceVerified') != 1 or echo.get('stopReason') != 0
                or not isinstance(echo.get('samples'), list) or not 1 <= len(echo['samples']) <= 190):
            raise ValueError('Missing completed local-interface Viewer echo for this run')
    if args.display_trace:
        copy_completed_report(args.device, folder, 'scroll-display-trace.json')
    av_report = None
    if renderer in ('av', 'av-paced'):
        av_report = common['read_report'](copy_completed_report(args.device, folder, 'av-performance.json'))
        av['validate_report'](av_report)
        expected_paced = int(renderer == 'av-paced')
        if (av_report.get('displayLinkPaced', 0) != expected_paced
                or av_report.get('displayLinkDelayMs', 0) != 8 * expected_paced):
            raise ValueError('Viewer AV timing settings differ from the requested renderer mode')
        if display_reads:
            validate_display_reads(json.loads(copy_completed_report(args.device, folder, 'av-display-reads.json').read_text()))
    read = analysis['scroll']['read']
    progress = read(folder / 'connection.json')
    if (progress.get('active') != 1 or progress.get('visible') != 1
            or progress.get('connected') != 1 or progress.get('exactMatchCount') != 1
            or progress.get('errorCode') != 0):
        raise ValueError('Viewer is not active on the exact saved connection')
    # Copy only named numeric cache reports. No credentials or arbitrary cache files.
    for source, destination in [(args.host_input, 'host-input-performance.json'),
                                (args.host_performance, 'host-performance.json')]:
        value = read(source)
        (folder / destination).write_text(json.dumps(value, allow_nan=False) + '\n')
    performance = read(folder / 'performance.json')
    media_result = None
    if media_environment:
        path = live_media_path or copy_completed_report(args.device, folder, 'live-media.json')
        if path.stat().st_size > (8 * 1024 * 1024 if getattr(args, 'quic_scroll_shadow', False) else 128 * 1024):
            raise ValueError('Live media report exceeds byte bound')
        media_report = read(path)
        if getattr(args, 'quic_scroll_shadow', False):
            shadow = validate_scroll_shadow(media_report, args.run_id, 'viewer')
            (folder / 'scroll-shadow-viewer.json').write_text(json.dumps(shadow, allow_nan=False) + '\n')
        media_result = validate_live_media_report(media_report, performance,
                                                  getattr(args, 'inject_live_media_loss', False),
                                                  getattr(args, 'quic_idr_receive_credit', False),
                                                  getattr(args, 'quic_idr_incremental_read', False),
                                                  getattr(args, 'quic_idr_hedge', False),
                                                  getattr(args, 'quic_keep_late_predecessor', False),
                                                  getattr(args, 'quic_xor_parity', False),
                                                  getattr(args, 'quic_decoded_credits', False),
                                                  getattr(args, 'accept_arrived_predecessor', False),
                                                  getattr(args, 'quic_dependent_repair', False),
                                                  getattr(args, 'quic_dependent_repair_adjacent', False))
    if any(sample.get('directLANTrial', 0) != int(bool(args.lan_connect))
           or sample.get('transportKind', 0) != int(certificate is not None) for sample in performance):
        raise ValueError('Viewer report differs from the requested transport and LAN route mode')
    if prefetch is not None and any(sample.get('videoPrefetchEnabled') != int(prefetch == 'on') for sample in performance):
        raise ValueError('Viewer runtime prefetch mode differs from the requested trial')
    if more_acks is not None and any(sample.get('tcpAckStretchingDisabled') != int(more_acks == 'on') for sample in performance):
        raise ValueError('Viewer runtime ACK mode differs from the requested trial')
    driver = read(folder / 'scroll-benchmark.json')
    if not 0 <= driver.get('elapsedSeconds', -1) <= time.monotonic() - origin:
        raise ValueError('Viewer driver timing is inconsistent with this collection')
    fixture_deadline = origin + 80
    while True:
        try:
            fixture = read(args.source_log, fixture=True)
            if fixture.get('markerRunID') == args.run_id:
                break
        except (OSError, ValueError):
            pass
        if time.monotonic() > fixture_deadline:
            raise ValueError('Prepared marker fixture did not finish before deadline')
        time.sleep(1)
    (folder / 'source.log').write_text(json.dumps(fixture, allow_nan=False) + '\n')
    if floating_fixture:
        validate_floating_fixture(fixture)
    result = analysis['analyze_trial'](args.encoder_depth, folder, folder / 'source.log',
                                       expected_transport=int(certificate is not None),
                                       scroll_seconds=args.scroll_seconds,
                                       capture_fps=args.capture_fps, capture_size=args.capture_size,
                                       encoder_hint=args.encoder_hint)
    if media_result is not None:
        result['liveMedia'] = media_result
    if getattr(args, 'decode_gap_trace', False):
        result['decodeGapTrace'] = validate_scroll_decode_gaps(
            av['read_decode_gap_report'](folder / 'decode-gaps.json'), performance)
    if result['decodedResponseLatency']['runID'] != args.run_id:
        raise ValueError('Copied response belongs to an earlier fixture run')
    if args.command_trace:
        validate_command_trace(read(folder / 'scroll-command-trace.json'), args.run_id, driver,
                               read(folder / 'scroll-response.json'), performance)
    if args.display_trace:
        result['displayObservationLatency'] = validate_display_trace(
                               read(folder / 'scroll-display-trace.json'), args.run_id, driver,
                               read(folder / 'scroll-command-trace.json'), renderer=renderer)
    if renderer == 'metal':
        result['metalPresentationCadence'] = validate_metal_cadence(
            performance, driver, gpu_inflight=metal_gpu_inflight, display_link=metal_display_link,
            main_arrival=metal_main_arrival, direct_main_arrival=metal_direct_main_arrival, late_latch=late_latch,
            deadline_fill=deadline_fill)
    if av_report is not None:
        result['avObservationCadence'] = validate_av_scroll_cadence(av_report, driver)
    if result.get('observedEncoderDepth') != args.encoder_depth:
        raise ValueError('Runtime encoder-depth telemetry is required')
    result['scrollShadowEnabled'] = getattr(args, 'quic_scroll_shadow', False)
    (folder / 'summary.json').write_text(json.dumps(result, indent=2, allow_nan=False) + '\n')
    (folder / 'run-status.json').write_text(json.dumps({'version': 1, 'complete': True}) + '\n')
    print(f"Host sent {result['hostScrollInterior']['sentFPS']:.3f} fps; exact response p95 "
          f"{result['decodedResponseLatency']['p95LatencyMs']:.3f} ms", flush=True)
    print(folder, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--host-address', required=True)
    parser.add_argument('--host-port', type=int, default=48732)
    parser.add_argument('--lan-connect')
    parser.add_argument('--lan-trial-port', type=int,
                        help='Guarded private TCP or live-media scroll-test port, preserving exact saved pairing selection')
    parser.add_argument('--command-trace', action='store_true', help='Require current-run numeric per-command decode correlations')
    parser.add_argument('--decode-gap-trace', action='store_true',
                        help='Archive and validate an optional final numeric trace retaining up to 2048 decode gaps')
    parser.add_argument('--tcp-more-acks', choices=('on', 'off'),
                        help='Require TCP ACK-stretching override; also set on the diagnostic Host')
    parser.add_argument('--channel-trace-id', help='Collect opt-in numeric transport timings for this exact run')
    parser.add_argument('--channel-echo', action='store_true',
                        help='Collect an independent bounded iPad ICMPv6 probe to the authenticated Wi-Fi peer')
    parser.add_argument('--service-class', choices=('bestEffort', 'responsiveData', 'interactiveVideo'),
                        help='Diagnostic transport service class, also selected on the test host')
    parser.add_argument('--display-trace', action='store_true',
                        help='Require complete display marker observations; needs --command-trace')
    parser.add_argument('--renderer', choices=('av', 'av-paced', 'metal'),
                        help='Select and verify the Debug renderer for the display marker comparison')
    parser.add_argument('--av-display-reads', action='store_true',
                        help='With --renderer av: log a second displayed-buffer read 8 ms after each display tick '
                             '(camera calibration only) and collect av-display-reads.json')
    parser.add_argument('--metal-gpu-inflight', type=int, choices=(1, 2, 4), default=2,
                        help='Use one, two, or four GPU slots with the Metal renderer')
    parser.add_argument('--metal-direct-main-arrival', action='store_true',
                        help='Draw directly on main decoder arrival; requires --metal-main-arrival')
    parser.add_argument('--metal-main-arrival', action='store_true',
                        help='Draw on main arrival with Metal; mutually exclusive with --metal-display-link')
    parser.add_argument('--metal-display-link', action='store_true',
                        help='Use CAMetalDisplayLink for Metal instead of background arrival drawing')
    parser.add_argument('--floating-fixture', action='store_true',
                        help='Use the nonactivating marker panel for the guarded 45-second trial')
    parser.add_argument('--scroll-hz', type=int, choices=(57, 60), default=60,
                        help='Synthetic intent cadence; 57 sweeps every phase of a 60 Hz panel within one run')
    parser.add_argument('--tcp-display-link-variants', action='store_true',
                        help='Allow late latch or deadline fill, with skipped pending redraws, on an ordinary TCP display-link trial')
    parser.add_argument('--metal-late-latch', action='store_true',
                        help='Select the newest picture near the render deadline in a floating Metal display-link trial')
    parser.add_argument('--metal-deadline-fill', action='store_true',
                        help='Use a newly decoded picture before the current drawable deadline')
    parser.add_argument('--quic-dependent-repair-adjacent', action='store_true',
                        help='Request the adjacent missing predecessor; requires dependent repair')
    parser.add_argument('--quic-dependent-repair', action='store_true',
                        help='Request bounded retransmission of a missing dependent frame before IDR recovery')
    parser.add_argument('--quic-scroll-shadow', action='store_true',
                        help='Copy exact scroll commands as authenticated receipt-only QUIC datagrams')
    parser.add_argument('--quic-xor-parity', action='store_true',
                        help='Opt in to live dependent-object XOR parity; requires --live-media')
    parser.add_argument('--quic-decoded-credits', action='store_true',
                        help='Bound live media to four dependent frames until contiguous decode receipts return')
    parser.add_argument('--accept-arrived-predecessor', action='store_true',
                        help='Use an exact predecessor that arrives just as the recovery deadline expires')
    parser.add_argument('--quic-keep-late-predecessor', action='store_true',
                        help='Retain late live-media predecessors with eight completed objects; requires --live-media')
    parser.add_argument('--quic-idr-hedge', action='store_true',
                        help='Opt in to IDR datagram hedges; requires --live-media')
    parser.add_argument('--quic-idr-incremental-read', action='store_true',
                        help='Opt in to incremental reliable IDR reads; requires --live-media')
    parser.add_argument('--quic-idr-receive-credit', action='store_true',
                        help='Opt in to 4 MiB reliable IDR receive credit; requires --live-media')
    parser.add_argument('--inject-live-media-loss', action='store_true',
                        help='Request one diagnostic sender omission; requires --live-media')
    parser.add_argument('--live-media', action='store_true',
                        help='Require live QUIC datagram media and Metal display/command traces')
    parser.add_argument('--quic-cert', type=Path, help='Opt in to live pinned QUIC over the explicit LAN endpoint')
    parser.add_argument('--run-id', type=int, required=True)
    parser.add_argument('--capture-fps', choices=('60', '120', '144', 'unlimited'), default='unlimited',
                        help='Require this capture preset. Unlimited is supported for legacy hosts.')
    parser.add_argument('--encoder-depth', type=int, choices=range(1, 7), required=True)
    parser.add_argument('--source-log', type=Path, required=True)
    parser.add_argument('--scroll-seconds', type=int, choices=(10, 30, 45), default=30,
                        help='10s diagnostic or guarded45s live Metal trial; default30s')
    cache = Path.home() / 'Library/Caches/8Remote'
    parser.add_argument('--host-input', type=Path, default=cache / 'host-input-performance.json')
    parser.add_argument('--host-performance', type=Path, default=cache / 'host-performance.json')
    parser.add_argument('--encoder-hint', type=int, choices=(60, 120, 144),
                        help='Require this observed encoder hint; default follows capture preset')
    parser.add_argument('--capture-size', choices=('3024x1964', '2464x1600', '2216x1440', '1662x1080', '1108x720',
                                                   '1512x982', '2360x1532'),
                        default='3024x1964')
    parser.add_argument('--tcp-video-prefetch', choices=('off', 'on'),
                        help='Require the TCP read-ahead mode reported by the paired Viewer')
    args = parser.parse_args()
    try:
        collect(args)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        # Device launch environment stays out of errors.
        detail = str(error) if isinstance(error, ValueError) else type(error).__name__
        parser.exit(1, f'Encoder-depth trial incomplete: {detail[:200]}\n')


if __name__ == '__main__':
    main()

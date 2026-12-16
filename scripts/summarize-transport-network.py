#!/usr/bin/env python3
"""Relate synthetic replay receipt stalls to sampled retransmission intervals."""
import argparse
from pathlib import Path
import runpy

replay = runpy.run_path(str(Path(__file__).with_name('measure-transport-replay.py')))
report_io = runpy.run_path(str(Path(__file__).with_name('measure-av-viewer.py')))
integer, number = replay['integer'], replay['number']
NS_PER_SECOND = 1_000_000_000
STALL_NS = 25_000_000
COUNTERS = (
    'sentApplicationByteCount', 'receivedApplicationByteCount',
    'sentTransportByteCount', 'receivedTransportByteCount',
    'retransmittedTransportByteCount', 'receivedDuplicateByteCount',
    'receivedOutOfOrderByteCount',
)
RTT_FIELDS = ('smoothedRTTSeconds', 'minimumRTTSeconds', 'rttVarianceSeconds')


def analyze(host, network):
    fields = {'version', 'runID', 'fixtureSHA256', 'startUptimeNs', 'endUptimeNs',
              'replayComplete', 'complete', 'failureCode', 'collectionSkippedTicks',
              'uncoveredNanoseconds', 'samples'}
    if not isinstance(network, dict) or set(network) != fields:
        raise ValueError('Unexpected network report schema')

    start, end = network['startUptimeNs'], network['endUptimeNs']
    host_start, host_end = host['startUptimeNs'], host['endUptimeNs']
    if (not integer(network['version'], 1, 1) or not integer(network['runID'], 1)
            or network['runID'] != host['runID'] or network['fixtureSHA256'] != host['fixtureSHA256']
            or not integer(start, host_start, host_start)
            or not integer(end, start + 1) or abs(end - host_end) > 2 * NS_PER_SECOND):
        raise ValueError('Network report does not match the validated replay identity or time bounds')
    if (network['replayComplete'] is not True or network['complete'] is not True
            or not integer(network['failureCode'], 0, 0)):
        raise ValueError('Network collection did not complete successfully')
    if (not integer(network['collectionSkippedTicks'], 0, 200)
            or not integer(network['uncoveredNanoseconds'], 0, end - start)):
        raise ValueError('Invalid network collection counters')

    samples = network['samples']
    if not isinstance(samples, list) or not 1 <= len(samples) <= 200:
        raise ValueError('Invalid network sample count')
    sample_fields = {'windowStartNs', 'collectRequestNs', 'callbackNs', 'durationSeconds',
                     'pathCount', *COUNTERS, *RTT_FIELDS}
    windows = []
    previous = start
    for sample in samples:
        if not isinstance(sample, dict) or set(sample) != sample_fields:
            raise ValueError('Unexpected network sample schema')
        window_start, request, callback = (sample[key] for key in ('windowStartNs', 'collectRequestNs', 'callbackNs'))
        if (not integer(window_start, previous, end) or not integer(request, window_start, end + 2 * NS_PER_SECOND)
                or not integer(callback, request, end + 2 * NS_PER_SECOND)
                or not number(sample['durationSeconds'], maximum=65)
                or not all(integer(sample[key]) for key in COUNTERS)
                or not all(number(sample[key], maximum=65) for key in RTT_FIELDS)
                or not integer(sample['pathCount'], 0, 255)):
            raise ValueError('Invalid network sample timing or counters')
        previous = callback
        clipped_end = min(end, request)
        if clipped_end > window_start:
            windows.append((window_start, clipped_end, sample['retransmittedTransportByteCount'] > 0))
    if not windows:
        raise ValueError('No positive-duration network sample windows')

    sampled_ns = sum(finish - begin for begin, finish, _ in windows)
    if end - start - sampled_ns != network['uncoveredNanoseconds']:
        raise ValueError('Network coverage does not reconcile with its sample windows')

    stalls = [(frame['sendUptimeNs'], frame['ackUptimeNs']) for frame in host['frames']
              if frame['ackUptimeNs'] - frame['sendUptimeNs'] > STALL_NS]
    overlapping = retransmission = fully_covered = 0
    for sent, acked in stalls:
        intersections = [(max(sent, begin), min(acked, finish), retransmitted)
                         for begin, finish, retransmitted in windows
                         if sent < finish and begin < acked]
        overlapping += bool(intersections)
        retransmission += any(item[2] for item in intersections)
        fully_covered += sum(finish - begin for begin, finish, _ in intersections) == acked - sent

    distribution = replay['distribution']
    return {
        'version': 1, 'runID': host['runID'], 'fixtureSHA256': host['fixtureSHA256'],
        'sampleCount': len(samples), 'collectionSkippedTicks': network['collectionSkippedTicks'],
        'sampleWindowSeconds': sampled_ns / NS_PER_SECOND,
        'frameworkReportedDurationSeconds': sum(sample['durationSeconds'] for sample in samples),
        'uncoveredSeconds': network['uncoveredNanoseconds'] / NS_PER_SECOND,
        'counterTotals': {key: sum(sample[key] for sample in samples) for key in COUNTERS},
        'pathCount': distribution([sample['pathCount'] for sample in samples]),
        'rttMilliseconds': {key.removesuffix('Seconds'): distribution([sample[key] * 1000 for sample in samples
                                                                      if sample['pathCount'] > 0])
                           for key in RTT_FIELDS},
        'stallCountOver25Ms': len(stalls), 'stallsOverlappingSampleWindow': overlapping,
        'stallsFullyCoveredBySampleWindows': fully_covered, 'stallsWithoutSampleOverlap': len(stalls) - overlapping,
        'stallsOverlappingRetransmissionWindow': retransmission,
        'retransmissionWindowCount': sum(window[2] for window in windows),
        'limits': ('Host-clock overlap between send-to-receipt-ACK stalls and sampled retransmission windows. '
                   'Overlap does not establish cause or identify a packet. Uncovered time and zero reported '
                   'retransmissions do not exclude transport delay. No cross-device clock subtraction.'),
    }


def run(folder, network_path):
    read_json = replay['read_json']
    summary = read_json(folder / 'summary.json')
    status = read_json(folder / 'run-status.json')
    if (not isinstance(summary, dict) or not isinstance(status, dict)
            or status.get('complete') is not True or not integer(status.get('runID'), 1)
            or not isinstance(summary.get('fixtureSHA256'), str)
            or not integer(summary.get('seconds'), 10, 45) or type(summary.get('directLAN')) is not bool):
        raise ValueError('Replay collector did not save a completed trial')
    host = read_json(folder / 'transport-host.json')
    viewer = read_json(folder / 'transport-viewer.json')
    validated = replay['validate_pair'](host, viewer, digest=summary['fixtureSHA256'], seconds=summary['seconds'],
                                        direct_lan=summary['directLAN'])
    if status['runID'] != validated['runID'] or summary.get('runID') != validated['runID']:
        raise ValueError('Replay collector output has inconsistent run identity')

    network = read_json(network_path)
    result = analyze(host, network)
    write_json = report_io['write_json']
    write_json(folder / 'transport-network.json', network)
    write_json(folder / 'transport-network-summary.json', result)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--replay-dir', type=Path, required=True)
    parser.add_argument('--network-report', type=Path, required=True)
    args = parser.parse_args()
    try:
        result = run(args.replay_dir, args.network_report)
    except (OSError, ValueError) as error:
        parser.exit(1, f'{error}\n')
    print(f"{result['stallsOverlappingRetransmissionWindow']}/{result['stallCountOver25Ms']} Host receipt-ACK stalls "
          "overlapped a retransmission window (association only).")
    print(args.replay_dir / 'transport-network-summary.json')


if __name__ == '__main__':
    main()

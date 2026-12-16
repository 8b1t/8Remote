#!/usr/bin/env python3
"""Describe retained decoder-gap records in a validated trial's measured interval."""
import argparse
from copy import deepcopy
import json
from pathlib import Path
import runpy

HERE = Path(__file__).parent
common = runpy.run_path(str(HERE / 'measure-viewer.py'))
collector = runpy.run_path(str(HERE / 'measure-av-viewer.py'))


def validate_series(samples, merge, *, host=False):
    if not isinstance(samples, list) or not 3 <= len(samples) <= 650:
        raise ValueError('Invalid retained performance sample count')
    normalized = deepcopy(samples)
    first = normalized[0]
    if not isinstance(first, dict):
        raise ValueError('Invalid performance sample')
    offset = first['elapsedSeconds'] - (first['sampleSeconds'] if host else 1)
    for sample in normalized:
        sample['elapsedSeconds'] -= offset
    collected = []
    for start in range(0, len(normalized), 59):
        chunk = normalized[max(0, start - 1):start + 59]
        if len(chunk) < 3:
            chunk = normalized[max(0, len(normalized) - 3):]
        merge(collected, chunk)
    return offset


def stats(frames):
    distribution = runpy.run_path(str(HERE / 'measure-transport-replay.py'))['distribution']
    return {'retainedGapCount': len(frames),
            **{field: distribution([frame[field] for frame in frames if field in frame])
               for field in ('gapMs', 'headerReadMs', 'bodyReadMs', 'decryptMs', 'decodeMs')}}


def analyze(summary, trace, performance, host):
    validate_series(performance, common['merge_samples'])
    validate_series(host, common['merge_host_samples'], host=True)
    end = performance[-1]['elapsedSeconds']
    collector['validate_decode_gaps'](trace, end)
    origin = trace['sessionStartUptime']
    if any(sample.get('sessionStartUptime') != origin for sample in performance):
        raise ValueError('Trace and performance origins differ')
    if trace['elapsedSeconds'] < end - 3 or trace['elapsedSeconds'] > end + 3:
        raise ValueError('Trace does not cover the retained performance end')
    if not isinstance(summary, dict) or not isinstance(summary.get('host'), dict):
        raise ValueError('Missing validated Host summary')
    # Recompute the saved Host evidence, including stream geometry and measured keyframe totals.
    expected = common['summarize_host'](host, performance)
    for field in ('width', 'height', 'keyframes', 'maximumKeyFrameIntervalSeconds'):
        if summary['host'].get(field) != expected.get(field):
            raise ValueError('Saved Host summary differs from retained evidence')

    start = next((sample['elapsedSeconds'] for sample in performance[:-1]
                  if sample['elapsedSeconds'] >= collector['WARMUP_SECONDS']), end)
    if end <= start:
        raise ValueError('No post-warmup retained performance interval')
    # Include a gap only if both completion endpoints fall inside the interval.
    selected = [frame for frame in trace['frames']
                if frame['completedElapsedSeconds'] <= end
                and frame['completedElapsedSeconds'] - frame['gapMs'] / 1000 >= start]
    return {
        'version': 1, 'sessionStartUptime': origin, 'windowStartSeconds': start, 'windowEndSeconds': end,
        'keyframeIntervalSeconds': expected.get('maximumKeyFrameIntervalSeconds'),
        'hostKeyframes': expected['keyframes'],
        'retainedKeyframeGaps': stats([frame for frame in selected if frame['keyframe'] == 1]),
        'retainedDependentFrameGaps': stats([frame for frame in selected if frame['keyframe'] == 0]),
        'traceTotalGaps': trace['totalGaps'], 'traceRetainedGaps': len(trace['frames']),
        'traceOmittedGaps': trace['omittedGaps'],
        'limits': ('Only retained decoder gaps over 25 ms with both endpoints inside the stated window. '
                   'The trace retains the first 128 gaps; omitted later gaps can bias comparisons. '
                   'Counts describe gaps, not all keyframes or dependent frames, FPS or presentation. '
                   'Host keyframe counters use their separately sampled post-warmup interval. '
                   'Sequential G10/G30 comparisons do not establish causality.'),
    }


def read_archive(path, limit):
    with path.open('rb') as source:
        data = source.read(limit + 1)
    if len(data) > limit:
        raise ValueError('Trial archive exceeds its byte bound')
    try:
        return json.loads(data)
    except RecursionError as error:
        raise ValueError("Trial archive JSON nesting exceeds its bound") from error


def run(folder):
    summary = read_archive(folder / 'summary.json', 256 * 1024)
    trace = read_archive(folder / 'decode-gaps.json', 128 * 1024)
    performance = read_archive(folder / 'performance.json', 2 * 1024 * 1024)
    host = read_archive(folder / 'host-performance.json', 4 * 1024 * 1024)
    status = read_archive(folder / 'run-status.json', 4096)
    if (not isinstance(status, dict) or type(status.get('version')) is not int or status['version'] != 1
            or status.get('complete') is not True):
        raise ValueError('Collector trial did not complete')
    for samples, count_field, end_field in [
            (performance, 'viewerSamples', 'viewerValidatedThroughSeconds'),
            (host, 'hostSamples', 'hostValidatedThroughSeconds')]:
        if (not isinstance(samples, list) or not samples or not isinstance(samples[-1], dict)
                or type(status.get(count_field)) is not int or status[count_field] != len(samples)
                or status.get(end_field) != samples[-1].get('elapsedSeconds')):
            raise ValueError('Collector status differs from retained samples')
    return analyze(summary, trace, performance, host)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('trial', type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(run(args.trial), indent=2, allow_nan=False))
    except (ValueError, OSError, KeyError, TypeError) as error:
        parser.exit(1, f'Invalid trial evidence: {error}\n')


if __name__ == '__main__':
    main()

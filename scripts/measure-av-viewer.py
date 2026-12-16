#!/usr/bin/env python3
"""Read numeric observation timing from one opted-in Debug AV viewer trial."""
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


COUNTERS = {
    'observedBuffers', 'enqueuedBuffers', 'replacedBeforeEnqueue', 'nilObservations',
    'unknownObservations', 'unmatchableEnqueues', 'sampleBufferFailures', 'backedUpTicks',
    'observedGapsOver25Ms',
}
CUMULATIVE_TIMES = {
    'totalEnqueueToObservationMs', 'maximumEnqueueToObservationMs', 'totalReadyToObservationMs',
}
SAMPLE_FIELDS = COUNTERS | CUMULATIVE_TIMES | {'elapsedSeconds', 'sampleSeconds'}
AV_METRIC_COUNTS = {'totalFrames', 'droppedFrames', 'corruptedFrames', 'optimizedCompositingFrames'}
AV_METRIC_FIELDS = AV_METRIC_COUNTS | {'totalAccumulatedFrameDelayMs'}
WARMUP_SECONDS = 5
MEASUREMENT_LIMITS = (
    'AV observations are display-link polls of displayed buffers and may miss intermediate buffers. '
    'They are not actual presentation FPS, scanout timestamps, or touch-to-screen latency. '
    'Observation rates and means exclude at least five seconds of warm-up. '
    'AV aggregate metrics and maximum enqueue-to-observation delay include warm-up since attachment. '
    'The latest available AV aggregate snapshot may precede the final observation sample.'
)


def is_private_lan_literal(literal):
    try:
        address = ipaddress.ip_address(literal)
    except ValueError:
        return False
    if isinstance(address, ipaddress.IPv4Address):
        return str(address) == literal and any(address in ipaddress.IPv4Network(net) for net in
            ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'))
    return (all(character in '0123456789abcdefABCDEF:' for character in literal)
            and address in ipaddress.IPv6Network('fc00::/7'))


def numeric(value):
    return type(value) in (int, float) and 0 <= value < 2**53 and math.isfinite(value)


def integer_count(value):
    return numeric(value) and int(value) == value


def read_decode_gap_report(path):
    with path.open('rb') as source:
        data = source.read(2 * 1024 * 1024 + 1)
    if len(data) > 2 * 1024 * 1024:
        raise ValueError('Decode-gap report exceeds its byte bound')
    try:
        return json.loads(data)
    except RecursionError as error:
        raise ValueError('Decode-gap JSON nesting exceeds its bound') from error


def validate_decode_gaps(report, viewer_elapsed, previous=None, *, maximum_frames=128, overlapping_receive=False):
    if type(maximum_frames) is not int or maximum_frames not in (128, 2048):
        raise ValueError("Invalid decode-gap retention bound")
    fields = {'version', 'sessionStartUptime', 'elapsedSeconds', 'completedFrames',
              'totalGaps', 'omittedGaps', 'frames'}
    counts = ('completedFrames', 'totalGaps', 'omittedGaps')
    if (not isinstance(report, dict) or set(report) != fields
            or type(report['version']) is not int or report['version'] != 1
            or any(not numeric(report[k]) for k in ('sessionStartUptime', 'elapsedSeconds'))
            or report['sessionStartUptime'] <= 0
            or any(type(report[k]) is not int or not 0 <= report[k] <= 1_000_000 for k in counts)
            or report['completedFrames'] < 1
            or report['totalGaps'] >= report['completedFrames']
            or abs(report['elapsedSeconds'] - viewer_elapsed) > 3):
        raise ValueError('Invalid or stale per-frame gap report')
    frames = report['frames']
    if (not isinstance(frames, list) or len(frames) > maximum_frames
            or report['totalGaps'] != len(frames) + report['omittedGaps']
            or (report['omittedGaps'] > 0 and len(frames) != maximum_frames)):
        raise ValueError('Inconsistent bounded gap counters')
    required = {'completedElapsedSeconds', 'gapMs', 'decodeMs', 'payloadTimestampUs',
                'previousPayloadTimestampUs', 'payloadBytes', 'keyframe'}
    receive = {'headerReadMs', 'bodyReadMs', 'decryptMs'}
    last_time = 0
    for frame in frames:
        if (not isinstance(frame, dict) or set(frame) not in (required, required | receive)
                or any(not numeric(frame[k]) for k in set(frame) - {'payloadTimestampUs', 'previousPayloadTimestampUs'})
                or type(frame['payloadTimestampUs']) is not int or not 0 <= frame['payloadTimestampUs'] < 2**64
                or type(frame['previousPayloadTimestampUs']) is not int
                or not 0 <= frame['previousPayloadTimestampUs'] < frame['payloadTimestampUs']
                or type(frame['payloadBytes']) is not int or not 1 <= frame['payloadBytes'] <= 8 * 1024 * 1024
                or type(frame['keyframe']) is not int or frame['keyframe'] not in (0, 1)
                or not last_time < frame['completedElapsedSeconds'] <= report['elapsedSeconds'] + 0.002
                or not 25 < frame['gapMs'] <= frame['completedElapsedSeconds'] * 1000 + 0.002
                or frame['decodeMs'] > frame['gapMs'] + 0.002):
            raise ValueError('Invalid same-frame gap timing')
        # With read-ahead the current read can start before the previous decode completes.
        stage_span = frame['completedElapsedSeconds'] * 1000 if overlapping_receive else frame['gapMs']
        if receive <= set(frame) and sum(frame[k] for k in receive) + frame['decodeMs'] > stage_span + 0.05:
            raise ValueError('Per-frame stage times exceed the available interval')
        last_time = frame['completedElapsedSeconds']
    if previous is not None:
        if (report['sessionStartUptime'] != previous['sessionStartUptime']
                or report['elapsedSeconds'] <= previous['elapsedSeconds']
                or any(report[k] < previous[k] for k in counts)
                or frames[:len(previous['frames'])] != previous['frames']):
            raise ValueError('Per-frame gap report changed session or lost its retained prefix')
    return report


def summarize_decode_gaps(report, *, maximum_frames=128):
    frames = report['frames']
    return {
        'completedFramesSinceStart': report['completedFrames'],
        'totalGapsSinceStart': report['totalGaps'],
        'retainedGaps': len(frames), 'omittedGaps': report['omittedGaps'],
        'retainedKeyframeGaps': sum(f['keyframe'] for f in frames),
        'retainedBodyReadsOver25Ms': sum(f.get('bodyReadMs', 0) > 25 for f in frames),
        'retainedDecodesOver25Ms': sum(f['decodeMs'] > 25 for f in frames),
        'retainedSourceIntervalsOver25Ms': sum((f['payloadTimestampUs'] - f['previousPayloadTimestampUs']) > 25000 for f in frames),
        'largestRetainedGap': max(frames, key=lambda f: f['gapMs'], default=None),
        'limits': f'Includes warmup; retains at most the first {maximum_frames} gaps. Each tuple describes the frame completing the gap. Source intervals use only host timestamps; absolute clocks are never compared across devices. Header read includes waiting for new source data. Decode completion is not display presentation.',
    }


def validate_report(report, maximum_samples=60):
    base_fields = {'version', 'active', 'samples', 'avMetrics'}
    timing_fields = {'scheduledTiming', 'scheduledLeadMs', 'displayLinkPaced', 'displayLinkDelayMs'}
    if (not isinstance(report, dict) or not base_fields <= set(report) <= base_fields | timing_fields
            or type(report['version']) is not int or report['version'] != 1
            or type(report['active']) is not int or report['active'] != 1
            or type(report.get('scheduledTiming', 0)) is not int or report.get('scheduledTiming', 0) not in (0, 1)
            or type(report.get('displayLinkPaced', 0)) is not int or report.get('displayLinkPaced', 0) not in (0, 1)
            or (report.get('displayLinkPaced', 0) and report.get('scheduledTiming', 0))
            or type(report.get('displayLinkDelayMs', 0)) is not int or report.get('displayLinkDelayMs', 0) not in (0, 8)
            or (report.get('displayLinkDelayMs', 0) and not report.get('displayLinkPaced', 0))
            or type(report.get('scheduledLeadMs', 0)) is not int or report.get('scheduledLeadMs', 0) not in (0, 8, 16, 24)
            or (not report.get('scheduledTiming', 0) and report.get('scheduledLeadMs', 0) != 0)):
        raise ValueError('AV report is unreadable, inactive, or has an unsupported schema')
    samples = report['samples']
    if not isinstance(samples, list) or not 2 <= len(samples) <= maximum_samples:
        raise ValueError('AV report has no bounded sample window')
    previous = None
    for sample in samples:
        if (not isinstance(sample, dict) or set(sample) != SAMPLE_FIELDS
                or not all(numeric(value) for value in sample.values())
                or not all(integer_count(sample[key]) for key in COUNTERS)
                or not 0.999 <= sample['sampleSeconds'] <= 2):
            raise ValueError('Unexpected or invalid numeric AV sample')
        elapsed_delta = sample['elapsedSeconds'] - previous['elapsedSeconds'] if previous else sample['sampleSeconds']
        if (sample['elapsedSeconds'] < sample['sampleSeconds'] - 0.002 or elapsed_delta <= 0
                or not math.isclose(elapsed_delta, sample['sampleSeconds'], abs_tol=0.002)):
            raise ValueError('AV report has a missing, restarted, or non-monotonic interval')
        if previous and any(sample[key] < previous[key] for key in COUNTERS | CUMULATIVE_TIMES):
            raise ValueError('AV report counters or cumulative times went backwards')
        if (sample['observedBuffers'] > sample['enqueuedBuffers']
                or sample['observedGapsOver25Ms'] > sample['observedBuffers']
                or sample['unmatchableEnqueues'] > sample['enqueuedBuffers']
                or sample['maximumEnqueueToObservationMs'] > sample['totalEnqueueToObservationMs']):
            raise ValueError('AV report has inconsistent counters')
        previous = sample

    metrics = report['avMetrics']
    if (not isinstance(metrics, dict) or not set(metrics) <= AV_METRIC_FIELDS
            or not all(numeric(value) for value in metrics.values())
            or not all(integer_count(metrics[key]) for key in metrics.keys() & AV_METRIC_COUNTS)):
        raise ValueError('Unexpected or invalid AV aggregate metric')
    return samples, metrics


def merge_av_report(collected, report, previous_metrics):
    window, metrics = validate_report(report)
    if not collected:
        if not math.isclose(window[0]['elapsedSeconds'], window[0]['sampleSeconds'], abs_tol=0.002):
            raise ValueError('Missing first AV observation interval')
    else:
        latest = collected[-1]['elapsedSeconds']
        existing = {sample['elapsedSeconds']: sample for sample in collected}
        if not any(sample['elapsedSeconds'] == latest for sample in window) or window[-1]['elapsedSeconds'] <= latest:
            raise ValueError('AV session restarted, stopped sampling, or lost report overlap')
        if any(existing.get(sample['elapsedSeconds']) != sample for sample in window if sample['elapsedSeconds'] <= latest):
            raise ValueError('AV observation session changed')
        window = [sample for sample in window if sample['elapsedSeconds'] > latest]
    if any(key not in metrics or metrics[key] < value for key, value in previous_metrics.items()):
        raise ValueError('AV aggregate metrics restarted or went backwards')
    if len(collected) + len(window) > 650:
        raise ValueError('Too many AV observation intervals')
    collected.extend(window)
    return metrics


def summarize(report, maximum_samples=60):
    samples, metrics = validate_report(report, maximum_samples)
    baseline = next((sample for sample in samples if sample['elapsedSeconds'] >= WARMUP_SECONDS), None)
    latest = samples[-1]
    if baseline is None or latest['elapsedSeconds'] - baseline['elapsedSeconds'] < 0.999:
        raise ValueError('AV report does not contain a complete interval after warm-up')
    duration = latest['elapsedSeconds'] - baseline['elapsedSeconds']
    counters = {key: int(latest[key] - baseline[key]) for key in sorted(COUNTERS)}
    observed = counters['observedBuffers']

    def mean(total):
        return round((latest[total] - baseline[total]) / observed, 3) if observed else None

    return {
        'scheduledTiming': report.get('scheduledTiming', 0),
        'scheduledLeadMs': report.get('scheduledLeadMs', 0),
        'displayLinkPaced': report.get('displayLinkPaced', 0),
        'displayLinkDelayMs': report.get('displayLinkDelayMs', 0),
        'measuredSeconds': round(duration, 3),
        'excludedWarmupSeconds': round(baseline['elapsedSeconds'], 3),
        'observedBuffersPerSecond': round(observed / duration, 3),
        'meanReadyToObservationMs': mean('totalReadyToObservationMs'),
        'meanEnqueueToObservationMs': mean('totalEnqueueToObservationMs'),
        'maximumEnqueueToObservationMsSinceAttach': latest['maximumEnqueueToObservationMs'],
        'countersAfterWarmup': counters,
        'avMetricsSinceAttach': metrics,
        'measurementLimits': MEASUREMENT_LIMITS,
    }


class TrialEvidence:
    def __init__(self):
        self._prefix = ([], [], [], {}, {})
        self.decode_gap_report = None
        self.viewer_startup_samples = []

    @property
    def av_samples(self):
        return self._prefix[0]

    @property
    def viewer_samples(self):
        return self._prefix[1]

    @property
    def host_samples(self):
        return self._prefix[2]

    @property
    def metrics(self):
        return self._prefix[3]

    def accept_poll(self, av_samples, viewer_samples, host_samples, metrics, progress):
        self._prefix = (av_samples, viewer_samples, host_samples, metrics, progress)

    def av_report(self, args):
        return {'version': 1, 'active': 1, 'samples': self.av_samples, 'avMetrics': self.metrics,
                'scheduledTiming': int(args.scheduled), 'scheduledLeadMs': args.lead_ms,
                'displayLinkPaced': int(getattr(args, 'display_link_paced', False)),
                'displayLinkDelayMs': getattr(args, 'display_link_delay_ms', 0)}

    def save(self, folder, args):
        if self.av_samples:
            write_json(folder / 'av-performance.json', self.av_report(args))
            write_json(folder / 'performance.json', self.viewer_samples)
            write_json(folder / 'connection.json', self._prefix[4])
            if self.viewer_startup_samples:
                write_json(folder / 'viewer-startup-exclusion.json', {
                    'version': 1, 'count': len(self.viewer_startup_samples),
                    'sessionStartUptime': self.viewer_startup_samples[0].get('sessionStartUptime'),
                    'firstElapsedSeconds': self.viewer_startup_samples[0]['elapsedSeconds'],
                    'lastElapsedSeconds': self.viewer_startup_samples[-1]['elapsedSeconds'],
                    'samples': self.viewer_startup_samples})
        if self.host_samples:
            write_json(folder / 'host-performance.json', self.host_samples)
        if self.decode_gap_report is not None:
            write_json(folder / 'decode-gaps.json', self.decode_gap_report)

    def status(self, complete):
        return {
            'version': 1, 'complete': complete, 'avSamples': len(self.av_samples),
            'viewerSamples': len(self.viewer_samples), 'hostSamples': len(self.host_samples),
            'avValidatedThroughSeconds': self.av_samples[-1]['elapsedSeconds'] if self.av_samples else 0,
            'viewerValidatedThroughSeconds': self.viewer_samples[-1]['elapsedSeconds'] if self.viewer_samples else 0,
            'hostValidatedThroughSeconds': self.host_samples[-1]['elapsedSeconds'] if self.host_samples else 0,
        }


def write_json(path, value):
    temporary = path.with_name(path.name + '.tmp')
    try:
        temporary.write_text(json.dumps(value, indent=2, allow_nan=False) + '\n')
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def optional_diagnostic_environment(args):
    run = getattr(args, 'typing_run', None)
    live = getattr(args, 'live_media', False)
    loss = getattr(args, 'inject_live_media_loss', False)
    recovery = getattr(args, 'tcp_recovery_typing', None)
    if recovery is not None:
        if recovery not in ('holds', 'natural') or run is None:
            raise ValueError('--tcp-recovery-typing requires holds/natural and --typing-run')
        if live or loss or getattr(args, 'quic_cert', None) is not None:
            raise ValueError('--tcp-recovery-typing requires private LAN TCP without QUIC/media diagnostics')
    if run is None and not live and not loss:
        return {}
    if run is not None and (type(run) is not int or not 1 <= run <= 65535):
        raise ValueError('--typing-run must be between 1 and 65535')
    if loss and not live:
        raise ValueError('--inject-live-media-loss requires --live-media')
    lan = getattr(args, 'lan_connect', None)
    try:
        saved = ipaddress.IPv4Address(args.host_address)
        exact = str(saved) == args.host_address and saved in ipaddress.IPv4Network('100.64.0.0/10')
    except ValueError:
        exact = False
    if not lan or not is_private_lan_literal(lan) or not exact:
        raise ValueError('Typing/live-media diagnostics require an exact saved target and --lan-connect private literal')
    if live and (getattr(args, 'quic_cert', None) is None or not 1 <= args.host_port <= 65532):
        raise ValueError('--live-media requires --quic-cert and room for two adjacent media ports')
    environment = {}
    if run is not None:
        environment['EIGHTREMOTE_TYPING_BENCHMARK_RUN'] = str(run)
    if recovery is not None:
        key = 'EIGHTREMOTE_TCP_RECOVERY_TRIAL' if recovery == 'holds' else 'EIGHTREMOTE_TCP_RECOVERY_NATURAL'
        environment[key] = '1'
    if live:
        environment.update(EIGHTREMOTE_LIVE_MEDIA='1', EIGHTREMOTE_MEDIA_INJECT_LOSS='1' if loss else '0')
    return environment


def copy_optional_diagnostics(args, common, staging, folder, evidence):
    names = []
    if getattr(args, 'typing_run', None) is not None:
        names.append('typing-benchmark.json')
    if getattr(args, 'live_media', False):
        names.append('live-media.json')
    reports = {}
    for name in names:
        path = common['copy_report'](args.device, staging, name)
        with Path(path).open('rb') as source:
            raw = source.read(2 * 1024 * 1024 + 1)
        if len(raw) > 2 * 1024 * 1024:
            raise ValueError('Optional diagnostic report exceeds byte bound')
        reports[name] = json.loads(raw)
    if 'typing-benchmark.json' in reports:
        typing = reports['typing-benchmark.json']
        if (typing.get('version') != 1 or typing.get('runID') != args.typing_run
                or typing.get('hostAuthorized') is not True):
            raise ValueError('Typing diagnostic run or guarded Host authorization differs')
        # New edge reports can additionally bind the iPad monotonic admission
        # times to this performance session. Legacy v1 remains run-correlated.
        if 'enqueues' in typing:
            enqueues = typing['enqueues']
            origin = evidence.viewer_samples[-1].get('sessionStartUptime')
            end = evidence.viewer_samples[-1]['elapsedSeconds']
            if (not isinstance(enqueues, list) or len(enqueues) > 96 or not numeric(origin)
                    or any(not isinstance(row, dict) or not integer_count(row.get('enqueueNs'))
                           or not origin <= row['enqueueNs'] / 1e9 <= origin + end + 3 for row in enqueues)):
                raise ValueError('Typing admissions do not match the current iPad session')
    if 'live-media.json' in reports:
        media = reports['live-media.json']
        run = media.get('runID')
        if (media.get('version') != 4 or not isinstance(run, str) or len(run) != 32
                or any(c not in '0123456789abcdef' for c in run) or int(run, 16) == 0
                or media.get('authenticated') is not True or media.get('active') is not True
                or media.get('liveMode') is not True
                or media.get('injectLoss') is not bool(getattr(args, 'inject_live_media_loss', False))
                or not numeric(media.get('elapsedSeconds'))
                or abs(media['elapsedSeconds'] - evidence.viewer_samples[-1]['elapsedSeconds']) > 7):
            raise ValueError('Live media report does not match the current requested session')
    for name, report in reports.items():
        write_json(folder / name, report)
    if reports:
        write_json(folder / 'diagnostic-copy-status.json', {
            'version': 1, 'correlationValidated': True,
            'typingRun': getattr(args, 'typing_run', None), 'liveMediaRequested': bool(getattr(args, 'live_media', False)),
            'injectedLossRequested': bool(getattr(args, 'inject_live_media_loss', False)),
            'classification': 'Report correlation only; use analyze-live-typing.py with guarded fixture and Host reports for complete trial classification.'})


def run_trial(args, common, folder, environment):
    environment = dict(environment)
    environment.update(optional_diagnostic_environment(args))
    evidence = TrialEvidence()
    status_path = folder / 'run-status.json'
    write_json(status_path, evidence.status(complete=False))
    try:
        launch_viewer(args, environment)
        print(f'Collecting AV observations for {args.seconds} seconds.', flush=True)
        # Raw windows may be malformed, stale, or incomplete. Keep them
        # separate from the validated evidence and remove them on exit.
        with tempfile.TemporaryDirectory(prefix='device-windows.', dir=folder) as staging:
            collect_reports(args, common, Path(staging), evidence)
            copy_optional_diagnostics(args, common, Path(staging), folder, evidence)
        summary = summarize_trial(args, common, evidence)
        evidence.save(folder, args)
        write_json(folder / 'summary.json', summary)
        write_json(status_path, evidence.status(complete=True))
    except BaseException:
        (folder / 'summary.json').unlink(missing_ok=True)
        evidence.save(folder, args)
        write_json(status_path, evidence.status(complete=False))
        print(f'Incomplete report: {folder}', flush=True)
        raise
    print(json.dumps(summary, indent=2, allow_nan=False))
    print(f'Report: {folder}')


def copy_device_window(device, copy_report, staging, decode_gap_trace=False):
    names = ('av-performance.json', 'connection.json', 'performance.json')
    if decode_gap_trace:
        names += ('decode-gaps.json',)
    before_copy = time.monotonic()
    retry_deadline = before_copy + 8
    try:
        return {name: copy_report(device, staging, name) for name in names}, before_copy
    except (subprocess.SubprocessError, OSError):
        delay = 1
        # Retry a promptly failed transfer once inside the current poll. The
        # common copy helper also bounds each device subprocess to eight seconds.
        if time.monotonic() + delay >= retry_deadline:
            raise ValueError('Could not copy the Debug AV diagnostic reports') from None
    time.sleep(delay)
    before_copy = time.monotonic()
    if before_copy >= retry_deadline:
        raise ValueError('Could not copy the Debug AV diagnostic reports within the retry window')
    try:
        return {name: copy_report(device, staging, name) for name in names}, before_copy
    except (subprocess.SubprocessError, OSError):
        raise ValueError('Could not copy the Debug AV diagnostic reports after one retry') from None


def collect_reports(args, common, staging, evidence):
    started = time.monotonic()
    next_poll = args.seconds if getattr(args, 'final_only', False) else min(10, args.seconds)
    first_poll = None
    while True:
        time.sleep(max(0, started + next_poll - time.monotonic()))
        files, before_copy = copy_device_window(args.device, common['copy_report'], staging,
                                               getattr(args, 'decode_gap_trace', False))
        try:
            av_report = common['read_report'](files['av-performance.json'])
            progress = common['read_report'](files['connection.json'])
            viewer_report = common['read_report'](files['performance.json'])
        except OSError:
            raise ValueError('Could not read the copied Debug AV diagnostic reports') from None

        common['validate_progress'](progress)
        flags = {'visible', 'active', 'connected', 'connecting', 'attempted'}
        counts = {'exactMatchCount', 'savedCount', 'errorCode'}
        if (set(progress) != flags | counts or any(type(progress[key]) is not bool for key in flags)
                or any(type(progress[key]) is not int or not integer_count(progress[key]) for key in counts)):
            raise ValueError('Unexpected numeric or state fields in the connection report')
        if progress['exactMatchCount'] != 1 or not progress['attempted'] or not progress['visible']:
            raise ValueError('Viewer did not use the uniquely matched saved host')
        # Common merge helpers mutate their destination. Stage all streams so a
        # rejected poll cannot advance durable evidence past the last good poll.
        samples = evidence.av_samples.copy()
        viewer_samples = evidence.viewer_samples.copy()
        host_samples = evidence.host_samples.copy()
        metrics = merge_av_report(samples, av_report, evidence.metrics)
        if av_report.get('scheduledTiming', 0) != int(args.scheduled):
            raise ValueError('AV timing mode does not match the requested trial')
        if av_report.get('scheduledLeadMs', 0) != args.lead_ms:
            raise ValueError('AV timing lead does not match the requested trial')
        if av_report.get('displayLinkPaced', 0) != int(getattr(args, 'display_link_paced', False)):
            raise ValueError('AV display-link pacing does not match the requested trial')
        if av_report.get('displayLinkDelayMs', 0) != getattr(args, 'display_link_delay_ms', 0):
            raise ValueError('AV display-link delay does not match the requested trial')
        startup_result = common['merge_samples'](viewer_samples, viewer_report)
        if any(sample.get('tcpAckStretchingDisabled', 0) != int(args.tcp_more_acks) for sample in viewer_samples):
            raise ValueError('TCP ACK configuration does not match the requested trial')
        if args.host_report is not None:
            try:
                common['merge_host_samples'](host_samples, common['read_report'](args.host_report),
                                             adaptive_bitrate=getattr(args, 'adaptive_bitrate', False))
            except OSError:
                raise ValueError('Could not read the current Host diagnostic report') from None
        after_copy = time.monotonic()
        av_elapsed = samples[-1]['elapsedSeconds']
        expected_interactive_video = int(getattr(args, 'interactive_video', False))
        if any(sample.get('interactiveVideoRequested', 0) != expected_interactive_video for sample in viewer_samples):
            raise ValueError('Viewer interactive video request did not match this trial')
        expected_lan = int(bool(getattr(args, 'lan_connect', None)))
        if any(sample.get('directLANTrial', 0) != expected_lan for sample in viewer_samples):
            raise ValueError('Viewer direct LAN configuration did not match this trial')
        expected_transport = int(getattr(args, 'quic_cert', None) is not None)
        if any(sample.get('transportKind', 0) != expected_transport for sample in viewer_samples):
            raise ValueError('Viewer video transport did not match this trial')
        viewer_elapsed = viewer_samples[-1]['elapsedSeconds']
        if (max(av_elapsed, viewer_elapsed) > after_copy - started + 3
                or min(av_elapsed, viewer_elapsed) < before_copy - started - 7
                or abs(viewer_elapsed - av_elapsed) > 7):
            raise ValueError('AV and viewer reports did not track the current launch')
        if host_samples and not before_copy - started - 7 <= host_samples[-1]['elapsedSeconds'] <= after_copy - started + 3:
            raise ValueError('Host report did not track the current AV trial')
        if first_poll is None:
            first_poll = (before_copy, av_elapsed)
        elif av_elapsed - first_poll[1] < before_copy - first_poll[0] - 5:
            raise ValueError('AV observations stopped tracking the current trial')

        gap_report = None
        if getattr(args, 'decode_gap_trace', False):
            gap_report = validate_decode_gaps(read_decode_gap_report(files['decode-gaps.json']), viewer_elapsed,
                                              getattr(evidence, 'decode_gap_report', None),
                                              maximum_frames=2048 if getattr(args, 'extended_decode_gap_trace', False) else 128)
            if any(sample.get('sessionStartUptime') != gap_report['sessionStartUptime'] for sample in viewer_samples):
                raise ValueError('Per-frame gap origin does not match the performance session')
        evidence.accept_poll(samples, viewer_samples, host_samples, metrics, progress)
        if startup_result and startup_result.get('discardedStartupSamples'):
            evidence.viewer_startup_samples = startup_result['discardedStartupSamples']
        if gap_report is not None:
            evidence.decode_gap_report = gap_report
        if next_poll >= args.seconds:
            break
        next_poll = min(next_poll + 20, args.seconds)
        if args.seconds - next_poll < 5:
            next_poll = args.seconds


def summarize_trial(args, common, evidence):
    av_report = evidence.av_report(args)
    viewer_samples = evidence.viewer_samples
    host_samples = evidence.host_samples
    summary = summarize(av_report, maximum_samples=650)
    summary['inputGeometryRequested'] = True
    summary['collectionMode'] = 'finalOnly' if getattr(args, 'final_only', False) else 'periodic'
    summary['tcpAckStretchingDisabled'] = args.tcp_more_acks
    summary['interactiveVideoRequested'] = bool(viewer_samples[-1].get('interactiveVideoRequested', 0))
    summary['directLANTrial'] = bool(viewer_samples[-1].get('directLANTrial', 0))
    summary['transportKind'] = viewer_samples[-1].get('transportKind', 0)
    if host_samples:
        summary['host'] = common['summarize_host'](host_samples, viewer_samples,
                                                  adaptive_bitrate=getattr(args, 'adaptive_bitrate', False))
    summary['decodedFrameSize'] = {key: viewer_samples[-1][key] for key in ('width', 'height')}
    decoded_intervals = [(sample, sample['elapsedSeconds'] - previous['elapsedSeconds'])
                         for previous, sample in zip(viewer_samples, viewer_samples[1:])
                         if previous['elapsedSeconds'] >= WARMUP_SECONDS]
    decoded_seconds = sum(seconds for _, seconds in decoded_intervals)
    decoded_counts = [round(sample['decodedFPS'] * seconds) for sample, seconds in decoded_intervals]
    decoded_frames = sum(decoded_counts)
    if decoded_seconds <= 0 or decoded_frames <= 0:
        raise ValueError('No decoded frames in the measured interval')
    summary['decoder'] = {
        'measuredSeconds': round(decoded_seconds, 3),
        'frames': decoded_frames,
        'framesPerSecond': round(decoded_frames / decoded_seconds, 3),
        'frameWeightedDecodeMs': round(sum(sample['meanDecodeMs'] * count
                                        for (sample, _), count in zip(decoded_intervals, decoded_counts)) / decoded_frames, 3),
        'meanMbps': round(sum(sample['videoMbps'] * seconds for sample, seconds in decoded_intervals) / decoded_seconds, 3),
    }
    summary['decoderCompletionCadence'] = common['decoder_completion_summary'](
        [sample for sample, _ in decoded_intervals])
    stage_fields = ('maximumDecodeMs', 'maximumDecodedACKLocalSendMs', 'maximumHeaderReadMs',
                    'maximumBodyReadMs', 'maximumDecryptMs')
    summary['receiverStageMaximums'] = {key: round(max(sample[key] for sample, _ in decoded_intervals), 3)
                                      for key in stage_fields if all(key in sample for sample, _ in decoded_intervals)}
    if getattr(evidence, 'decode_gap_report', None) is not None:
        summary['sameFrameDecodeGaps'] = summarize_decode_gaps(evidence.decode_gap_report,
                                                                 maximum_frames=2048 if getattr(args, 'extended_decode_gap_trace', False) else 128)
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--host-address', required=True)
    parser.add_argument('--host-port', type=int, default=48732)
    parser.add_argument('--seconds', type=int, default=35)
    parser.add_argument('--final-only', action='store_true',
                        help='Copy reports only at the end (10–45 seconds), to isolate collection overhead')
    parser.add_argument('--host-report', type=Path, help='Read the current Debug host report alongside AV observations')
    parser.add_argument('--adaptive-bitrate', action='store_true',
                        help='Allow the Adaptive 60 Host target tiers in --host-report')
    timing = parser.add_mutually_exclusive_group()
    timing.add_argument('--scheduled', action='store_true', help='Schedule AV samples at viewer-ready time instead of DisplayImmediately')
    timing.add_argument('--display-link-paced', action='store_true',
                        help='Submit at most the newest decoded frame on each AV display-link tick')
    parser.add_argument('--display-link-delay-ms', choices=(0, 8), type=int, default=0,
                        help='Shift the AV submission phase within the refresh cycle; requires --display-link-paced')
    parser.add_argument('--lead-ms', type=int, choices=(0, 8, 16, 24), default=0, help='Known scheduling lead; requires --scheduled')
    parser.add_argument('--tcp-more-acks', action='store_true', help='Compare the Debug TCP ACK-stretching option')
    parser.add_argument('--interactive-video', action='store_true',
                        help='Request the Debug interactive video service class')
    parser.add_argument('--lan-connect', help='Debug-only private IPv4 or ULA IPv6 override for an exact saved Tailscale target')
    parser.add_argument('--quic-cert', type=Path,
                        help='Explicit Debug live QUIC trial with a public DER pin; requires --lan-connect')
    parser.add_argument('--typing-run', type=int, help='Guarded automated typing run ID (1–65535); requires exact --lan-connect target')
    parser.add_argument('--tcp-recovery-typing', choices=('holds', 'natural'),
                        help='Debug TCP typing trial: five receiver holds or natural pacing; requires --typing-run and explicit private --lan-connect, without QUIC')
    parser.add_argument('--live-media', action='store_true', help='Use the authenticated live QUIC media sidecars; requires --quic-cert')
    parser.add_argument('--inject-live-media-loss', action='store_true', help='Request exactly one diagnostic sender loss; requires --live-media')
    parser.add_argument('--extended-decode-gap-trace', action='store_true',
                        help='Retain up to 2048 numeric decode gaps and require the gap trace')
    parser.add_argument('--decode-gap-trace', action='store_true', help='Require bounded per-frame timing for decode gaps from the current Debug viewer')
    args = parser.parse_args()
    if args.extended_decode_gap_trace:
        args.decode_gap_trace = True
    if args.lan_connect is not None:
        try:
            original = ipaddress.IPv4Address(args.host_address)
            if not (is_private_lan_literal(args.lan_connect) and str(original) == args.host_address
                    and original in ipaddress.IPv4Network('100.64.0.0/10')):
                raise ValueError
        except ValueError:
            parser.error('--lan-connect requires a private IPv4 or ULA IPv6 literal and an exact saved Tailscale IPv4 address')
    if not args.device.strip() or not args.host_address.strip():
        parser.error('Specify a nonempty device and saved host address')
    if not 1 <= args.host_port <= 65535:
        parser.error('--host-port must be between 1 and 65535')
    if not 10 <= args.seconds <= 600:
        parser.error('--seconds must be between 10 and 600')
    if args.final_only and args.seconds > 45:
        parser.error('--final-only is limited to 45 seconds to retain the complete rolling report origin')
    if args.adaptive_bitrate and args.host_report is None:
        parser.error('--adaptive-bitrate requires --host-report')
    if args.lead_ms and not args.scheduled:
        parser.error('--lead-ms requires --scheduled')
    if args.display_link_delay_ms and not args.display_link_paced:
        parser.error('--display-link-delay-ms requires --display-link-paced')
    certificate = None
    if args.quic_cert is not None:
        if not args.lan_connect or args.tcp_more_acks or args.interactive_video:
            parser.error('QUIC requires --lan-connect and excludes TCP/service-class overrides')
        if not args.quic_cert.is_file():
            parser.error('QUIC requires a bounded public DER certificate file')
        with args.quic_cert.open('rb') as source:
            certificate = source.read(8193)
        if not 64 <= len(certificate) <= 8192:
            parser.error('Invalid QUIC certificate size')

    try:
        optional_diagnostic_environment(args)
    except ValueError as error:
        parser.error(str(error))

    root = Path(__file__).resolve().parents[1]
    common = runpy.run_path(str(root / 'scripts/measure-viewer.py'))
    runs = root / '.build/profiles'
    runs.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix='av-metrics.', dir=runs))
    environment = {
        'EIGHTREMOTE_DIAGNOSTICS': '1',
        'EIGHTREMOTE_AV_RENDER': '1',
        'EIGHTREMOTE_AV_INPUT': '1',
        'EIGHTREMOTE_AV_SCHEDULED': '1' if args.scheduled else '0',
        'EIGHTREMOTE_AV_DISPLAY_LINK_PACED': '1' if args.display_link_paced else '0',
        'EIGHTREMOTE_AV_DISPLAY_LINK_DELAY_MS': str(args.display_link_delay_ms),
        'EIGHTREMOTE_AV_LEAD_MS': str(args.lead_ms),
        'EIGHTREMOTE_TCP_MORE_ACKS': '1' if args.tcp_more_acks else '0',
        'EIGHTREMOTE_INTERACTIVE_VIDEO': '1' if args.interactive_video else '0',
        'EIGHTREMOTE_NV12_DECODE': '1',
        'EIGHTREMOTE_TEST_HOST_ADDRESS': args.host_address,
        'EIGHTREMOTE_TEST_HOST_PORT': str(args.host_port),
    }
    if args.extended_decode_gap_trace:
        environment['EIGHTREMOTE_EXTENDED_DECODE_GAP_TRACE'] = '1'
    if args.lan_connect is not None:
        environment['EIGHTREMOTE_TEST_LAN_CONNECT'] = args.lan_connect
    if certificate is not None:
        environment.update(EIGHTREMOTE_TEST_QUIC='1', EIGHTREMOTE_TEST_QUIC_LIVE='1',
                           EIGHTREMOTE_TEST_QUIC_CERT_DER=base64.b64encode(certificate).decode('ascii'))
    run_trial(args, common, folder, environment)


def launch_viewer(args, environment):
    try:
        subprocess.run(
            ['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', args.device,
             '--terminate-existing', '--environment-variables', json.dumps(environment),
             'com.eightremote.viewer'],
            check=True, timeout=45, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    except (subprocess.SubprocessError, OSError):
        raise ValueError('Could not launch the Debug AV viewer') from None


if __name__ == '__main__':
    try:
        main()
    except ValueError as error:
        raise SystemExit(str(error)) from None

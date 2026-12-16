#!/usr/bin/env python3
"""Validate completed scroll archives and compare requested encoder depths offline."""
import argparse
import json
from pathlib import Path
import runpy

HERE = Path(__file__).parent
scroll = runpy.run_path(str(HERE / 'summarize-scroll-benchmark.py'))
common = runpy.run_path(str(HERE / 'measure-viewer.py'))


def scroll_host_window(host, inputs, *, scroll_seconds=30):
    accepted = [(a, b) for a, b, row in scroll['windows'](inputs, explicit_interval=True)
                if row.get('acceptedScrollMessages', 0) > 0]
    if len(accepted) < 3:
        raise ValueError('Insufficient accepted-scroll intervals')
    # Both clocks are on the Host but have separate origins. Reports lack absolute
    # uptime. Align their final sample endpoints and trim uncertainty at both edges.
    offset = inputs[-1]['elapsedSeconds'] - host[-1]['elapsedSeconds']
    uncertainty = max(inputs[-1]['sampleSeconds'], host[-1]['sampleSeconds']) + .25
    start = accepted[0][1] - offset + uncertainty
    end = accepted[-1][0] - offset - uncertainty
    selected = [row for a, b, row in scroll['windows'](host, explicit_interval=True)
                if a >= start and b <= end]
    if (len(selected) < 10 if scroll_seconds in (30, 45)
            else len(selected) < 3 or sum(row["sampleSeconds"] for row in selected) < 3):
        raise ValueError('Insufficient interior Host coverage during scroll')
    seconds = sum(row['sampleSeconds'] for row in selected)
    return {
        'sampleSeconds': seconds, 'sampleWindows': len(selected),
        'captureFPS': sum(row['capturedFrames'] for row in selected) / seconds,
        'sentFPS': sum(row['locallySentFrames'] for row in selected) / seconds,
        'rawReplacements': sum(row['rawReplacements'] for row in selected),
        'captureElapsedStartSeconds': selected[0]['elapsedSeconds'] - selected[0]['sampleSeconds'],
        'captureElapsedEndSeconds': selected[-1]['elapsedSeconds'],
        'estimatedInputMinusCaptureOriginSeconds': offset,
        'boundaryTrimSeconds': uncertainty,
        'limits': 'Estimated alignment from final Host report endpoints; both edge input windows plus uncertainty are excluded. Absolute capture/input origins are unavailable.',
    }


def analyze_trial(depth, folder, source, *, expected_transport=0, scroll_seconds=30, capture_fps="unlimited", capture_size="3024x1964", encoder_hint=None):
    if type(expected_transport) is not int or expected_transport not in (0, 1):
        raise ValueError('Invalid expected video transport')
    if type(depth) is not int or depth not in range(1, 7):
        raise ValueError('Requested depth must be 1 through 6')
    # 2216x1440, 1662x1080 and 1108x720 are the Sharper, Balanced and Bandwidth Saver
    # outputs for a 3024x1964 source.
    capture_sizes = {'3024x1964': (3024, 1964), '2464x1600': (2464, 1600), '2216x1440': (2216, 1440),
                     '1662x1080': (1662, 1080), '1108x720': (1108, 720),
                     # Debug EIGHTREMOTE_TRIAL_SIZE comparisons: exact 2:1 and iPad-panel-matched.
                     '1512x982': (1512, 982), '2360x1532': (2360, 1532)}
    if capture_size not in capture_sizes or (capture_size == '2464x1600' and capture_fps != '60'):
        raise ValueError('Unsupported capture size for this frame-rate comparison')
    # The 120 preset throttles at 1/124 s since 20 Nov 2026; archived trials used exactly 1/120 s.
    intervals = {'60': (1 / 61,), '120': (1 / 124, 1 / 120), '144': (1 / 144,), 'unlimited': (0,)}
    if capture_fps not in intervals:
        raise ValueError('Capture fps must be 60, 120, 144 or legacy unlimited')
    if encoder_hint is None:
        encoder_hint = 120 if capture_fps == 'unlimited' else int(capture_fps)
    if type(encoder_hint) is not int or encoder_hint not in (60, 120, 144):
        raise ValueError('Encoder hint must be 60, 120 or 144')
    if capture_fps == 'unlimited' and encoder_hint != 120:
        raise ValueError('Unlimited capture requires the production 120 encoder hint')
    read = scroll['read']
    driver = read(folder / 'scroll-benchmark.json')
    performance = read(folder / 'performance.json')
    inputs = read(folder / 'host-input-performance.json')
    response = read(folder / 'scroll-response.json')
    fixture = read(source, fixture=True)
    host = read(folder / 'host-performance.json')
    # These short trials retain startup; require the ordinary strict host validator.
    checked = []
    runtime = []
    for sample in host:
        if not isinstance(sample, dict):
            raise ValueError('Invalid Host sample')
        fields = {'encoderDepth', 'peakPendingEncodes'} & set(sample)
        if fields and fields != {'encoderDepth', 'peakPendingEncodes'}:
            raise ValueError('Incomplete encoder-depth metrics')
        if fields:
            actual, peak = sample['encoderDepth'], sample['peakPendingEncodes']
            if (type(actual) is not int or actual not in range(1, 7)
                    or type(peak) is not int or not 0 <= peak <= actual or type(sample.get('maximumVideoCredits')) is not int
                    or not actual <= sample['maximumVideoCredits'] <= 6):
                raise ValueError('Invalid runtime encoder-depth bounds')
            runtime.append((sample['elapsedSeconds'], actual, peak))
    if runtime and len(runtime) != len(host):
        raise ValueError('Encoder-depth metrics missing from part of the session')
    normalized_host = host
    common['merge_host_samples'](checked, normalized_host)
    checked_viewer = []
    common['merge_samples'](checked_viewer, performance)
    summary = scroll['summarize'](driver, performance, inputs, fixture, normalized_host, response,
                                  scroll_seconds=scroll_seconds)
    measured = common['summarize_host'](checked, checked_viewer)
    hint = encoder_hint
    if ((measured['width'], measured['height'], measured['encoderFPSHint']) != (*capture_sizes[capture_size], hint)
            or measured['configuredCaptureIntervalSeconds'] not in intervals[capture_fps]):
        raise ValueError(f'Comparison requires {capture_size} {capture_fps} capture and encoder hint {hint}')
    if any(sample.get('directLANTrial', 0) != 1 or sample.get('transportKind', 0) != expected_transport for sample in performance):
        raise ValueError('Depth comparison requires the requested explicit local transport trial')
    result = {
        'transportKind': expected_transport,
        'captureSize': capture_size,
        'hostScrollInterior': scroll_host_window(normalized_host, inputs, scroll_seconds=scroll_seconds),
        'requestedEncoderDepth': depth,
        'driver': summary['driver'],
        'viewerDriverInterior': summary['viewerDriverInterior'],
        'decodedResponseLatency': summary['decodedResponseLatency'],
        'hostAcceptedScrollWindows': summary['hostAcceptedScrollWindows'],
        'fixtureAppKit': summary['fixtureAppKit'],
        'hostPostWarmup': measured,
    }
    if runtime:
        # Startup may still use the legacy one-frame path until credit negotiation.
        active = [(at, actual, peak) for at, actual, peak in runtime if at >= 5]
        if not active or any(actual != depth for _, actual, _ in active):
            raise ValueError('Recorded encoder depth differs from requested post-warmup trial')
        result['observedEncoderDepth'] = depth
        result['peakPendingEncodes'] = max(peak for _, _, peak in active)
    return result


def compare(trials):
    if len(trials) < 2 or len(trials) > 12:
        raise ValueError('Provide 2–12 completed trials')
    identities = [trial['decodedResponseLatency']['runID'] for trial in trials]
    if len(set(identities)) != len(identities):
        raise ValueError('Repeated response run cannot form an independent comparison')
    reference = trials[0]['hostPostWarmup']
    settings = ('width', 'height', 'targetBitrate', 'configuredCaptureIntervalSeconds',
                'encoderFPSHint', 'encoderRealTime', 'maximumVideoCredits', 'maximumKeyFrameIntervalSeconds')
    if any(any(trial['hostPostWarmup'].get(key) != reference.get(key) for key in settings) for trial in trials):
        raise ValueError('Trials changed stream settings in addition to requested depth')
    return {
        'version': 1, 'trials': trials,
        'limits': [
            'Requested depth is a supplied label unless the Host report records its confirmed value.',
            'Each archive must contain a completed driver and decoded marker with exact run/session/final-pixel agreement.',
            'Host post-warmup totals cover the Host report interval, separately from the Viewer driver interior.',
            'Response exact-subset and cumulative completion metrics retain their separate coverage meanings.',
            'Sequential comparisons do not establish causality. Source draws and decoded frames do not establish panel presentation.',
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--trial', action='append', nargs=3, metavar=('DEPTH', 'ARCHIVE', 'SOURCE_LOG'), required=True)
    parser.add_argument('--transport', choices=('tcp', 'quic'), default='tcp')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--scroll-seconds', type=int, choices=(10, 30, 45), default=30)
    parser.add_argument('--capture-fps', choices=('60', '120', '144', 'unlimited'), default='unlimited',
                        help='Require this capture preset. Unlimited is supported for legacy reports.')
    parser.add_argument('--encoder-hint', type=int, choices=(60, 120, 144),
                        help='Require this observed encoder hint; default follows capture preset')
    parser.add_argument('--capture-size', choices=('3024x1964', '2464x1600'), default='3024x1964')
    args = parser.parse_args()
    try:
        trials = [analyze_trial(int(depth), Path(folder), Path(source), expected_transport=int(args.transport == 'quic'), scroll_seconds=args.scroll_seconds, capture_fps=args.capture_fps, capture_size=args.capture_size, encoder_hint=args.encoder_hint) for depth, folder, source in args.trial]
        report = compare(trials)
        encoded = json.dumps(report, indent=2, allow_nan=False) + '\n'
        temporary = args.output.with_name(args.output.name + '.tmp')
        temporary.write_text(encoded)
        temporary.replace(args.output)
        for trial in trials:
            host = trial['hostScrollInterior']
            response = trial['decodedResponseLatency']
            print(f"Depth {trial['requestedEncoderDepth']}: Host {host['sentFPS']:.3f} sent fps, "
                  f"response p95 {response['p95LatencyMs']:.3f} ms, coverage {response['coverage']:.2%}")
        print(args.output)
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f'Invalid encoder-depth comparison: {type(error).__name__}\n')


if __name__ == '__main__':
    main()

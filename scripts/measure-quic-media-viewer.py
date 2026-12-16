#!/usr/bin/env python3
"""Run an explicit synthetic QUIC media recovery trial on the paired Debug Viewer."""
import argparse
import base64
import hashlib
import ipaddress
import json
import math
import os
import re
from pathlib import Path
import secrets
import subprocess
import tempfile
import time


def read_report(path):
    with path.open('rb') as source:
        data = source.read(65_537)
    if len(data) > 65_536:
        raise ValueError('Oversized numeric report')
    try:
        return json.loads(data)
    except RecursionError as error:
        raise ValueError('Report nesting exceeds its bound') from error


COUNTERS = {
    'epochsSent', 'keyframesSent', 'keyframesDecoded', 'keyframeACKs',
    'recoveryRequestsSent', 'recoveryRequestsReceived', 'injectedLosses',
    'dependentSent', 'dependentCompleted', 'dependentDecoded', 'dependentAfterRecovery',
    'discardedObjects', 'expiredPartials', 'receivedFragments', 'sentFragments',
    'decodeErrors', 'localSendFailures', 'decodedFrames', 'decodeGapsOver25Ms',
    'offeredSlots', 'skippedSlots',
}
TIMINGS = {
    'elapsedSeconds', 'decodeMillisecondsTotal', 'decodeMillisecondsMaximum',
    'decodedSpanSeconds', 'maximumDecodeGapMs', 'initialKeyframeDecodeMs', 'maximumRecoveryMs',
}
FLAGS = {'injectLoss', 'complete', 'active', 'authenticated', 'finishReceived'}


def validate(host, viewer, run_id, digest, seconds, inject_loss, completed_capacity=3):
    version = host.get('version') if isinstance(host, dict) else None
    if type(version) is not int or version not in (1, 2, 3, 4):
        raise ValueError('Unsupported media report version')
    reasons = {'gapRecoveries', 'capacityRecoveries', 'decodeFailureRecoveries'} if version >= 2 else set()
    skip_reasons = {'skippedWaitingKeyframe', 'skippedAdmission', 'skippedSchedule', 'skippedGOPBoundary'} if version >= 2 else set()
    counters = COUNTERS | reasons | skip_reasons
    fields = counters | TIMINGS | FLAGS | {'version', 'runID', 'fixtureSHA256', 'seconds', 'quicConnections'}
    if version >= 2:
        fields.add('fixtureFrameCount')
    if version >= 3:
        fields.add('maximumCompletedObjects')
    if version == 4:
        fields.add('endReason')
    if (not isinstance(run_id, str) or re.fullmatch(r'[0-9a-f]{32}', run_id) is None
            or not isinstance(digest, str) or re.fullmatch(r'[0-9a-f]{64}', digest) is None
            or type(seconds) is not int or not 10 <= seconds <= 310 or type(inject_loss) is not bool):
        raise ValueError('Invalid requested media trial')
    if type(completed_capacity) is not int or completed_capacity not in (3, 4):
        raise ValueError('Invalid requested completion capacity')
    for report in (host, viewer):
        if (not isinstance(report, dict) or set(report) != fields
                or type(report['version']) is not int or report['version'] != version
                or report['runID'] != run_id or report['fixtureSHA256'] != digest
                or type(report['quicConnections']) is not int or report['quicConnections'] != 2
                or type(report['seconds']) is not int or report['seconds'] != seconds
                or any(type(report[key]) is not bool for key in FLAGS)
                or report['injectLoss'] != inject_loss or report['complete'] is not True
                or report['authenticated'] is not True or report['active'] is not False):
            raise ValueError('Incomplete or mismatched media report')
        if any(type(report[key]) is not int or not 0 <= report[key] <= 1_000_000 for key in counters):
            raise ValueError('Invalid media counter')
        if any(type(report[key]) not in (int, float) or not math.isfinite(report[key]) or report[key] < 0 for key in TIMINGS):
            raise ValueError('Invalid media timing')
        elapsed = report['elapsedSeconds']
        if (not seconds - .1 <= elapsed <= seconds + 20 or report['decodedSpanSeconds'] > elapsed
                or report['maximumDecodeGapMs'] > report['decodedSpanSeconds'] * 1000 + .001
                or report['decodeMillisecondsMaximum'] > report['decodeMillisecondsTotal']
                or report['decodeMillisecondsTotal'] > elapsed * 1000 + .001
                or report['initialKeyframeDecodeMs'] > report['decodeMillisecondsMaximum']
                or report['maximumRecoveryMs'] > elapsed * 1000
                or report['localSendFailures'] != 0 or report['decodeErrors'] != 0):
            raise ValueError('Unsuccessful media timing or delivery')
    if version >= 2 and (type(host['fixtureFrameCount']) is not int
                         or host['fixtureFrameCount'] not in (600, 1800)
                         or type(viewer['fixtureFrameCount']) is not int
                         or viewer['fixtureFrameCount'] != host['fixtureFrameCount']
                         or sum(host[key] for key in skip_reasons) != host['skippedSlots']
                         or any(viewer[key] != 0 for key in skip_reasons)):
        raise ValueError('Fixture length or skip reasons do not reconcile')
    if version >= 3 and any(type(report['maximumCompletedObjects']) is not int
                            or report['maximumCompletedObjects'] != completed_capacity for report in (host, viewer)):
        raise ValueError('Completion capacity differs from requested trial')
    if version == 4 and any(type(report['endReason']) is not int or report['endReason'] != 0
                            for report in (host, viewer)):
        raise ValueError('Media trial did not terminate successfully')
    host_zero = {'keyframesDecoded', 'recoveryRequestsSent', 'dependentCompleted', 'dependentDecoded',
                 'dependentAfterRecovery', 'decodedFrames', 'decodeGapsOver25Ms'}
    viewer_zero = {'epochsSent', 'keyframesSent', 'keyframeACKs', 'recoveryRequestsReceived',
                   'injectedLosses', 'dependentSent', 'offeredSlots', 'skippedSlots'}
    if (any(host[key] != 0 for key in host_zero) or any(viewer[key] != 0 for key in viewer_zero)
            or host['finishReceived'] is not False or viewer['finishReceived'] is not True
            or host['offeredSlots'] != seconds * 60 or host['skippedSlots'] > host['offeredSlots']
            or host['dependentSent'] + host['skippedSlots'] != host['offeredSlots']
            or not 1 <= host['epochsSent'] == host['keyframesSent'] == host['keyframeACKs']
            or viewer['keyframesDecoded'] != host['keyframeACKs']
            or viewer['decodedFrames'] != viewer['keyframesDecoded'] + viewer['dependentDecoded']
            or not 0 < viewer['dependentDecoded'] <= viewer['dependentCompleted'] <= host['dependentSent']
            or viewer['dependentAfterRecovery'] > viewer['dependentDecoded']
            or host['recoveryRequestsReceived'] != viewer['recoveryRequestsSent']
            or viewer['decodeGapsOver25Ms'] > viewer['decodedFrames'] - 1):
        raise ValueError('Media role counters do not reconcile')
    if version >= 2 and not (1 + host['skippedGOPBoundary'] <= host['epochsSent']
                             <= 1 + host['skippedGOPBoundary'] + host['recoveryRequestsReceived']):
        raise ValueError('Keyframe epochs exceed GOP and recovery accounting')
    if version >= 2 and (any(host[key] != 0 for key in reasons)
                         or sum(viewer[key] for key in reasons) != viewer['recoveryRequestsSent']
                         or viewer['decodeFailureRecoveries'] > viewer['decodeErrors']):
        raise ValueError('Recovery reasons do not reconcile')
    if inject_loss:
        if (host['injectedLosses'] != 1 or host['recoveryRequestsReceived'] < 1
                or host['epochsSent'] < 2 or viewer['dependentAfterRecovery'] < 1):
            raise ValueError('Injected loss recovery was not demonstrated')
    elif host['injectedLosses'] != 0:
        raise ValueError('Unexpected injected loss')
    result = dict(
        version=version, runID=run_id, fixtureSHA256=digest, seconds=seconds, injectLoss=inject_loss, quicConnections=2,
        decodedFrames=viewer['decodedFrames'], elapsedSeconds=viewer['elapsedSeconds'],
        decodedPerElapsedSecond=viewer['decodedFrames'] / viewer['elapsedSeconds'],
        decodedSpanSeconds=viewer['decodedSpanSeconds'],
        decodedPerSpanSecond=((viewer['decodedFrames'] - 1) / viewer['decodedSpanSeconds']
                              if viewer['decodedSpanSeconds'] else None),
        hostCounters={key: host[key] for key in sorted(counters)},
        viewerCounters={key: viewer[key] for key in sorted(counters)},
        viewerTimings={key: viewer[key] for key in sorted(TIMINGS)},
        limits='Custom pilot using two QUIC connections for control and datagrams; no MoQ wire compatibility. Synthetic hardware H.264 decode and loss recovery. Decoded span excludes startup. '
               'No capture, physical input, uniquely presented FPS or panel timing is established.')
    if version >= 2:
        result['fixtureFrameCount'] = host['fixtureFrameCount']
    if version >= 3:
        result['maximumCompletedObjects'] = completed_capacity
    if version == 4:
        result['endReason'] = 0
    return result


def run(args):
    root = Path(__file__).resolve().parents[1]
    address = ipaddress.ip_address(args.host)
    ranges = ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7')
    if (str(address) != args.host or not any(address in ipaddress.ip_network(x) for x in ranges)
            or not 1 <= args.port <= 65534 or not 10 <= args.seconds <= 310):
        raise ValueError('Use a literal private LAN address, port and 10–310 seconds')
    if not 0 < args.fixture.stat().st_size <= 64 * 1024 * 1024:
        raise ValueError('Invalid fixture size')
    if not 0 < args.cert.stat().st_size <= 8192:
        raise ValueError('Invalid certificate size')
    digest = hashlib.sha256(args.fixture.read_bytes()).hexdigest()
    (root / '.build/profiles').mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix='quic-media.', dir=root/'.build/profiles'))
    print(f'Report: {output}', flush=True)
    # Disposable, per-run fixture credentials stay in memory, never in reports or logs.
    run_id = secrets.token_hex(16)
    (output / 'request.json').write_text(json.dumps({
        'version': 1, 'runID': run_id, 'fixtureSHA256': digest, 'seconds': args.seconds,
        'injectLoss': args.inject_loss, 'maximumCompletedObjects': args.completed_capacity
    }, allow_nan=False) + '\n')
    (output / 'run-status.json').write_text(json.dumps({'version': 1, 'complete': False}) + '\n')
    shared = dict(EIGHTREMOTE_QUIC_MEDIA_PROBE='1', EIGHTREMOTE_DATAGRAM_HOST=args.host,
                  EIGHTREMOTE_DATAGRAM_PORT=str(args.port),
                  EIGHTREMOTE_DATAGRAM_SECRET=base64.b64encode(secrets.token_bytes(32)).decode(),
                  EIGHTREMOTE_DATAGRAM_RUN_ID=run_id, EIGHTREMOTE_DATAGRAM_SECONDS=str(args.seconds),
                  EIGHTREMOTE_TEST_QUIC='1', EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY=str(args.completed_capacity))
    if args.inject_loss:
        shared['EIGHTREMOTE_MEDIA_INJECT_LOSS'] = '1'
    host_report = output/'host.json'
    host_environment = dict(os.environ, **shared,
                            EIGHTREMOTE_MEDIA_FIXTURE=str(args.fixture.resolve()),
                            EIGHTREMOTE_MEDIA_REPORT=str(host_report),
                            EIGHTREMOTE_TEST_QUIC_IDENTITY=str(args.identity.resolve()))
    viewer_environment = dict(shared, EIGHTREMOTE_TEST_QUIC_CERT_DER=base64.b64encode(args.cert.read_bytes()).decode())
    server = subprocess.Popen([str(root/'.build/quic-media-recovery/server')], env=host_environment,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        ready_deadline = time.monotonic() + 3
        while not host_report.exists():
            if server.poll() is not None or time.monotonic() >= ready_deadline:
                raise ValueError('Synthetic server did not initialize')
            time.sleep(.05)
        launch = subprocess.run(['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', args.device,
                                 '--terminate-existing', '--environment-variables', json.dumps(viewer_environment),
                                 'com.eightremote.viewer'], capture_output=True, timeout=30)
        if launch.returncode:
            raise ValueError('Viewer launch failed')
        deadline = time.monotonic() + args.seconds + 13
        while server.poll() is None and time.monotonic() < deadline:
            time.sleep(.25)
        if server.poll() is None:
            raise ValueError('Synthetic server exceeded its deadline')
        if server.returncode != 0:
            raise ValueError('Synthetic server failed')
        # Allow the client's bounded post-finish reassembly drain and atomic report write.
        time.sleep(2)
        copied = output/'device'
        copied.mkdir()
        result = subprocess.run(['xcrun', 'devicectl', 'device', 'copy', 'from', '--device', args.device,
                                 '--domain-type', 'appDataContainer', '--domain-identifier', 'com.eightremote.viewer',
                                 '--source', 'Library/Caches/8Remote/quic-media-probe.json',
                                 '--destination', str(copied/'viewer.json')], capture_output=True, timeout=20)
        if result.returncode:
            raise ValueError('Could not copy Viewer numeric report')
        host = read_report(host_report)
        viewer = read_report(copied/'viewer.json')
        summary = validate(host, viewer, run_id, digest, args.seconds, args.inject_loss, args.completed_capacity)
        (output/'summary.json').write_text(json.dumps(summary, indent=2, allow_nan=False)+'\n')
        (output / 'run-status.json').write_text(json.dumps({'version': 1, 'complete': True}) + '\n')
        print(json.dumps(summary, indent=2), flush=True)
    finally:
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=3)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait(timeout=3)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--validate-dir', type=Path, help='Analyze archived reports without launching anything')
    parser.add_argument('--completed-capacity', type=int, choices=(3, 4), default=3)
    parser.add_argument('--inject-loss', action='store_true')
    parser.add_argument('--device')
    parser.add_argument('--host')
    parser.add_argument('--port', type=int, default=48990)
    parser.add_argument('--seconds', type=int, default=30)
    parser.add_argument('--fixture', type=Path)
    parser.add_argument('--identity', type=Path)
    parser.add_argument('--cert', type=Path)
    args = parser.parse_args()
    try:
        if args.validate_dir:
            host = read_report(args.validate_dir / 'host.json')
            viewer = read_report(args.validate_dir / 'device/viewer.json')
            request = read_report(args.validate_dir / 'request.json')
            if not isinstance(request, dict) or set(request) not in ({'version', 'runID', 'fixtureSHA256', 'seconds', 'injectLoss'},
                                                  {'version', 'runID', 'fixtureSHA256', 'seconds', 'injectLoss', 'maximumCompletedObjects'}):
                raise ValueError('Invalid saved media request')
            if type(request['version']) is not int or request['version'] != 1:
                raise ValueError('Invalid saved media request version')
            summary = validate(host, viewer, request['runID'], request['fixtureSHA256'],
                               request['seconds'], request['injectLoss'], request.get('maximumCompletedObjects', 3))
            print(json.dumps(summary, indent=2, allow_nan=False))
        else:
            if any(getattr(args, name) is None for name in ('device', 'host', 'fixture', 'identity', 'cert')):
                raise ValueError('Specify device, host, fixture, identity and certificate for a live trial')
            run(args)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        # Never include subprocess arguments: the device launch contains disposable credentials.
        parser.exit(1, f'QUIC media trial failed: {type(error).__name__}\n')


if __name__ == '__main__':
    main()

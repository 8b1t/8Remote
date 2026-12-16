#!/usr/bin/env python3
"""Run an explicit synthetic QUIC datagram trial on the paired Debug Viewer."""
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


def validate(host, viewer, run_id, digest, seconds):
    fields = {'version', 'runID', 'fixtureSHA256', 'seconds', 'complete', 'active', 'authenticated',
              'elapsedSeconds', 'finishReceived', 'expectedSentFrames', 'expectedSentFragments',
              'sentFragments', 'offeredSlots', 'skippedSlots', 'sentFrames', 'completedFrames',
              'receivedFragments', 'preReadyDrops', 'localSendFailures', 'receiptSpanSeconds',
              'receivedBytes', 'rejectedDatagrams', 'partialFrames', 'expiredFrames',
              'maximumReceiptGapMs', 'receiptGapsOver25Ms'}
    if (not isinstance(run_id, str) or re.fullmatch(r'[0-9a-f]{32}', run_id) is None
            or not isinstance(digest, str) or re.fullmatch(r'[0-9a-f]{64}', digest) is None
            or type(seconds) is not int or not 10 <= seconds <= 310):
        raise ValueError('Invalid requested trial identity')
    timing = {'elapsedSeconds', 'receiptSpanSeconds', 'maximumReceiptGapMs'}
    booleans = {'complete', 'active', 'authenticated', 'finishReceived'}
    text = {'runID', 'fixtureSHA256'}
    version = host.get('version') if isinstance(host, dict) else None
    if type(version) is not int or version not in (1, 2):
        raise ValueError('Unsupported datagram report version')
    new_fields = {'missingLogicalFrameIDs', 'missingFrameIDsOmitted', 'completedKeyframes', 'outOfOrderCompletions'}
    if version == 2:
        fields |= new_fields
    for report in (host, viewer):
        if (not isinstance(report, dict) or set(report) != fields
                or type(report['version']) is not int or report['version'] != version
                or report['runID'] != run_id or report['fixtureSHA256'] != digest
                or type(report['seconds']) is not int or report['seconds'] != seconds
                or report['complete'] is not True or report['active'] is not False
                or report['authenticated'] is not True
                or any(type(report[key]) is not bool for key in booleans)):
            raise ValueError('Incomplete, stale or mismatched datagram trial')
        for key in timing:
            value = report[key]
            if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                raise ValueError('Invalid report timing')
        if not seconds - .1 <= report['elapsedSeconds'] <= seconds + 12:
            raise ValueError('Report duration differs from requested trial')
        for key in fields - timing - booleans - text - {'missingLogicalFrameIDs'}:
            if type(report[key]) is not int or not 0 <= report[key] <= 2**53:
                raise ValueError('Invalid numeric report counter')
        if report['localSendFailures'] != 0 or report['partialFrames'] != 0:
            raise ValueError('Unsuccessful datagram completion')
    def count(report, key, maximum):
        value = report.get(key)
        if type(value) is not int or not 0 <= value <= maximum:
            raise ValueError('Invalid counter')
        return value
    offered = count(host, 'offeredSlots', seconds * 60)
    sent = count(host, 'sentFrames', offered)
    skipped = count(host, 'skippedSlots', offered)
    received = count(viewer, 'completedFrames', sent)
    fragments = count(host, 'sentFragments', sent * 1840)
    if (offered != seconds * 60 or sent + skipped != offered or sent == 0 or received == 0
            or viewer.get('finishReceived') is not True
            or viewer.get('expectedSentFrames') != sent
            or viewer.get('expectedSentFragments') != fragments
            or count(viewer, 'partialFrames', 3) != 0):
        raise ValueError('Datagram counters do not reconcile')
    if fragments < sent:
        raise ValueError('Missing sent fragments')
    if (host['completedFrames'] != 0 or viewer['offeredSlots'] != 0 or viewer['sentFrames'] != 0
            or viewer['sentFragments'] != 0 or viewer['skippedSlots'] != 0
            or host['expectedSentFrames'] != 0 or host['expectedSentFragments'] != 0
            or host['finishReceived'] is not False):
        raise ValueError('Endpoint role counters are inconsistent')
    for report in (host, viewer):
        if (report['receivedFragments'] > (seconds * 60 * 1840 + 10000)
                or report['receivedBytes'] > report['receivedFragments'] * 1200
                or report['receivedBytes'] < report['receivedFragments'] * 49):
            raise ValueError('Received byte accounting exceeds datagram bounds')
    if version == 2:
        for report in (host, viewer):
            ids = report['missingLogicalFrameIDs']
            if (not isinstance(ids, list) or len(ids) > 64
                    or any(type(value) is not int or not 1 <= value <= sent for value in ids)
                    or ids != sorted(set(ids))):
                raise ValueError('Invalid retained missing logical frame identifiers')
        if (host['missingLogicalFrameIDs'] or any(host[key] != 0 for key in new_fields - {'missingLogicalFrameIDs'})
                or len(viewer['missingLogicalFrameIDs']) != min(64, sent - received)
                or len(viewer['missingLogicalFrameIDs']) + viewer['missingFrameIDsOmitted'] != sent - received
                or viewer['completedKeyframes'] > received
                or viewer['outOfOrderCompletions'] > max(0, received - 1)):
            raise ValueError('Missing-frame and completion diagnostics do not reconcile')
    gaps = count(viewer, 'receiptGapsOver25Ms', max(0, received - 1))
    maximum = viewer.get('maximumReceiptGapMs')
    span = viewer.get('receiptSpanSeconds')
    if (type(maximum) not in (int, float) or not 0 <= maximum <= (seconds + 5) * 1000
            or type(span) not in (int, float) or not 0 <= span <= seconds + 5
            or maximum > span * 1000 + .000001
            or (gaps == 0 and maximum > 25) or (gaps > 0 and maximum <= 25)
            or (received == 1 and (span != 0 or maximum != 0))):
        raise ValueError('Invalid receipt timing')
    result = dict(version=version, runID=run_id, fixtureSHA256=digest, seconds=seconds,
                offered=offered, sent=sent, skipped=skipped, completed=received,
                incompleteOrNotReceived=sent-received,
                completedPerOfferSecond=received/seconds,
                receiptSpanSeconds=span, receiptGapsOver25Ms=gaps,
                maximumReceiptGapMs=maximum,
                limits='Synthetic packet reassembly only. No capture, decode, display or input. '
                       'Missing completions include expiry and loss, not identified network packet loss. '
                       '50 ms expiry starts at first fragment; it is not an end-to-end latency bound.')
    if version == 2:
        result.update({key: viewer[key] for key in new_fields})
        result['limits'] += ' Missing identifiers retain only the first 64 logical sent-frame ordinals.'
    return result


def run(args):
    root = Path(__file__).resolve().parents[1]
    address = ipaddress.ip_address(args.host)
    ranges = ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7')
    if (str(address) != args.host or not any(address in ipaddress.ip_network(x) for x in ranges)
            or not 1 <= args.port <= 65535 or not 10 <= args.seconds <= 310):
        raise ValueError('Use a literal private LAN address, port and 10–310 seconds')
    if not 0 < args.fixture.stat().st_size <= 64 * 1024 * 1024:
        raise ValueError('Invalid fixture size')
    if not 0 < args.cert.stat().st_size <= 8192:
        raise ValueError('Invalid certificate size')
    digest = hashlib.sha256(args.fixture.read_bytes()).hexdigest()
    (root / '.build/profiles').mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix='datagram.', dir=root/'.build/profiles'))
    print(f'Report: {output}', flush=True)
    # Disposable, per-run fixture credentials stay in memory, never in reports or logs.
    run_id = secrets.token_hex(16)
    shared = dict(EIGHTREMOTE_DATAGRAM_PROBE='1', EIGHTREMOTE_DATAGRAM_HOST=args.host,
                  EIGHTREMOTE_DATAGRAM_PORT=str(args.port),
                  EIGHTREMOTE_DATAGRAM_SECRET=base64.b64encode(secrets.token_bytes(32)).decode(),
                  EIGHTREMOTE_DATAGRAM_RUN_ID=run_id, EIGHTREMOTE_DATAGRAM_SECONDS=str(args.seconds),
                  EIGHTREMOTE_TEST_QUIC='1')
    host_report = output/'host.json'
    host_environment = dict(os.environ, **shared,
                            EIGHTREMOTE_DATAGRAM_FIXTURE=str(args.fixture.resolve()),
                            EIGHTREMOTE_DATAGRAM_REPORT=str(host_report),
                            EIGHTREMOTE_TEST_QUIC_IDENTITY=str(args.identity.resolve()))
    viewer_environment = dict(shared, EIGHTREMOTE_TEST_QUIC_CERT_DER=base64.b64encode(args.cert.read_bytes()).decode())
    server = subprocess.Popen([str(root/'.build/datagram-replay/server')], env=host_environment,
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
                                 '--source', 'Library/Caches/8Remote/datagram-probe.json',
                                 '--destination', str(copied/'viewer.json')], capture_output=True, timeout=20)
        if result.returncode:
            raise ValueError('Could not copy Viewer numeric report')
        host = read_report(host_report)
        viewer = read_report(copied/'viewer.json')
        summary = validate(host, viewer, run_id, digest, args.seconds)
        (output/'summary.json').write_text(json.dumps(summary, indent=2, allow_nan=False)+'\n')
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
    parser.add_argument('--device', required=True)
    parser.add_argument('--host', required=True)
    parser.add_argument('--port', type=int, default=48990)
    parser.add_argument('--seconds', type=int, default=30)
    parser.add_argument('--fixture', type=Path, required=True)
    parser.add_argument('--identity', type=Path, required=True)
    parser.add_argument('--cert', type=Path, required=True)
    args = parser.parse_args()
    try:
        run(args)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        # Never include subprocess arguments: the device launch contains disposable credentials.
        parser.exit(1, f'Datagram trial failed: {type(error).__name__}\n')


if __name__ == '__main__':
    main()

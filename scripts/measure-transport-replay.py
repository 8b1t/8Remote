#!/usr/bin/env python3
"""Collect a bounded synthetic transport-only trial; never infer video presentation."""
import argparse
import base64
import hashlib
import json
import math
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import time


def integer(value, minimum=0, maximum=2**64 - 1):
    return type(value) is int and minimum <= value <= maximum


def number(value, minimum=0, maximum=120_000):
    return type(value) in (int, float) and math.isfinite(value) and minimum <= value <= maximum


def read_json(path):
    if path.stat().st_size > 4 * 1024 * 1024:
        raise ValueError('Diagnostic report exceeded its bound')
    return json.loads(path.read_text())


def distribution(values):
    ordered = sorted(values)
    if not ordered:
        return {'count': 0}
    return {'count': len(ordered), 'mean': sum(ordered) / len(ordered),
            'p50': ordered[math.ceil(len(ordered) * .50) - 1],
            'p95': ordered[math.ceil(len(ordered) * .95) - 1],
            'p99': ordered[math.ceil(len(ordered) * .99) - 1], 'max': ordered[-1]}


def validate_pair(host, viewer, *, digest, seconds, direct_lan, previous_run_id=None, transport_kind=0):
    host_fields = {'version', 'runID', 'fixtureSHA256', 'seconds', 'framesPerSecond', 'maximumCredits',
                   'directLAN', 'complete', 'failureCode', 'offered', 'skipped', 'sent', 'acknowledged',
                   'skipReasons', 'startUptimeNs', 'endUptimeNs', 'frames'}
    viewer_fields = {'version', 'runID', 'sessionStartUptime', 'elapsedSeconds', 'complete', 'terminalReason',
                     'directLANTrial', 'frameLimit', 'framesPerSecond', 'fixtureSHA256', 'receivedCount',
                     'maximumReceiptGapMs', 'receiptGapsOver25Ms', 'frames'}
    if (not isinstance(host, dict) or set(host) not in (host_fields, host_fields | {'transportKind'})
            or not isinstance(viewer, dict) or set(viewer) not in (viewer_fields, viewer_fields | {'transportKind'})):
        raise ValueError('Unexpected transport report schema')
    if (type(transport_kind) is not int or transport_kind not in (0, 1)
            or ('transportKind' in host) != ('transportKind' in viewer)
            or any(type(report.get('transportKind', 0)) is not int
                   or report.get('transportKind', 0) != transport_kind for report in (host, viewer))):
        raise ValueError('Reports do not match the requested TCP or QUIC stream transport')
    if (type(host['version']) is not int or host['version'] != 1 or type(viewer['version']) is not int
            or viewer['version'] != 1 or host['complete'] is not True or viewer['complete'] is not True
            or type(host['failureCode']) is not int or host['failureCode'] != 0
            or type(viewer['terminalReason']) is not int or viewer['terminalReason'] != 0):
        raise ValueError('Transport trial did not complete successfully on both endpoints')
    if (not re.fullmatch(r'[0-9a-f]{64}', digest) or host['fixtureSHA256'] != digest
            or viewer['fixtureSHA256'] != digest or not integer(host['runID'], 1)
            or not integer(viewer['runID'], 1) or host['runID'] != viewer['runID']
            or host['runID'] == previous_run_id):
        raise ValueError('Stale, mismatched or unexpected replay identity')
    if (not integer(seconds, 10, 45) or type(host['seconds']) is not int or host['seconds'] != seconds
            or type(host['framesPerSecond']) is not int or host['framesPerSecond'] != 60
            or type(viewer['framesPerSecond']) is not int or viewer['framesPerSecond'] != 60
            or type(host['maximumCredits']) is not int or host['maximumCredits'] != 3
            or type(host['directLAN']) is not bool or host['directLAN'] != direct_lan
            or type(viewer['directLANTrial']) is not int or viewer['directLANTrial'] != int(direct_lan)
            or not integer(viewer['frameLimit']) or viewer['frameLimit'] != seconds * 60):
        raise ValueError('Replay configuration differs from the requested trial')
    for field in ('offered', 'skipped', 'sent', 'acknowledged'):
        if not integer(host[field], 0, seconds * 60):
            raise ValueError('Invalid host counter')
    if (host['offered'] != seconds * 60 or host['sent'] < 1
            or host['sent'] + host['skipped'] != host['offered'] or host['acknowledged'] != host['sent']
            or not integer(viewer['receivedCount'], 1, seconds * 60) or viewer['receivedCount'] != host['sent']):
        raise ValueError('Replay counters do not reconcile')
    reasons = host['skipReasons']
    if (not isinstance(reasons, dict) or set(reasons) != {'schedulerLate', 'localSendBusy', 'creditsFull', 'senderAdmissionFailed'}
            or not all(integer(value, 0, seconds * 60) for value in reasons.values())
            or sum(reasons.values()) != host['skipped'] or reasons['senderAdmissionFailed'] != 0):
        raise ValueError('Replay skip reasons do not reconcile')
    if (not integer(host['startUptimeNs'], 1) or not integer(host['endUptimeNs'], host['startUptimeNs'])
            or not seconds - .1 <= (host['endUptimeNs'] - host['startUptimeNs']) / 1e9 <= seconds + 4
            or not number(viewer['sessionStartUptime'], minimum=.001, maximum=1e12)
            or not number(viewer['elapsedSeconds'], minimum=seconds - 1, maximum=65)
            or not number(viewer['maximumReceiptGapMs']) or not integer(viewer['receiptGapsOver25Ms'], 0, seconds * 60)):
        raise ValueError('Invalid replay duration or clock fields')
    if (not isinstance(host['frames'], list) or not isinstance(viewer['frames'], list)
            or len(host['frames']) != host['sent'] or len(viewer['frames']) != host['sent']):
        raise ValueError('Unbounded or incomplete frame reports')
    hfields = {'timestampUs', 'bytes', 'keyframe', 'sendUptimeNs', 'localSendDoneUptimeNs', 'ackUptimeNs'}
    vfields = {'ordinal', 'payloadTimestampUs', 'payloadBytes', 'keyframe', 'receiptElapsedMs',
               'headerReadMs', 'bodyReadMs', 'decryptMs', 'parseMs'}
    previous_pts = previous_send = 0
    previous_receipt = None
    gaps_ns, ack_times, local_times, send_gaps, stage = [], [], [], [], {k: [] for k in ('headerReadMs', 'bodyReadMs', 'decryptMs', 'parseMs')}
    for index, (h, v) in enumerate(zip(host['frames'], viewer['frames'])):
        if not isinstance(h, dict) or set(h) != hfields or not isinstance(v, dict) or set(v) != vfields:
            raise ValueError('Unexpected frame fields')
        if (not integer(h['timestampUs'], previous_pts + 1) or not integer(v['payloadTimestampUs'], 1)
                or v['payloadTimestampUs'] != h['timestampUs'] or not integer(h['bytes'], 1, 2 * 1024 * 1024)
                or not integer(v['payloadBytes'], 1) or h['bytes'] != v['payloadBytes']
                or type(h['keyframe']) is not bool or type(v['keyframe']) is not int
                or v['keyframe'] != int(h['keyframe']) or (index == 0 and not h['keyframe'])
                or type(v['ordinal']) is not int or v['ordinal'] != index + 1):
            raise ValueError('Host and viewer frame identities differ')
        slot = (h['timestampUs'] * 60 + 999_999) // 1_000_000
        if not 1 <= slot <= host['offered'] or h['timestampUs'] != slot * 1_000_000 // 60:
            raise ValueError('Invalid paced slot timestamp')
        if (not integer(h['sendUptimeNs'], max(host['startUptimeNs'], previous_send + 1), host['endUptimeNs'])
                or not integer(h['localSendDoneUptimeNs'], h['sendUptimeNs'], host['endUptimeNs'])
                or not integer(h['ackUptimeNs'], h['sendUptimeNs'], host['endUptimeNs'])
                or not number(v['receiptElapsedMs'], maximum=65_000)
                or v['receiptElapsedMs'] > viewer['elapsedSeconds'] * 1000
                or not all(number(v[key]) for key in stage)):
            raise ValueError('Invalid per-frame timing')
        if (index > 0 and h['sendUptimeNs'] < host['frames'][index - 1]['localSendDoneUptimeNs']) or (
                index >= 3 and h['sendUptimeNs'] < host['frames'][index - 3]['ackUptimeNs']):
            raise ValueError('Sender exceeded its local-send or receipt-credit bound')
        if index > 0 and h['ackUptimeNs'] < host['frames'][index - 1]['ackUptimeNs']:
            raise ValueError('Receipt ACK time went backwards')
        receipt_ns = round(v['receiptElapsedMs'] * 1_000_000)
        if previous_receipt is None:
            if v['receiptElapsedMs'] != 0:
                raise ValueError('Missing receiver time origin')
        else:
            gap = receipt_ns - previous_receipt
            if gap < 0:
                raise ValueError('Receiver time went backwards')
            gaps_ns.append(gap)
            send_gaps.append((h['sendUptimeNs'] - previous_send) / 1e6)
        ack_times.append((h['ackUptimeNs'] - h['sendUptimeNs']) / 1e6)
        local_times.append((h['localSendDoneUptimeNs'] - h['sendUptimeNs']) / 1e6)
        for key in stage:
            stage[key].append(v[key])
        previous_pts, previous_send, previous_receipt = h['timestampUs'], h['sendUptimeNs'], receipt_ns
    if (max(gaps_ns, default=0) != round(viewer['maximumReceiptGapMs'] * 1_000_000)
            or sum(gap > 25_000_000 for gap in gaps_ns) != viewer['receiptGapsOver25Ms']):
        raise ValueError('Receiver gap totals differ from frame evidence')
    return {'runID': host['runID'], 'fixtureSHA256': digest, 'seconds': seconds, 'directLAN': direct_lan,
            'transportKind': transport_kind,
            'offered': host['offered'], 'sent': host['sent'], 'received': viewer['receivedCount'],
            'deliveredPerOfferSecond': host['sent'] / seconds, 'skipped': host['skipped'], 'skipReasons': reasons,
            'receiptGapsOver25Ms': viewer['receiptGapsOver25Ms'], 'receiptGapMs': distribution([gap / 1_000_000 for gap in gaps_ns]),
            'sendGapMs': distribution(send_gaps), 'sendToReceiptACKMs': distribution(ack_times),
            'localSendMs': distribution(local_times), 'receiverStages': {k: distribution(v) for k, v in stage.items()},
            'limits': 'Synthetic pre-encoded bytes through the authenticated bounded transport. ACK means receipt and parse, not decode. No screen capture, image rendering, physical input, presentation FPS or cross-device clock subtraction.'}


def make_run_folder(root):
    runs = root / '.build/profiles'
    runs.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix='transport.', dir=runs))


def read_viewer_report(copy_report, device, folder, run_id, *, wait=time.sleep):
    for attempt in range(2):
        try:
            report = read_json(copy_report(device, folder, 'transport-viewer.json'))
        except (OSError, subprocess.SubprocessError):
            if attempt == 1:
                raise
        else:
            if (not isinstance(report, dict) or attempt == 1
                    or (report.get('runID') == run_id and report.get('terminalReason') != 1)):
                return report
        wait(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--host-address', required=True)
    parser.add_argument('--host-port', type=int, default=48732)
    parser.add_argument('--seconds', type=int, default=30)
    parser.add_argument('--fixture', type=Path, required=True)
    parser.add_argument('--host-report', type=Path, default=Path.home() / 'Library/Caches/8Remote/transport-host.json')
    parser.add_argument('--lan-connect')
    parser.add_argument('--quic-cert', type=Path,
                        help='Opt into the Debug QUIC stream replay with an exact public DER certificate pin (requires --lan-connect)')
    args = parser.parse_args()
    av = runpy.run_path(str(Path(__file__).with_name('measure-av-viewer.py')))
    if not 10 <= args.seconds <= 45 or not 1 <= args.host_port <= 65535:
        parser.error('Use 10–45 seconds and a valid port')
    if args.lan_connect and not av['is_private_lan_literal'](args.lan_connect):
        parser.error('The LAN override must be a private literal')
    certificate = None
    if args.quic_cert is not None:
        if not args.lan_connect or not args.quic_cert.is_file() or not 64 <= args.quic_cert.stat().st_size <= 8192:
            parser.error('QUIC requires an explicit private LAN endpoint and a bounded public DER certificate file')
        certificate = args.quic_cert.read_bytes()
    if not args.fixture.is_file() or not 1 <= args.fixture.stat().st_size <= 64 * 1024 * 1024:
        parser.error('Specify the bounded generated fixture')
    digest = hashlib.sha256(args.fixture.read_bytes()).hexdigest()
    previous_id = read_json(args.host_report).get('runID') if args.host_report.exists() else None
    root = Path(__file__).resolve().parents[1]
    folder = make_run_folder(root)
    (folder / 'run-status.json').write_text(json.dumps({'complete': False}) + '\n')
    environment = {'EIGHTREMOTE_DIAGNOSTICS': '1', 'EIGHTREMOTE_TRANSPORT_PROBE': '1',
                   'EIGHTREMOTE_TEST_HOST_ADDRESS': args.host_address, 'EIGHTREMOTE_TEST_HOST_PORT': str(args.host_port)}
    if args.lan_connect:
        environment['EIGHTREMOTE_TEST_LAN_CONNECT'] = args.lan_connect
    if certificate is not None:
        environment['EIGHTREMOTE_TEST_QUIC'] = '1'
        environment['EIGHTREMOTE_TEST_QUIC_CERT_DER'] = base64.b64encode(certificate).decode('ascii')
    started = time.monotonic()
    av['launch_viewer'](args, environment)
    print(f'Synthetic transport test, {args.seconds} seconds. Report: {folder}', flush=True)
    try:
        while True:
            try:
                host = read_json(args.host_report)
                if host.get('runID') != previous_id:
                    break
            except (OSError, ValueError):
                pass
            if time.monotonic() - started > args.seconds + 15:
                raise ValueError('No fresh host result before the deadline')
            time.sleep(.5)
        (folder / 'transport-host.json').write_text(json.dumps(host, indent=2) + '\n')
        common = runpy.run_path(str(Path(__file__).with_name('measure-viewer.py')))
        # Reports are written asynchronously. One retry allows the terminal report to land.
        viewer = read_viewer_report(common['copy_report'], args.device, folder, host['runID'])
        result = validate_pair(host, viewer, digest=digest, seconds=args.seconds,
                               direct_lan=bool(args.lan_connect), previous_run_id=previous_id,
                               transport_kind=int(certificate is not None))
        (folder / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
        (folder / 'run-status.json').write_text(json.dumps({'complete': True, 'runID': result['runID']}) + '\n')
        print(json.dumps(result, indent=2))
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f'Incomplete report: {folder}', flush=True)
        raise SystemExit(str(error)) from None


if __name__ == '__main__':
    main()

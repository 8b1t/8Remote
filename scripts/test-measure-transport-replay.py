#!/usr/bin/env python3
import json
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
import unittest

probe = runpy.run_path(str(Path(__file__).with_name('measure-transport-replay.py')))
DIGEST = 'ab' * 32


def fixture():
    start = 100_000_000_000
    host = dict(version=1, runID=1729, fixtureSHA256=DIGEST, seconds=10, framesPerSecond=60,
                maximumCredits=3, directLAN=False, complete=True, failureCode=0, offered=600,
                skipped=596, sent=4, acknowledged=4, startUptimeNs=start, endUptimeNs=start + 10_000_000_000,
                skipReasons=dict(schedulerLate=596, localSendBusy=0, creditsFull=0, senderAdmissionFailed=0), frames=[])
    viewer = dict(version=1, runID=1729, sessionStartUptime=1000., elapsedSeconds=10.1, complete=True,
                  terminalReason=0, directLANTrial=0, frameLimit=600, framesPerSecond=60,
                  fixtureSHA256=DIGEST, receivedCount=4, maximumReceiptGapMs=17., receiptGapsOver25Ms=0, frames=[])
    for i in range(4):
        send = start + i * 17_000_000
        pts = (i + 1) * 1_000_000 // 60
        host['frames'].append(dict(timestampUs=pts, bytes=4000, keyframe=i == 0, sendUptimeNs=send,
                                   localSendDoneUptimeNs=send + 100_000, ackUptimeNs=send + 5_000_000))
        viewer['frames'].append(dict(ordinal=i + 1, payloadTimestampUs=pts, payloadBytes=4000,
                                     keyframe=int(i == 0), receiptElapsedMs=i * 17.,
                                     headerReadMs=10., bodyReadMs=2., decryptMs=.1, parseMs=.1))
    return host, viewer


def validate(host, viewer, **kwargs):
    return probe['validate_pair'](host, viewer, digest=DIGEST, seconds=10, direct_lan=False, **kwargs)


class ReplayEvidence(unittest.TestCase):
    def test_transport_identity_is_explicit_and_matched(self):
        host, viewer = fixture()
        self.assertEqual(validate(host, viewer)['transportKind'], 0)
        with self.assertRaises(ValueError):
            validate(host, viewer, transport_kind=1)
        host['transportKind'] = 1
        with self.assertRaises(ValueError):
            validate(host, viewer, transport_kind=1)
        viewer['transportKind'] = 1
        self.assertEqual(validate(host, viewer, transport_kind=1)['transportKind'], 1)
        with self.assertRaises(ValueError):
            validate(host, viewer)
        for value in (True, -1, 2, '1'):
            viewer['transportKind'] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                validate(host, viewer, transport_kind=1)

    def test_valid_skips_and_frame_identity(self):
        result = validate(*fixture())
        self.assertEqual(result['received'], 4)
        self.assertEqual(result['skipped'], 596)
        self.assertEqual(result['sendToReceiptACKMs']['mean'], 5)
        self.assertIn('not decode', result['limits'])

    def test_stale_and_mixed_run_rejected(self):
        host, viewer = fixture()
        with self.assertRaises(ValueError):
            validate(host, viewer, previous_run_id=1729)
        viewer['runID'] += 1
        with self.assertRaises(ValueError):
            validate(host, viewer)

    def test_incomplete_is_never_success(self):
        for side, field, value in [(0, 'complete', False), (1, 'complete', False),
                                    (0, 'failureCode', 4), (1, 'terminalReason', 4)]:
            pair = fixture()
            pair[side][field] = value
            with self.assertRaises(ValueError):
                validate(*pair)

    def test_ambiguous_and_malformed_metadata_rejected(self):
        for side, field, value in [(0, 'runID', True), (0, 'version', True), (1, 'receivedCount', True),
                                   (1, 'framesPerSecond', 120), (0, 'fixtureSHA256', 'cd' * 32),
                                   (0, 'offered', 601), (1, 'frameLimit', 2700), (1, 'directLANTrial', 1),
                                   (1, 'elapsedSeconds', float('nan'))]:
            pair = fixture()
            pair[side][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate(*pair)

    def test_missing_frame_or_changed_payload_rejected(self):
        for field, value in [('payloadTimestampUs', 5555), ('payloadBytes', 4001), ('ordinal', 8),
                              ('keyframe', True), ('parseMs', -1), ('receiptElapsedMs', -1)]:
            host, viewer = fixture()
            viewer['frames'][1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate(host, viewer)
        host, viewer = fixture()
        viewer['frames'].pop()
        with self.assertRaises(ValueError):
            validate(host, viewer)

    def test_counter_and_gap_reconciliation(self):
        host, viewer = fixture()
        host['skipReasons']['creditsFull'] = 1
        with self.assertRaises(ValueError):
            validate(host, viewer)
        for field, value in [('maximumReceiptGapMs', 18), ('receiptGapsOver25Ms', 1)]:
            host, viewer = fixture()
            viewer[field] = value
            with self.assertRaises(ValueError):
                validate(host, viewer)

    def test_local_send_and_credit_bounds(self):
        host, viewer = fixture()
        host['frames'][0]['localSendDoneUptimeNs'] = host['frames'][1]['sendUptimeNs'] + 1
        with self.assertRaises(ValueError):
            validate(host, viewer)
        host, viewer = fixture()
        for row in host['frames']:
            row['ackUptimeNs'] += 100_000_000
        with self.assertRaises(ValueError):
            validate(host, viewer)

    def test_receipt_gap_nanosecond_boundary(self):
        host, viewer = fixture()
        for frame, elapsed in zip(viewer['frames'], [0, 25, 50.000001, 67.000001]):
            frame['receiptElapsedMs'] = elapsed
        viewer.update(maximumReceiptGapMs=25.000001, receiptGapsOver25Ms=1)
        result = validate(host, viewer)
        self.assertEqual(result['receiptGapsOver25Ms'], 1)
        self.assertEqual(result['receiptGapMs']['max'], 25.000001)

    def test_fresh_checkout_creates_run_directory(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            first = probe['make_run_folder'](root)
            second = probe['make_run_folder'](root)
            self.assertEqual(first.parent, root / '.build/profiles')
            self.assertTrue(first.is_dir() and second.is_dir())
            self.assertNotEqual(first, second)

    def test_initial_copy_failure_retries_and_validates_terminal_report(self):
        host, viewer = fixture()
        for failure in [FileNotFoundError(), subprocess.CalledProcessError(1, ['copy']),
                        subprocess.TimeoutExpired(['copy'], 8), None]:
            with self.subTest(failure=failure), TemporaryDirectory() as temp:
                calls, pauses = [], []
                folder = Path(temp)
                def copy(device, destination, name):
                    calls.append((device, destination, name))
                    if len(calls) == 1 and failure is not None:
                        raise failure
                    path = destination / name
                    report = dict(viewer, terminalReason=1) if len(calls) == 1 else viewer
                    path.write_text(json.dumps(report))
                    return path
                report = probe['read_viewer_report'](copy, 'device', folder, host['runID'], wait=pauses.append)
                self.assertEqual(calls, [('device', folder, 'transport-viewer.json')] * 2)
                self.assertEqual(pauses, [1])
                self.assertEqual(validate(host, report)['received'], 4)

    def test_copy_retry_stops_after_second_failure(self):
        calls, pauses = [], []
        def copy(*args):
            calls.append(args)
            raise FileNotFoundError()
        with self.assertRaises(FileNotFoundError):
            probe['read_viewer_report'](copy, 'device', Path('/unused'), 1729, wait=pauses.append)
        self.assertEqual(len(calls), 2)
        self.assertEqual(pauses, [1])

    def test_ack_before_local_completion_is_valid(self):
        host, viewer = fixture()
        for row in host['frames']:
            row['localSendDoneUptimeNs'] = row['sendUptimeNs'] + 6_000_000
        validate(host, viewer)


if __name__ == '__main__':
    unittest.main()

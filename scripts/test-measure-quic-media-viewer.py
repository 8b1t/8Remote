import json
from tempfile import TemporaryDirectory
from unittest.mock import patch
from pathlib import Path
import runpy
import unittest

module = runpy.run_path(str(Path(__file__).with_name('measure-quic-media-viewer.py')))
RUN, DIGEST = 'ab' * 16, 'cd' * 32


def fixture(inject=False):
    base = dict.fromkeys(module['COUNTERS'] | module['TIMINGS'], 0)
    base.update(version=1, quicConnections=2, runID=RUN, fixtureSHA256=DIGEST, seconds=10, injectLoss=inject,
                complete=True, active=False, authenticated=True, finishReceived=False, elapsedSeconds=11)
    epochs = 2 if inject else 1
    host = dict(base, epochsSent=epochs, keyframesSent=epochs, keyframeACKs=epochs, dependentSent=500,
                offeredSlots=600, skippedSlots=100, injectedLosses=int(inject),
                recoveryRequestsReceived=int(inject))
    viewer = dict(base, finishReceived=True, keyframesDecoded=epochs, dependentCompleted=450,
                  dependentDecoded=440, dependentAfterRecovery=100 if inject else 0,
                  decodedFrames=440+epochs, recoveryRequestsSent=int(inject), decodedSpanSeconds=9,
                  maximumDecodeGapMs=200, decodeGapsOver25Ms=5, decodeMillisecondsTotal=900,
                  decodeMillisecondsMaximum=5, initialKeyframeDecodeMs=4, maximumRecoveryMs=200 if inject else 0)
    return host, viewer


def validate(pair, inject=False):
    return module['validate'](*pair, RUN, DIGEST, 10, inject)


class MediaEvidence(unittest.TestCase):
    def test_positive_and_injected_recovery(self):
        self.assertEqual(validate(fixture())['decodedFrames'], 441)
        result = validate(fixture(True), True)
        self.assertEqual(result['viewerCounters']['dependentAfterRecovery'], 100)
        self.assertAlmostEqual(result['decodedPerSpanSecond'], 441/9)

    def test_malformed_and_mismatched_reports(self):
        for side in (0, 1):
            for field, value in [('version', True), ('quicConnections', 1), ('quicConnections', True), ('complete', False), ('active', True),
                                 ('authenticated', False), ('runID', 'ff'*16), ('fixtureSHA256', 'ff'*32),
                                 ('seconds', 11), ('unknown', 1), ('elapsedSeconds', float('nan')),
                                 ('localSendFailures', 1), ('decodeErrors', 1), ('dependentSent', True)]:
                pair = list(fixture())
                pair[side][field] = value
                with self.subTest(side=side, field=field), self.assertRaises(ValueError):
                    validate(pair)

    def test_v2_reason_reconciliation_and_v1_compatibility(self):
        pair = list(fixture(True))
        for report in pair:
            report.update(version=2, fixtureFrameCount=600, gapRecoveries=0, capacityRecoveries=0, decodeFailureRecoveries=0,
                          skippedWaitingKeyframe=0, skippedAdmission=0, skippedSchedule=0, skippedGOPBoundary=0)
        pair[0]['skippedWaitingKeyframe'] = 100
        pair[1]['gapRecoveries'] = 1
        result = validate(pair, True)
        self.assertEqual(result['version'], 2)
        self.assertEqual(result['viewerCounters']['gapRecoveries'], 1)
        for side, field, value in [(0, 'gapRecoveries', 1), (1, 'gapRecoveries', 0),
                                    (1, 'capacityRecoveries', 1), (1, 'decodeFailureRecoveries', 1),
                                    (1, 'gapRecoveries', True), (1, 'version', 1),
                                    (0, 'fixtureFrameCount', 1200), (1, 'fixtureFrameCount', 1800),
                                    (0, 'skippedSchedule', 1), (1, 'skippedAdmission', 1)]:
            bad = [dict(report) for report in pair]
            bad[side][field] = value
            with self.subTest(side=side, field=field), self.assertRaises(ValueError):
                validate(bad, True)
        self.assertEqual(validate(fixture())['version'], 1)

    def test_v3_explicit_completed_capacity(self):
        pair = list(fixture(True))
        for report in pair:
            report.update(version=3, fixtureFrameCount=1800, maximumCompletedObjects=4,
                          gapRecoveries=0, capacityRecoveries=0, decodeFailureRecoveries=0,
                          skippedWaitingKeyframe=0, skippedAdmission=0, skippedSchedule=0, skippedGOPBoundary=0)
        pair[0]['skippedWaitingKeyframe'] = 100
        pair[1]['gapRecoveries'] = 1
        self.assertEqual(module['validate'](*pair, RUN, DIGEST, 10, True, 4)['maximumCompletedObjects'], 4)
        for value in (3, 5, True, None):
            bad = [dict(report) for report in pair]
            if value is None:
                del bad[1]['maximumCompletedObjects']
            else:
                bad[1]['maximumCompletedObjects'] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                module['validate'](*bad, RUN, DIGEST, 10, True, 4)

    def test_v4_requires_terminal_success_reason(self):
        pair = list(fixture(True))
        for report in pair:
            report.update(version=4, fixtureFrameCount=1800, maximumCompletedObjects=4, endReason=0,
                          gapRecoveries=0, capacityRecoveries=0, decodeFailureRecoveries=0,
                          skippedWaitingKeyframe=0, skippedAdmission=0, skippedSchedule=0, skippedGOPBoundary=0)
        pair[0]['skippedWaitingKeyframe'] = 100
        pair[1]['gapRecoveries'] = 1
        self.assertEqual(module['validate'](*pair, RUN, DIGEST, 10, True, 4)['endReason'], 0)
        for value in (1, 12, 13, -1, True, None):
            bad = [dict(report) for report in pair]
            if value is None:
                del bad[1]['endReason']
            else:
                bad[1]['endReason'] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                module['validate'](*bad, RUN, DIGEST, 10, True, 4)

    def test_offer_and_epoch_bounds_allow_tail_recovery_race(self):
        pair = list(fixture(True))
        for report in pair:
            report.update(version=4, fixtureFrameCount=1800, maximumCompletedObjects=3, endReason=0,
                          gapRecoveries=0, capacityRecoveries=0, decodeFailureRecoveries=0,
                          skippedWaitingKeyframe=0, skippedAdmission=0, skippedSchedule=0, skippedGOPBoundary=0)
        pair[0].update(skippedWaitingKeyframe=99, skippedGOPBoundary=1)
        pair[1]['gapRecoveries'] = 1
        # A natural GOP supplies epoch 2 before the prior epoch's request arrives.
        self.assertEqual(validate(pair, True)['hostCounters']['epochsSent'], 2)
        for change in [{'dependentSent': 499}, {'skippedSlots': 99},
                       {'epochsSent': 4, 'keyframesSent': 4, 'keyframeACKs': 4},
                       {'epochsSent': 1, 'keyframesSent': 1, 'keyframeACKs': 1}]:
            bad = [dict(report) for report in pair]
            bad[0].update(change)
            if 'epochsSent' in change:
                bad[1]['keyframesDecoded'] = change['epochsSent']
                bad[1]['decodedFrames'] = bad[1]['dependentDecoded'] + change['epochsSent']
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate(bad, True)

    def test_offline_reports_and_bounded_read(self):
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder/'device').mkdir()
            host, viewer = fixture(True)
            for name, report in [('host.json', host), ('device/viewer.json', viewer)]:
                path = folder/name
                path.write_text(json.dumps(report))
                self.assertIsInstance(module['read_report'](path), dict)
            path = folder/'oversized.json'
            path.write_bytes(b' ' * 65537)
            with self.assertRaises(ValueError):
                module['read_report'](path)
            path.write_text('['*2000 + '0' + ']'*2000)
            with self.assertRaises(ValueError):
                module['read_report'](path)

    def test_counter_and_failed_recovery_rejected(self):
        for field, value in [('finishReceived', False), ('keyframesDecoded', 1),
                             ('dependentDecoded', 501), ('decodedFrames', 100),
                             ('dependentAfterRecovery', 0), ('recoveryRequestsSent', 0),
                             ('decodeMillisecondsMaximum', 1000), ('decodedSpanSeconds', 12)]:
            pair = list(fixture(True))
            pair[1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate(pair, True)


if __name__ == '__main__':
    unittest.main()

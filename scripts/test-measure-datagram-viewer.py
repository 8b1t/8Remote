from copy import deepcopy
import json
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest

module = runpy.run_path(str(Path(__file__).with_name('measure-datagram-viewer.py')))
RUN, DIGEST = 'ab' * 16, 'cd' * 32


def fixture():
    base = dict(version=1, runID=RUN, fixtureSHA256=DIGEST, seconds=10, complete=True,
                active=False, authenticated=True, elapsedSeconds=11, finishReceived=False,
                expectedSentFrames=0, expectedSentFragments=0, sentFragments=0,
                offeredSlots=0, skippedSlots=0, sentFrames=0, completedFrames=0,
                receivedFragments=1, receivedBytes=100, preReadyDrops=0, localSendFailures=0,
                rejectedDatagrams=0, partialFrames=0, expiredFrames=0,
                receiptSpanSeconds=0, maximumReceiptGapMs=0, receiptGapsOver25Ms=0)
    host = dict(base, offeredSlots=600, skippedSlots=100, sentFrames=500, sentFragments=1000)
    viewer = dict(base, finishReceived=True, expectedSentFrames=500, expectedSentFragments=1000,
                  completedFrames=450, receivedFragments=950, receivedBytes=95000, expiredFrames=20,
                  receiptSpanSeconds=9.9, maximumReceiptGapMs=50, receiptGapsOver25Ms=3)
    return host, viewer


def validate(pair):
    return module['validate'](*pair, RUN, DIGEST, 10)


class DatagramReports(unittest.TestCase):
    def test_missing_completions_are_valid_and_not_packet_loss(self):
        result = validate(fixture())
        self.assertEqual(result['incompleteOrNotReceived'], 50)
        self.assertEqual(result['completedPerOfferSecond'], 45)
        self.assertIn('not identified network packet loss', result['limits'])

    def test_identity_completion_and_schema(self):
        changes = [('version', True), ('runID', '01' * 16), ('fixtureSHA256', 'ff' * 32),
                   ('complete', False), ('active', True), ('seconds', True), ('authenticated', False),
                   ('unknown', 0)]
        for side in (0, 1):
            for field, value in changes:
                pair = list(fixture())
                pair[side] = dict(pair[side], **{field: value})
                with self.subTest(side=side, field=field), self.assertRaises(ValueError):
                    validate(pair)

    def test_finish_timing_and_counter_mismatch(self):
        for field, value in [('finishReceived', False), ('expectedSentFrames', 499),
                             ('expectedSentFragments', 999), ('partialFrames', 1),
                             ('elapsedSeconds', 2), ('elapsedSeconds', float('nan')),
                             ('receiptSpanSeconds', float('inf')), ('completedFrames', 501),
                             ('receiptGapsOver25Ms', 450), ('maximumReceiptGapMs', 10001),
                             ('receivedBytes', 950 * 1200 + 1), ('sentFrames', 1),
                             ('localSendFailures', 1), ('expiredFrames', True)]:
            pair = list(fixture())
            pair[1] = dict(pair[1], **{field: value})
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate(pair)
        pair = list(fixture())
        pair[0]['skippedSlots'] = 99
        with self.assertRaises(ValueError):
            validate(pair)

    def test_v2_missing_ledger_and_legacy_schema(self):
        pair = list(fixture())
        for report in pair:
            report.update(version=2, missingLogicalFrameIDs=[], missingFrameIDsOmitted=0,
                          completedKeyframes=0, outOfOrderCompletions=0)
        pair[1].update(missingLogicalFrameIDs=list(range(1, 51)), completedKeyframes=1,
                       outOfOrderCompletions=3)
        result = validate(pair)
        self.assertEqual(result['version'], 2)
        self.assertEqual(result['missingLogicalFrameIDs'], list(range(1, 51)))
        self.assertIn('first 64', result['limits'])
        for changes in [
            {'missingLogicalFrameIDs': [1, 1]}, {'missingLogicalFrameIDs': [2, 1]},
            {'missingLogicalFrameIDs': [0]}, {'missingLogicalFrameIDs': [501]},
            {'missingLogicalFrameIDs': [True]}, {'missingFrameIDsOmitted': 1},
            {'completedKeyframes': 451}, {'outOfOrderCompletions': 450},
            {'version': 1},
        ]:
            bad = deepcopy(pair)
            bad[1].update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                validate(bad)
        bad = deepcopy(pair)
        bad[0]['completedKeyframes'] = 1
        with self.assertRaises(ValueError):
            validate(bad)
        pair[1].update(completedFrames=400, missingLogicalFrameIDs=list(range(1, 65)), missingFrameIDsOmitted=36)
        self.assertEqual(validate(pair)['missingFrameIDsOmitted'], 36)

    def test_bounded_report_read(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / 'report.json'
            path.write_text(json.dumps(fixture()[0]))
            self.assertEqual(module['read_report'](path)['runID'], RUN)
            path.write_bytes(b' ' * 65537)
            with self.assertRaises(ValueError):
                module['read_report'](path)
            path.write_text('[' * 2000 + '0' + ']' * 2000)
            with self.assertRaises(ValueError):
                module['read_report'](path)


if __name__ == '__main__':
    unittest.main()

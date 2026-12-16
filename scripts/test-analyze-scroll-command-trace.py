from copy import deepcopy
from pathlib import Path
import runpy
import unittest

analyze = runpy.run_path(str(Path(__file__).with_name('analyze-scroll-command-trace.py')))['analyze']


def fixture():
    # Device clocks intentionally have very different origins.
    ns = lambda ms: int(ms * 1e6)
    viewer = dict(version=1, runID=7, markerRunID=7, sessionStartUptime=100,
                  completed=True, invalidCorrelations=0, commands=[])
    for ordinal, enqueue in [(1, 100000), (2, 100001)]:
        viewer['commands'].append(dict(ordinal=ordinal, enqueueNs=ns(enqueue), wireSequence=4,
                                       wireStartNs=ns(100002), confirmedOrdinal=2, packetTimestampUs=123,
                                       decodeStartNs=ns(100030), decodeCompletionNs=ns(100032)))
    host = dict(version=1, runID=7, startUptimeNs=ns(100), endUptimeNs=ns(200), omitted=0,
                records=[dict(seq=4, receivedNs=ns(110), mainEntryNs=ns(111), validatedNs=ns(112),
                              guardPassedNs=ns(113), postStartNs=ns(114), postEndNs=ns(115),
                              finishedNs=ns(116), disposition=1, dyPixels=6, postedPixels=6,
                              cumulativePostedPixels=6)])
    frames = dict(trace=dict(omittedFrames=0, frames=[dict(timestampUs=123, capturedNs=ns(120),
                                                         encodeSubmitNs=ns(121), encodeCallbackNs=ns(125),
                                                         sendEnqueueNs=ns(126), localSendSucceeded=1, discarded=0)]))
    source = dict(version=1, runID=7, complete=True, finalPixels=6,
                  applied=[dict(pixels=6, uptimeNs=ns(117))], drawn=[dict(pixels=6, uptimeNs=ns(119))])
    return viewer, host, frames, source


class CommandJoin(unittest.TestCase):
    def test_coalescing_disjoint_phase_sum_and_clock_independence(self):
        result = analyze(*fixture())
        self.assertEqual(result['matchedCommands'], 2)
        self.assertEqual(result['uniqueWireGroups'], 1)
        self.assertEqual(result['exactOrdinalInclusion']['commands'], 1)
        phases = result['allFirstCover']['phasesMs']
        self.assertEqual(phases['combinedUploadAndReturnResidualMs']['mean'], 12)
        self.assertEqual(sum(value['mean'] for value in phases.values()), 31.5)

    def test_joined_rows_partition_and_matched_frame_metrics(self):
        values = fixture()
        frame = values[2]['trace']['frames'][0]
        frame.update(localSendCompletionNs=128_000_000, decodedACKEntryNs=140_000_000,
                     encodedBytes=5000, keyframe=1)
        rows = []
        analyze(*values, joined_rows=rows)
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]['hostLocalSendMs'], 2)
        self.assertEqual(rows[0]['hostDecodedACKMs'], 14)
        self.assertEqual(rows[0]['isKeyframe'], 1)
        self.assertEqual(rows[0]['encodedBytes'], 5000)
        phases = rows[0]['phases']
        self.assertEqual(phases['hostReceiveToMainMs'], 1)
        self.assertEqual(phases['hostMainToValidatedMs'], 1)
        self.assertEqual(phases['hostValidatedToGuardMs'], 1)
        self.assertEqual(phases['hostGuardToPostMs'], 1)
        self.assertEqual(sum(phases.values()), rows[0]['totalMs'])

    def test_intermediate_draw_wait_is_distinct_from_appkit_wait(self):
        values = fixture()
        values[3]['drawn'] = [dict(pixels=3, uptimeNs=118_000_000),
                              dict(pixels=6, uptimeNs=119_000_000)]
        rows = []
        analyze(*values, joined_rows=rows)
        self.assertEqual(rows[0]['phases']['appKitApplyToFirstCoveringDrawMs'], 1)
        self.assertEqual(rows[0]['phases']['firstCoveringDrawToRepresentedDrawMs'], 1)
        self.assertEqual(rows[1]['phases']['firstCoveringDrawToRepresentedDrawMs'], 0)
        self.assertEqual(sum(rows[0]['phases'].values()), rows[0]['totalMs'])
        values[0]['commands'][0]['confirmedOrdinal'] = 1
        values[3]['drawn'] = [dict(pixels=6, uptimeNs=119_000_000)]
        with self.assertRaisesRegex(ValueError, 'exact AppKit draw'):
            analyze(*values)

    def test_missing_coverage_explicit(self):
        values = fixture()
        del values[0]['commands'][0]['decodeStartNs']
        result = analyze(*values)
        self.assertEqual(result['matchedFraction'], .5)
        self.assertEqual(result['missing']['missingViewerStages'], 1)

    def test_invalid_identity_incomplete_order_and_totals(self):
        for change in ('run', 'complete', 'stage', 'pixels', 'hostTotal', 'duplicate'):
            values = deepcopy(fixture())
            if change == 'run': values[3]['runID'] = 8
            elif change == 'complete': values[0]['completed'] = False
            elif change == 'stage': values[0]['commands'][0]['wireStartNs'] = 1
            elif change == 'pixels': values[3]['finalPixels'] = 9
            elif change == 'hostTotal': values[1]['records'][0]['cumulativePostedPixels'] = 3
            else: values[2]['trace']['frames'] *= 2
            with self.subTest(change=change), self.assertRaises(ValueError):
                analyze(*values)

    def test_negative_association_is_visible(self):
        values = fixture()
        values[3]['drawn'][0]['uptimeNs'] += 5_000_000
        result = analyze(*values)
        self.assertEqual(result['allFirstCover']['negativePhaseCommands'], 2)
        self.assertLess(result['allFirstCover']['phasesMs']['representedDrawToCaptureCallbackMs']['mean'], 0)


if __name__ == '__main__':
    unittest.main()

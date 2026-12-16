from copy import deepcopy
from pathlib import Path
import runpy
import unittest

module = runpy.run_path(str(Path(__file__).with_name('analyze-channel-scroll.py')))
analyze = module['analyze']
IntervalIntegral = module['IntervalIntegral']
analyze_echo = module['analyze_echo']


def fixture():
    ns = lambda ms: int(ms * 1e6)
    viewer = dict(version=1, runID=7, markerRunID=7, completed=True, invalidCorrelations=0,
                  commands=[dict(ordinal=i, enqueueNs=ns(100000+i), wireSequence=4,
                                 wireStartNs=ns(100002), confirmedOrdinal=2, packetTimestampUs=123,
                                 decodeStartNs=ns(100200), decodeCompletionNs=ns(100202)) for i in (1, 2)])
    host = dict(version=1, runID=7, omitted=0, startUptimeNs=ns(1), endUptimeNs=ns(500),
                records=[dict(seq=4, receivedNs=ns(111), finishedNs=ns(116), disposition=1)])
    def trace(side, rows):
        return dict(schema=1, side=side, runID='a'*32, sessionID='b'*32,
                    channelID='12345678-1234-1234-1234-123456789012', capacity=16384, dropped=0,
                    startedNs=ns(1 if side == 1 else 100000), snapshotNs=ns(500 if side == 1 else 100500),
                    closed=0, rows=[[e, ident, kind, key, ns(ms), value] for e, ident, kind, key, ms, value in rows])
    vc = trace(2, [(e, 1, 1, 4, t, 1 if e == 4 else 0) for e,t in ((1,100003),(2,100004),(3,100005),(4,100006))] +
                  [(e, 2, 2, 123, t, 1 if e == 4 else 0) for e,t in ((1,100203),(2,100204),(3,100205),(4,100206))])
    hc = trace(1, [(5,1,0,0,2,0),(6,1,0,0,3,0),(7,1,0,0,4,0),(8,1,1,3,5,0),
                   (9,1,1,3,5,0),(10,1,1,3,65,0),
                   (5,2,0,0,65,0),(6,2,0,0,108,0),(7,2,0,0,109,0),(8,2,1,4,110,0),
                   (5,3,0,0,117,0),(6,3,0,0,210,0),(7,3,0,0,211,0),(8,3,2,123,212,0),
                   (5,4,0,0,213,0)])
    return viewer, host, vc, hc


def echo_fixture():
    ns = lambda ms: int(ms * 1e6)
    _, _, viewer, host = fixture()
    viewer.update(startedNs=ns(900), snapshotNs=ns(3000), rows=[])
    host.update(startedNs=ns(10000), snapshotNs=ns(12000), rows=[])
    for identity, kind, key, start in [(1,1,1,1000), (2,1,2,2000), (3,2,99,1200)]:
        viewer['rows'].extend([[e,identity,kind,key,ns(start+e-1),1 if e==4 else 0] for e in (1,2,3,4)])
    for identity, kind, key, start in [(1,1,1,10097), (2,1,2,11097), (3,2,99,11197)]:
        host['rows'].extend([[e,identity,kind if e==8 else 0,key if e==8 else 0,ns(start+e-5),0] for e in (5,6,7,8)])
    frames = dict(version=1,runID=777,startUptimeNs=ns(10000),snapshotUptimeNs=ns(12000),
                  trace=dict(omittedFrames=0,frames=[dict(timestampUs=99,sendEnqueueNs=ns(10200),
                             localSendSucceeded=1,discarded=0,decodedACKEntryNs=ns(11201),decodedACKValidatedNs=ns(11202))]))
    samples=[]
    for sequence in range(190):
        scheduled=ns(900) if not samples else samples[-1]['sendReturnNs']+ns(200)
        samples.append(dict(sequence=sequence,scheduledNs=scheduled,sendEntryNs=scheduled,
                            sendReturnNs=scheduled+ns(.001),sendErrno=0,replyNs=scheduled+ns(5),replyCount=1))
    echo=dict(schema=1,runID=viewer['runID'],startedNs=ns(900),stoppedNs=ns(38900),stopReason=0,
              interfaceVerified=1,configuredIntervalNs=ns(200),maximumDurationNs=ns(38000),samples=samples)
    return viewer,host,frames,echo


class ChannelJoin(unittest.TestCase):
    def test_echo_exact_causality_and_drift_margin_are_separate(self):
        result = analyze_echo(*echo_fixture(),50)
        gap = result['gaps'][0]
        self.assertTrue(gap['pureCausalCompleteEchoSequences'])
        self.assertTrue(gap['completeEchoExchangesInsideGuaranteedGap'])
        bounds = result['clockBounds']
        self.assertEqual(bounds['relativeClockRateBoundPPM'],200)
        self.assertLess(bounds['driftConservativeHostMinusViewerLowerNs'],bounds['constantHostMinusViewerLowerNs'])
        self.assertGreater(bounds['driftConservativeHostMinusViewerUpperNs'],bounds['constantHostMinusViewerUpperNs'])
        start,end=bounds['evaluatedViewerSpanNs']
        for prefix in ('lower','upper'):
            at=bounds[prefix+'AnchorViewerNs']
            self.assertEqual(bounds[prefix+'AnchorMarginNs'],(max(abs(at-start),abs(end-at))*200+999999)//1000000)

    def test_echo_rejects_bad_schema_partial_or_stale_evidence(self):
        for change in ('extra','bool','run','session','incomplete','count','schedule','reply','errorReply','time','frame','frameDuplicate','dropped'):
            with self.subTest(change=change):
                viewer,host,frames,echo=deepcopy(echo_fixture())
                if change=='extra': echo['extra']=1
                if change=='bool': echo['schema']=True
                if change=='run': echo['runID']='f'*32
                if change=='session': host['sessionID']='c'*32
                if change=='incomplete': echo['stopReason']=1
                if change=='count': echo['samples']*=2
                if change=='schedule': echo['samples'][1]['scheduledNs']+=1
                if change=='reply': echo['samples'][0]['replyNs']=1
                if change=='errorReply': echo['samples'][0]['sendErrno']=1
                if change=='time': echo['startedNs']=1
                if change=='frame': frames['trace']['frames'][0]['decodedACKEntryNs']=1
                if change=='frameDuplicate': frames['trace']['frames']*=2
                if change=='dropped': host['dropped']=1
                with self.assertRaises(ValueError): analyze_echo(viewer,host,frames,echo,50)

    def test_interval_lookup_matches_exact_overlap_at_boundaries(self):
        for intervals in ([], [(5, 5)], [(1, 3), (3, 3), (3, 5), (7, 9)], [(5, 10), (20, 25)]):
            lookup = IntervalIntegral(intervals)
            for start in range(28):
                for end in range(start, 28):
                    expected = sum(max(0, min(end, b)-max(start, a)) for a, b in intervals)
                    self.assertEqual(lookup.overlap(start, end), expected)

    def test_coalescing_clock_independence_and_silences(self):
        result = analyze(*fixture(), silence_ms=40)
        self.assertEqual(result['commands'], 2)
        self.assertEqual(result['uniqueWireGroups'], 1)
        self.assertEqual(result['perCommandSegmentsMs']['viewerInputQueueMs']['p95'], 1)
        silence = result['hostSilences'][0]
        self.assertEqual(silence['silenceMs'], 105)
        self.assertEqual(silence['headerPendingMs'], 43)
        self.assertEqual(silence['nonArmedMs'], 60)
        self.assertEqual(silence['pauseOverlapMs'], 60)
        self.assertEqual(result['largeSilences']['silenceMs']['maximum'], 105)

    def test_retroactive_rows_need_not_be_time_sorted(self):
        values = fixture()
        values[3]['rows'].reverse()
        self.assertEqual(analyze(*values)['commands'], 2)

    def test_reject_stale_incomplete_or_invalid(self):
        for change in ('session', 'run', 'drops', 'missingACK', 'incompleteSend', 'failedSend',
                       'duplicate', 'backwards', 'staleTime', 'viewerIncomplete', 'omitted', 'pause', 'outside'):
            with self.subTest(change=change):
                v,h,vc,hc = deepcopy(fixture())
                if change == 'session': hc['sessionID'] = 'c'*32
                if change == 'run': hc['runID'] = 'c'*32
                if change == 'drops': hc['dropped'] = 1
                if change == 'missingACK': hc['rows'] = [r for r in hc['rows'] if not (r[0] == 8 and r[3] == 123)]
                if change == 'incompleteSend': vc['rows'].pop()
                if change == 'failedSend': vc['rows'][3][5] = 0
                if change == 'duplicate': hc['rows'].append(hc['rows'][0])
                if change == 'backwards': vc['rows'][1][4] = vc['rows'][2][4]+1
                if change == 'staleTime': v['commands'][0]['wireStartNs'] += 10_000_000
                if change == 'viewerIncomplete': v['completed'] = False
                if change == 'omitted': h['omitted'] = 1
                if change == 'pause': hc['rows'] = [r for r in hc['rows'] if r[0] != 10]
                if change == 'outside': hc['snapshotNs'] = 1
                with self.assertRaises(ValueError): analyze(v,h,vc,hc)

    def test_intervening_ack_does_not_erase_input_silence(self):
        values = fixture()
        values[3]['rows'] = [r for r in values[3]['rows'] if r[0] not in (9, 10)]
        values[3]['rows'].extend([[5,5,0,0,20_000_000,0],[6,5,0,0,30_000_000,0],
                                 [7,5,0,0,31_000_000,0],[8,5,2,100,32_000_000,0]])
        self.assertEqual(analyze(*values)['hostSilences'][0]['silenceMs'], 105)

    def test_non_target_header_pending_is_counted(self):
        values = fixture()
        # A complete unclassified receive between authenticated events.
        rows = values[3]['rows']
        values[3]['rows'] = rows = [r for r in rows if r[0] not in (9, 10)]
        rows.extend([[5,5,0,0,20_000_000,0],[6,5,0,0,30_000_000,0],[7,5,0,0,31_000_000,0]])
        result = analyze(*values)
        self.assertEqual(result['hostSilences'][0]['headerPendingMs'], 53)
        self.assertEqual(result['hostSilences'][0]['nonArmedMs'], 15)


if __name__ == '__main__':
    unittest.main()

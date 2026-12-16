import runpy
import unittest
from pathlib import Path

analyze = runpy.run_path(str(Path(__file__).with_name("analyze-native-transport-trial.py")))["analyze"]

class TraceTests(unittest.TestCase):
    def fixtures(self):
        row = dict(timestampUs=10,capturedNs=1000,encodeSubmitNs=2000,encodeCallbackNs=3_002_000,
                   encodeHandledNs=3_102_000,sendEnqueueNs=3_202_000,
                   decodedACKEntryNs=20_202_000,encodedBytes=120,keyframe=1)
        host = dict(version=1,runID=99,stopped=1,maximumFrames=45000,
                    trace=dict(omittedFrames=0,frames=[row]))
        gap = dict(payloadTimestampUs=10,previousPayloadTimestampUs=9,payloadBytes=120,keyframe=1,gapMs=40,
                   decodeMs=2,headerReadMs=1,bodyReadMs=32,decryptMs=1,completedElapsedSeconds=6)
        viewer = dict(version=1,sessionStartUptime=100,elapsedSeconds=7,completedFrames=400,totalGaps=1,omittedGaps=0,frames=[gap])
        return host,viewer
    def test_exact_join_and_local_deltas(self):
        h,v=self.fixtures(); result=analyze(h,v)
        self.assertEqual(result["postwarmupMatchedCount"],1)
        self.assertEqual(result["retainedGapMatches"][0]["hostStages"]["encodeMs"],3)
        self.assertEqual(result["retainedGapMatches"][0]["hostStages"]["decodedACKMs"],17)
    def test_no_cross_clock_assumption(self):
        h,v=self.fixtures();v["frames"][0]["completedElapsedSeconds"]=1
        self.assertTrue(analyze(h,v)["retainedGapMatches"][0]["startup"])
    def test_mismatch_and_incomplete_rejected(self):
        for change in ("bytes","incomplete","clock"):
            h,v=self.fixtures()
            if change=="bytes":v["frames"][0]["payloadBytes"]=121
            elif change=="incomplete":h["stopped"]=0
            else:h["trace"]["frames"][0]["encodeCallbackNs"]=1
            with self.assertRaises(ValueError):analyze(h,v)
    def test_missing_identifier_explicit(self):
        h,v=self.fixtures();v["frames"][0]["payloadTimestampUs"]=11
        with self.assertRaises(ValueError): analyze(h,v)

    def test_exact_interval_and_origin(self):
        h,v=self.fixtures()
        common=runpy.run_path(str(Path(__file__).with_name("measure-viewer.py")))
        rows=[]
        for second in range(1,8):
            row=dict.fromkeys(common["PERFORMANCE_FIELDS"],0)
            row.update(elapsedSeconds=second,width=640,height=480,screenHz=60,
                       sessionStartUptime=100,decodedCompletionFrames=60,
                       decodedCompletionGaps=0,maximumDecodedCompletionGapMs=0)
            rows.append(row)
        result=analyze(h,v,performance=rows)
        self.assertEqual(result["eligibleDecodedCompletions"],120)
        self.assertEqual(result["measuredSeconds"],2)
        rows[-1]["sessionStartUptime"]=101
        with self.assertRaises(ValueError):analyze(h,v,performance=rows)

    def test_extended_bound_is_explicit(self):
        h,v=self.fixtures()
        template=v["frames"][0]
        v["frames"]=[{**template,"payloadTimestampUs":index+10,
                      "previousPayloadTimestampUs":index+9,
                      "completedElapsedSeconds":6+index*.04} for index in range(129)]
        v.update(totalGaps=129,elapsedSeconds=12,completedFrames=500)
        with self.assertRaises(ValueError):analyze(h,v)
        self.assertEqual(analyze(h,v,extended=True)["matchedCount"],1)

    def test_long_merged_report_and_short_tail(self):
        for count in (301,302,303):
            h,v=self.fixtures()
            common=runpy.run_path(str(Path(__file__).with_name("measure-viewer.py")))
            rows=[]
            for second in range(1,count+1):
                row=dict.fromkeys(common["PERFORMANCE_FIELDS"],0)
                row.update(elapsedSeconds=second,width=640,height=480,screenHz=60,
                           sessionStartUptime=100,decodedCompletionFrames=60,
                           decodedCompletionGaps=0,maximumDecodedCompletionGapMs=0)
                rows.append(row)
            v.update(elapsedSeconds=count,completedFrames=count*60)
            self.assertEqual(analyze(h,v,performance=rows)["eligibleDecodedCompletions"],(count-5)*60)
        v["elapsedSeconds"]=count-4
        with self.assertRaises(ValueError):analyze(h,v,performance=rows)

unittest.main()

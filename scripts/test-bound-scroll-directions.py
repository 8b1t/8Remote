import runpy
import unittest
from pathlib import Path
analyze=runpy.run_path(str(Path(__file__).with_name("bound-scroll-directions.py")))["analyze"]

class Bounds(unittest.TestCase):
    def fixture(self):
        # Mac clock ahead 100ms, forward delay10ms, return20ms.
        viewer=dict(version=1,completed=True,runID=7,commands=[])
        host=dict(runID=7,records=[])
        frame=dict(version=1,stopped=1,trace=dict(frames=[]))
        for ordinal in (1,2):
            send=ordinal*1_000_000_000
            viewer["commands"].append(dict(ordinal=ordinal,enqueueNs=send,wireSequence=ordinal,wireStartNs=send,
                decodeStartNs=send+60_000_000,decodeCompletionNs=send+62_000_000,packetTimestampUs=ordinal))
            host["records"].append(dict(seq=ordinal,receivedNs=send+110_000_000,disposition=1))
            frame["trace"]["frames"].append(dict(timestampUs=ordinal,sendEnqueueNs=send+140_000_000,
                decodedACKEntryNs=send+167_000_000,decodedACKValidatedNs=send+168_000_000))
        return viewer,host,frame
    def test_true_delays_contained_and_ack_tightens(self):
        v,h,f=self.fixture();r=analyze(v,h,f,0)
        for row in r["commands"]:
            self.assertLessEqual(row["forwardApplicationLeg"]["minimumMs"],10)
            self.assertGreaterEqual(row["forwardApplicationLeg"]["maximumMs"],10)
            self.assertLessEqual(row["returnApplicationLeg"]["minimumMs"],20)
            self.assertGreaterEqual(row["returnApplicationLeg"]["maximumMs"],20)
        self.assertEqual(r["offsetAtAnchorNs"]["maximum"],105_000_000)
    def test_drift_relaxes_bounds(self):
        v,h,f=self.fixture()
        a=analyze(v,h,f,0);b=analyze(v,h,f,500)
        self.assertGreaterEqual(b["commands"][-1]["forwardApplicationLeg"]["widthMs"],
                                a["commands"][-1]["forwardApplicationLeg"]["widthMs"])
    def test_inconsistent_or_missing_rejected(self):
        for kind in ("missing","inconsistent"):
            v,h,f=self.fixture()
            if kind=="missing": f["trace"]["frames"].pop()
            else: h["records"][0]["receivedNs"]=1
            with self.assertRaises(ValueError):analyze(v,h,f)
    def test_wide_bounds_not_attributed(self):
        v,h,f=self.fixture()
        for row in f["trace"]["frames"]: row.pop("decodedACKEntryNs")
        r=analyze(v,h,f,0)
        self.assertIn("unidentifiable",r["commands"][0]["forwardApplicationLeg"]["assessment"])

    def test_known_drift_and_late_event_bounds(self):
        v,h,f=self.fixture()
        v["commands"]=[];h["records"]=[];f["trace"]["frames"]=[]
        rate=200/1_000_000
        for ordinal in range(1,31):
            sent=ordinal*1_000_000_000
            decode=sent+60_000_000
            theta_send=100_000_000+int(rate*(sent-1_000_000_000))
            theta_decode=100_000_000+int(rate*(decode-1_000_000_000))
            v["commands"].append(dict(ordinal=ordinal,enqueueNs=sent,wireSequence=ordinal,wireStartNs=sent,
                decodeStartNs=decode,decodeCompletionNs=decode+2_000_000,packetTimestampUs=ordinal))
            h["records"].append(dict(seq=ordinal,receivedNs=sent+theta_send+10_000_000,disposition=1))
            f["trace"]["frames"].append(dict(timestampUs=ordinal,sendEnqueueNs=decode+theta_decode-20_000_000,
                decodedACKEntryNs=decode+2_000_000+theta_decode+5_000_000,
                decodedACKValidatedNs=decode+2_000_000+theta_decode+6_000_000))
        result=analyze(v,h,f,200)
        for row in result["commands"]:
            for name,truth in (("forwardApplicationLeg",10),("returnApplicationLeg",20)):
                self.assertLessEqual(row[name]["minimumMs"],truth+.001)
                self.assertGreaterEqual(row[name]["maximumMs"],truth-.001)
        self.assertLess(result["commands"][-1]["forwardApplicationLeg"]["widthMs"],26)
    def test_invalid_post_discard_or_marker(self):
        for problem in ("unposted","discarded","marker","invalid"):
            v,h,f=self.fixture()
            if problem=="unposted":h["records"][0]["disposition"]=2
            elif problem=="discarded":f["trace"]["frames"][0]["discarded"]=1
            elif problem=="marker":v["markerRunID"]=8
            else:v["invalidCorrelations"]=1
            with self.assertRaises(ValueError):analyze(v,h,f)

    def test_adjacent_direction_changes_cancel_offset_and_bound_skew(self):
        v,h,f=self.fixture()
        # 200ppm skew across the1s adjacent interval appears as+0.2ms
        # forward and−0.2ms return, whose intervals include zero true change.
        h["records"][1]["receivedNs"]+=200_000
        f["trace"]["frames"][1]["sendEnqueueNs"]+=200_000
        f["trace"]["frames"][1]["decodedACKEntryNs"]+=200_000
        f["trace"]["frames"][1]["decodedACKValidatedNs"]+=200_000
        change=analyze(v,h,f,200)["commands"][1]["adjacentCommandChange"]
        self.assertAlmostEqual(change["forwardApplicationLeg"]["estimateMs"],.2)
        self.assertAlmostEqual(change["returnApplicationLeg"]["estimateMs"],-.2)
        for direction in ("forwardApplicationLeg","returnApplicationLeg"):
            self.assertLessEqual(change[direction]["minimumMs"],0)
            self.assertGreaterEqual(change[direction]["maximumMs"],0)
    def test_adjacent_coalesced_commands_have_zero_changes(self):
        v,h,f=self.fixture()
        second={**v["commands"][0],"ordinal":2,"enqueueNs":999_999_999}
        v["commands"][1]=second
        change=analyze(v,h,f,200)["commands"][1]["adjacentCommandChange"]
        self.assertTrue(change["sameWireSequence"] and change["sameResponsePacket"])
        for direction in ("forwardApplicationLeg","returnApplicationLeg"):
            self.assertEqual(change[direction]["estimateMs"],0)
            self.assertEqual(change[direction]["driftUncertaintyMs"],0)

unittest.main()

#!/usr/bin/env python3
import runpy
import unittest
from pathlib import Path

module = runpy.run_path(str(Path(__file__).with_name('analyze-tcp-recovery.py')))
cohort = module['cohort']


class Recovery(unittest.TestCase):
    def test_only_during_hold_inputs_and_first_shown_are_used(self):
        admissions = [{'ordinal':i, 'enqueueNs':t} for i,t in enumerate([5,10,15,20],1)]
        edges = [dict(e, observedNs=25, coveringOrdinal=4) for e in admissions]
        result = cohort(admissions,edges,10,20)
        self.assertEqual(result['admittedDuringStall'],2)
        self.assertEqual(result['firstShownOrdinal'],2)
        self.assertEqual(result['endToFirstShownMs'],5/1e6)
        self.assertTrue(result['eligibleForPairedComparison'])
        self.assertFalse(result['postEndAuthorshipProven'])

    def test_missing_and_empty_are_unknown_never_zero(self):
        admission = [{'ordinal':1,'enqueueNs':12}]
        result = cohort(admission,[],10,20)
        self.assertEqual(result['unknown'],1)
        self.assertIsNone(result['endToFirstShownMs'])
        self.assertIsNone(result['inputAdmissionToShownMs']['p50Ms'])
        self.assertFalse(result['eligibleForPairedComparison'])
        self.assertFalse(cohort([],[],10,20)['eligibleForPairedComparison'])

    def test_partial_or_already_shown_excluded_from_pairs(self):
        admissions = [{'ordinal':1,'enqueueNs':12},{'ordinal':2,'enqueueNs':14}]
        edge = dict(admissions[0],observedNs=18,coveringOrdinal=1)
        result = cohort(admissions,[edge],10,20)
        self.assertEqual(result['coverage'],'partial')
        self.assertEqual(result['shownBeforeStallEnd'],1)
        self.assertFalse(result['eligibleForPairedComparison'])

    def test_partial_display_validation_and_contradiction(self):
        typing = {'admitted':2, 'enqueues':[{'ordinal':1,'enqueueNs':10},{'ordinal':2,'enqueueNs':20}],
                  'displayEdges':[{'ordinal':1,'enqueueNs':10,'observedNs':30,'coveringOrdinal':1}],
                  'displayedBuffer':{'count':1,'meanMs':20/1e6,'p50Ms':20/1e6,
                                     'p95Ms':20/1e6,'maximumMs':20/1e6},
                  'displayBaselineObserved':True,'displayCoverageComplete':False,
                  'displayInvalidObservations':0,'displayUnknownObservations':0,
                  'displayed':1,'displayPending':1}
        validate = module['BASE']['displayed_buffer_detail']
        self.assertEqual(validate(typing)['coverageStatus'],'prefix')
        typing['displayEdges'][0]['enqueueNs'] = 11
        with self.assertRaises(ValueError):
            validate(typing)

    def test_latest_hold_and_post_release_input_endpoints(self):
        admissions = [{'ordinal':i,'enqueueNs':t} for i,t in enumerate([11,18,21],1)]
        edges = [dict(e,observedNs=30+i,coveringOrdinal=i) for i,e in enumerate(admissions,1)]
        result = cohort(admissions,edges,10,20)
        self.assertEqual(result['latestDuringHoldOrdinal'],2)
        self.assertEqual(result['endToLatestDuringHoldShownMs'],12/1e6)
        self.assertEqual(result['firstPostReleaseOrdinal'],3)
        self.assertEqual(result['firstPostReleaseInputToShownMs'],12/1e6)

    def test_pair_matches_identity_and_requires_complete_similar_holds(self):
        anchor = {'anchor':16,'eligibleForPairedComparison':True,'kind':'receiver-hold',
                  'durationMs':180,'endToFirstShownMs':40}
        left = {'status':'included','hostFastRecoveryEnabled':False,'controlledPauses':[anchor]}
        right = {'status':'included','hostFastRecoveryEnabled':True,
                 'controlledPauses':[dict(anchor,endToFirstShownMs=30)]}
        pair = module['paired_anchors']([left,right])[0]
        self.assertTrue(pair['eligible'])
        self.assertEqual(pair['secondMinusFirstEndToShownMs'],-10)
        right['controlledPauses'][0]['durationMs'] = 220
        self.assertFalse(module['paired_anchors']([left,right])[0]['eligible'])
        right['controlledPauses'] = []
        self.assertFalse(module['paired_anchors']([left,right])[0]['eligible'])

    def test_regular_latency_excludes_intersection_and_release_tail(self):
        admissions = [{'ordinal':i,'enqueueNs':t} for i,t in enumerate([1,50,200,300_000_101,400_000_000],1)]
        edges = [dict(e,observedNs=e['enqueueNs']+10,coveringOrdinal=e['ordinal']) for e in admissions[:-1]]
        result = module['regular_latency'](admissions,edges,[(55,100)])
        self.assertEqual(result['coveredRegular'],2)
        self.assertEqual(result['excludedHoldAnd250msTail'],2)
        self.assertEqual(result['unknownShownCoverage'],1)
        self.assertEqual(result['coverage'],'partial')


if __name__ == '__main__':
    unittest.main()

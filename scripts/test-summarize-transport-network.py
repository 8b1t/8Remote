#!/usr/bin/env python3
import json
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest

scripts = Path(__file__).parent
analyzer = runpy.run_path(str(scripts / 'summarize-transport-network.py'))
fixtures = runpy.run_path(str(scripts / 'test-measure-transport-replay.py'))


def fixture():
    host, viewer = fixtures['fixture']()
    start = host['startUptimeNs']
    for index, (sent, acked) in enumerate([(0, 30), (17, 42), (34, 66), (51, 101)]):
        frame = host['frames'][index]
        frame['sendUptimeNs'] = start + sent * 1_000_000
        frame['ackUptimeNs'] = start + acked * 1_000_000
    end = host['endUptimeNs']

    def sample(begin, finish, retransmitted):
        return dict(windowStartNs=start + begin * 1_000_000, collectRequestNs=start + finish * 1_000_000,
                    callbackNs=start + (finish + 1) * 1_000_000,
                    durationSeconds=(finish - begin) / 1000, pathCount=1,
                    sentApplicationByteCount=300, receivedApplicationByteCount=100,
                    sentTransportByteCount=350, receivedTransportByteCount=130,
                    retransmittedTransportByteCount=retransmitted, receivedDuplicateByteCount=0,
                    receivedOutOfOrderByteCount=0, smoothedRTTSeconds=.008,
                    minimumRTTSeconds=.005, rttVarianceSeconds=.002)

    network = dict(version=1, runID=host['runID'], fixtureSHA256=host['fixtureSHA256'],
                   startUptimeNs=start, endUptimeNs=end, replayComplete=True, complete=True,
                   failureCode=0, collectionSkippedTicks=1, uncoveredNanoseconds=9_940_000_000,
                   samples=[sample(0, 30, 0), sample(31, 50, 200), sample(51, 62, 0)])
    return host, viewer, network


class NetworkEvidence(unittest.TestCase):
    def test_exact_host_overlap_and_counter_totals(self):
        host, _, network = fixture()
        result = analyzer['analyze'](host, network)
        self.assertEqual(result['stallCountOver25Ms'], 3)
        self.assertEqual(result['stallsFullyCoveredBySampleWindows'], 1)
        self.assertEqual(result['stallsOverlappingSampleWindow'], 3)
        self.assertEqual(result['stallsOverlappingRetransmissionWindow'], 1)
        self.assertEqual(result['counterTotals']['retransmittedTransportByteCount'], 200)
        self.assertEqual(result['counterTotals']['sentTransportByteCount'], 1050)
        self.assertEqual(result['sampleWindowSeconds'], .06)
        self.assertIn('does not establish cause', result['limits'])

    def test_invalid_bound_and_identity_rejected(self):
        for field, value in [('runID', 42), ('fixtureSHA256', 'ff' * 32), ('startUptimeNs', 1),
                             ('endUptimeNs', 1), ('complete', False), ('replayComplete', False),
                             ('failureCode', 1), ('uncoveredNanoseconds', -1), ('uncoveredNanoseconds', 0), ('collectionSkippedTicks', True),
                             ('samples', [{}] * 201)]:
            host, _, network = fixture()
            network[field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                analyzer['analyze'](host, network)

    def test_invalid_sample_timing_and_counters_rejected(self):
        for field, value in [('windowStartNs', 1), ('collectRequestNs', 1), ('callbackNs', 1),
                             ('durationSeconds', float('inf')), ('smoothedRTTSeconds', float('nan')),
                             ('sentTransportByteCount', -1), ('pathCount', 256)]:
            host, _, network = fixture()
            network['samples'][1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                analyzer['analyze'](host, network)

    def test_final_collection_after_stop_clips_window_to_run(self):
        host, _, network = fixture()
        final = network['samples'][-1]
        final['collectRequestNs'] = network['endUptimeNs'] + 1
        final['callbackNs'] = network['endUptimeNs'] + 2
        final['pathCount'] = 0
        network['uncoveredNanoseconds'] = 2_000_000
        result = analyzer['analyze'](host, network)
        self.assertEqual(result['sampleWindowSeconds'], 9.998)
        self.assertEqual(result['rttMilliseconds']['smoothedRTT']['count'], 2)

    def test_report_is_saved_only_after_both_replays_and_network_validate(self):
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            host, viewer, network = fixture()
            summary = fixtures['validate'](host, viewer)
            def write(name, payload):
                path = folder / name
                path.write_text(json.dumps(payload))
                return path
            write('run-status.json', {'complete': True, 'runID': host['runID']})
            write('summary.json', summary)
            write('transport-host.json', host)
            viewer_file = write('transport-viewer.json', dict(viewer, runID=99))
            path = write('incoming-network.json', network)
            with self.assertRaises(ValueError):
                analyzer['run'](folder, path)
            self.assertFalse((folder / 'transport-network.json').exists())
            viewer_file.write_text(json.dumps(viewer))
            path.write_text(json.dumps(dict(network, complete=False, failureCode=1)))
            with self.assertRaises(ValueError):
                analyzer['run'](folder, path)
            self.assertTrue(path.exists())
            self.assertFalse((folder / 'transport-network-summary.json').exists())
            path.write_text(json.dumps(network))
            summary = analyzer['run'](folder, path)
            self.assertEqual(summary['sampleCount'], 3)
            self.assertEqual(json.loads((folder / 'transport-network.json').read_text()), network)
            self.assertEqual(json.loads((folder / 'transport-network-summary.json').read_text()), summary)


if __name__ == '__main__':
    unittest.main()

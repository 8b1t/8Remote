#!/usr/bin/env python3
import json
from tempfile import TemporaryDirectory
from pathlib import Path
import runpy
import unittest

HERE = Path(__file__).parent
analyzer = runpy.run_path(str(HERE / 'analyze-keyframe-trial.py'))
fixtures = runpy.run_path(str(HERE / 'test-measure-av.py'))
common = analyzer['common']


def fixture():
    performance = []
    for second in range(1, 11):
        sample = dict.fromkeys(common['PERFORMANCE_FIELDS'] - {'screenHz'}, 0)
        sample.update(elapsedSeconds=second, width=1662, height=1080, sessionStartUptime=1000)
        performance.append(sample)
    host = [fixtures['CaptureDiagnosticsValidation'].host_sample(second) for second in range(1, 11)]
    summary = {'host': common['summarize_host'](host, performance)}
    def frame(at, key=0):
        return dict(completedElapsedSeconds=at, gapMs=100, decodeMs=2,
                    payloadTimestampUs=int(at * 1e6), previousPayloadTimestampUs=int((at - .016) * 1e6),
                    payloadBytes=4000, keyframe=key, headerReadMs=80, bodyReadMs=10, decryptMs=1)
    trace = dict(version=1, sessionStartUptime=1000, elapsedSeconds=10.02,
                 completedFrames=600, totalGaps=5, omittedGaps=0,
                 frames=[frame(1, 1), frame(5.05, 1), frame(6, 1), frame(9), frame(10.01)])
    return summary, trace, performance, host


class KeyframeEvidence(unittest.TestCase):
    def test_startup_crossing_and_end_excluded(self):
        result = analyzer['analyze'](*fixture())
        self.assertEqual(result['retainedKeyframeGaps']['retainedGapCount'], 1)
        self.assertEqual(result['retainedDependentFrameGaps']['retainedGapCount'], 1)
        self.assertEqual(result['retainedKeyframeGaps']['headerReadMs']['p95'], 80)

    def test_malformed_and_origin_rejected(self):
        for mutation in ('origin', 'frame', 'summary'):
            data = list(fixture())
            if mutation == 'origin':
                data[2][5]['sessionStartUptime'] = 999
            elif mutation == 'frame':
                data[1]['frames'][0]['decodeMs'] = float('nan')
            else:
                data[0]['host']['keyframes']['count'] = 99
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                analyzer['analyze'](*data)

    def test_stale_earlier_or_later_trace_rejected(self):
        for elapsed in (6, 14):
            data = list(fixture())
            data[1]['elapsedSeconds'] = elapsed
            with self.assertRaises(ValueError):
                analyzer['analyze'](*data)

    def test_retained_window_excludes_preceding_completions(self):
        data = list(fixture())
        data[2] = data[2][6:]
        # Host summary is recomputed against the same retained viewer boundary.
        data[0] = {'host': common['summarize_host'](data[3], data[2])}
        result = analyzer['analyze'](*data)
        self.assertEqual(result['windowStartSeconds'], 7)
        self.assertEqual(result['retainedKeyframeGaps']['retainedGapCount'], 0)
        self.assertEqual(result['retainedDependentFrameGaps']['retainedGapCount'], 1)

    def test_fractional_collector_warmup_boundary(self):
        data = list(fixture())
        for sample in data[2]:
            sample['elapsedSeconds'] += .25
        data[1]['elapsedSeconds'] = 10.25
        data[0] = {'host': common['summarize_host'](data[3], data[2])}
        self.assertEqual(analyzer['analyze'](*data)['windowStartSeconds'], 5.25)

    def test_disk_archive_above128k_and_status(self):
        summary, trace, performance, host = fixture()
        for second in range(11, 311):
            performance.append(dict(performance[-1], elapsedSeconds=second))
            host.append(fixtures['CaptureDiagnosticsValidation'].host_sample(second))
        summary = {'host': common['summarize_host'](host, performance)}
        trace['elapsedSeconds'] = 310
        status = dict(version=1, complete=True, viewerSamples=310, hostSamples=310,
                      viewerValidatedThroughSeconds=310, hostValidatedThroughSeconds=310)
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            for name, value in [('summary.json', summary), ('decode-gaps.json', trace),
                                ('performance.json', performance), ('host-performance.json', host),
                                ('run-status.json', status)]:
                (folder / name).write_text(json.dumps(value))
            self.assertGreater((folder / 'host-performance.json').stat().st_size, 128 * 1024)
            self.assertEqual(analyzer['run'](folder)['windowEndSeconds'], 310)
            for changed in [dict(status, complete=False), dict(status, version=True), dict(status, viewerSamples=309),
                            dict(status, hostValidatedThroughSeconds=309)]:
                (folder / 'run-status.json').write_text(json.dumps(changed))
                with self.assertRaises(ValueError):
                    analyzer['run'](folder)

    def test_bad_disk_end_and_json_nesting(self):
        summary, trace, performance, host = fixture()
        status = dict(version=1, complete=True, viewerSamples=10, hostSamples=10,
                      viewerValidatedThroughSeconds=10, hostValidatedThroughSeconds=10)
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            for name, value in [('summary.json', summary), ('decode-gaps.json', trace),
                                ('performance.json', performance), ('host-performance.json', host),
                                ('run-status.json', status)]:
                (folder / name).write_text(json.dumps(value))
            for filename, values in [('performance.json', performance), ('host-performance.json', host)]:
                (folder / filename).write_text(json.dumps([*values[:-1], 0]))
                with self.assertRaises(ValueError):
                    analyzer['run'](folder)
                (folder / filename).write_text(json.dumps(values))
            (folder / 'summary.json').write_text('[' * 2000 + '0' + ']' * 2000)
            with self.assertRaisesRegex(ValueError, 'nesting'):
                analyzer['run'](folder)

    def test_first128_truncation_is_explicit(self):
        data = list(fixture())
        base = data[1]['frames'][2]
        data[1]['frames'] = [dict(base, completedElapsedSeconds=6 + i * .02,
                                  payloadTimestampUs=6_000_000 + i * 20_000,
                                  previousPayloadTimestampUs=5_984_000 + i * 20_000)
                             for i in range(128)]
        data[1].update(totalGaps=140, omittedGaps=12)
        result = analyzer['analyze'](*data)
        self.assertEqual(result['traceOmittedGaps'], 12)
        self.assertIn('first 128', result['limits'])


if __name__ == '__main__':
    unittest.main()

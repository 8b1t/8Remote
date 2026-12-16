from copy import deepcopy
import json
from tempfile import TemporaryDirectory
from pathlib import Path
import runpy
import unittest
from types import SimpleNamespace

module = runpy.run_path(str(Path(__file__).with_name('analyze-encoder-depth-scroll.py')))
collector = runpy.run_path(str(Path(__file__).with_name('measure-encoder-depth-scroll.py')))


class LiveMediaScrollValidation(unittest.TestCase):
    def test_display_read_log_must_be_bounded_ordered_and_complete(self):
        validate = collector['validate_display_reads']
        ticks = [[tick, 1000 + tick * 16, 1016 + tick * 16, 1001 + tick * 16, tick // 2, 1003 + tick * 16, tick // 2]
                 for tick in range(1, 1801)]
        enqueues = [[ordinal, 900 + ordinal * 20, 905 + ordinal * 20] for ordinal in range(1, 901)]
        good = {'version': 1, 'active': 1, 'secondReadDelayMs': 8, 'omittedTicks': 0, 'omittedEnqueues': 0,
                'ticks': ticks, 'enqueues': enqueues}
        validate(good)
        broken = [
            {**good, 'secondReadDelayMs': 4},
            {**good, 'ticks': ticks[:100]},
            {**good, 'ticks': ticks * 5},
            {**good, 'enqueues': []},
            {**good, 'ticks': [row[:6] for row in ticks]},
            {**good, 'ticks': [[float(value) for value in row] for row in ticks]},
            {**good, 'ticks': ticks[:900] + ticks[:900]},
            {**good, 'ticks': [row[:5] + [0, 0] for row in ticks]},
        ]
        for report in broken:
            with self.assertRaises(ValueError):
                validate(report)

    def test_floating_fixture_checks_window_geometry_and_input(self):
        panel = {'fixtureWindowAreaFraction': .101, 'fixtureWindowTakesKeyboard': 0,
                 'fixtureWindowPassesPointer': 1, 'activationRequests': 0,
                 'fixtureFrontmostAtFirstScroll': 1, 'fixtureFrontmostAtFinish': 1}
        check = collector['validate_floating_fixture']
        check(panel)
        for key, bad in [('fixtureWindowAreaFraction', 1), ('fixtureWindowTakesKeyboard', 1),
                         ('fixtureWindowPassesPointer', 0), ('activationRequests', 1)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                check(panel | {key: bad})

    def test_live_media_requires_exact_guarded_metal_trial(self):
        args = SimpleNamespace(live_media=True, lan_trial_port=65533, host_port=48732,
                               host_address='100.64.0.1', lan_connect='192.168.1.2',
                               quic_cert=Path('public.der'), renderer='metal',
                               command_trace=True, display_trace=True)
        self.assertEqual(collector['live_media_environment'](args)['EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY'], '4')
        for field, value in [('lan_trial_port', 65534), ('host_address', '192.168.1.1'),
                             ('quic_cert', None), ('renderer', 'av'), ('display_trace', False),
                             ('command_trace', False), ('lan_connect', '127.0.0.1')]:
            invalid = deepcopy(args)
            setattr(invalid, field, value)
            with self.subTest(field=field), self.assertRaises(ValueError):
                collector['live_media_environment'](invalid)
        args.inject_live_media_loss = True
        self.assertEqual(collector['live_media_environment'](args)['EIGHTREMOTE_MEDIA_INJECT_LOSS'], '1')
        args.live_media = False
        with self.assertRaises(ValueError):
            collector['live_media_environment'](args)
        args.inject_live_media_loss = False
        self.assertEqual(collector['live_media_environment'](args), {})

    def test_idr_receive_credit_requires_live_media(self):
        args = SimpleNamespace(live_media=False, quic_idr_receive_credit=True)
        with self.assertRaises(ValueError):
            collector['live_media_environment'](args)
        args = SimpleNamespace(live_media=True, quic_idr_receive_credit=True,
                               lan_trial_port=49152, host_port=48732,
                               host_address='100.64.0.1', lan_connect='192.168.1.2',
                               quic_cert=Path('public.der'), renderer='metal',
                               command_trace=True, display_trace=True)
        self.assertEqual(collector['live_media_environment'](args)['EIGHTREMOTE_QUIC_IDR_RECEIVE_CREDIT'], '1')
        args.quic_idr_incremental_read = True
        self.assertEqual(collector['live_media_environment'](args)['EIGHTREMOTE_QUIC_IDR_INCREMENTAL_READ'], '1')
        args.live_media = False
        args.quic_idr_receive_credit = False
        with self.assertRaises(ValueError):
            collector['live_media_environment'](args)
        args.live_media = True
        args.quic_idr_incremental_read = False
        args.quic_idr_hedge = True
        self.assertEqual(collector['live_media_environment'](args)['EIGHTREMOTE_QUIC_IDR_HEDGE'], '1')
        args.live_media = False
        with self.assertRaises(ValueError):
            collector['live_media_environment'](args)
        args.live_media = True
        args.quic_idr_hedge = False
        self.assertNotIn('EIGHTREMOTE_QUIC_IDR_HEDGE', collector['live_media_environment'](args))
        self.assertNotIn('EIGHTREMOTE_QUIC_IDR_INCREMENTAL_READ', collector['live_media_environment'](args))
        self.assertNotIn('EIGHTREMOTE_QUIC_IDR_RECEIVE_CREDIT', collector['live_media_environment'](args))

    def test_late_predecessor_requires_live_media_and_eight_objects(self):
        args = SimpleNamespace(live_media=False, quic_keep_late_predecessor=True)
        with self.assertRaises(ValueError):
            collector['live_media_environment'](args)
        args = SimpleNamespace(live_media=True, quic_keep_late_predecessor=True,
                               lan_trial_port=49152, host_port=48732,
                               host_address='100.64.0.1', lan_connect='192.168.1.2',
                               quic_cert=Path('public.der'), renderer='metal',
                               command_trace=True, display_trace=True)
        env = collector['live_media_environment'](args)
        self.assertEqual(env['EIGHTREMOTE_QUIC_LIVE_REORDER_BURST'], '1')
        self.assertEqual(env['EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY'], '8')
        args.quic_keep_late_predecessor = False
        args.quic_xor_parity = True
        self.assertEqual(collector['live_media_environment'](args)['EIGHTREMOTE_QUIC_LIVE_XOR_PARITY'], '1')
        args.live_media = False
        with self.assertRaises(ValueError):
            collector['live_media_environment'](args)
        args.live_media = True
        args.quic_xor_parity = False
        env = collector['live_media_environment'](args)
        self.assertNotIn('EIGHTREMOTE_QUIC_LIVE_REORDER_BURST', env)
        self.assertEqual(env['EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY'], '4')

    def test_live_media_requires_current_healthy_receiver_report(self):
        report = dict(version=4, runID='1' * 32, liveMode=True, liveSource=False,
                      authenticated=True, active=True, complete=False, endReason=0,
                      injectLoss=False, injectedLosses=0, quicConnections=2,
                      maximumCompletedObjects=4, decodeErrors=0, localSendFailures=0,
                      elapsedSeconds=32, keyframesDecoded=2, dependentDecoded=1400)
        samples = [{'elapsedSeconds': 34}]
        validate = collector['validate_live_media_report']
        parity = dict(report, xorParityEnabled=True, parityRecoveredObjects=1,
                      parityRecoveryRecords=[{'epoch': 1, 'ordinal': 2}])
        self.assertEqual(validate(parity, samples, xor_parity=True)['parityRecoveredObjects'], 1)
        validate(dict(parity, parityRecoveredObjects=0, parityRecoveryRecords=[]), samples, xor_parity=True)
        for key, values in [('xorParityEnabled', (None, False, 1)),
                            ('parityRecoveredObjects', (None, True, -1, 1.0)),
                            ('parityRecoveryRecords', (None, [{}] * 129, [{'epoch': True, 'ordinal': 1}],
                                                      [{'epoch': 0, 'ordinal': 1}], [{'epoch': 1, 'ordinal': -1}],
                                                      [{'epoch': 1, 'ordinal': 1, 'extra': 1}]))]:
            for value in values:
                with self.subTest(parity_field=key, value=value), self.assertRaises(ValueError):
                    validate(dict(parity, **{key: value}), samples, xor_parity=True)
        with self.assertRaises(ValueError):
            validate(parity, samples)
        with self.assertRaises(ValueError):
            validate(report, samples, xor_parity=True)
        retained = dict(report, maximumCompletedObjects=8, peakCompletedObjects=8)
        self.assertEqual(validate(retained, samples, keep_late_predecessor=True)['peakCompletedObjects'], 8)
        for value in (None, True, 0, -1, 9, 8.0, '8'):
            with self.subTest(peak=value), self.assertRaises(ValueError):
                validate(dict(retained, peakCompletedObjects=value), samples, keep_late_predecessor=True)
        with self.assertRaises(ValueError):
            validate(dict(report, maximumCompletedObjects=8), samples, keep_late_predecessor=True)
        with self.assertRaises(ValueError):
            validate(dict(report, peakCompletedObjects=1), samples, keep_late_predecessor=True)
        with self.assertRaises(ValueError):
            validate(retained, samples)
        validate(dict(report, idrHedgeEnabled=False), samples)
        hedge = dict(report, idrHedgeEnabled=True, idrHedgeAccepted=2, idrHedgeDuplicates=0)
        self.assertEqual(validate(hedge, samples, idr_hedge=True)['idrHedgeAccepted'], 2)
        for value in (None, 0, 1, 'true', False):
            with self.subTest(hedge=value), self.assertRaises(ValueError):
                validate(dict(hedge, idrHedgeEnabled=value), samples, idr_hedge=True)
        for key in ('idrHedgeAccepted', 'idrHedgeDuplicates'):
            for value in (None, True, -1, 0.0, '0'):
                with self.subTest(counter=key, value=value), self.assertRaises(ValueError):
                    validate(dict(hedge, **{key: value}), samples, idr_hedge=True)
            missing = dict(hedge)
            del missing[key]
            with self.assertRaises(ValueError):
                validate(missing, samples, idr_hedge=True)
        with self.assertRaises(ValueError):
            validate(report, samples, idr_hedge=True)
        with self.assertRaises(ValueError):
            validate(hedge, samples)
        validate(dict(report, idrIncrementalRead=False), samples)
        validate(dict(report, idrIncrementalRead=True), samples, idr_incremental_read=True)
        for value in (None, 0, 1, 'true', False):
            with self.subTest(incremental=value), self.assertRaises(ValueError):
                validate(dict(report, idrIncrementalRead=value), samples, idr_incremental_read=True)
        with self.assertRaises(ValueError):
            validate(report, samples, idr_incremental_read=True)
        with self.assertRaises(ValueError):
            validate(dict(report, idrIncrementalRead=True), samples)
        validate(dict(report, idrReceiveCreditBytes=0), samples)
        validate(dict(report, idrReceiveCreditBytes=4194304), samples, idr_receive_credit=True)
        for value in (None, True, 0.0, -1, 4194303, 4194305, '4194304'):
            with self.subTest(credit=value), self.assertRaises(ValueError):
                validate(dict(report, idrReceiveCreditBytes=value), samples, idr_receive_credit=True)
        with self.assertRaises(ValueError):
            validate(report, samples, idr_receive_credit=True)
        with self.assertRaises(ValueError):
            validate(dict(report, idrReceiveCreditBytes=4194304), samples)
        self.assertEqual(collector['validate_live_media_report'](report, samples)['dependentDecoded'], 1400)
        collector['validate_live_media_report'](dict(report, injectLoss=True), samples, inject_loss=True)
        with self.assertRaises(ValueError):
            collector['validate_live_media_report'](dict(report, injectLoss=True), samples)
        for field, value in [('version', 3), ('runID', '0' * 32), ('liveMode', False),
                             ('maximumCompletedObjects', 3), ('elapsedSeconds', 1),
                             ('elapsedSeconds', float('nan')), ('decodeErrors', 1),
                             ('active', False), ('keyframesDecoded', True), ('dependentDecoded', 0)]:
            invalid = dict(report, **{field: value})
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                collector['validate_live_media_report'](invalid, samples)


class DisplayObservationValidation(unittest.TestCase):
    def test_four_gpu_slots_require_matching_telemetry_and_three_drawables(self):
        driver = {'sessionStartUptime': 100, 'startUptime': 100, 'endUptime': 105}
        samples = [dict(elapsedSeconds=elapsed, maximumDrawableCount=3,
                        gpuInflightLimit=4, backgroundDrawCallsPerSecond=60,
                        shownFPS=60, decodedFPS=60, meanPresentationMs=2,
                        meanDecodeMs=1, presentationGaps=0) for elapsed in (1, 2, 3, 4)]
        result = collector['validate_metal_cadence'](samples, driver, gpu_inflight=4)
        self.assertEqual(result['gpuInflightLimit'], 4)
        for index, sample in enumerate(samples):
            sample.update(peakGPUCommandsInFlight=4 if index == 0 else 2, gpuBusySkips=2)
        result = collector['validate_metal_cadence'](samples, driver, gpu_inflight=4)
        self.assertEqual(result['sessionPeakGPUCommandsInFlight'], 4)
        self.assertEqual(result['gpuBusySkips'], 6)
        for invalid in (0, 5, True, None):
            invalid_peaks = deepcopy(samples)
            for sample in invalid_peaks:
                sample['peakGPUCommandsInFlight'] = invalid
            with self.subTest(peak=invalid), self.assertRaises(ValueError):
                collector['validate_metal_cadence'](invalid_peaks, driver, gpu_inflight=4)
        for field, value in (('gpuInflightLimit', 2), ('maximumDrawableCount', 4)):
            mismatched = deepcopy(samples)
            mismatched[1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                collector['validate_metal_cadence'](mismatched, driver, gpu_inflight=4)

    def test_main_arrival_requires_actual_draw_and_display_evidence(self):
        driver = {'sessionStartUptime': 100, 'startUptime': 100, 'endUptime': 105}
        samples = [dict(elapsedSeconds=elapsed, maximumDrawableCount=3,
                        gpuInflightLimit=2, arrivalDrawCallsPerSecond=60,
                        shownFPS=60, decodedFPS=60, meanPresentationMs=2,
                        meanDecodeMs=1, presentationGaps=0) for elapsed in (1, 2, 3, 4)]
        result = collector['validate_metal_cadence'](samples, driver, main_arrival=True)
        self.assertIs(result['metalMainArrival'], True)
        self.assertIs(result['metalDisplayLink'], False)
        for field, value in [('arrivalDrawCallsPerSecond', 0), ('shownFPS', 0),
                             ('maximumDrawableCount', 2), ('gpuInflightLimit', 4)]:
            invalid = deepcopy(samples)
            for sample in invalid:
                sample[field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                collector['validate_metal_cadence'](invalid, driver, main_arrival=True)
        with self.assertRaises(ValueError):
            collector['validate_metal_cadence'](samples, driver, main_arrival=True, display_link=True)
        with self.assertRaises(ValueError):
            collector['validate_metal_cadence'](samples, driver)

    def test_direct_main_arrival_requires_exact_runtime_mode(self):
        driver = {'sessionStartUptime': 100, 'startUptime': 100, 'endUptime': 105}
        samples = [dict(elapsedSeconds=elapsed, maximumDrawableCount=3,
                        gpuInflightLimit=2, arrivalDrawCallsPerSecond=60,
                        shownFPS=60, decodedFPS=60, meanPresentationMs=2,
                        meanDecodeMs=1, presentationGaps=0, metalDirectMainArrival=1)
                   for elapsed in (1, 2, 3, 4)]
        validate = collector['validate_metal_cadence']
        result = validate(samples, driver, main_arrival=True, direct_main_arrival=True)
        self.assertIs(result['metalDirectMainArrival'], True)
        with self.assertRaises(ValueError):
            validate(samples, driver, direct_main_arrival=True)
        with self.assertRaises(ValueError):
            validate(samples, driver, main_arrival=True)
        for value in (None, True, 0, 1.0, 2):
            invalid = deepcopy(samples)
            invalid[1]['metalDirectMainArrival'] = value
            with self.subTest(mode=value), self.assertRaises(ValueError):
                validate(invalid, driver, main_arrival=True, direct_main_arrival=True)
        for sample in samples:
            sample['metalDirectMainArrival'] = 0
        self.assertIs(validate(samples, driver, main_arrival=True)['metalDirectMainArrival'], False)
        for sample in samples:
            del sample['metalDirectMainArrival']
        with self.assertRaises(ValueError):
            validate(samples, driver, main_arrival=True, direct_main_arrival=True)
        self.assertIs(validate(samples, driver, main_arrival=True)['metalDirectMainArrival'], False)

    def test_45_second_command_cohort_preserves_legacy_bound(self):
        count = 2700
        report = dict(version=1, runID=7, markerRunID=7, sessionStartUptime=100,
                      completed=True, invalidCorrelations=0,
                      commands=[{'ordinal': ordinal} for ordinal in range(1, count + 1)])
        driver = dict(queued=count, requestedSeconds=45, sessionStartUptime=100)
        response = dict(queuedIntents=count, sessionStartUptime=100)
        performance = [{'sessionStartUptime': 100}]
        validate = collector['validate_command_trace']
        validate(report, 7, driver, response, performance)
        for requested in (10, 30):
            with self.subTest(requested=requested), self.assertRaises(ValueError):
                validate(report, 7, dict(driver, requestedSeconds=requested), response, performance)
        extended = dict(report, commands=[{'ordinal': ordinal} for ordinal in range(1, 2802)])
        with self.assertRaises(ValueError):
            validate(extended, 7, dict(driver, queued=2801), dict(response, queuedIntents=2801), performance)

    def setUp(self):
        self.driver = {'queued': 3, 'sessionStartUptime': 100}
        self.commands = {'sessionStartUptime': 100, 'commands': [
            {'enqueueNs': 10_000_000, 'decodeCompletionNs': 35_000_000},
            {'enqueueNs': 20_000_000, 'decodeCompletionNs': 35_000_000},
            {'enqueueNs': 30_000_000, 'decodeCompletionNs': 45_000_000}]}
        self.report = {'version': 1, 'runID': 7, 'markerRunID': 7,
                       'sessionId': '00000000-0000-0000-0000-000000000001',
                       'sessionStartUptime': 100, 'active': False, 'driverCompleted': True,
                       'completed': True, 'queuedIntents': 3, 'observedThroughOrdinal': 3,
                       'omittedObservations': 0, 'rejectedObservations': 0,
                       'invalidMarkerObservations': 2, 'observations': [
                           {'markerOrdinal': 0, 'observedNs': 5_000_000},
                           {'markerOrdinal': 2, 'observedNs': 40_000_000},
                           {'markerOrdinal': 3, 'observedNs': 50_000_000}]}

    def summary(self):
        return collector['validate_display_trace'](self.report, 7, self.driver, self.commands)

    def test_first_cumulative_coverage_and_decode_to_observed_sign(self):
        result = self.summary()
        # Marker2 first covers intents1+2 at40ms; marker3 covers intent3 at50ms.
        self.assertEqual(result['intentToFirstDisplayObservationMs'],
                         {'count': 3, 'p50': 20, 'p95': 30, 'p99': 30, 'maximum': 30})
        self.assertEqual(result['decodeToFirstDisplayObservationMs'],
                         {'count': 3, 'p50': 5, 'p95': 5, 'p99': 5, 'maximum': 5})

    def test_distinct_scroll_cadence_trims_edges_and_counts_only_gaps_above_25_ms(self):
        result = collector['scroll_marker_cadence'](
            [{'observedNs': timestamp} for timestamp in
             (500_000_000, 1_100_000_000, 1_125_000_000, 1_155_000_000, 3_500_000_000)],
            [{'enqueueNs': 100_000_000}, {'enqueueNs': 4_100_000_000}],
        )
        self.assertEqual(result['measuredSeconds'], 2)
        self.assertEqual(result['distinctPositions'], 3)
        self.assertEqual(result['gapsOver25Ms'], 1)
        self.assertEqual(result['maximumGapMs'], 30)

    def test_corrupt_command_timestamps_and_boolean_observation_rejected(self):
        original = deepcopy(self.commands)
        for field in ('enqueueNs', 'decodeCompletionNs'):
            for invalid in (0, -1, 2**64, True, False, 12.0, float('nan'), '12'):
                self.commands = deepcopy(original)
                self.commands['commands'][0][field] = invalid
                with self.subTest(field=field, invalid=invalid), self.assertRaises(ValueError):
                    self.summary()
        self.commands = deepcopy(original)
        self.commands['commands'][0]['decodeCompletionNs'] = 9_000_000
        with self.assertRaises(ValueError):
            self.summary()
        self.commands = deepcopy(original)
        self.commands['commands'][1]['enqueueNs'] = 9_000_000
        with self.assertRaises(ValueError):
            self.summary()
        self.commands = original
        self.report['observations'][1]['observedNs'] = True
        with self.assertRaises(ValueError):
            self.summary()

    def test_stale_session_predecode_marker_and_partial_coverage_rejected(self):
        original = deepcopy(self.report)
        for fault in ('run', 'session', 'predecode', 'baseline', 'final', 'terminal', 'omitted'):
            self.report = deepcopy(original)
            if fault == 'run': self.report['runID'] = 8
            elif fault == 'session': self.report['sessionStartUptime'] = 101
            elif fault == 'predecode': self.report['observations'][1]['observedNs'] = 30_000_000
            elif fault == 'baseline': self.report['observations'].pop(0)
            elif fault == 'final': self.report['observations'].pop()
            elif fault == 'terminal': self.report['driverCompleted'] = False
            else: self.report['omittedObservations'] = 1
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                self.summary()


class DepthComparison(unittest.TestCase):
    def test_completed_archive_and_independent_run_check(self):
        root = Path(__file__).resolve().parents[1]
        folder = root / '.build/space21-scroll-lan'
        source = root / '.build/space21-scroll-lan-source.log'
        if not folder.exists() or not source.exists():
            self.skipTest('Saved numeric smoke fixture unavailable')
        # Older Balanced archives remain valid general scroll evidence, but are
        # deliberately ineligible for Native/Unlimited depth comparison.
        with self.assertRaises(ValueError):
            module['analyze_trial'](1, folder, source)
        trial = {'hostPostWarmup': {'sentFPS': 59, 'targetBitrate': 48000000},
                 'decodedResponseLatency': {'runID': 1}, 'requestedEncoderDepth': 1}
        self.assertGreater(trial['hostPostWarmup']['sentFPS'], 0)
        with self.assertRaises(ValueError):
            module['compare']([trial, trial])
        other = deepcopy(trial)
        other['decodedResponseLatency']['runID'] += 1
        other['requestedEncoderDepth'] = 2
        self.assertEqual(len(module['compare']([trial, other])['trials']), 2)
        other['hostPostWarmup']['maximumVideoCredits'] = 6
        with self.assertRaises(ValueError):
            module['compare']([trial, other])

    def test_runtime_depth_metrics_and_peak_bound(self):
        root = Path(__file__).resolve().parents[1]
        saved = root / '.build/space21-scroll-lan'
        source = root / '.build/space21-scroll-lan-source.log'
        if not saved.exists() or not source.exists():
            self.skipTest('Saved numeric smoke fixture unavailable')
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in ('scroll-benchmark.json', 'performance.json', 'host-input-performance.json',
                         'scroll-response.json', 'host-performance.json'):
                (folder / name).write_bytes((saved / name).read_bytes())
            host_path = folder / 'host-performance.json'
            performance_path = folder / 'performance.json'
            performance = json.loads(performance_path.read_text())
            for sample in performance:
                sample.update(width=3024, height=1964, directLANTrial=1, transportKind=0)
            performance_path.write_text(json.dumps(performance))
            host = json.loads(host_path.read_text())
            for sample in host:
                sample.update(encoderDepth=2, peakPendingEncodes=2, width=3024, height=1964,
                              configuredCaptureIntervalSeconds=0, encoderFPSHint=120)
            host_path.write_text(json.dumps(host))
            result = module['analyze_trial'](2, folder, source)
            self.assertEqual(result['observedEncoderDepth'], 2)
            self.assertEqual(result['peakPendingEncodes'], 2)
            # Native60 can independently require the Debug 120 encoder hint.
            for sample in host:
                sample['configuredCaptureIntervalSeconds'] = 1 / 61
            host_path.write_text(json.dumps(host))
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source, capture_fps='60')
            self.assertEqual(module['analyze_trial'](
                2, folder, source, capture_fps='60', encoder_hint=120
            )['observedEncoderDepth'], 2)
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source, encoder_hint=60)
            for sample in host:
                sample['encoderFPSHint'] = 60
            host_path.write_text(json.dumps(host))
            module['analyze_trial'](2, folder, source, capture_fps='60', encoder_hint=60)
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source, capture_fps='60', encoder_hint=120)
            # The 120 preset accepts the current 1/124 s throttle and archived exact 1/120 s trials.
            for rate, timescale in ((120, 120), (120, 124), (144, 144)):
                for sample in host:
                    sample.update(configuredCaptureIntervalSeconds=1 / timescale, encoderFPSHint=rate)
                host_path.write_text(json.dumps(host))
                self.assertEqual(module['analyze_trial'](
                    2, folder, source, capture_fps=str(rate)
                )['observedEncoderDepth'], 2)
            for sample in host:
                sample.update(configuredCaptureIntervalSeconds=1 / 122, encoderFPSHint=120)
            host_path.write_text(json.dumps(host))
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source, capture_fps='120')
            for sample in host:
                sample.update(configuredCaptureIntervalSeconds=0, encoderFPSHint=120)
            host_path.write_text(json.dumps(host))
            for sample in performance:
                sample['transportKind'] = 1
            performance_path.write_text(json.dumps(performance))
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source)
            self.assertEqual(module['analyze_trial'](2, folder, source, expected_transport=1)['transportKind'], 1)
            performance[0]['transportKind'] = 0
            performance_path.write_text(json.dumps(performance))
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source, expected_transport=1)
            for sample in performance:
                sample['transportKind'] = 0
            performance_path.write_text(json.dumps(performance))

            with self.assertRaises(ValueError):
                module['analyze_trial'](1, folder, source)
            host[-1]['peakPendingEncodes'] = 3
            host_path.write_text(json.dumps(host))
            with self.assertRaises(ValueError):
                module['analyze_trial'](2, folder, source)


if __name__ == '__main__':
    unittest.main()

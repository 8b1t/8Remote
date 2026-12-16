#!/usr/bin/env python3
"""Exercise rolling AV observation evidence validation without a device."""
from contextlib import redirect_stdout
from copy import deepcopy
import io
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

collector = runpy.run_path(str(Path(__file__).with_name('measure-av-viewer.py')))
common = runpy.run_path(str(Path(__file__).with_name('measure-viewer.py')))


def report(first, last):
    samples = []
    for second in range(first, last + 1):
        sample = {key: 0 for key in collector['SAMPLE_FIELDS']}
        sample.update(elapsedSeconds=second, sampleSeconds=1, observedBuffers=second * 59,
                      enqueuedBuffers=second * 60, totalEnqueueToObservationMs=second * 590,
                      totalReadyToObservationMs=second * 708, maximumEnqueueToObservationMs=10)
        samples.append(sample)
    return {'version': 1, 'active': 1, 'samples': samples,
            'avMetrics': {'totalFrames': last * 60, 'droppedFrames': 0, 'corruptedFrames': 0,
                          'optimizedCompositingFrames': last * 60, 'totalAccumulatedFrameDelayMs': last}}


class EvidenceValidation(unittest.TestCase):
    def test_lan_override_is_private_literal_only(self):
        for literal in ('10.0.0.1', '172.16.0.1', '172.31.255.254', '192.168.1.2',
                        'fd12:3456:789a::1', 'FD12:3456:789A:0000:0000:0000:0000:0001', 'fc00::1'):
            self.assertTrue(collector['is_private_lan_literal'](literal), literal)
        for literal in ('', 'host.local', '192.168.01.2', '127.0.0.1', '172.32.0.1',
                        '100.64.0.1', '169.254.1.2', '8.8.8.8', '::1', '::',
                        '2001:db8::1', 'fe80::1', 'fd12::1%en0', '[fd12::1]',
                        '::ffff:192.168.1.2', 'fd12::1 ', 'fd12::192.168.1.2'):
            self.assertFalse(collector['is_private_lan_literal'](literal), literal)

    def test_overlapping_windows_preserve_every_interval(self):
        samples, metrics = [], {}
        for end in (10, 30, 50, 70, 90, 110, 120):
            metrics = collector['merge_av_report'](samples, report(max(1, end - 59), end), metrics)
        self.assertEqual([s['elapsedSeconds'] for s in samples], list(range(1, 121)))
        merged = {'version': 1, 'active': 1, 'samples': samples, 'avMetrics': metrics}
        summary = collector['summarize'](merged, maximum_samples=650)
        self.assertEqual(summary['measuredSeconds'], 115)
        self.assertEqual(summary['observedBuffersPerSecond'], 59)
        self.assertEqual(summary['meanReadyToObservationMs'], 12)

    def test_missing_origin_rejected(self):
        with self.assertRaises(ValueError):
            collector['merge_av_report']([], report(2, 10), {})

    def test_missing_overlap_or_restart_rejected(self):
        for window in (report(11, 30), report(1, 8)):
            samples = []
            metrics = collector['merge_av_report'](samples, report(1, 10), {})
            with self.assertRaises(ValueError):
                collector['merge_av_report'](samples, window, metrics)

    def test_mutated_overlap_rejected(self):
        samples = []
        metrics = collector['merge_av_report'](samples, report(1, 10), {})
        window = report(1, 30)
        window['samples'][8]['totalReadyToObservationMs'] += 1
        with self.assertRaises(ValueError):
            collector['merge_av_report'](samples, window, metrics)

    def test_counter_reset_and_boolean_rejected(self):
        for field, value in (('enqueuedBuffers', 0), ('observedBuffers', True), ('elapsedSeconds', float('nan'))):
            window = report(1, 10)
            window['samples'][-1][field] = value
            with self.assertRaises(ValueError):
                collector['validate_report'](window)

    def test_missing_interval_rejected(self):
        window = report(1, 10)
        del window['samples'][5]
        with self.assertRaises(ValueError):
            collector['validate_report'](window)

    def test_aggregate_reset_rejected(self):
        samples = []
        metrics = collector['merge_av_report'](samples, report(1, 10), {})
        window = report(1, 30)
        window['avMetrics']['totalFrames'] = 1
        with self.assertRaises(ValueError):
            collector['merge_av_report'](samples, window, metrics)

    def test_report_bounds_and_unknown_field_rejected(self):
        cases = [report(1, 61), report(1, 10)]
        cases[-1]['samples'][0]['unrecognized'] = 1
        for window in cases:
            with self.assertRaises(ValueError):
                collector['validate_report'](deepcopy(window))

    def test_timing_mode_is_explicit_numeric_flag(self):
        window = report(1, 10)
        window['scheduledTiming'] = 1
        self.assertEqual(collector['summarize'](window)['scheduledTiming'], 1)
        for invalid in (True, 2, '1'):
            window['scheduledTiming'] = invalid
            with self.assertRaises(ValueError):
                collector['validate_report'](window)

    def test_display_link_pacing_is_explicit_and_excludes_scheduled_timing(self):
        window = report(1, 10)
        self.assertEqual(collector['summarize'](window)['displayLinkPaced'], 0)
        window['displayLinkPaced'] = 1
        self.assertEqual(collector['summarize'](window)['displayLinkPaced'], 1)
        for invalid in (True, 2, '1'):
            window['displayLinkPaced'] = invalid
            with self.assertRaises(ValueError):
                collector['validate_report'](window)
        window.update(displayLinkPaced=1, scheduledTiming=1)
        with self.assertRaises(ValueError):
            collector['validate_report'](window)
        window.update(scheduledTiming=0, displayLinkDelayMs=8)
        self.assertEqual(collector['summarize'](window)['displayLinkDelayMs'], 8)
        window['displayLinkPaced'] = 0
        with self.assertRaises(ValueError):
            collector['validate_report'](window)

    def test_decoder_completion_is_optional_and_rejects_partial_or_invalid_counts(self):
        samples = []
        for second in range(1, 4):
            sample = dict.fromkeys(common["PERFORMANCE_FIELDS"], 0)
            sample.update(elapsedSeconds=second, width=1662, height=1080, screenHz=60)
            samples.append(sample)
        self.assertIsNone(common["decoder_completion_summary"](samples))
        for count, sample in enumerate(samples):
            sample.update(decodedCompletionFrames=60, decodedCompletionGaps=count,
                          maximumDecodedCompletionGapMs=17 + 10 * count)
        common["merge_samples"]([], samples)
        self.assertEqual(common["decoder_completion_summary"](samples), {
            "decodedCompletionFrames": 180, "decodedCompletionGaps": 3,
            "maximumDecodedCompletionGapMs": 37,
        })
        for patch in ({"decodedCompletionGaps": 61}, {"decodedCompletionFrames": 60.0}):
            malformed = [*samples[:-1], {**samples[-1], **patch}]
            with self.assertRaises(ValueError):
                common["merge_samples"]([], malformed)
        del samples[-1]["maximumDecodedCompletionGapMs"]
        with self.assertRaises(ValueError):
            common["merge_samples"]([], samples)

    def test_direct_lan_and_interactive_video_reject_wrong_types_and_mixed_configurations(self):
        samples = []
        for second in range(1, 4):
            sample = dict.fromkeys(common["PERFORMANCE_FIELDS"], 0)
            sample.update(elapsedSeconds=second, width=1662, height=1080, screenHz=60)
            samples.append(sample)
        common["merge_samples"]([], samples)  # Historical reports represent the default route.
        for field in ("directLANTrial", "interactiveVideoRequested", "transportKind"):
            common["merge_samples"]([], [{**sample, field: 1} for sample in samples])
            for invalid in (True, 2, "1", 1.0, 1):
                malformed = [*samples[:-1], {**samples[-1], field: invalid}]
                with self.assertRaises(ValueError):
                    common["merge_samples"]([], malformed)

    def test_tcp_trial_must_not_mix_configurations(self):
        def viewer_window(first, last, flag):
            result = []
            for second in range(first, last + 1):
                sample = dict.fromkeys(common['PERFORMANCE_FIELDS'], 0)
                sample.update(elapsedSeconds=second, width=1662, height=1080, screenHz=60,
                              decodedFPS=60, tcpAckStretchingDisabled=flag)
                result.append(sample)
            return result
        samples = []
        common['merge_samples'](samples, viewer_window(1, 3, 0))
        mixed = viewer_window(1, 6, 0)
        mixed[-1]['tcpAckStretchingDisabled'] = 1
        with self.assertRaises(ValueError):
            common['merge_samples'](samples, mixed)
        for invalid in (True, 2, '1', 1.0):
            with self.assertRaises(ValueError):
                common['merge_samples']([], viewer_window(1, 3, invalid))

    def test_lead_requires_known_scheduled_mode(self):
        window = report(1, 10)
        window['scheduledTiming'] = 1
        for valid in (0, 8, 16, 24):
            window['scheduledLeadMs'] = valid
            self.assertEqual(collector['summarize'](window)['scheduledLeadMs'], valid)
        for invalid in (True, 9, -1, '16'):
            window['scheduledLeadMs'] = invalid
            with self.assertRaises(ValueError):
                collector['validate_report'](window)
        window['scheduledLeadMs'] = 16
        window['scheduledTiming'] = 0
        with self.assertRaises(ValueError):
            collector['validate_report'](window)


class CaptureDiagnosticsValidation(unittest.TestCase):
    @staticmethod
    def host_sample(second, include_diagnostics=True):
        sample = dict.fromkeys(common['HOST_REQUIRED_FIELDS'], 0)
        sample.update(elapsedSeconds=second, sampleSeconds=1, width=1662, height=1080,
                      capturedFrames=59, captureFPS=59, locallySentFrames=59, sentFPS=59,
                      totalSentFrames=second * 59,
                      replacements=dict.fromkeys(common['HOST_REPLACEMENTS'], 0),
                      keyframes={'count': 0, 'bytes': 0, 'peakBytes': 0,
                                 'encode': {'count': 0}, 'captureToSend': {'count': 0}})
        for field in common['HOST_TIMING_FIELDS']:
            sample[field] = {'count': 0}
        if include_diagnostics:
            capture = dict.fromkeys(common['CAPTURE_COUNTS'], 0)
            capture.update(screenCallbacks=62, complete=60, idle=1, missingMetadata=1, missingImage=2,
                           missingDisplayTime=1, futureDisplayTime=1, nonmonotonicDisplayTime=1, invalidPTS=1,
                           completeArrival={'count': 59, 'gapsOver25Milliseconds': 1, 'maxMilliseconds': 25.01},
                           displayTimeArrival={'count': 56, 'gapsOver25Milliseconds': 0, 'maxMilliseconds': 25})
            sample['captureDiagnostics'] = capture
        return sample

    def test_old_and_new_samples_accepted_and_summarized(self):
        viewer = [{'elapsedSeconds': second, 'width': 1662, 'height': 1080} for second in range(1, 11)]
        old = [self.host_sample(second, include_diagnostics=False) for second in range(1, 11)]
        new = [self.host_sample(second) for second in range(1, 11)]
        for samples in (old, new):
            common['merge_host_samples']([], samples)
        self.assertNotIn('captureDiagnostics', common['summarize_host'](old, viewer))
        capture = common['summarize_host'](new, viewer)['captureDiagnostics']
        self.assertEqual(capture['screenCallbacks'], 310)
        self.assertEqual(capture['completeArrival'],
                         {'count': 295, 'gapsOver25Milliseconds': 5, 'maxMilliseconds': 25.01})
        self.assertEqual(capture['displayTimeArrival']['gapsOver25Milliseconds'], 0)

    def test_adaptive_bitrate_allows_only_sampled_tier_changes(self):
        tiers = [9_000_000] * 3 + [4_000_000] * 3 + [6_000_000] * 4
        samples = [dict(self.host_sample(i), targetBitrate=tier, encoderFPSHint=60)
                   for i, tier in enumerate(tiers, 1)]
        viewer = [{'elapsedSeconds': i, 'width': 1662, 'height': 1080} for i in range(1, 11)]
        with self.assertRaisesRegex(ValueError, 'stream settings changed'):
            common['merge_host_samples']([], samples)
        collected = []
        common['merge_host_samples'](collected, samples[:6], adaptive_bitrate=True)
        common['merge_host_samples'](collected, samples[3:], adaptive_bitrate=True)
        self.assertEqual(collected, samples)
        summary = common['summarize_host'](collected, viewer, adaptive_bitrate=True)
        self.assertNotIn('targetBitrate', summary)
        self.assertEqual(summary['adaptiveBitrate']['sampledTransitionCount'], 2)
        self.assertEqual(summary['adaptiveBitrate']['sampledTargetRuns'], [
            {'firstObservedElapsedSeconds': 1, 'targetBitrate': 9_000_000},
            {'firstObservedElapsedSeconds': 4, 'targetBitrate': 4_000_000},
            {'firstObservedElapsedSeconds': 7, 'targetBitrate': 6_000_000},
        ])
        constant = [dict(sample, targetBitrate=6_000_000) for sample in samples]
        self.assertEqual(common['summarize_host'](constant, viewer)['targetBitrate'], 6_000_000)
        self.assertEqual(common['summarize_host'](constant, viewer, adaptive_bitrate=True)
                         ['adaptiveBitrate']['sampledTransitionCount'], 0)

    def test_adaptive_bitrate_rejects_unsupported_config_and_overlap(self):
        samples = [dict(self.host_sample(i), targetBitrate=12_000_000, encoderFPSHint=60)
                   for i in range(1, 11)]
        for change in ({'targetBitrate': 7_000_000}, {'encoderFPSHint': 120},
                       {'width': 1680}, {'encoderRealTime': 0}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                common['merge_host_samples']([], [*samples[:-1], dict(samples[-1], **change)], adaptive_bitrate=True)
        collected = []
        common['merge_host_samples'](collected, samples[:6], adaptive_bitrate=True)
        with self.assertRaisesRegex(ValueError, 'performance session changed'):
            common['merge_host_samples'](collected, [dict(samples[3], targetBitrate=9_000_000), *samples[4:]],
                                         adaptive_bitrate=True)
        self.assertEqual(collected, samples[:6])

    def test_optional_encoder_depth_legacy_and_bounds(self):
        original = self.host_sample(1)
        common['validate_host_sample'](original)
        common['validate_host_sample'](dict(original, encoderDepth=2, peakPendingEncodes=2, maximumVideoCredits=3))
        for change in ({'encoderDepth': 2}, {'encoderDepth': 4, 'peakPendingEncodes': 1},
                       {'encoderDepth': True, 'peakPendingEncodes': 1},
                       {'encoderDepth': 1, 'peakPendingEncodes': 2}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                common['validate_host_sample'](dict(original, **change))

    def test_extended_credits_require_matching_depth_evidence(self):
        sample = self.host_sample(1)
        common['validate_host_sample'](dict(sample, encoderDepth=6, peakPendingEncodes=6, maximumVideoCredits=6))
        for change in [
                {'maximumVideoCredits': 6},
                {'encoderDepth': 6, 'peakPendingEncodes': 6, 'maximumVideoCredits': 5},
                {'encoderDepth': 7, 'peakPendingEncodes': 6, 'maximumVideoCredits': 6},
                {'encoderDepth': 5, 'peakPendingEncodes': 6, 'maximumVideoCredits': 6},
                {'encoderDepth': 6, 'peakPendingEncodes': 6, 'maximumVideoCredits': 7}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                common['validate_host_sample'](dict(sample, **change))

    def test_invalid_counts_threshold_and_shape_rejected(self):
        for change in (
            {'screenCallbacks': 0}, {'missingImage': True}, {'unknownStatus': 1}, {'nonmonotonicPTS': 1_000},
            {'missingDisplayTime': 1_000}, {'unrecognizedField': 1},
            {'completeArrival': {'count': 2, 'gapsOver25Milliseconds': 0, 'maxMilliseconds': 25.01}},
            {'displayTimeArrival': {'count': 0, 'gapsOver25Milliseconds': 0, 'maxMilliseconds': 1}},
            {'displayTimeArrival': {'count': 1_000, 'gapsOver25Milliseconds': 0, 'maxMilliseconds': 25}},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                sample = self.host_sample(1)
                sample['captureDiagnostics'].update(change)
                common['validate_host_sample'](sample)

    def test_long_gop_trial_is_explicit_and_cannot_change_mid_session(self):
        samples = [self.host_sample(second) for second in range(1, 11)]
        for sample in samples:
            sample['maximumKeyFrameIntervalSeconds'] = 30
        common['merge_host_samples']([], samples)
        viewer = [{'elapsedSeconds': second, 'width': 1662, 'height': 1080} for second in range(1, 11)]
        self.assertEqual(common['summarize_host'](samples, viewer)['maximumKeyFrameIntervalSeconds'], 30)
        for invalid in (True, 30.0, '30', 31, -1):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                common['validate_host_sample']({**samples[-1], 'maximumKeyFrameIntervalSeconds': invalid})
        with self.assertRaises(ValueError):
            common['merge_host_samples']([], [*samples[:-1],
                {**samples[-1], 'maximumKeyFrameIntervalSeconds': 10}])

    def test_ordinary_backstop_interval_is_accepted_exactly(self):
        samples = [self.host_sample(second) for second in range(1, 11)]
        for sample in samples:
            sample['maximumKeyFrameIntervalSeconds'] = 240
        common['merge_host_samples']([], samples)
        viewer = [{'elapsedSeconds': second, 'width': 1662, 'height': 1080} for second in range(1, 11)]
        self.assertEqual(common['summarize_host'](samples, viewer)['maximumKeyFrameIntervalSeconds'], 240)
        for invalid in (239, 241, 240.0, '240'):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                common['validate_host_sample']({**samples[-1], 'maximumKeyFrameIntervalSeconds': invalid})


class DecodeGapValidation(unittest.TestCase):
    def fixture(self):
        return {'version': 1, 'sessionStartUptime': 500, 'elapsedSeconds': 10,
                'completedFrames': 590, 'totalGaps': 1, 'omittedGaps': 0,
                'frames': [{'completedElapsedSeconds': 5, 'gapMs': 40, 'decodeMs': 4,
                            'headerReadMs': 5, 'bodyReadMs': 30, 'decryptMs': 0.5,
                            'payloadTimestampUs': 123456, 'previousPayloadTimestampUs': 106789,
                            'payloadBytes': 100000, 'keyframe': 1}]}

    def test_valid_same_frame_and_optional_receive_timing(self):
        data = self.fixture()
        collector['validate_decode_gaps'](data, 10)
        result = collector['summarize_decode_gaps'](data)
        self.assertEqual(result['retainedKeyframeGaps'], 1)
        self.assertEqual(result['retainedBodyReadsOver25Ms'], 1)
        self.assertEqual(result['retainedDecodesOver25Ms'], 0)
        for key in ('headerReadMs', 'bodyReadMs', 'decryptMs'):
            del data['frames'][0][key]
        collector['validate_decode_gaps'](data, 10)

    def test_receive_lookahead_can_cross_previous_decode_completion(self):
        data = self.fixture()
        data['frames'][0]['bodyReadMs'] = 44
        with self.assertRaises(ValueError):
            collector['validate_decode_gaps'](data, 10)
        collector['validate_decode_gaps'](data, 10, overlapping_receive=True)
        data['frames'][0]['bodyReadMs'] = 5000
        with self.assertRaises(ValueError):
            collector['validate_decode_gaps'](data, 10, overlapping_receive=True)

    def test_extended_bound_omissions_and_byte_reader(self):
        data = self.fixture()
        template = data['frames'][0]
        data.update(elapsedSeconds=100, completedFrames=6000, totalGaps=2049, omittedGaps=1)
        data['frames'] = [dict(template, completedElapsedSeconds=5 + index * .04,
                               payloadTimestampUs=123456 + index * 40000,
                               previousPayloadTimestampUs=106789 + index * 40000)
                          for index in range(2048)]
        with self.assertRaises(ValueError):
            collector['validate_decode_gaps'](data, 100)
        collector['validate_decode_gaps'](data, 100, maximum_frames=2048)
        self.assertIn('2048', collector['summarize_decode_gaps'](data, maximum_frames=2048)['limits'])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'decode-gaps.json'
            path.write_text(json.dumps(data))
            self.assertGreater(path.stat().st_size, 128 * 1024)
            self.assertEqual(collector['read_decode_gap_report'](path), data)
            path.write_bytes(b' ' * (2 * 1024 * 1024 + 1))
            with self.assertRaises(ValueError):
                collector['read_decode_gap_report'](path)
        data['omittedGaps'] = 0
        with self.assertRaises(ValueError):
            collector['validate_decode_gaps'](data, 100, maximum_frames=2048)

    def test_inconsistent_stale_or_partial_trace_rejected(self):
        changes = [lambda d: d.update(version=True), lambda d: d.update(elapsedSeconds=1),
                   lambda d: d.update(omittedGaps=1), lambda d: d.update(totalGaps=600),
                   lambda d: d['frames'][0].update(bodyReadMs=90),
                   lambda d: d['frames'][0].pop('bodyReadMs'),
                   lambda d: d['frames'][0].update(payloadBytes=True),
                   lambda d: d['frames'][0].update(gapMs=25),
                   lambda d: d['frames'][0].update(decodeMs=float('nan'))]
        for change in changes:
            data = self.fixture()
            change(data)
            with self.assertRaises(ValueError):
                collector['validate_decode_gaps'](data, 10)

    def test_session_change_and_prefix_mutation_rejected(self):
        previous = self.fixture()
        current = deepcopy(previous)
        current.update(elapsedSeconds=30, completedFrames=1790)
        collector['validate_decode_gaps'](current, 30, previous)
        for change in (lambda d: d.update(sessionStartUptime=501),
                       lambda d: d['frames'][0].update(payloadTimestampUs=123457)):
            data = deepcopy(current)
            change(data)
            with self.assertRaises(ValueError):
                collector['validate_decode_gaps'](data, 30, previous)

    def test_bounded_prefix_and_omissions_remain_explicit(self):
        data = self.fixture()
        sample = data['frames'][0]
        data.update(elapsedSeconds=130, completedFrames=7800, totalGaps=132, omittedGaps=4,
                    frames=[{**sample, 'completedElapsedSeconds': i + 1, 'payloadTimestampUs': (i+1)*20000,
                             'previousPayloadTimestampUs': i*20000}
                            for i in range(128)])
        collector['validate_decode_gaps'](data, 130)
        self.assertEqual(collector['summarize_decode_gaps'](data)['omittedGaps'], 4)


class EvidencePersistence(unittest.TestCase):
    def run_fixture(self, bad_window=None, transient_first_copy=False, gap_trace=False, final_only=False, quic=False):
        args = SimpleNamespace(device='fixture', seconds=45 if final_only else 65, scheduled=False, lead_ms=0,
                               tcp_more_acks=False, host_report=None, decode_gap_trace=gap_trace, final_only=final_only,
                               quic_cert=Path('fixture.der') if quic else None)
        clock = SimpleNamespace(now=0)
        final_second = args.seconds
        copies = []
        launches = []
        failures = []

        def sleep(seconds):
            clock.now += seconds

        def copy_report(_device, staging, name):
            end = int(clock.now)
            copies.append((end, name))
            if name == 'connection.json':
                if transient_first_copy and not failures:
                    failures.append(end)
                    raise subprocess.CalledProcessError(1, ['fixture-copy'])
                if end >= final_second and bad_window == 'repeatedCopyFailure':
                    failures.append(end)
                    raise OSError('fixture copy failed')
            first = max(1, end - 59)
            if name == 'av-performance.json':
                window = report(first, end)
                if end == final_second and bad_window == 'corrupt':
                    window['samples'][-1]['unexpectedNonNumericPayload'] = 'fixture'
            elif name == 'connection.json':
                disconnected = end == final_second and bad_window == 'disconnected'
                window = dict(visible=True, active=not disconnected, connected=not disconnected,
                              connecting=False, attempted=True, exactMatchCount=1, savedCount=1, errorCode=0)
            elif name == 'decode-gaps.json':
                window = {'version': 1, 'sessionStartUptime': 500, 'elapsedSeconds': end,
                          'completedFrames': end * 60, 'totalGaps': 0, 'omittedGaps': 0, 'frames': []}
                if end == final_second and bad_window == 'wrongGapSession':
                    window['sessionStartUptime'] = 501
                if bad_window == 'wrongGapOriginFirst':
                    window['sessionStartUptime'] = 501
            else:
                window = []
                for second in range(first, end + 1):
                    sample = dict.fromkeys(common['PERFORMANCE_FIELDS'], 0)
                    sample.update(elapsedSeconds=second, width=1662, height=1080, screenHz=60, decodedFPS=60,
                                  tcpAckStretchingDisabled=int(end == final_second and bad_window == 'wrongTCP'))
                    if quic:
                        sample['transportKind'] = 1
                    if bad_window == 'wrongTransport':
                        sample['transportKind'] = int(not quic)
                    if bad_window == 'missingTransport':
                        sample.pop('transportKind', None)
                    if gap_trace:
                        sample['sessionStartUptime'] = 500
                    window.append(sample)
            destination = staging / name
            destination.write_text(json.dumps(window))
            return destination

        run = collector['run_trial']
        test_common = {**common, 'copy_report': copy_report}
        timer = SimpleNamespace(monotonic=lambda: clock.now, sleep=sleep)
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()):
            folder = Path(directory)
            with patch.dict(run.__globals__, {'launch_viewer': lambda _args, _env: launches.append(True), 'time': timer}):
                if bad_window:
                    with self.assertRaises(ValueError):
                        run(args, test_common, folder, {})
                else:
                    run(args, test_common, folder, {})
            self.assertEqual(len(launches), 1)
            if final_only:
                self.assertEqual([end for end, _ in copies], [45] * (4 if gap_trace else 3))
            if transient_first_copy:
                self.assertEqual(failures, [10])
                self.assertEqual(copies[:4], [(10, 'av-performance.json'), (10, 'connection.json'),
                                             (11, 'av-performance.json'), (11, 'connection.json')])
            if bad_window == 'repeatedCopyFailure':
                self.assertEqual(failures, [65, 66])
            if bad_window in ('corrupt', 'wrongTCP', 'disconnected'):
                self.assertEqual([name for end, name in copies if end >= final_second],
                                 ['av-performance.json', 'connection.json', 'performance.json'])
            return {path.name: json.loads(path.read_text()) for path in folder.iterdir()}

    def test_only_validated_prefix_survives_rejected_late_poll(self):
        for bad_window in ('corrupt', 'wrongTCP', 'disconnected', 'repeatedCopyFailure'):
            with self.subTest(bad_window=bad_window):
                result = self.run_fixture(bad_window=bad_window)
                self.assertEqual(set(result), {'run-status.json', 'av-performance.json', 'performance.json',
                                               'connection.json'})
                self.assertIs(result['run-status.json']['complete'], False)
                self.assertEqual(result['run-status.json']['avValidatedThroughSeconds'], 50)
                self.assertEqual(result['run-status.json']['viewerValidatedThroughSeconds'], 50)
                self.assertEqual([s['elapsedSeconds'] for s in result['av-performance.json']['samples']],
                                 list(range(1, 51)))
                self.assertEqual([s['elapsedSeconds'] for s in result['performance.json']], list(range(1, 51)))
                self.assertEqual(result['av-performance.json']['avMetrics']['totalFrames'], 50 * 60)

    def test_first_copy_failure_retries_same_session(self):
        result = self.run_fixture(transient_first_copy=True)
        self.assertIs(result['run-status.json']['complete'], True)
        self.assertEqual(result['run-status.json']['avValidatedThroughSeconds'], 65)
        self.assertIn('summary.json', result)

    def test_completed_run_keeps_normal_summary_and_prefix(self):
        result = self.run_fixture()
        self.assertIs(result['run-status.json']['complete'], True)
        self.assertEqual(result['run-status.json']['avSamples'], 65)
        self.assertEqual(result['run-status.json']['viewerSamples'], 65)
        self.assertEqual(result['summary.json']['measuredSeconds'], 60)
        self.assertEqual(result['summary.json']['decoder']['framesPerSecond'], 60)

    def test_live_quic_report_must_prove_selected_transport(self):
        valid = self.run_fixture(quic=True)
        self.assertTrue(valid['run-status.json']['complete'])
        self.assertEqual(valid['summary.json']['transportKind'], 1)
        for requested, failure in ((True, 'wrongTransport'), (True, 'missingTransport'),
                                   (False, 'wrongTransport')):
            rejected = self.run_fixture(quic=requested, bad_window=failure)
            self.assertFalse(rejected['run-status.json']['complete'])
            self.assertNotIn('summary.json', rejected)

    def test_final_only_retains_origin_without_live_copies(self):
        result = self.run_fixture(gap_trace=True, final_only=True)
        self.assertIs(result['run-status.json']['complete'], True)
        self.assertEqual(result['run-status.json']['viewerSamples'], 45)
        self.assertEqual(result['summary.json']['collectionMode'], 'finalOnly')
        self.assertEqual(result['summary.json']['measuredSeconds'], 40)
        failed = self.run_fixture(bad_window='disconnected', final_only=True)
        self.assertFalse(failed['run-status.json']['complete'])
        self.assertNotIn('summary.json', failed)

    def test_gap_trace_saved_and_bad_late_poll_preserves_all_prefixes(self):
        good = self.run_fixture(gap_trace=True)
        self.assertEqual(good['decode-gaps.json']['elapsedSeconds'], 65)
        self.assertEqual(good['summary.json']['sameFrameDecodeGaps']['totalGapsSinceStart'], 0)
        bad = self.run_fixture(gap_trace=True, bad_window='wrongGapSession')
        self.assertNotIn('summary.json', bad)
        self.assertFalse(bad['run-status.json']['complete'])
        self.assertEqual(bad['decode-gaps.json']['elapsedSeconds'], 50)
        self.assertEqual(bad['performance.json'][-1]['elapsedSeconds'], 50)

    def test_stale_trace_with_matching_elapsed_is_rejected_on_first_poll(self):
        bad = self.run_fixture(gap_trace=True, bad_window='wrongGapOriginFirst')
        self.assertEqual(set(bad), {'run-status.json'})
        self.assertFalse(bad['run-status.json']['complete'])
        self.assertEqual(bad['run-status.json']['viewerSamples'], 0)


class ViewerStartupPrefix(unittest.TestCase):
    def window(self, count=6):
        rows = []
        for i in range(1, count + 1):
            row = dict.fromkeys(common['PERFORMANCE_FIELDS'], 0)
            row.update(elapsedSeconds=i + .07, width=1662, height=1080, screenHz=60,
                       decodedFPS=60, decodedCompletionFrames=60, decodedCompletionGaps=0,
                       maximumDecodedCompletionGapMs=17, sessionStartUptime=1000)
            rows.append(row)
        return rows

    def empty(self, row):
        row.update(width=0, height=0, decodedFPS=0, decodedCompletionFrames=0,
                   decodedCompletionGaps=0, maximumDecodedCompletionGapMs=0)
        return row

    def test_leading_prevideo_prefix_discarded_and_overlap_revalidated(self):
        rows = self.window(); self.empty(rows[0])
        result = []
        common['merge_samples'](result, rows[:3])
        self.assertEqual(result, rows[1:3])
        common['merge_samples'](result, rows)
        self.assertEqual(result, rows[1:])
        self.assertEqual(rows[0]['width'], 0)  # Caller report remains unchanged.

    def test_startup_exclusion_persisted_and_revalidated_without_clock_shift(self):
        rows = self.window(60); self.empty(rows[0])
        retained = []
        result = common['merge_samples'](retained, rows)
        evidence = collector['TrialEvidence']()
        av = report(1, 3)
        evidence.accept_poll(av['samples'], retained, [], av['avMetrics'], {})
        evidence.viewer_startup_samples = result['discardedStartupSamples']
        analyzer = runpy.run_path(str(Path(__file__).with_name('analyze-live-typing.py')))
        validate = analyzer['validate_startup_performance']
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            evidence.save(folder, SimpleNamespace(scheduled=False, lead_ms=0))
            self.assertEqual(validate(folder, retained, common), 1)
            self.assertEqual(retained[0]['elapsedSeconds'], 2.07)
            self.assertEqual(retained[-1]['elapsedSeconds'], 60.07)
            missing = deepcopy(retained); missing.pop(12); missing.pop(12)
            with self.assertRaises(ValueError): validate(folder, missing, common)
            changed = deepcopy(retained); changed[0]['sessionStartUptime'] = 999
            with self.assertRaises(ValueError): validate(folder, changed, common)
            (folder / 'viewer-startup-exclusion.json').unlink()
            with self.assertRaises(ValueError): validate(folder, retained, common)

    def test_startup_schema_and_clock_not_bypassed(self):
        for mutation in ({'unknown': 1}, {'screenHz': True}, {'sessionStartUptime': 999},
                         {'elapsedSeconds': 0}, {'decodedCompletionFrames': 1},
                         {'decodedFPS': 1}, {'width': 0, 'height': 1080}):
            rows = self.window(); self.empty(rows[0]); rows[0].update(mutation)
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                common['merge_samples']([], rows)

    def test_all_empty_mid_session_and_postwarmup_zero_rejected(self):
        cases = []
        rows = self.window(); [self.empty(row) for row in rows]; cases.append(rows)
        rows = self.window(); self.empty(rows[2]); cases.append(rows)
        rows = self.window(); rows[0]['elapsedSeconds'] = 5.1; self.empty(rows[0]); cases.append(rows)
        for rows in cases:
            with self.assertRaises(ValueError): common['merge_samples']([], rows)
        collected = []
        common['merge_samples'](collected, self.window()[:3])
        rows = self.window(); self.empty(rows[0])
        with self.assertRaises(ValueError): common['merge_samples'](collected, rows)

    def test_prevideo_prefix_config_and_origin_must_match(self):
        for field in ('sessionStartUptime', 'transportKind', 'directLANTrial', 'screenHz'):
            rows = self.window(); self.empty(rows[0])
            rows[0][field] = 1
            with self.subTest(field=field), self.assertRaises(ValueError):
                common['merge_samples']([], rows)


class OptionalTypingCollection(unittest.TestCase):
    def args(self, **changes):
        values = dict(device='offline', host_address='100.64.0.10', host_port=48732,
                      lan_connect='fd00::1', quic_cert=None, typing_run=123,
                      live_media=False, inject_live_media_loss=False)
        values.update(changes)
        return SimpleNamespace(**values)

    def test_typing_tcp_and_live_loss_environment(self):
        env = collector['optional_diagnostic_environment'](self.args())
        self.assertEqual(env, {'EIGHTREMOTE_TYPING_BENCHMARK_RUN': '123'})
        env = collector['optional_diagnostic_environment'](self.args(live_media=True, quic_cert=Path('pin.der'), inject_live_media_loss=True))
        self.assertEqual(env['EIGHTREMOTE_LIVE_MEDIA'], '1')
        self.assertEqual(env['EIGHTREMOTE_MEDIA_INJECT_LOSS'], '1')
        self.assertEqual(collector['optional_diagnostic_environment'](SimpleNamespace()), {})

    def test_tcp_recovery_modes_add_exactly_one_mode_variable(self):
        base = {'EIGHTREMOTE_TYPING_BENCHMARK_RUN': '123'}
        for mode, key in (('holds', 'EIGHTREMOTE_TCP_RECOVERY_TRIAL'),
                          ('natural', 'EIGHTREMOTE_TCP_RECOVERY_NATURAL')):
            with self.subTest(mode=mode):
                env = collector['optional_diagnostic_environment'](self.args(tcp_recovery_typing=mode))
                self.assertEqual(env, dict(base, **{key:'1'}))

    def test_tcp_recovery_requires_typing_and_explicit_private_tcp(self):
        for changes in ({'typing_run':None}, {'tcp_recovery_typing':'unknown'},
                        {'lan_connect':None}, {'lan_connect':'8.8.8.8'},
                        {'host_address':'192.168.1.10'},
                        {'quic_cert':Path('pin.der')}, {'live_media':True},
                        {'inject_live_media_loss':True}):
            options = dict(tcp_recovery_typing='holds')
            options.update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                collector['optional_diagnostic_environment'](self.args(**options))

    def test_invalid_modes_fail_closed(self):
        for changes in ({'typing_run': 0}, {'typing_run': 65536}, {'typing_run': True},
                        {'live_media': True}, {'inject_live_media_loss': True},
                        {'lan_connect': None}, {'host_address': '100.064.0.10'},
                        {'live_media': True, 'quic_cert': Path('pin.der'), 'host_port': 65534}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                collector['optional_diagnostic_environment'](self.args(**changes))

    def copy(self, args, reports):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            staging, folder = root / 'staging', root / 'archive'
            staging.mkdir(); folder.mkdir()
            def copy_report(_device, _staging, name):
                path = staging / name
                path.write_text(json.dumps(reports[name]))
                return path
            evidence = SimpleNamespace(viewer_samples=[dict(sessionStartUptime=1000, elapsedSeconds=40)])
            collector['copy_optional_diagnostics'](args, {'copy_report': copy_report}, staging, folder, evidence)
            return {path.name: json.loads(path.read_text()) for path in folder.iterdir()}

    def typing(self, **changes):
        value = dict(version=1, runID=123, hostAuthorized=True,
                     enqueues=[dict(ordinal=1, enqueueNs=1001000000000)])
        value.update(changes)
        return value

    def test_correlated_reports_saved_without_combined_success_claim(self):
        result = self.copy(self.args(), {'typing-benchmark.json': self.typing()})
        self.assertIn('typing-benchmark.json', result)
        self.assertTrue(result['diagnostic-copy-status.json']['correlationValidated'])
        self.assertNotIn('complete', result['diagnostic-copy-status.json'])

    def test_stale_wrong_run_and_unauthorized_report_rejected(self):
        for changes in ({'runID': 124}, {'hostAuthorized': False},
                        {'enqueues': [dict(ordinal=1, enqueueNs=900000000000)]}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.copy(self.args(), {'typing-benchmark.json': self.typing(**changes)})

    def test_live_report_requires_current_authenticated_requested_mode(self):
        args = self.args(live_media=True, quic_cert=Path('pin.der'))
        live = dict(version=4, runID='1' * 32, authenticated=True, active=True, liveMode=True,
                    injectLoss=False, elapsedSeconds=39)
        reports = {'typing-benchmark.json': self.typing(), 'live-media.json': live}
        self.assertIn('live-media.json', self.copy(args, reports))
        for changes in ({'elapsedSeconds': 10}, {'authenticated': False}, {'active': False},
                        {'injectLoss': True}, {'runID': '0' * 32}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.copy(args, dict(reports, **{'live-media.json': dict(live, **changes)}))


if __name__ == '__main__':
    unittest.main()

#!/usr/bin/env python3
"""Launch one opted-in Debug viewer trial and read its numeric-only performance report."""
import argparse
import json
import math
from pathlib import Path
import statistics
import subprocess
import tempfile
import time


PERFORMANCE_FIELDS = {'elapsedSeconds', 'width', 'height', 'screenHz', 'shownFPS', 'decodedFPS',
                      'videoMbps', 'meanDecodeMs', 'meanPresentationMs', 'maximumPresentationMs',
                      'presentationGaps'}
COMPLETION_FIELDS = {'decodedCompletionFrames', 'decodedCompletionGaps', 'maximumDecodedCompletionGapMs'}
METAL_GPU_STAGE_FIELDS = {'metalGPUTimingSamples', 'meanPresentRequestToGPUStartMs',
                          'meanGPUExecutionMs', 'meanGPUEndToDisplayMs'}
REFRESH_TARGET_COUNTS = {'frames', 'presentCalledAfterRenderTarget', 'gpuAfterRenderTarget',
                         'presentedOverOneMillisecondAfterTarget'}
REFRESH_TARGET_TIMES = {'meanCallbackToRenderTargetMs', 'meanPresentCallToRenderTargetMs', 'meanGPUToRenderTargetMs',
                        'meanGPUToExpectedPresentationMs', 'meanPresentationErrorMs'}
OPTIONAL_FIELDS = COMPLETION_FIELDS | METAL_GPU_STAGE_FIELDS | {'metalDirectMainArrival', 'metalRefreshTargets', 'metalLateLatch',
                   'metalDeadlineFill', 'metalDeadlineFillSubmissions',
                   'sessionStartUptime', 'mtkDrawCallsPerSecond', 'metalDisplayLinkDrawCallsPerSecond', 'gpuBusySkips',
                   'identicalPresentedSkips', 'decodedTextureGaps', 'maximumDecodedTextureGapMs',
                   'thermalState', 'lowPowerMode', 'nv12DecodedFPS',
                   'duplicatePendingSubmissions', 'pendingRedrawSkips', 'pixelFormat',
                   'chromaLocation', 'chromaLocationSource', 'colorPrimaries', 'transferFunction', 'matrix',
                   'meanDrawableAcquisitionMs', 'maximumDrawableAcquisitionMs', 'meanFrameSelectionAgeMs',
                   'meanPresentRequestToDisplayMs', 'maximumPresentRequestToDisplayMs', 'arrivalDrawCallsPerSecond',
                   'formatColorPrimaries', 'formatTransferFunction', 'formatMatrix',
                   'presentsWithTransaction', 'framebufferOnly', 'maximumDrawableCount',
                   'gpuInflightLimit', 'peakGPUCommandsInFlight', 'outOfOrderPresentationCallbacks', 'backgroundDrawCallsPerSecond',
                   'viewOpaque', 'layerOpaque', 'maximumDecodeMs', 'maximumDecodedACKLocalSendMs',
                   'maximumHeaderReadMs', 'maximumBodyReadMs', 'maximumDecryptMs', 'tcpAckStretchingDisabled', 'directLANTrial', 'interactiveVideoRequested', 'transportKind', 'videoPrefetchEnabled'}
CONNECTION_FIELDS = {'visible', 'active', 'connecting', 'connected', 'attempted', 'savedCount',
                     'exactMatchCount', 'errorCode'}
MAX_SAMPLE_INTERVAL = 2.0
OPACITY_FIELDS = {'viewOpaque', 'layerOpaque'}
HOST_REPLACEMENTS = {'creditFull', 'encodeBusy', 'stagedOrSending', 'other'}
HOST_INTEGER_FIELDS = {'width', 'height', 'encoderFPSHint', 'targetBitrate', 'capturedFrames',
                       'locallySentFrames', 'locallySentBytes', 'rawReplacements', 'totalSentFrames'}
HOST_RATE_FIELDS = {'captureFPS', 'sentFPS', 'sentMegabitsPerSecond'}
HOST_TIMING_FIELDS = {'captureToEncode', 'captureToSend', 'windowServerToCallback',
                      'encodeCallbackToQueue', 'decodedACKValidation'}
HOST_REQUIRED_FIELDS = (HOST_INTEGER_FIELDS | HOST_RATE_FIELDS | HOST_TIMING_FIELDS
                        | {'elapsedSeconds', 'sampleSeconds', 'configuredCaptureIntervalSeconds', 'replacements', 'keyframes'})
HOST_OPTIONAL_FIELDS = {'encoderDepth', 'peakPendingEncodes', 'meanEncodeMilliseconds', 'meanLocalSendMilliseconds', 'outstandingVideoFrames',
                        'meanDecodedACKMilliseconds', 'maxDecodedACKMilliseconds', 'oldestOutstandingAtSampleEndMs',
                        'maximumVideoCredits', 'maximumKeyFrameIntervalSeconds', 'encoderRealTime',
                        'maximumLocalSendMilliseconds', 'captureDiagnostics'}

CAPTURE_STATUS_COUNTS = {'missingMetadata', 'missingStatus', 'complete', 'idle', 'blank',
                         'suspended', 'started', 'stopped', 'unknownStatus'}
CAPTURE_COUNTS = CAPTURE_STATUS_COUNTS | {
    'screenCallbacks', 'missingImage', 'missingDisplayTime', 'futureDisplayTime',
    'nonmonotonicDisplayTime', 'invalidPTS', 'nonmonotonicPTS',
}
CAPTURE_INTERARRIVALS = {'completeArrival', 'displayTimeArrival'}


def read_report(path):
    with path.open('rb') as report:
        contents = report.read(128 * 1024 + 1)
    if len(contents) > 128 * 1024:
        raise ValueError('Diagnostic report exceeds the size limit')
    try:
        return json.loads(contents)
    except (ValueError, RecursionError):
        raise ValueError('Invalid diagnostic report') from None


def validate_progress(progress):
    if (not isinstance(progress, dict) or not set(progress) <= CONNECTION_FIELDS
            or any(type(value) not in (bool, int) for value in progress.values())):
        raise ValueError('Unexpected connection report schema')
    if (progress.get('active') is not True or progress.get('connected') is not True
            or progress.get('connecting') is not False or progress.get('errorCode') != 0):
        raise ValueError('Viewer disconnected or is inactive')


def decoder_completion_summary(samples):
    if not samples or not all(COMPLETION_FIELDS <= set(sample) for sample in samples):
        return None
    return {
        'decodedCompletionFrames': sum(sample['decodedCompletionFrames'] for sample in samples),
        'decodedCompletionGaps': sum(sample['decodedCompletionGaps'] for sample in samples),
        'maximumDecodedCompletionGapMs': round(max(sample['maximumDecodedCompletionGapMs'] for sample in samples), 3),
    }


def merge_samples(collected, window):
    if not isinstance(window, list) or not 3 <= len(window) <= 60:
        raise ValueError('No usable bounded metrics; verify the Debug viewer connected successfully')
    previous = None
    video_started = False
    startup_count = 0
    full_window = window
    for sample in window:
        if (not isinstance(sample, dict) or not set(sample) <= PERFORMANCE_FIELDS | OPTIONAL_FIELDS
                or not PERFORMANCE_FIELDS - {'screenHz'} <= set(sample)):
            raise ValueError('Unexpected performance report schema')
        if any(type(value) not in (int, float) or not 0 <= value < 2**64 or not math.isfinite(value)
               for key, value in sample.items() if key != 'metalRefreshTargets'):
            raise ValueError('Invalid numeric performance field')
        draw_mode = sample.get('metalDirectMainArrival', 0)
        if type(draw_mode) is not int or draw_mode not in (0, 1):
            raise ValueError('Invalid direct Metal draw mode')
        late_latch = sample.get('metalLateLatch', 0)
        if type(late_latch) is not int or late_latch not in (0, 1):
            raise ValueError('Invalid Metal late latch mode')
        deadline_fill = sample.get('metalDeadlineFill', 0)
        fill_submissions = sample.get('metalDeadlineFillSubmissions', 0)
        if (type(deadline_fill) is not int or deadline_fill not in (0, 1) or (deadline_fill and late_latch)
                or type(fill_submissions) is not int or not 0 <= fill_submissions <= (8192 if deadline_fill else 0)):
            raise ValueError('Invalid Metal drawable deadline-fill sample')
        stages = METAL_GPU_STAGE_FIELDS & sample.keys()
        if stages:
            count = sample.get('metalGPUTimingSamples')
            if (stages != METAL_GPU_STAGE_FIELDS or type(count) is not int or not 0 <= count <= 8192
                    or any(sample[key] > (10_000 if count else 0)
                           for key in METAL_GPU_STAGE_FIELDS - {'metalGPUTimingSamples'})):
                raise ValueError('Invalid matched Metal GPU timing sample')
        if 'metalRefreshTargets' in sample:
            target = sample['metalRefreshTargets']
            if (not isinstance(target, dict) or target.keys() != REFRESH_TARGET_COUNTS | REFRESH_TARGET_TIMES
                    or any(type(target[key]) is not int for key in REFRESH_TARGET_COUNTS)
                    or not 1 <= target['frames'] <= sample.get('metalGPUTimingSamples', 0)
                    or any(not 0 <= target[key] <= target['frames'] for key in REFRESH_TARGET_COUNTS - {'frames'})
                    or any(type(target[key]) not in (int, float) or not -1_000 <= target[key] <= 1_000
                           for key in REFRESH_TARGET_TIMES)):
                raise ValueError('Invalid Metal display-link timing sample')
        if 'peakGPUCommandsInFlight' in sample:
            peak = sample['peakGPUCommandsInFlight']
            limit = sample.get('gpuInflightLimit')
            if type(peak) is not int or type(limit) is not int or not 0 <= peak <= limit:
                raise ValueError('Invalid peak Metal command count')
        dimensions = (sample['width'], sample['height'])
        if any(type(sample[key]) is not int for key in ('width', 'height')):
            raise ValueError('Viewer has invalid video dimensions')
        if dimensions == (0, 0):
            # A renderer can publish its first timer sample before the first
            # decoded image. Discard only that validated leading warmup prefix.
            if (video_started or sample['elapsedSeconds'] > 5
                    or (collected and sample['elapsedSeconds'] >= collected[0]['elapsedSeconds'])
                    or not COMPLETION_FIELDS <= set(sample)
                    or any(sample[key] != 0 for key in ('decodedFPS', 'shownFPS', 'decodedCompletionFrames',
                                                       'decodedCompletionGaps', 'maximumDecodedCompletionGapMs'))
                    or sample.get('nv12DecodedFPS', 0) != 0):
                raise ValueError('Invalid pre-video startup sample')
            startup_count += 1
        elif any(value <= 0 for value in dimensions):
            raise ValueError('Viewer has no decoded video dimensions')
        else:
            video_started = True
        completion = set(sample) & COMPLETION_FIELDS
        if completion and (completion != COMPLETION_FIELDS
                           or any(type(sample[key]) is not int for key in COMPLETION_FIELDS
                                  if key != 'maximumDecodedCompletionGapMs')
                           or sample['decodedCompletionGaps'] > sample['decodedCompletionFrames']):
            raise ValueError('Invalid decoder completion cadence')
        opacity = set(sample) & OPACITY_FIELDS
        if opacity and (opacity != OPACITY_FIELDS
                        or any(type(sample[key]) is not int or sample[key] not in (0, 1) for key in opacity)):
            raise ValueError('Invalid viewer opacity configuration')
        if 'tcpAckStretchingDisabled' in sample and (type(sample['tcpAckStretchingDisabled']) is not int
                                                    or sample['tcpAckStretchingDisabled'] not in (0, 1)):
            raise ValueError('Invalid TCP ACK configuration')
        if 'directLANTrial' in sample and (type(sample['directLANTrial']) is not int
                                           or sample['directLANTrial'] not in (0, 1)):
            raise ValueError('Invalid direct LAN configuration')
        if 'transportKind' in sample and (type(sample['transportKind']) is not int
                                           or sample['transportKind'] not in (0, 1)):
            raise ValueError('Invalid video transport kind')
        if 'interactiveVideoRequested' in sample and (type(sample['interactiveVideoRequested']) is not int
                                                       or sample['interactiveVideoRequested'] not in (0, 1)):
            raise ValueError('Invalid interactive video request configuration')
        if 'videoPrefetchEnabled' in sample and (type(sample['videoPrefetchEnabled']) is not int
                                                 or sample['videoPrefetchEnabled'] not in (0, 1)):
            raise ValueError('Invalid video prefetch configuration')
        elapsed = sample['elapsedSeconds']
        if previous is not None and not 0.999 <= elapsed - previous <= MAX_SAMPLE_INTERVAL:
            raise ValueError('Missing or non-monotonic performance interval')
        previous = elapsed

    prefetch_modes = {sample.get('videoPrefetchEnabled') for sample in (*collected, *full_window)}
    if len(prefetch_modes) > 1:
        raise ValueError('Viewer video prefetch mode changed')
    origins = {sample.get('sessionStartUptime') for sample in (*collected, *full_window)}
    if len(origins) > 1:
        raise ValueError('Viewer performance session origin changed')
    if startup_count == len(window):
        raise ValueError('Viewer has no decoded video samples')
    if not collected and not 0.999 <= window[0]['elapsedSeconds'] <= MAX_SAMPLE_INTERVAL:
        raise ValueError('Missing first performance interval')
    window = window[startup_count:]
    if collected:
        newest = collected[-1]
        latest = newest['elapsedSeconds']
        if not any(s['elapsedSeconds'] == latest for s in window) or window[-1]['elapsedSeconds'] <= latest:
            raise ValueError('Viewer restarted, stopped sampling, or lost report overlap')
        existing = {s['elapsedSeconds']: s for s in collected}
        for sample in window:
            if sample['elapsedSeconds'] <= latest and existing.get(sample['elapsedSeconds']) != sample:
                raise ValueError('Viewer performance session changed')
        window = [s for s in window if s['elapsedSeconds'] > latest]

    reference = collected[0] if collected else window[0]
    geometry = (reference['width'], reference['height'])
    if any((s['width'], s['height']) != geometry for s in window):
        raise ValueError('Video geometry changed during measurement')
    if len({s['screenHz'] for s in (*collected, *full_window) if 'screenHz' in s}) > 1:
        raise ValueError('Display refresh rate changed during measurement')
    if len({(s['viewOpaque'], s['layerOpaque']) for s in (*collected, *full_window) if 'viewOpaque' in s}) > 1:
        raise ValueError('Viewer opacity configuration changed during measurement')
    if len({s['tcpAckStretchingDisabled'] for s in (*collected, *full_window) if 'tcpAckStretchingDisabled' in s}) > 1:
        raise ValueError('TCP ACK configuration changed during measurement')
    if len({s.get('directLANTrial', 0) for s in (*collected, *full_window)}) > 1:
        raise ValueError('Direct LAN configuration changed during measurement')
    if len({s.get('transportKind', 0) for s in (*collected, *full_window)}) > 1:
        raise ValueError('Video transport changed during measurement')
    if len({s.get('interactiveVideoRequested', 0) for s in (*collected, *full_window)}) > 1:
        raise ValueError('Interactive video request changed during measurement')
    if len(collected) + len(window) > 650:
        raise ValueError('Too many performance samples')
    collected.extend(window)
    return {'discardedStartupSamples': full_window[:startup_count]}


def is_number(value):
    return type(value) in (int, float) and 0 <= value < 2**64 and math.isfinite(value)


def is_count(value):
    return type(value) is int and 0 <= value < 2**64


def validate_host_timing(timing):
    if (not isinstance(timing, dict) or not set(timing) <= {'count', 'meanMilliseconds', 'maxMilliseconds'}
            or not is_count(timing.get('count'))):
        raise ValueError('Unexpected host timing schema')
    if timing['count'] == 0:
        if any(not is_number(value) or value != 0 for key, value in timing.items() if key != 'count'):
            raise ValueError('Invalid empty host timing')
    else:
        mean = timing.get('meanMilliseconds')
        maximum = timing.get('maxMilliseconds')
        if not is_number(mean) or not is_number(maximum) or mean > maximum + 1e-9:
            raise ValueError('Invalid host timing')


def validate_capture_diagnostics(capture, captured_frames):
    if (not isinstance(capture, dict) or set(capture) != CAPTURE_COUNTS | CAPTURE_INTERARRIVALS
            or any(not is_count(capture[key]) for key in CAPTURE_COUNTS)):
        raise ValueError('Unexpected host capture diagnostic schema')
    callbacks = capture['screenCallbacks']
    missing_image = capture['missingImage']
    complete = capture['complete']
    missing_display_time = capture['missingDisplayTime'] + capture['futureDisplayTime']
    if (sum(capture[key] for key in CAPTURE_STATUS_COUNTS) != callbacks
            or missing_image > callbacks
            or not max(0, complete - missing_image) <= captured_frames <= min(complete, callbacks - missing_image)
            or capture['invalidPTS'] + capture['nonmonotonicPTS'] > captured_frames
            or missing_display_time + capture['nonmonotonicDisplayTime'] > captured_frames):
        raise ValueError('Invalid host capture diagnostic counts')

    max_interarrivals = {
        'completeArrival': captured_frames,
        'displayTimeArrival': captured_frames - missing_display_time - capture['nonmonotonicDisplayTime'],
    }
    for field, ceiling in max_interarrivals.items():
        intervals = capture[field]
        if not isinstance(intervals, dict) or set(intervals) != {'count', 'gapsOver25Milliseconds', 'maxMilliseconds'}:
            raise ValueError('Unexpected host capture interarrival schema')
        count = intervals['count']
        gaps = intervals['gapsOver25Milliseconds']
        maximum = intervals['maxMilliseconds']
        if (not is_count(count) or not is_count(gaps) or not is_number(maximum)
                or not gaps <= count <= ceiling or (count == 0 and maximum != 0)
                or (maximum > 25) != (gaps > 0)):
            raise ValueError('Invalid host capture interarrival')


def validate_host_sample(sample):
    if (not isinstance(sample, dict) or not HOST_REQUIRED_FIELDS <= set(sample)
            or not set(sample) <= HOST_REQUIRED_FIELDS | HOST_OPTIONAL_FIELDS):
        raise ValueError('Unexpected host performance report schema')
    depth_fields = {'encoderDepth', 'peakPendingEncodes'} & set(sample)
    if depth_fields and (depth_fields != {'encoderDepth', 'peakPendingEncodes'}
                         or type(sample['encoderDepth']) is not int or sample['encoderDepth'] not in range(1, 7)
                         or type(sample['peakPendingEncodes']) is not int
                         or not 0 <= sample['peakPendingEncodes'] <= sample['encoderDepth']):
        raise ValueError('Invalid optional encoder-depth metrics')
    nested = HOST_TIMING_FIELDS | {'replacements', 'keyframes', 'captureDiagnostics'}
    if any(not is_number(value) for key, value in sample.items() if key not in nested):
        raise ValueError('Invalid numeric host performance field')
    if any(not is_count(sample[key]) for key in HOST_INTEGER_FIELDS | (set(sample) & {'outstandingVideoFrames'})):
        raise ValueError('Invalid host performance count')
    if sample['width'] <= 0 or sample['height'] <= 0 or not 0.999 <= sample['sampleSeconds'] <= MAX_SAMPLE_INTERVAL:
        raise ValueError('Invalid host geometry or sample interval')
    if 'captureDiagnostics' in sample:
        validate_capture_diagnostics(sample['captureDiagnostics'], sample['capturedFrames'])
    credits = sample.get('maximumVideoCredits')
    if credits is not None and (not is_count(credits)
                                or credits not in (range(2, 7) if depth_fields else (2, 3))
                                or sample.get('outstandingVideoFrames', 0) > credits):
        raise ValueError('Invalid host video credit limit')
    if depth_fields and (credits is None or sample['encoderDepth'] > credits):
        raise ValueError('Encoder depth exceeds confirmed video credits')
    keyframe_interval = sample.get('maximumKeyFrameIntervalSeconds')
    # 240 is the ordinary backstop; the others are Debug comparisons and earlier defaults.
    if keyframe_interval is not None and (not is_count(keyframe_interval) or keyframe_interval not in (0, 2, 10, 12, 30, 240)):
        raise ValueError('Invalid host maximum keyframe interval')

    if 'encoderRealTime' in sample and (not is_count(sample['encoderRealTime']) or sample['encoderRealTime'] not in (0, 1)):
        raise ValueError('Invalid host encoder real-time setting')

    replacements = sample['replacements']
    if (not isinstance(replacements, dict) or set(replacements) != HOST_REPLACEMENTS
            or any(not is_count(value) for value in replacements.values())
            or sum(replacements.values()) != sample['rawReplacements']):
        raise ValueError('Invalid host replacement counts')
    keyframes = sample['keyframes']
    if (not isinstance(keyframes, dict)
            or set(keyframes) != {'count', 'bytes', 'peakBytes', 'encode', 'captureToSend'}
            or any(not is_count(keyframes[key]) for key in ('count', 'bytes', 'peakBytes'))
            or keyframes['peakBytes'] > keyframes['bytes']):
        raise ValueError('Invalid host keyframe sample')
    for timing in [sample[key] for key in HOST_TIMING_FIELDS] + [keyframes['encode'], keyframes['captureToSend']]:
        validate_host_timing(timing)
    ack_count = sample['decodedACKValidation']['count']
    ack_mean = sample.get('meanDecodedACKMilliseconds')
    ack_max = sample.get('maxDecodedACKMilliseconds')
    if (ack_count > 0 and (ack_mean is None or ack_max is None or ack_mean > ack_max + 1e-9)
            or ack_count == 0 and (ack_mean is not None or ack_max is not None)):
        raise ValueError('Invalid host ACK timing')
    duration = sample['sampleSeconds']
    if not all(math.isclose(sample[key], value, rel_tol=1e-9, abs_tol=1e-9)
               for key, value in (('captureFPS', sample['capturedFrames'] / duration),
                                  ('sentFPS', sample['locallySentFrames'] / duration),
                                  ('sentMegabitsPerSecond', sample['locallySentBytes'] * 8 / duration / 1_000_000))):
        raise ValueError('Host rates do not match the sample counts')


ADAPTIVE_BITRATES = frozenset({12_000_000, 9_000_000, 6_000_000, 4_000_000})


def merge_host_samples(collected, window, *, adaptive_bitrate=False):
    if not isinstance(window, list) or not 3 <= len(window) <= 60:
        raise ValueError('No usable bounded host performance report')
    previous = None
    for sample in window:
        validate_host_sample(sample)
        if adaptive_bitrate and (sample['encoderFPSHint'] != 60 or sample['targetBitrate'] not in ADAPTIVE_BITRATES):
            raise ValueError('Adaptive bitrate measurement requires a 60 fps encoder hint and supported target tiers')
        if previous is not None:
            elapsed = sample['elapsedSeconds'] - previous['elapsedSeconds']
            sent = sample['totalSentFrames'] - previous['totalSentFrames']
            if (not 0.999 <= elapsed <= MAX_SAMPLE_INTERVAL
                    or not math.isclose(elapsed, sample['sampleSeconds'], rel_tol=0, abs_tol=1e-6)
                    or sent != sample['locallySentFrames']):
                raise ValueError('Missing or non-monotonic host performance interval')
        previous = sample

    if not collected:
        first = window[0]
        if (not math.isclose(first['elapsedSeconds'], first['sampleSeconds'], rel_tol=0, abs_tol=1e-6)
                or first['totalSentFrames'] != first['locallySentFrames']):
            raise ValueError('Missing first host performance interval')
    else:
        latest = collected[-1]['elapsedSeconds']
        if not any(sample['elapsedSeconds'] == latest for sample in window) or window[-1]['elapsedSeconds'] <= latest:
            raise ValueError('Host restarted, stopped sampling, or lost report overlap')
        existing = {sample['elapsedSeconds']: sample for sample in collected}
        for sample in window:
            if sample['elapsedSeconds'] <= latest and existing.get(sample['elapsedSeconds']) != sample:
                raise ValueError('Host performance session changed')
        window = [sample for sample in window if sample['elapsedSeconds'] > latest]

    reference = collected[0] if collected else window[0]
    settings = ('width', 'height', 'configuredCaptureIntervalSeconds', 'encoderFPSHint',
                'maximumVideoCredits', 'maximumKeyFrameIntervalSeconds', 'encoderRealTime')
    if not adaptive_bitrate:
        settings += ('targetBitrate',)
    if any(any(sample.get(key) != reference.get(key) for key in settings) for sample in window):
        raise ValueError('Host geometry or stream settings changed during measurement')
    if len(collected) + len(window) > 650:
        raise ValueError('Too many host performance samples')
    collected.extend(window)


def summarize_host(host_samples, viewer_samples, *, adaptive_bitrate=False):
    # Both devices use local elapsed clocks. Compare coverage with tolerance for session setup
    # and report copies, without comparing independent clock origins for latency.
    measured = [sample for sample in host_samples if sample['elapsedSeconds'] - sample['sampleSeconds'] >= 5]
    if not measured or abs(host_samples[-1]['elapsedSeconds'] - viewer_samples[-1]['elapsedSeconds']) > 5:
        raise ValueError('Host report does not cover the viewer trial')
    if any(measured[0][key] != viewer_samples[-1][key] for key in ('width', 'height')):
        raise ValueError('Host stream geometry does not match the viewer')
    duration = sum(sample['sampleSeconds'] for sample in measured)
    viewer_duration = viewer_samples[-1]['elapsedSeconds'] - next(
        sample['elapsedSeconds'] for sample in viewer_samples if sample['elapsedSeconds'] >= 5
    )
    if duration < viewer_duration - 5:
        raise ValueError('Insufficient host performance coverage')

    captured = sum(sample['capturedFrames'] for sample in measured)
    sent = sum(sample['locallySentFrames'] for sample in measured)
    sent_bytes = sum(sample['locallySentBytes'] for sample in measured)
    ack_samples = [sample for sample in measured if sample['decodedACKValidation']['count'] > 0]
    ack_count = sum(sample['decodedACKValidation']['count'] for sample in ack_samples)
    summary = {
        'samples': len(measured),
        'measuredSeconds': round(duration, 3),
        'width': measured[0]['width'],
        'height': measured[0]['height'],
        'configuredCaptureIntervalSeconds': measured[0]['configuredCaptureIntervalSeconds'],
        'encoderFPSHint': measured[0]['encoderFPSHint'],
        'capturedFrames': captured,
        'locallySentFrames': sent,
        'locallySentBytes': sent_bytes,
        'captureFPS': round(captured / duration, 3),
        'sentFPS': round(sent / duration, 3),
        'sentMegabitsPerSecond': round(sent_bytes * 8 / duration / 1_000_000, 3),
        'rawReplacements': sum(sample['rawReplacements'] for sample in measured),
        'replacementReasons': {key: sum(sample['replacements'][key] for sample in measured)
                               for key in sorted(HOST_REPLACEMENTS)},
        'keyframes': {
            'count': sum(sample['keyframes']['count'] for sample in measured),
            'bytes': sum(sample['keyframes']['bytes'] for sample in measured),
            'peakBytes': max(sample['keyframes']['peakBytes'] for sample in measured),
        },
        'decodedACKCount': ack_count,
        'meanDecodedACKMilliseconds': round(sum(sample['meanDecodedACKMilliseconds'] *
                                                 sample['decodedACKValidation']['count'] for sample in ack_samples)
                                            / ack_count, 3) if ack_count else None,
        'maxDecodedACKMilliseconds': round(max(sample['maxDecodedACKMilliseconds'] for sample in ack_samples), 3)
        if ack_count else None,
    }
    if adaptive_bitrate:
        targets = []
        for sample in host_samples:
            target = sample['targetBitrate']
            if not targets or targets[-1]['targetBitrate'] != target:
                targets.append({'firstObservedElapsedSeconds': sample['elapsedSeconds'], 'targetBitrate': target})
        summary['adaptiveBitrate'] = {
            'sampledTargetRuns': targets,
            'sampledTransitionCount': len(targets) - 1,
            'limits': 'Host report samples include startup. Changes between samples may be missed.',
        }
    else:
        summary['targetBitrate'] = measured[0]['targetBitrate']
    for setting in ('maximumVideoCredits', 'maximumKeyFrameIntervalSeconds', 'encoderRealTime'):
        if setting in measured[0]:
            summary[setting] = measured[0][setting]
    if all('captureDiagnostics' in sample for sample in measured):
        diagnostics = [sample['captureDiagnostics'] for sample in measured]
        capture = {field: sum(sample[field] for sample in diagnostics) for field in sorted(CAPTURE_COUNTS)}
        for field in sorted(CAPTURE_INTERARRIVALS):
            capture[field] = {
                'count': sum(sample[field]['count'] for sample in diagnostics),
                'gapsOver25Milliseconds': sum(sample[field]['gapsOver25Milliseconds'] for sample in diagnostics),
                'maxMilliseconds': max(sample[field]['maxMilliseconds'] for sample in diagnostics),
            }
        summary['captureDiagnostics'] = capture
    local_send_maxima = [sample['maximumLocalSendMilliseconds'] for sample in measured
                        if 'maximumLocalSendMilliseconds' in sample]
    if local_send_maxima:
        summary['maximumLocalSendMilliseconds'] = round(max(local_send_maxima), 3)
    return summary


def viewer_frame_summary(measured):
    fields = (('shownFPS', 'meanPresentationMs', 'shownFrames', 'frameWeightedMeanPresentationMs'),
              ('decodedFPS', 'meanDecodeMs', 'decodedFrames', 'frameWeightedMeanDecodeMs'))
    summary = {}
    for rate, timing, frame_field, timing_field in fields:
        counts = [round(sample[rate] * interval) for sample, interval in measured]
        frames = sum(counts)
        summary[frame_field] = frames
        summary[timing_field] = round(sum(sample[timing] * count for (sample, _), count in zip(measured, counts))
                                      / frames, 3) if frames else None
    return summary


def copy_report(device, folder, name):
    path = folder / name
    path.unlink(missing_ok=True)
    subprocess.run(['xcrun', 'devicectl', 'device', 'copy', 'from', '--device', device,
                    '--domain-type', 'appDataContainer', '--domain-identifier', 'com.eightremote.viewer',
                    '--source', f'Library/Caches/8Remote/{name}', '--destination', str(path)],
                   check=True, timeout=8)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument('--saved-host')
    target.add_argument('--host-address')
    parser.add_argument('--host-port', type=int, default=48732)
    parser.add_argument('--host-report', type=Path, help='Collect a rolling numeric Debug host report from this path')
    parser.add_argument('--drawables', type=int, choices=(2, 3), required=True)
    parser.add_argument('--metal-display-link', action='store_true')
    parser.add_argument('--nv12', action='store_true', help='Opt into native SDR NV12 decode and Metal conversion')
    parser.add_argument('--skip-pending-redraw', action='store_true')
    parser.add_argument('--draw-on-arrival', action='store_true')
    parser.add_argument('--gpu-inflight', type=int, choices=(1, 2), default=1)
    parser.add_argument('--background-render', action='store_true')
    parser.add_argument('--opaque-render', action='store_true', help='Request opaque UIKit and Metal rendering')
    parser.add_argument('--seconds', type=int, default=35)
    args = parser.parse_args()
    if not 10 <= args.seconds <= 600:
        parser.error('--seconds must be between 10 and 600')
    if not 1 <= args.host_port <= 65535:
        parser.error('--host-port must be between 1 and 65535')
    if args.background_render and not args.draw_on_arrival:
        parser.error('--background-render requires --draw-on-arrival')
    if args.metal_display_link and args.draw_on_arrival:
        parser.error('--metal-display-link cannot be combined with --draw-on-arrival')
    if not (args.saved_host or args.host_address):
        parser.error('Specify a nonempty saved host name or host address')
    root = Path(__file__).resolve().parents[1]
    runs = root / '.build/profiles'
    runs.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=f'metrics-{args.drawables}.', dir=runs))
    environment = {'EIGHTREMOTE_DIAGNOSTICS': '1', 'EIGHTREMOTE_DRAWABLE_COUNT': str(args.drawables),
                   'EIGHTREMOTE_NV12_DECODE': '1' if args.nv12 else '0',
                   'EIGHTREMOTE_DRAW_ON_ARRIVAL': '1' if args.draw_on_arrival else '0',
                   'EIGHTREMOTE_BACKGROUND_RENDER': '1' if args.background_render else '0',
                   'EIGHTREMOTE_OPAQUE_RENDER': '1' if args.opaque_render else '0',
                   'EIGHTREMOTE_GPU_INFLIGHT': str(args.gpu_inflight)}
    if args.metal_display_link:
        environment['EIGHTREMOTE_METAL_DISPLAY_LINK'] = '1'
    if args.skip_pending_redraw:
        environment['EIGHTREMOTE_SKIP_PENDING_REDRAW'] = '1'
    if args.draw_on_arrival:
        environment['EIGHTREMOTE_DRAW_ON_ARRIVAL'] = '1'
    if args.background_render:
        environment['EIGHTREMOTE_BACKGROUND_RENDER'] = '1'
    if args.saved_host:
        environment['EIGHTREMOTE_TEST_SAVED_HOST'] = args.saved_host
    else:
        environment.update(EIGHTREMOTE_TEST_HOST_ADDRESS=args.host_address,
                           EIGHTREMOTE_TEST_HOST_PORT=str(args.host_port))
    try:
        subprocess.run(['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', args.device,
                        '--terminate-existing', '--environment-variables', json.dumps(environment),
                        'com.eightremote.viewer'], check=True, timeout=45,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (subprocess.SubprocessError, OSError):
        raise SystemExit('Could not launch the Debug viewer') from None

    print(f'Measuring for {args.seconds} seconds; {args.drawables} drawable buffers.', flush=True)
    samples = []
    host_samples = []
    started = time.monotonic()
    next_poll = min(10, args.seconds)
    first_poll = None
    first_host_poll = None
    while True:
        time.sleep(max(0, started + next_poll - time.monotonic()))
        before_copy = time.monotonic()
        try:
            window = read_report(copy_report(args.device, folder, 'performance.json'))
            progress = read_report(copy_report(args.device, folder, 'connection.json'))
            validate_progress(progress)
            merge_samples(samples, window)
        except (subprocess.SubprocessError, OSError):
            raise SystemExit('Could not read Viewer diagnostic reports') from None

        after_copy = time.monotonic()
        if first_poll is None:
            first_poll = (before_copy, samples[-1]['elapsedSeconds'])
            if samples[-1]['elapsedSeconds'] > after_copy - started + 3:
                raise ValueError('Performance report predates this launch')
        else:
            earlier_wall, earlier_elapsed = first_poll
            if samples[-1]['elapsedSeconds'] - earlier_elapsed < before_copy - earlier_wall - 5:
                raise ValueError('Viewer performance report stopped tracking the trial')
        if args.host_report is not None:
            try:
                merge_host_samples(host_samples, read_report(args.host_report))
            except OSError:
                raise SystemExit('Could not read Host diagnostic report') from None
            host_poll = time.monotonic()
            host_elapsed = host_samples[-1]['elapsedSeconds']
            if first_host_poll is None:
                first_host_poll = (host_poll, host_elapsed)
                if host_elapsed > host_poll - started + 3:
                    raise ValueError('Host performance report predates this trial')
            else:
                earlier_wall, earlier_elapsed = first_host_poll
                if host_elapsed - earlier_elapsed < host_poll - earlier_wall - 5:
                    raise ValueError('Host performance report stopped tracking the trial')
        if next_poll >= args.seconds:
            break
        if after_copy - started >= args.seconds:
            next_poll = args.seconds
        else:
            next_poll = min(next_poll + 20, args.seconds)
            if args.seconds - next_poll < 5:
                next_poll = args.seconds

    (folder / 'performance.json').write_text(json.dumps(samples, indent=2) + '\n')
    measured = []
    for previous, sample in zip(samples, samples[1:]):
        interval = sample['elapsedSeconds'] - previous['elapsedSeconds']
        if interval <= 0:
            raise ValueError('Non-monotonic performance samples')
        if previous['elapsedSeconds'] >= 5:
            measured.append((sample, interval))
    if not measured:
        raise ValueError('Insufficient samples after warmup')
    duration = sum(dt for _, dt in measured)
    averages = {key: round(sum(s[key] * dt for s, dt in measured) / duration, 3)
                for key in ('shownFPS', 'decodedFPS', 'videoMbps', 'meanDecodeMs', 'meanPresentationMs')}
    summary = {'drawables': args.drawables, 'metalDisplayLink': args.metal_display_link, 'nv12Requested': args.nv12,
               'skipPendingRedraw': args.skip_pending_redraw,
               'drawOnArrival': args.draw_on_arrival,
               'gpuInflightRequested': args.gpu_inflight,
               'backgroundRender': args.background_render,
               'opaqueRenderRequested': args.opaque_render,
               'samples': len(measured), 'measuredSeconds': round(duration, 3),
               'width': measured[-1][0]['width'], 'height': measured[-1][0]['height'],
               'averages': averages,
               'shownSampleMin': round(min(s['shownFPS'] for s, _ in measured), 3),
               'shownSampleMedian': round(statistics.median(s['shownFPS'] for s, _ in measured), 3),
               'shownSampleMax': round(max(s['shownFPS'] for s, _ in measured), 3),
               'maximumPresentationMs': round(max(s['maximumPresentationMs'] for s, _ in measured), 3),
               'presentationGapsOver25ms': sum(s['presentationGaps'] for s, _ in measured),
               'limits': 'Complete sampled intervals after warmup; partial wall-clock boundaries excluded. '
                         'Unique video FPS and local presentation age; no touch-to-screen latency measurement.'}
    summary.update(viewer_frame_summary(measured))
    summary["decoderCompletionCadence"] = decoder_completion_summary([s for s, _ in measured])
    if args.host_report is not None:
        summary['host'] = summarize_host(host_samples, samples)
        (folder / 'host-performance.json').write_text(json.dumps(host_samples, indent=2) + '\n')
    for key in ('mtkDrawCallsPerSecond', 'metalDisplayLinkDrawCallsPerSecond', 'arrivalDrawCallsPerSecond',
                'backgroundDrawCallsPerSecond', 'nv12DecodedFPS',
                'meanDrawableAcquisitionMs', 'meanFrameSelectionAgeMs', 'meanPresentRequestToDisplayMs'):
        if all(key in s for s, _ in measured):
            summary[key] = round(sum(s[key] * dt for s, dt in measured) / duration, 3)
    for key in ('gpuBusySkips', 'identicalPresentedSkips', 'decodedTextureGaps',
                'duplicatePendingSubmissions', 'pendingRedrawSkips', 'outOfOrderPresentationCallbacks'):
        if all(key in s for s, _ in measured):
            summary[key] = sum(s[key] for s, _ in measured)
    for key in ('maximumDecodedTextureGapMs', 'thermalState', 'lowPowerMode',
                'maximumDrawableAcquisitionMs', 'maximumPresentRequestToDisplayMs'):
        if all(key in s for s, _ in measured):
            summary[key] = round(max(s[key] for s, _ in measured), 3)
    format_fields = ('pixelFormat', 'chromaLocation', 'chromaLocationSource', 'colorPrimaries', 'transferFunction', 'matrix',
                     'formatColorPrimaries', 'formatTransferFunction', 'formatMatrix')
    summary['decoderFormats'] = {key: sorted({s[key] for s, _ in measured if key in s})
                                 for key in format_fields if any(key in s for s, _ in measured)}
    summary['renderConfiguration'] = {key: sorted({s[key] for s, _ in measured if key in s})
                                      for key in ('presentsWithTransaction', 'framebufferOnly', 'maximumDrawableCount',
                                                  'gpuInflightLimit', 'viewOpaque', 'layerOpaque')}
    (folder / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary, indent=2))
    print(f'Report: {folder}')


if __name__ == '__main__':
    try:
        main()
    except ValueError as error:
        raise SystemExit(str(error)) from None

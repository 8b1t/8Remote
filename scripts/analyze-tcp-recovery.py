#!/usr/bin/env python3
"""Analyze same-iPad-clock TCP typing recovery; unknown coverage stays unknown."""
import argparse
import json
import runpy
from pathlib import Path

HERE = Path(__file__).resolve().parent
BASE = runpy.run_path(str(HERE / 'analyze-live-typing.py'))
require, read, distribution = (BASE[k] for k in ('require', 'read', 'distribution'))


def cohort(enqueues, edges, start, end):
    """Half-open stall admissions; endpoint is observed AV displayed buffer."""
    admitted = [e for e in enqueues if start <= e['enqueueNs'] < end]
    by_id = {e['ordinal']: e for e in edges}
    covered = [by_id[e['ordinal']] for e in admitted if e['ordinal'] in by_id]
    after = [e for e in covered if e['observedNs'] >= end]
    already = [e for e in covered if e['observedNs'] < end]
    complete = bool(admitted) and len(covered) == len(admitted)
    latest = by_id.get(admitted[-1]['ordinal']) if admitted else None
    post = next((e for e in enqueues if e['enqueueNs'] >= end), None)
    post_shown = by_id.get(post['ordinal']) if post else None
    first = min(after, key=lambda e: (e['observedNs'], e['ordinal']), default=None)
    return {'admittedDuringStall': len(admitted), 'shown': len(covered),
            'unknown': len(admitted) - len(covered), 'shownBeforeStallEnd': len(already),
            'coverage': 'complete' if complete else 'partial' if covered else 'none',
            'inputAdmissionToShownMs': distribution([(e['observedNs'] - e['enqueueNs']) / 1e6 for e in covered]),
            'endToFirstShownMs': (first['observedNs'] - end) / 1e6 if first else None,
            'endToLatestDuringHoldShownMs': (latest['observedNs']-end)/1e6 if latest and latest['observedNs'] >= end else None,
            'latestDuringHoldOrdinal': admitted[-1]['ordinal'] if admitted else None,
            'firstPostReleaseOrdinal': post['ordinal'] if post else None,
            'firstPostReleaseInputToShownMs': (post_shown['observedNs']-post['enqueueNs'])/1e6 if post_shown else None,
            'firstShownOrdinal': first['ordinal'] if first else None,
            'firstShownCoveringOrdinal': first['coveringOrdinal'] if first else None,
            'eligibleForPairedComparison': complete and not already and first is not None,
            'postEndAuthorshipProven': False,
            'authorshipLimit': 'An edit admitted during the hold can be authored and buffered before release. Display marker has no source-frame identity; later observation proves visibility, not later capture/authorship.'}


def regular_latency(enqueues, edges, holds):
    by_id = {e['ordinal']:e for e in edges}
    windows = [(start,end+250_000_000) for start,end in holds]
    values, excluded, unknown = [], 0, 0
    for admission in enqueues:
        edge = by_id.get(admission['ordinal'])
        if edge is None:
            unknown += 1
        elif any(admission['enqueueNs'] <= end and edge['observedNs'] >= start for start,end in windows):
            excluded += 1
        else:
            values.append((edge['observedNs']-admission['enqueueNs'])/1e6)
    return {'admitted':len(enqueues),'coveredRegular':len(values),'excludedHoldAnd250msTail':excluded,
            'unknownShownCoverage':unknown,'latencyMs':distribution(values),
            'coverage':'complete' if unknown == 0 else 'partial',
            'rule':'Exclude any admission-to-first-shown interval intersecting a hold or its first 250ms after release.'}


def analyze(folder, width, height, port, threshold):
    t = read(folder, 'typing-benchmark.json', 256 * 1024)
    fixture = read(folder, 'fixture.json', 256 * 1024)
    require(t.get('version') == 1 and t.get('runID') == fixture.get('runID'), 'Typing fixture identity differs')
    enqueues = t.get('enqueues')
    require(isinstance(enqueues, list) and len(enqueues) == t.get('admitted') == 96,
            'Expected 96 retained admissions')
    require(all(e.get('ordinal') == i and type(e.get('enqueueNs')) is int and e['enqueueNs'] > 0
                and (i == 1 or e['enqueueNs'] >= enqueues[i-2]['enqueueNs']) for i, e in enumerate(enqueues, 1)), 'Invalid admissions')
    display = BASE['displayed_buffer_detail'](t)
    require(display['available'], 'No displayed-buffer evidence')
    delivery = BASE['input_delivery'](folder, fixture)
    require(fixture.get('eventsChangingText') == fixture.get('remainingCharacterCount') == 96
            and fixture.get('orderErrors') == 0, 'Fixture text delivery incomplete')
    perf = read(folder, 'performance.json')
    common = runpy.run_path(str(HERE / 'measure-viewer.py'))
    BASE['validate_startup_performance'](folder, perf, common)
    require(all(p.get('transportKind') == 0 and p.get('directLANTrial') == 1
                and p.get('width') == width and p.get('height') == height for p in perf), 'TCP LAN dimensions differ')
    gaps = read(folder, 'decode-gaps.json')
    validator = runpy.run_path(str(HERE / 'measure-av-viewer.py'))
    validator['validate_decode_gaps'](gaps, perf[-1]['elapsedSeconds'], maximum_frames=2048)
    require(all(p['sessionStartUptime'] == gaps['sessionStartUptime'] for p in perf), 'Session clocks differ')
    require(delivery.get('available') and delivery.get('firstIncompleteStage') is None
            and delivery.get('hostOmittedRows', 0) == 0 and delivery.get('applicationOmittedArrivals', 0) == 0
            and delivery.get('applicationDownUpOrder') is True
            and all(name in delivery.get('stages', {}) for name in ('hostValidated','hostExecuted','hostPostToPidCalled','fixtureApplicationArrival','fixtureTextResponder')), 'Input delivery evidence incomplete')
    edges = t.get('displayEdges', [])
    pauses = t.get('tcpRecoveryPauses', [])
    require(isinstance(pauses, list) and len(pauses) <= 32, 'Invalid controlled pause bound')
    controlled = []
    require(len(pauses) <= 5 and len({r.get('ordinal') for r in pauses}) == len(pauses), 'Duplicate or excessive pauses')
    previous = 0
    holds = []
    for i, pause in enumerate(pauses):
        start, end = pause.get('startNs'), pause.get('endNs')
        anchor = pause.get('ordinal')
        require(type(anchor) is int and anchor in (16,32,48,64,80), 'Invalid pause anchor')
        if pause.get('complete') is not True or end is None:
            controlled.append({'anchor': anchor, 'kind': pause.get('kind'), 'coverage': 'unknown',
                               'eligibleForPairedComparison': False, 'endToFirstShownMs': None})
            continue
        require(type(start) is int and type(end) is int and previous <= start < end
                and pause.get('complete') is True and pause.get('kind') in ('receiver-hold', 'network-hold'), 'Invalid controlled pause')
        previous = end
        holds.append((start,end))
        controlled.append(dict(anchor=anchor, kind=pause['kind'], durationMs=(end-start)/1e6,
                               **cohort(enqueues, edges, start, end)))
    present_anchors = {p['anchor'] for p in controlled}
    for anchor in (16,32,48,64,80):
        if anchor not in present_anchors:
            controlled.append({'anchor':anchor,'kind':'receiver-hold','coverage':'missing',
                               'eligibleForPairedComparison':False,'endToFirstShownMs':None})
    controlled.sort(key=lambda p:p['anchor'])
    natural = []
    uninduced = []
    for frame in gaps['frames']:
        end = round((gaps['sessionStartUptime'] + frame['completedElapsedSeconds']) * 1e9)
        start = end - round(frame['gapMs'] * 1e6)
        if not any(start < hold_end and end > hold_start for hold_start,hold_end in holds):
            uninduced.append(frame)
            if frame['gapMs'] >= threshold:
                natural.append(dict(gapMs=frame['gapMs'], **cohort(enqueues, edges, start, end)))
    intervals = [(b, b['elapsedSeconds']-a['elapsedSeconds']) for a,b in zip(perf, perf[1:]) if a['elapsedSeconds'] >= 5]
    seconds = sum(dt for _,dt in intervals)
    measured_gaps = [f for f in gaps['frames'] if any(b['elapsedSeconds']-dt < f['completedElapsedSeconds'] <= b['elapsedSeconds'] for b,dt in intervals)]
    policy = read(folder, 'tcp-fast-recovery.json', 2*1024*1024) if (folder/'tcp-fast-recovery.json').exists() else None
    require(policy is not None and type(policy.get('enabled')) is bool, 'Missing or invalid host recovery mode')
    require(policy.get('benchmarkRunID') == str(t['runID']) and policy.get('omitted') == 0, 'Host policy identity/retention mismatch')
    start_host, snapshot_host = policy.get('startUptimeNs'), policy.get('snapshotUptimeNs')
    require(type(start_host) is int and type(snapshot_host) is int and 0 < start_host <= snapshot_host, 'Host policy timeline invalid')
    host_edges = fixture.get('edges', [])
    require(host_edges and all(start_host <= e['receivedNs'] <= snapshot_host for e in host_edges), 'Host policy does not span typing')
    events = policy.get('events')
    require(isinstance(events,list) and len(events) <= 1024 and all(type(e.get('uptimeNs')) is int and start_host <= e['uptimeNs'] <= snapshot_host for e in events), 'Host event timeline invalid')
    first_submit = next((e for e in events if e.get('kind') == 3), None)
    return {'hostFastRecoveryEnabled': policy['enabled'] if policy else None, 'status': 'included', 'runID': t['runID'], 'dimensions': [width,height],
            'tcpRecoveryNatural': t.get('tcpRecoveryNatural', False),
            'expectedControlledAnchorsPresent': None if t.get('tcpRecoveryNatural') is True else present_anchors == {16,32,48,64,80},
            'firstAffectedEncoderSubmission': {'available': first_submit is not None, 'timestampUs': first_submit.get('timestampUs') if first_submit else None, 'displayAttribution': 'unknown: displayed marker has no source-frame identity'},
            'flow': BASE['flow_proof'](folder, 'tcp', port), 'displayedBuffer': display,
            'inputDelivery': delivery, 'controlledPauses': controlled,
            'regularKeyAdmissionToShown':regular_latency(enqueues,edges,holds),
            'postWarmupGapsOver25Ms': {'count':sum(p['decodedCompletionGaps'] for p,_ in intervals),
                'measuredSeconds':seconds,
                'perMinute':sum(p['decodedCompletionGaps'] for p,_ in intervals)*60/seconds if seconds else None,
                'retainedGapDurationMs':sum(f['gapMs'] for f in measured_gaps),
                'retainedCount':len(measured_gaps),
                'durationComplete':gaps['omittedGaps'] == 0 and len(measured_gaps) == sum(p['decodedCompletionGaps'] for p,_ in intervals),
                'scope':'Completion endpoints inside the same post-warmup sample intervals as count; durations include the full gap.'},
            'uninducedGapsOver25Ms': {'retainedCount':len(uninduced), 'exactCount':len(uninduced) if gaps['omittedGaps'] == 0 else None, 'omittedTail':gaps['omittedGaps']},
            'naturalDecodeCompletionGaps': natural, 'omittedDecodeGaps': gaps['omittedGaps'],
            'decodedFPS': sum(p['decodedCompletionFrames'] for p,_ in intervals)/seconds if seconds else None,
            'maximumCompletionGapMs': max((p['maximumDecodedCompletionGapMs'] for p,_ in intervals), default=None)}


def paired_anchors(trials):
    pairs = []
    if len(trials) == 2 and all(t['status'] == 'included' for t in trials):
        left, right = trials
        anchors = {row['anchor']: row for row in right['controlledPauses']}
        for x in left['controlledPauses']:
            y = anchors.get(x['anchor'])
            if y is None:
                pairs.append({'anchor': x['anchor'], 'eligible': False, 'secondMinusFirstEndToShownMs': None})
                continue
            eligible = ((left['hostFastRecoveryEnabled'] is False and right['hostFastRecoveryEnabled'] is True
                        or left['hostFastRecoveryEnabled'] is True and right['hostFastRecoveryEnabled'] is False) and x['eligibleForPairedComparison'] and y['eligibleForPairedComparison'] and x['kind'] == y['kind']
                        and abs(x.get('durationMs',0)-180) <= 25 and abs(y.get('durationMs',0)-180) <= 25
                        and abs(x.get('durationMs',0)-y.get('durationMs',0)) <= 25)
            pairs.append({'anchor': x['anchor'], 'eligible': eligible,
                          'holdDurationDifferenceMs': y.get('durationMs', 0)-x.get('durationMs', 0),
                          'secondMinusFirstEndToShownMs': y['endToFirstShownMs']-x['endToFirstShownMs'] if eligible else None})
    return pairs


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--trial', action='append', required=True, help='LABEL=FOLDER')
    p.add_argument('--width', type=int, default=1662)
    p.add_argument('--height', type=int, default=1080)
    p.add_argument('--port', type=int, default=48732)
    p.add_argument('--stall-threshold-ms', type=float, default=100)
    p.add_argument('--output', type=Path)
    a = p.parse_args()
    trials = []
    for item in a.trial:
        label, sep, path = item.partition('=')
        require(sep and label and path, 'Trial requires LABEL=FOLDER')
        try:
            result = analyze(Path(path), a.width, a.height, a.port, a.stall_threshold_ms)
        except (ValueError, OSError, KeyError, TypeError) as error:
            result = {'status':'excluded', 'reason': str(error) if type(error) is ValueError else type(error).__name__}
        trials.append(dict(label=label, **result))
    pairs = paired_anchors(trials)
    report = {'version':1, 'trials':trials, 'pairedAnchors':pairs, 'limits':[
        'Shown means the first polling observation of a distinct AV displayed buffer containing the cumulative text marker; excludes panel scanout and physical input acquisition.',
        'All admission, hold and shown intervals use iPad monotonic time. Mac source timestamps are never subtracted from iPad timestamps.',
        'Natural decode gaps are completion intervals, not known network stalls or independent holds. Their end already includes first recovered decode.',
        'Pair eligibility requires complete displayed coverage of both during-hold cohorts. Sequential Wi-Fi comparisons do not isolate causality; empty and partial cohorts are not zero-latency recoveries.']}
    rendered = json.dumps(report, indent=2, allow_nan=False)+'\n'
    if a.output:
        a.output.write_text(rendered)
    print(rendered,end='')


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Summarize viewer-attributed drawable swaps, not unique decoded video frames."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET


def read_table(trace, schema):
    output = trace.with_name(trace.stem + '-' + schema + '.xml')
    # A failed Xcode export can leave truncated XML. Preserve the previous export.
    with tempfile.TemporaryDirectory(prefix='trace-export-', dir=output.parent) as scratch:
        pending = Path(scratch) / 'table.xml'
        command = ['xcrun', 'xctrace', 'export', '--input', str(trace.resolve()),
                   '--xpath', f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]',
                   '--output', str(pending.resolve())]
        # This Xcode sometimes crashes while exporting an otherwise readable trace.
        # Retry only those tool crashes, never permission or schema failures.
        for attempt in range(3):
            exported = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if exported.returncode == 0:
                break
            if exported.returncode not in (-signal.SIGABRT, -signal.SIGSEGV) or attempt == 2:
                raise RuntimeError(f'xctrace export failed for {schema}: {exported.returncode}\n{exported.stderr}')
            pending.unlink(missing_ok=True)
            time.sleep(1)
        root = ET.parse(pending).getroot()
        pending.replace(output)
    definitions = {e.attrib['id']: e for e in root.iter() if 'id' in e.attrib}

    def resolve(e):
        while 'ref' in e.attrib:
            e = definitions[e.attrib['ref']]
        return e

    columns = [c.findtext('mnemonic') for c in root.findall('.//schema/col')]
    if not columns:
        raise ValueError(f'Trace has no {schema} schema')
    return [{name: resolve(value) for name, value in zip(columns, row)}
            for row in root.findall('.//row')]


def value(e):
    return int(e.text)


def percentiles(values):
    ordered = sorted(values)
    if not ordered:
        return None
    return {name: round(ordered[round((len(ordered) - 1) * q)], 3)
            for name, q in [('p50', .50), ('p95', .95), ('p99', .99), ('max', 1)]}


def unique_mapping(pairs):
    result = {}
    for key, mapped in pairs:
        if key in result and result[key] != mapped:
            raise ValueError('Ambiguous trace join key; refusing a misleading latency report')
        result[key] = mapped
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('trace', type=Path)
    args = parser.parse_args()
    submissions = read_table(args.trace, 'metal-application-command-buffer-submissions')
    processes = {r['process'].attrib.get('fmt', '') for r in submissions
                 if r['process'].attrib.get('fmt', '').startswith('EightRemoteViewer (')}
    if len(processes) != 1:
        raise ValueError('Expected exactly one EightRemoteViewer process in this recording')
    process = processes.pop()
    commands = unique_mapping((value(r['frame-number']), value(r['cmdbuffer-id'])) for r in submissions
                              if r['process'].attrib.get('fmt') == process)
    requests = unique_mapping(((value(r['cmdbuffer-id']), value(r['surface-id'])), value(r['timestamp']))
                              for r in read_table(args.trace, 'ca-client-present-request')
                              if r['process'].attrib.get('fmt') == process)
    pattern = re.compile(re.escape(process) + r'\s*:Frame\s+([\d,]+)\s*:Surface\s+([\d,]+)')
    swaps = []
    ages = []
    seen = set()
    for row in read_table(args.trace, 'displayed-surfaces-interval'):
        match = pattern.search(row['event-label'].attrib.get('fmt', ''))
        if not match:
            continue
        frame, surface = (int(s.replace(',', '')) for s in match.groups())
        swap = value(row['start'])
        event = (swap, frame, surface)
        if event in seen:
            continue
        seen.add(event)
        swaps.append(swap)
        request = requests.get((commands.get(frame), surface))
        if request is not None and swap >= request:
            ages.append((swap - request) / 1_000_000)
    swaps.sort()
    if len(swaps) < 2 or swaps[-1] <= swaps[0]:
        raise ValueError('Insufficient viewer-attributed displayed surfaces')
    intervals = [(b - a) / 1_000_000 for a, b in zip(swaps, swaps[1:])]
    seconds = Counter(t // 1_000_000_000 for t in swaps)
    complete = {s: seconds[s] for s in range(min(seconds) + 1, max(seconds))}
    report = {
        'measurement': 'Viewer-attributed drawable presentations; not unique decoded frames or end-to-end latency',
        'attributed_presentations': len(swaps),
        'attributed_interval_seconds': [swaps[0] / 1e9, swaps[-1] / 1e9],
        'presentation_rate': round((len(swaps) - 1) * 1e9 / (swaps[-1] - swaps[0]), 3),
        'presentation_interval_ms': percentiles(intervals),
        'gaps_over_25_ms': sum(i > 25 for i in intervals),
        'presentations_per_complete_second': complete,
        'matched_present_requests': len(ages),
        'request_to_display_ms': percentiles(ages),
        'limits': 'Motion/touch activity and profiler overhead are not measured by this report.'
    }
    destination = args.trace.with_suffix('.summary.json')
    destination.write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Attribute experimental AV enqueues to scaler activity and, when available, actual display events."""
import argparse
from bisect import bisect_right
from collections import defaultdict
from dataclasses import dataclass
import json
from pathlib import Path
import re
import statistics
import xml.etree.ElementTree as ET


AV_FORMAT = 'ordinal=%{public}llu surfaceID=%{public}u readyToEnqueueNs=%{public}llu'
SCALER_LABEL = re.compile(r'^Surface\s+([\d,]+)\s+->\s+([\d,]+)$')
VIEWER_THREAD = re.compile(r'\(EightRemoteViewer, pid:\s*(\d+)\)$')
NS_PER_MS = 1_000_000


@dataclass(frozen=True)
class Enqueue:
    time: int
    ordinal: int
    surface: int
    ready_delay: int


@dataclass(frozen=True)
class Scale:
    start: int
    end: int
    source: int
    target: int


@dataclass(frozen=True)
class Display:
    time: int
    surfaces: tuple


def trace_rows(path, schema):
    if path is None:
        return
    root = ET.parse(path).getroot()
    for node in root.findall('.//node'):
        description = node.find('schema')
        if description is None or description.get('name') != schema:
            continue
        columns = [col.findtext('mnemonic') for col in description.findall('col')]
        if not columns or len(columns) != len(set(columns)):
            raise ValueError(f'Unexpected {schema} columns')
        definitions = {element.get('id'): element for element in node.iter() if element.get('id')}

        def resolve(element):
            seen = set()
            while ref := element.get('ref'):
                if ref in seen or ref not in definitions:
                    raise ValueError('Invalid xctrace element reference')
                seen.add(ref)
                element = definitions[ref]
            return element

        for row in node.findall('row'):
            if len(row) != len(columns):
                raise ValueError(f'Unexpected {schema} row length')
            yield {column: resolve(element) for column, element in zip(columns, row)}


def number(row, column):
    element = row.get(column)
    if element is None or element.tag == 'sentinel' or element.text is None:
        return None
    value = int(element.text)
    if value < 0:
        raise ValueError(f'Negative trace field: {column}')
    return value


def label(row, column):
    element = row.get(column)
    return (element.get('fmt') or element.text or '') if element is not None else ''


def read_enqueues(path, pid):
    arguments = defaultdict(dict)
    for row in trace_rows(path, 'os-signpost-arg'):
        if (label(row, 'signpost-name') != 'AV Enqueue'
                or label(row, 'subsystem') != 'com.eightremote.viewer'
                or label(row, 'category') not in ('PointsOfInterest', 'av-presentation')):
            continue
        match = VIEWER_THREAD.search(label(row, 'thread'))
        if match is None or int(match.group(1)) != pid:
            continue
        name = label(row, 'name')
        value = number(row, 'value')
        timestamp = number(row, 'time')
        identifier = number(row, 'identifier')
        if (label(row, 'format-string') != AV_FORMAT or name not in ('arg0', 'arg1', 'arg2')
                or None in (value, timestamp, identifier)):
            raise ValueError('Malformed AV Enqueue signpost argument')
        group = arguments[(timestamp, identifier, label(row, 'thread'))]
        if name in group and group[name] != value:
            raise ValueError('Ambiguous AV Enqueue signpost argument')
        group[name] = value

    events = []
    for (timestamp, _, _), group in arguments.items():
        if set(group) != {'arg0', 'arg1', 'arg2'}:
            raise ValueError('Incomplete AV Enqueue signpost argument set')
        ordinal, surface, ready_delay = (group[name] for name in ('arg0', 'arg1', 'arg2'))
        if ordinal <= 0 or not 0 < surface < 2**32 or ready_delay >= 10**10:
            raise ValueError('Invalid AV Enqueue event')
        events.append(Enqueue(timestamp, ordinal, surface, ready_delay))
    events.sort(key=lambda event: event.time)
    if len(events) < 2:
        raise ValueError('No usable viewer AV Enqueue events; confirm scope, Points of Interest and viewer PID')
    if any(a.time >= b.time or a.ordinal >= b.ordinal for a, b in zip(events, events[1:])):
        raise ValueError('AV enqueue times or ordinals are ambiguous or restarted')
    return events


def read_scales(path, display):
    scales = []
    for row in trace_rows(path, 'display-events-interval'):
        if label(row, 'event-name') != 'Scaler' or label(row, 'display-name') != display:
            continue
        match = SCALER_LABEL.fullmatch(label(row, 'event-label').strip())
        if match is None:
            continue
        source, target = (int(part.replace(',', '')) for part in match.groups())
        start = number(row, 'start')
        duration = number(row, 'duration')
        if source and target and start is not None and duration is not None:
            scales.append(Scale(start, start + duration, source, target))
    return sorted(set(scales), key=lambda event: event.start)


def read_displays(swap_path, interval_path, display, interval_display):
    # Raw swaps contain the base surface and any hardware overlay surfaces.
    records = []
    for row in trace_rows(swap_path, 'display-surface-swap'):
        if label(row, 'display-name') != display:
            continue
        time = number(row, 'timestamp')
        surfaces = {number(row, name) for name in ('surface-id', 'layer1-surface-id', 'layer2-surface-id')}
        if time is not None:
            records.append(Display(time, tuple(sorted(surface for surface in surfaces if surface))))
    if records:
        return merge_display_planes(records), 'display-surface-swap'
    if interval_display is None:
        return [], None

    # Fallback only to intervals explicitly marked direct to the named display.
    for row in trace_rows(interval_path, 'displayed-surfaces-interval'):
        if label(row, 'display-name') != interval_display or number(row, 'direct-to-display') != 1:
            continue
        time = number(row, 'start')
        surface = number(row, 'surface-id')
        if time is not None and surface:
            records.append(Display(time, (surface,)))
    return merge_display_planes(records), 'displayed-surfaces-interval' if records else None


def merge_display_planes(records):
    surfaces_by_time = defaultdict(set)
    for record in records:
        surfaces_by_time[record.time].update(record.surfaces)
    return [Display(time, tuple(sorted(surfaces))) for time, surfaces in sorted(surfaces_by_time.items())]


def index_by_surface(events, surface, timestamp):
    grouped = defaultdict(list)
    for event in events:
        grouped[surface(event)].append((timestamp(event), event))
    return {key: ([time for time, _ in entries], [event for _, event in entries])
            for key, entries in grouped.items()}


def most_recent(index, surface, time):
    if surface not in index:
        return None
    times, events = index[surface]
    position = bisect_right(times, time) - 1
    if position < 0 or (position > 0 and times[position] == times[position - 1]):
        return None
    return events[position]


def times_ms(values):
    ordered = sorted(values)
    if not ordered:
        return None
    return {
        'mean': round(statistics.mean(ordered) / NS_PER_MS, 3),
        'p50': round(ordered[round((len(ordered) - 1) * .5)] / NS_PER_MS, 3),
        'p95': round(ordered[round((len(ordered) - 1) * .95)] / NS_PER_MS, 3),
        'max': round(ordered[-1] / NS_PER_MS, 3),
    }


def analyze(enqueues, scales, displays, source, maximum_age):
    enqueue_index = index_by_surface(enqueues, lambda event: event.surface, lambda event: event.time)
    scale_index = index_by_surface(scales, lambda event: event.target, lambda event: event.start)
    matched_scales = {}
    first_scaled = {}
    for scale in scales:
        enqueue = most_recent(enqueue_index, scale.source, scale.start)
        if enqueue is not None and scale.start - enqueue.time <= maximum_age:
            matched_scales[scale] = enqueue
            first_scaled.setdefault(enqueue, scale.start)
    report = {
        'traceEnqueues': len(enqueues),
        'observedScalerEvents': len(scales),
        'enqueuesMatchedToScaler': len(first_scaled),
        'readyToFirstMatchedScalerMs': times_ms([
            start - enqueue.time + enqueue.ready_delay for enqueue, start in first_scaled.items()
        ]),
        'observedDisplayEvents': len(displays),
        'displayEvidenceSchema': source,
        'uniqueEnqueuesConfirmedAtDisplay': None,
        'readyToConfirmedDisplayMs': None,
    }

    seen = {}
    ambiguous = 0
    previous_surfaces = set()
    for display in displays:
        surfaces = set(display.surfaces)
        claims = set()
        for surface in surfaces - previous_surfaces:
            direct = most_recent(enqueue_index, surface, display.time)
            if direct is not None and display.time - direct.time <= maximum_age:
                claims.add(direct)
            # If this output has since been overwritten by an unmatched scaler,
            # it cannot validate the previous source buffer.
            scale = most_recent(scale_index, surface, display.time)
            if scale is not None and scale.end <= display.time:
                enqueue = matched_scales.get(scale)
                if enqueue is not None and display.time - enqueue.time <= maximum_age:
                    claims.add(enqueue)
        previous_surfaces = surfaces
        if len(claims) == 1:
            seen.setdefault(claims.pop(), display.time)
        elif len(claims) > 1:
            ambiguous += 1

    if not seen:
        report['limits'] = 'No unique decoded frame was attributable to an actual display event. Scaler activity is not scanout.'
        return report
    report.update({
        'uniqueEnqueuesConfirmedAtDisplay': len(seen),
        'ambiguousDisplayEvents': ambiguous,
        'readyToConfirmedDisplayMs': times_ms([
            time - enqueue.time + enqueue.ready_delay for enqueue, time in seen.items()
        ]),
        'limits': 'Counts cover only confirmed surface activations. Unmatched or repeated surfaces are not evidence of displayed FPS.',
    })
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--signposts', type=Path, required=True, help='Export of os-signpost-arg')
    parser.add_argument('--viewer-pid', type=int, required=True)
    parser.add_argument('--scaler', type=Path, help='Export of display-events-interval')
    parser.add_argument('--swaps', type=Path, help='Export of display-surface-swap')
    parser.add_argument('--intervals', type=Path, help='Optional direct displayed-surfaces-interval fallback')
    parser.add_argument('--display', default='Built-In Display')
    parser.add_argument('--interval-display', help='Explicit direct interval display name, for example Display 1')
    parser.add_argument('--maximum-join-ms', type=int, default=250)
    args = parser.parse_args()
    if args.viewer_pid <= 0 or not 0 < args.maximum_join_ms <= 1000:
        parser.error('Choose a positive viewer PID and maximum join age of 1–1000 ms.')
    try:
        enqueues = read_enqueues(args.signposts, args.viewer_pid)
        scales = read_scales(args.scaler, args.display)
        displays, source = read_displays(args.swaps, args.intervals, args.display, args.interval_display)
        report = analyze(enqueues, scales, displays, source, args.maximum_join_ms * NS_PER_MS)
    except (OSError, ValueError, ET.ParseError) as error:
        raise SystemExit(str(error)) from None
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()

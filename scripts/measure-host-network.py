#!/usr/bin/env python3
"""Record bounded numeric TCP telemetry for one explicit Host process and flow."""
import argparse
import csv
import io
import ipaddress
import json
import math
from pathlib import Path
import re
import subprocess
import time

COLUMNS = ['interface', 'state', 'bytes_in', 'bytes_out', 'rx_dupe', 'rx_ooo', 're-tx', 'rtt_avg']


def endpoint(address, port):
    parsed = ipaddress.ip_address(address)
    if '%' in address or str(parsed) != address or not 1 <= port <= 65535:
        raise ValueError('Use a canonical address and nonzero port')
    return f'{address}.{port}' if parsed.version == 6 else f'{address}:{port}'


def parse_rows(text, local, remote, interface):
    if len(text) > 1024 * 1024:
        raise ValueError('Nettop snapshot exceeds its bound')
    rows = list(csv.reader(io.StringIO(text)))
    header = None
    selected = []
    for row in rows:
        if row and row[0] == '' and set(COLUMNS) <= set(row):
            header = row
            continue
        if not row or '<->' not in row[0]:
            continue
        # nettop prints IPv6 addresses without brackets.
        if row[0] not in (f'tcp4 {local}<->{remote}', f'tcp6 {local}<->{remote}'):
            continue
        if header is None or len(row) != len(header):
            raise ValueError('Missing or malformed nettop header')
        values = dict(zip(header[1:], row[1:]))
        if values.get('interface') != interface:
            raise ValueError('Selected flow changed interface')
        if values.get('state') != 'Established':
            continue
        sample = {}
        for key in ('bytes_in', 'bytes_out', 'rx_dupe', 'rx_ooo', 're-tx'):
            value = values.get(key, '')
            if not value.isdecimal() or int(value) >= 2**64:
                raise ValueError('Invalid nettop byte counter')
            sample[key] = int(value)
        match = re.fullmatch(r'([0-9]+(?:\.[0-9]+)?) ms', values.get('rtt_avg', ''))
        if not match or not math.isfinite(float(match[1])):
            raise ValueError('Invalid nettop RTT')
        sample['rttAverageMs'] = float(match[1])
        selected.append(sample)
    if len(selected) > 1:
        raise ValueError('Ambiguous selected flow in one nettop snapshot')
    return selected[0] if selected else None


def collect(args):
    local = endpoint(args.local_address, args.local_port)
    remote = endpoint(args.remote_address, args.remote_port)
    if not re.fullmatch(r'[A-Za-z][A-Za-z0-9]{0,15}', args.interface):
        raise ValueError('Invalid interface')
    if not 1 <= args.pid or not 1 <= args.seconds <= 600 or not 1 <= args.interval <= 5:
        raise ValueError('Use a PID, 1–600 seconds and 1–5 second interval')
    start = time.monotonic_ns()
    samples, missing = [], 0
    deadline = start + args.seconds * 1_000_000_000
    while time.monotonic_ns() < deadline:
        requested = time.monotonic_ns()
        # Each subprocess produces one snapshot and exits. No global rows are persisted.
        result = subprocess.run(['nettop', '-m', 'tcp', '-n', '-x', '-p', str(args.pid),
                                 '-L', '1', '-J', ','.join(COLUMNS)],
                                capture_output=True, text=True, check=True, timeout=4)
        sample = parse_rows(result.stdout, local, remote, args.interface)
        if sample is None:
            missing += 1
        else:
            sample['requestedUptimeNs'] = requested
            sample['completedUptimeNs'] = time.monotonic_ns()
            samples.append(sample)
        args.output.write_text(json.dumps({
            'version': 1, 'complete': False, 'startUptimeNs': start, 'missingSnapshots': missing, 'samples': samples
        }, allow_nan=False) + '\n')
        remaining = min(args.interval - (time.monotonic_ns() - requested) / 1e9,
                        (deadline - time.monotonic_ns()) / 1e9)
        if remaining > 0:
            time.sleep(remaining)
    if not samples:
        raise ValueError('No established matching flow was observed')
    return dict(version=1, complete=True, startUptimeNs=start, endUptimeNs=time.monotonic_ns(),
                missingSnapshots=missing, samples=samples,
                limits='Exact process/flow snapshots. Cumulative counters and RTT estimator, without packet identity or causal attribution.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pid', type=int, required=True)
    parser.add_argument('--local-address', required=True)
    parser.add_argument('--local-port', type=int, required=True)
    parser.add_argument('--remote-address', required=True)
    parser.add_argument('--remote-port', type=int, required=True)
    parser.add_argument('--interface', required=True)
    parser.add_argument('--seconds', type=int, default=45)
    parser.add_argument('--interval', type=int, default=1)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    try:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        report = collect(args)
        args.output.write_text(json.dumps(report, allow_nan=False) + '\n')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f'Network collection failed: {type(error).__name__}\n')


if __name__ == '__main__':
    main()

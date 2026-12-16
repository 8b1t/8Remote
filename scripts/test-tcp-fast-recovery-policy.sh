#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
probe_dir=$(mktemp -d)
trap 'rm -rf "$probe_dir"' EXIT
sed -n '/^\/\/ BEGIN HostTCPFastRecoveryPolicy$/,/^\/\/ END HostTCPFastRecoveryPolicy$/p' apple/MacHost/HostCapture.swift > "$probe_dir/main.swift"
cat >> "$probe_dir/main.swift" <<'SWIFT'
func check(_ value: Bool, _ label: String) { precondition(value, label) }
var p = HostTCPFastRecoveryPolicy(baseline: 12_000_000)
p.activate(at: 0)
for n in 1...30 { p.acknowledge(at: UInt64(n) * 20_000_000, milliseconds: 20) }
check(p.evaluate(at: 999_999_999, outstanding: 3, oldestMs: 50) == nil, "startup")
check(p.evaluate(at: 1_000_000_000, outstanding: 2, oldestMs: 100) == nil, "three outstanding")
check(p.evaluate(at: 1_000_000_000, outstanding: 3, oldestMs: 49.99) == nil, "50ms threshold")
check(p.evaluate(at: 1_000_000_000, outstanding: 3, oldestMs: 50) == 9_000_000, "12 to 9")
p.didApply(9_000_000)
for n in 0...49 { p.acknowledge(at: 2_000_000_000 + UInt64(n) * 20_000_000, milliseconds: 20) }
check(p.evaluate(at: 2_980_000_000, outstanding: 1, oldestMs: 20) == nil, "full healthy second")
p.acknowledge(at: 3_000_000_000, milliseconds: 20)
check(p.evaluate(at: 3_000_000_000, outstanding: 1, oldestMs: 20) == 12_000_000, "restore")
check(p.evaluate(at: 3_200_000_000, outstanding: 0, oldestMs: 0) == nil, "silence is not health")
p.acknowledge(at: 3_200_000_000, milliseconds: 60)
check(p.evaluate(at: 3_200_000_000, outstanding: 0, oldestMs: 0) == nil, "slow ACK resets health")
var native = HostTCPFastRecoveryPolicy(baseline: 36_000_000)
native.activate(at: 0)
for n in 1...30 { native.acknowledge(at: UInt64(n) * 20_000_000, milliseconds: 20) }
check(native.evaluate(at: 1_000_000_000, outstanding: 3, oldestMs: 50) == 27_000_000, "native effective baseline ratio")
print("TCP fast recovery policy: PASS")
SWIFT
xcrun swiftc "$probe_dir/main.swift" -o "$probe_dir/probe"
"$probe_dir/probe"

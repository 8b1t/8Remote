#!/usr/bin/env bash
# The scroll fixture can drive itself (--self-scroll), for capture studies that need no remote
# input. Builds the fixture and runs it for five seconds in its small floating window: the Mac's
# display must be awake. Checks the options it refuses and the trace of what it drew.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/.build/self-scroll-fixture-test"
rm -rf "$work"
mkdir -p "$work" .build/module-cache
{
    cat apple/Tests/NativeMotionBenchmark.swift
    sed -n '/^\/\/ BEGIN ScrollResponseMarker$/,/^\/\/ END ScrollResponseMarker$/p' apple/Shared/Protocol.swift
} > "$work/main.swift"
xcrun swiftc -O -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    "$work/main.swift" -o "$work/motion-benchmark"
fixture="$work/motion-benchmark"

refused() {
    if "$fixture" "$@" > /dev/null 2>&1; then
        echo "FAIL accepted: $*" >&2
        exit 1
    fi
}
common=(--remote-scroll --floating-test --response-marker 4242)
refused "${common[@]}" --command-trace-file "$work/a.json" --self-scroll 57
refused "${common[@]}" --command-trace-file "$work/b.json" --self-scroll 57 50 55
refused "${common[@]}" --command-trace-file "$work/c.json" --self-scroll 20 5 8
refused "${common[@]}" --command-trace-file "$work/d.json" --self-scroll 57 5 6
refused "${common[@]}" --command-trace-file "$work/e.json" --self-scroll 57 5 --self-scroll 57 5 8
refused --remote-scroll --floating-test --self-scroll 57 5 8
refused --self-scroll 57 5 8
for stray in a b c d e; do
    [ ! -e "$work/$stray.json" ] || { echo "FAIL a refused run wrote a trace" >&2; exit 1; }
done

"$fixture" "${common[@]}" --command-trace-file "$work/trace.json" --draw-pause 520 100 --self-scroll 57 5 8 > "$work/summary.txt"

python3 - "$work" <<'PY'
import json, pathlib, statistics, sys
work = pathlib.Path(sys.argv[1])
trace = json.loads((work / "trace.json").read_text())
assert trace["complete"] is True and trace["runID"] == 4242, trace.get("complete")
steps = 57 * 5
assert trace["finalPixels"] == steps * 3, trace["finalPixels"]
drawn = trace["drawn"]
pixels = [row["pixels"] for row in drawn]
assert pixels == sorted(set(pixels)) and all(value % 3 == 0 for value in pixels) and pixels[-1] == steps * 3
times = [row["uptimeNs"] / 1e6 for row in drawn]
gaps = [later - earlier for earlier, later in zip(times, times[1:])]
pauses = [gap for gap in gaps if gap >= 60]
# One 100 ms pause in every 520 ms of a five-second scroll.
assert 8 <= len(pauses) <= 10, len(pauses)
assert all(85 <= gap <= 135 for gap in pauses), pauses
ordinary = [gap for gap in gaps if gap < 60]
assert 16.0 <= statistics.median(ordinary) <= 19.0, statistics.median(ordinary)
assert 4.6 <= (times[-1] - times[0]) / 1000 <= 5.3, (times[-1] - times[0]) / 1000
# After each pause the held steps arrive together.
jumps = [later - earlier for earlier, later in zip(pixels, pixels[1:])]
assert max(jumps) >= 12 and min(jumps) == 3, (min(jumps), max(jumps))
summary = (work / "summary.txt").read_text()
assert '"selfScrollSteps":%d' % steps in summary.replace(" ", ""), summary[-400:]
print(f"PASS self-driven scroll fixture: {len(drawn)} draws of {steps} steps in {(times[-1] - times[0]) / 1000:.2f} s, "
      f"{len(pauses)} pauses of {min(pauses):.0f}-{max(pauses):.0f} ms, refusals checked")
PY

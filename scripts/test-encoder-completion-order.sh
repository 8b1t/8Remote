#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/encoder-completion-order"
mkdir -p "$build_dir"
python3 - "$build_dir/CompletionHarness.swift" <<'PY'
from pathlib import Path
import sys
source=Path('apple/MacHost/HostCapture.swift').read_text()
start=source.index('    private func drainEncodedCallbacks()')
end=source.index('    private func didEncode(',start)
methods=source[start:end].replace('private func ', 'func ')
Path(sys.argv[1]).write_text('''final class CompletionHarness {
    var stopped = false
    var failed = false
    var invalidatingEncodes = false
    var forceKeyframe = false
    var pendingEncodes: [UInt64] = []
    var completedEncodes: [UInt64: () -> Void] = [:]
    var pumpCalls = 0
    var lastRawFrame: Int? = 1
    var onPump: (() -> Void)?
    func pump() { pumpCalls += 1; onPump?() }
'''+methods+'}\n')
PY
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/CompletionHarness.swift" \
    apple/Tests/EncoderCompletionOrderProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

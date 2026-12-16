#!/usr/bin/env bash
# Compiles the Host's stream silence watch on its own and runs its probe.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/stream-silence-watch"
mkdir -p "$build_dir"
python3 - "$build_dir/Watch.swift" <<'PY'
from pathlib import Path
import sys
source = Path('apple/MacHost/HostCapture.swift').read_text()
start = source.index('    struct StreamSilenceWatch {')
opening = source.index('{', start); depth = 1; end = opening + 1
while depth:
    depth += (source[end] == '{') - (source[end] == '}'); end += 1
# Keep the documentation comment that precedes the type.
comment = source.rfind('\n\n', 0, start) + 2
Path(sys.argv[1]).write_text('import Foundation\nenum HostCapture {\n' + source[comment:end] + '\n}\n')
PY
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Watch.swift" \
    apple/Tests/StreamSilenceWatchProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

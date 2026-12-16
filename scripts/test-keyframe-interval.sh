#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/keyframe-interval-tests"
mkdir -p "$build_dir"
# Reuse the existing test's image, bounded encode callback, packet and decoder helpers.
# The generated copy only exposes test helper access and removes its executable entry point.
python3 - "$build_dir/HardwareProbeHelpers.swift" <<'PY'
from pathlib import Path
import sys
source = Path('apple/Tests/HardwareProbe.swift').read_text()
source = source.replace('@main\n', '', 1)
source = source.replace('    private static ', '    static ')
source = source.replace('    static func main() {', '    static func unusedMain() {', 1)
Path(sys.argv[1]).write_text(source)
PY
cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -O -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache \
    apple/Shared/*.swift apple/MacHost/HostVideoEncoder.swift apple/MacHost/HostInput.swift \
    apple/Viewer/VideoDecoder.swift apple/Viewer/VideoRenderer.swift apple/Tests/RelayFixture.swift \
    "$build_dir/HardwareProbeHelpers.swift" apple/Tests/KeyframeIntervalProbe.swift \
    target/release/libeightremote_core.a -o "$build_dir/probe"
intervals=(10 30 240)
if [[ "$#" == 1 && ( "$1" == 10 || "$1" == 30 || "$1" == 240 ) ]]; then
    intervals=("$1")
elif [[ "$#" != 0 ]]; then
    printf 'Usage: %s [10|30|240]\n' "$0" >&2
    exit 2
fi
for interval in "${intervals[@]}"; do
    if [[ "$interval" == 240 ]]; then
        # The ordinary backstop has no Debug override value; it is the default.
        env -u EIGHTREMOTE_KEYFRAME_SECONDS "$build_dir/probe" "$interval" > "$build_dir/gop$interval.json"
    else
        EIGHTREMOTE_KEYFRAME_SECONDS="$interval" "$build_dir/probe" "$interval" > "$build_dir/gop$interval.json"
    fi
done

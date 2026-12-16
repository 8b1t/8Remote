#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/transport-replay"
keyframe_seconds=10
generator_flags=()
if [[ "$#" == 1 && "$1" == --long-gop ]]; then
    build_dir="$PWD/.build/quic-media-recovery/g30-fixture"
    keyframe_seconds=30
    generator_flags=(--long-gop)
elif [[ "$#" != 0 ]]; then
    printf 'Usage: %s [--long-gop]\n' "$0" >&2
    exit 2
fi
mkdir -p "$build_dir"

cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -DDEBUG -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache \
    apple/Shared/*.swift apple/MacHost/HostVideoEncoder.swift apple/Viewer/VideoDecoder.swift \
    apple/Tests/TransportReplayFixtureGenerator.swift target/release/libeightremote_core.a -o "$build_dir/generate"
EIGHTREMOTE_KEYFRAME_SECONDS="$keyframe_seconds" "$build_dir/generate" "$build_dir" ${generator_flags[@]+"${generator_flags[@]}"}
printf '%s\n' "$build_dir/fixture.bin" "$build_dir/metadata.json"

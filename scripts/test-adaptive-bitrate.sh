#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/adaptive-bitrate"
mkdir -p "$build_dir"

cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -DDEBUG -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache apple/Shared/*.swift \
    apple/MacHost/HostCapture.swift apple/MacHost/HostVideoEncoder.swift apple/Viewer/VideoDecoder.swift \
    apple/Tests/AdaptiveBitrateProbe.swift target/release/libeightremote_core.a -o "$build_dir/probe"
EIGHTREMOTE_KEYFRAME_SECONDS=10 "$build_dir/probe"

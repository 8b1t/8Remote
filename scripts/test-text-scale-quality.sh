#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/text-scale-quality"
mkdir -p "$build_dir"

cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -D DEBUG -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache \
    apple/Shared/*.swift apple/MacHost/HostVideoEncoder.swift apple/Viewer/VideoDecoder.swift \
    apple/Tests/TextScaleQualityProbe.swift target/release/libeightremote_core.a -o "$build_dir/probe"
"$build_dir/probe" > "$build_dir/report-glyph-bins.json"
cat "$build_dir/report-glyph-bins.json"

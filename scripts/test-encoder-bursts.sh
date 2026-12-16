#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
case "${1:-}" in
    "") build_dir="$PWD/.build/encoder-bursts" ;;
    --native-entropy) build_dir="$PWD/.build/native-entropy-quality" ;;
    --native) build_dir="$PWD/.build/native-encoder-bursts" ;;
    *) printf 'Usage: %s [--native | --native-entropy]\n' "$0" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then printf 'Only one optional mode flag is accepted.\n' >&2; exit 2; fi
mkdir -p "$build_dir"

cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -D DEBUG -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache \
    apple/Shared/*.swift apple/MacHost/HostVideoEncoder.swift apple/Viewer/VideoDecoder.swift \
    apple/Tests/EncoderBurstProbe.swift target/release/libeightremote_core.a -o "$build_dir/probe"
if [[ -n "${1:-}" ]]; then
    "$build_dir/probe" "$1" > "$build_dir/report.json"
else
    "$build_dir/probe" > "$build_dir/report.json"
fi
cat "$build_dir/report.json"

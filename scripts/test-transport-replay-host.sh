#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/transport-replay-host-test"
mkdir -p "$build_dir"

cargo build --locked --offline --release -p eightremote-core
{
    printf 'import Darwin\nimport Foundation\nimport Network\n'
    sed -n '/^\/\/ BEGIN HostTransportReplay$/,/^\/\/ END HostTransportReplay$/p' apple/MacHost/HostCapture.swift
} > "$build_dir/HostTransportReplay.swift"
xcrun swiftc -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache \
    apple/Shared/*.swift "$build_dir/HostTransportReplay.swift" apple/Tests/TransportReplayHostProbe.swift \
    target/release/libeightremote_core.a -o "$build_dir/probe"
"$build_dir/probe"

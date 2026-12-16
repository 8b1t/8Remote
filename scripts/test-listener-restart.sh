#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/listener-restart"
mkdir -p "$build_dir/module-cache"

cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path "$build_dir/module-cache" \
    apple/Shared/*.swift apple/MacHost/{HostCapture,HostInput,HostSession,HostVideoEncoder}.swift \
    apple/Tests/ListenerRestartProbe.swift target/release/libeightremote_core.a \
    -o "$build_dir/test-listener-restart"
"$build_dir/test-listener-restart"

#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/transport-replay"
mkdir -p "$build_dir"

cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -DDEBUG -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path .build/module-cache apple/Shared/*.swift \
    apple/Tests/TransportReplayProtocolProbe.swift target/release/libeightremote_core.a -o "$build_dir/protocol-probe"
"$build_dir/protocol-probe"

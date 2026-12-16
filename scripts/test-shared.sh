#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/shared-tests"
mkdir -p "$build_dir/module-cache"

cargo build --locked --offline --release -p eightremote-core
if [[ " $* " == *" --network "* ]]; then
    cargo build --locked --offline --release -p eightremote-relay
fi
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path "$build_dir/module-cache" \
    apple/Shared/*.swift apple/Tests/RelayFixture.swift apple/Tests/main.swift \
    target/release/libeightremote_core.a -o "$build_dir/test-shared"
EIGHTREMOTE_TEST_RELAY_BINARY="$PWD/target/release/eightremote-relay" "$build_dir/test-shared" "$@"

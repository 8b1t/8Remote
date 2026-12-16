#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/tests .build/module-cache
cargo build --locked --offline --release -p eightremote-core
if [[ " $* " == *" --network "* ]]; then
  cargo build --locked --offline --release -p eightremote-relay
fi
xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
  -module-cache-path .build/module-cache \
  apple/Shared/*.swift apple/Viewer/VideoDecoder.swift apple/Viewer/VideoRenderer.swift \
  apple/MacHost/HostVideoEncoder.swift apple/MacHost/HostInput.swift \
  apple/Tests/RelayFixture.swift apple/Tests/HardwareProbe.swift \
  target/release/libeightremote_core.a \
  -o .build/tests/hardware-probe
EIGHTREMOTE_TEST_RELAY_BINARY="$PWD/target/release/eightremote-relay" .build/tests/hardware-probe "$@"

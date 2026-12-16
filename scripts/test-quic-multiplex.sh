#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/quic-multiplex
xcrun swiftc -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift apple/Shared/SecureChannel.swift \
    apple/Tests/QuicMultiplexProbe.swift -o .build/quic-multiplex/probe
.build/quic-multiplex/probe "$PWD/.build/quic-replay-test"

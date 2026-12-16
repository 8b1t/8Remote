#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/quic-datagrams
xcrun swiftc -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
  apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift apple/Shared/SecureChannel.swift \
  apple/Tests/QuicDatagramTransportProbe.swift -o .build/quic-datagrams/probe
.build/quic-datagrams/probe "$PWD/.build/quic-replay-test"

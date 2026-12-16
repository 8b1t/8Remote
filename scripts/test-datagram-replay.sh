#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/datagram-replay
xcrun swiftc -O -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
 apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift apple/Shared/SecureChannel.swift \
 apple/Shared/DebugDatagramCodec.swift apple/Shared/DebugDatagramTransport.swift \
 apple/Tests/DatagramReplayLoopbackProbe.swift -o .build/datagram-replay/loopback
.build/datagram-replay/loopback "$PWD"

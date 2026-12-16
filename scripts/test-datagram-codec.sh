#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/datagram-codec
xcrun swiftc -D DEBUG -O -parse-as-library -swift-version 5 \
    apple/Shared/DebugDatagramCodec.swift apple/Tests/DatagramCodecProbe.swift \
    -o .build/datagram-codec/probe
.build/datagram-codec/probe

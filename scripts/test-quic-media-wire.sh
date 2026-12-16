#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/quic-media-wire
cp apple/Tests/QuicMediaWireProbe.swift .build/quic-media-wire/main.swift
xcrun swiftc -D DEBUG -swift-version 5 apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift  apple/Shared/DebugQuicMediaWire.swift .build/quic-media-wire/main.swift -o .build/quic-media-wire/probe
.build/quic-media-wire/probe

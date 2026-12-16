#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/quic-media-recovery
shared=(apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift apple/Shared/SecureChannel.swift
 apple/Shared/DebugDatagramCodec.swift apple/Shared/DebugDatagramTransport.swift
 apple/Shared/DebugMediaRecovery.swift apple/Shared/DebugQuicMediaWire.swift apple/Shared/DebugQuicMediaEndpoint.swift)
xcrun swiftc -O -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
 "${shared[@]}" apple/Tests/QuicMediaServer.swift -o .build/quic-media-recovery/server
xcrun swiftc -O -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
 "${shared[@]}" apple/Viewer/VideoDecoder.swift apple/Viewer/DebugQuicMediaClient.swift \
 apple/Tests/QuicMediaLoopbackProbe.swift -o .build/quic-media-recovery/loopback
xcrun swiftc -O -D DEBUG -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
 "${shared[@]}" apple/Viewer/VideoDecoder.swift apple/Viewer/DebugQuicMediaClient.swift \
 apple/Tests/QuicLiveMediaLoopbackProbe.swift -o .build/quic-media-recovery/live-loopback

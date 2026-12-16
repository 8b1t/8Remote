#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/encoder-concurrency
xcrun swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0   apple/Shared/Protocol.swift   apple/Shared/CryptoSession.swift   apple/MacHost/HostVideoEncoder.swift   apple/Tests/EncoderConcurrencyProbe.swift   -o .build/encoder-concurrency/probe
if [[ "${1:-}" != "--build-only" ]]; then
  .build/encoder-concurrency/probe
fi

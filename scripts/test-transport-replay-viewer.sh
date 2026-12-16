#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
{
  printf 'import Foundation\nimport OSLog\n'
  sed -n '/^\/\/ BEGIN ViewerTransportReplay$/,/^\/\/ END ViewerTransportReplay$/p' apple/Viewer/ViewerSession.swift
  sed -n '/^\/\/ BEGIN ViewerDecodeGapTrace$/,/^\/\/ END ViewerDecodeGapTrace$/p' apple/Viewer/ViewerSession.swift
  cat apple/Tests/TransportReplayViewerProbe.swift
} > "$scratch/main.swift"
xcrun swiftc -D DEBUG -swift-version 5 -target arm64-apple-macosx15.0 \
  apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe" "$scratch"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
{
  printf 'import CoreVideo\nimport Foundation\n'
  sed -n '/^\/\/ BEGIN ScrollResponseTracker$/,/^\/\/ END ScrollResponseTracker$/p' apple/Viewer/ViewerSession.swift
} > "$scratch/ScrollResponseTracker.swift"
cp apple/Tests/ScrollResponseTrackerProbe.swift "$scratch/main.swift"
xcrun swiftc -D DEBUG -swift-version 5 -target arm64-apple-macosx15.0 \
  apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift \
  "$scratch/ScrollResponseTracker.swift" "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe"

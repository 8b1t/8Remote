#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
{
  printf 'import Foundation\n'
  sed -n '/^\/\/ BEGIN ViewerDecodeGapTrace$/,/^\/\/ END ViewerDecodeGapTrace$/p' apple/Viewer/ViewerSession.swift
} > "$scratch/ViewerDecodeGapTrace.swift"
cp apple/Tests/ViewerDecodeGapTraceProbe.swift "$scratch/main.swift"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 \
  "$scratch/ViewerDecodeGapTrace.swift" "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
{
  printf 'import Foundation\n'
  sed -n '/^\/\/ BEGIN SavedRoutePolicy$/,/^\/\/ END SavedRoutePolicy$/p' apple/Viewer/ViewerSession.swift
} > "$scratch/SavedRoutePolicy.swift"
cp apple/Tests/SavedRoutePolicyProbe.swift "$scratch/main.swift"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 \
  apple/Shared/Protocol.swift apple/Shared/CryptoSession.swift apple/Shared/SecureChannel.swift \
  "$scratch/SavedRoutePolicy.swift" "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe"

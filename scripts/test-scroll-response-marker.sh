#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
marker_test_dir="$PWD/.build/scroll-response-marker-test"
mkdir -p "$marker_test_dir"
{
    printf 'import Foundation\nimport CoreGraphics\n'
    sed -n '/^\/\/ BEGIN ScrollResponseMarker$/,/^\/\/ END ScrollResponseMarker$/p' apple/Shared/Protocol.swift
} > "$marker_test_dir/ScrollResponseMarker.swift"
xcrun swiftc -parse-as-library -swift-version 5 \
    "$marker_test_dir/ScrollResponseMarker.swift" apple/Tests/ScrollResponseMarkerProbe.swift \
    -o "$marker_test_dir/marker-probe"
"$marker_test_dir/marker-probe"

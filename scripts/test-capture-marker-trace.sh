#!/usr/bin/env bash
# Compiles the Host's Debug capture marker trace on its own, with the shared scroll marker, and runs its probe.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/capture-marker-trace"
mkdir -p "$build_dir" .build/module-cache
{
    echo 'import CoreVideo'
    echo 'import Foundation'
    echo 'import zlib'
    sed -n '/^\/\/ BEGIN ScrollResponseMarker$/,/^\/\/ END ScrollResponseMarker$/p' apple/Shared/Protocol.swift
    sed -n '/^\/\/ BEGIN HostCaptureMarkerTrace$/,/^\/\/ END HostCaptureMarkerTrace$/p' apple/MacHost/HostCapture.swift
} > "$build_dir/Trace.swift"
grep -q 'struct HostCaptureMarkerTrace' "$build_dir/Trace.swift" || { echo "FAIL the trace block was not found" >&2; exit 1; }
xcrun swiftc -D DEBUG -parse-as-library -swift-version 5 -module-cache-path .build/module-cache \
    "$build_dir/Trace.swift" apple/Tests/CaptureMarkerTraceProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

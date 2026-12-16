#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-frame-trace-check"
mkdir -p "$build_dir"
{
    printf 'import Foundation\n'
    sed -n '/^\/\/ BEGIN HostFrameTraceBuffer$/,/^\/\/ END HostFrameTraceBuffer$/p' apple/MacHost/HostCapture.swift
    sed -n '/^\/\/ BEGIN HostFrameTraceMailbox$/,/^\/\/ END HostFrameTraceMailbox$/p' apple/MacHost/HostCapture.swift
} > "$build_dir/HostFrameTraceBuffer.swift"
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/HostFrameTraceBuffer.swift" \
    apple/Tests/HostFrameTraceProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

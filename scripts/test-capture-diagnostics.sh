#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/capture-diagnostics-check"
mkdir -p "$build_dir"
{
    printf 'import ScreenCaptureKit\n'
    sed -n '/^    struct CaptureDiagnostics: Encodable {/,/^    struct Metrics: Encodable {/p' apple/MacHost/HostCapture.swift | sed '$d'
} > "$build_dir/CaptureDiagnostics.swift"

xcrun swiftc -parse-as-library -swift-version 5 \
    "$build_dir/CaptureDiagnostics.swift" apple/Tests/CaptureDiagnosticsProbe.swift \
    -o "$build_dir/probe"
"$build_dir/probe"

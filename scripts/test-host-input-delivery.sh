#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-input-delivery-test"
mkdir -p "$build_dir"
{
    printf 'import Foundation\n'
    sed -n '/^\/\/ BEGIN HostInputDelivery$/,/^\/\/ END HostInputDelivery$/p' apple/MacHost/HostSession.swift
    sed -n '/^\/\/ BEGIN SecureInputReceivePause$/,/^\/\/ END SecureInputReceivePause$/p' apple/Shared/SecureChannel.swift
} > "$build_dir/HostInputDelivery.swift"

xcrun swiftc -parse-as-library -swift-version 5 \
    "$build_dir/HostInputDelivery.swift" apple/Tests/HostInputDeliveryProbe.swift \
    -o "$build_dir/input-delivery-probe"
"$build_dir/input-delivery-probe"

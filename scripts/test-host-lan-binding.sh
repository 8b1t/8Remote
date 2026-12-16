#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-lan-binding-test"
mkdir -p "$build_dir"
{
    printf 'import Darwin\nimport Foundation\nimport Network\n'
    sed -n '/^enum LocalRouteAddress {$/,/^}$/p' apple/Shared/Protocol.swift
    sed -n '/^\/\/ BEGIN HostLocalRouteBinding$/,/^\/\/ END HostLocalRouteBinding$/p' apple/MacHost/HostSession.swift
    sed -n '/^\/\/ BEGIN HostLANInterfaceLookup$/,/^\/\/ END HostLANInterfaceLookup$/p' apple/MacHost/HostSession.swift
} > "$build_dir/HostLANTestBinding.swift"

xcrun swiftc -parse-as-library -swift-version 5 \
    "$build_dir/HostLANTestBinding.swift" apple/Tests/HostLANTestBindingProbe.swift \
    -o "$build_dir/lan-binding-probe"
"$build_dir/lan-binding-probe" "$@"

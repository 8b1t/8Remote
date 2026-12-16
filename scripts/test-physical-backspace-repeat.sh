#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
sed -n '/^\/\/ BEGIN PhysicalBackspaceRepeat$/,/^\/\/ END PhysicalBackspaceRepeat$/p' apple/Viewer/RemoteSurface.swift > "$scratch/PhysicalBackspaceRepeat.swift"
cp apple/Tests/PhysicalBackspaceRepeatProbe.swift "$scratch/main.swift"
xcrun swiftc -swift-version 5 "$scratch/PhysicalBackspaceRepeat.swift" "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe"
xcrun swiftc -swift-version 5 -D DEBUG apple/Shared/Protocol.swift apple/MacHost/HostInput.swift \
    apple/Tests/HostBackspaceProbe.swift -framework AppKit -o "$scratch/host-probe"
"$scratch/host-probe"

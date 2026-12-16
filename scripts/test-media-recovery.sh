#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/media-recovery
cp apple/Tests/MediaRecoveryProbe.swift .build/media-recovery/main.swift
xcrun swiftc -D DEBUG -swift-version 5 apple/Shared/DebugMediaRecovery.swift  .build/media-recovery/main.swift -o .build/media-recovery/probe
.build/media-recovery/probe

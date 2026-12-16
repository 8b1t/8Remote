#!/bin/bash
set -euo pipefail
# Usage: run-motion-benchmark.sh [--static | --remote-scroll | --foreground-test] [seconds]
cd "$(dirname "$0")/.."
mkdir -p .build/native-motion .build/module-cache
work="$(mktemp -d "$PWD/.build/native-motion/compile.XXXXXX")"
trap 'rm -rf "$work"' EXIT
{
  cat apple/Tests/NativeMotionBenchmark.swift
  sed -n '/^\/\/ BEGIN ScrollResponseMarker$/,/^\/\/ END ScrollResponseMarker$/p' apple/Shared/Protocol.swift
} > "$work/main.swift"
xcrun swiftc -O -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
  "$work/main.swift" -o "$work/motion-benchmark"
mv "$work/motion-benchmark" .build/native-motion/motion-benchmark
rm -rf "$work"
trap - EXIT
exec .build/native-motion/motion-benchmark "$@"

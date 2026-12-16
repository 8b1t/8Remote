#!/bin/bash
set -euo pipefail
# --keyframe-bursts runs a paced 60Hz ABBA sync-frame size comparison.
# It requires exclusive hardware codec capacity for roughly 70 seconds.
cd "$(dirname "$0")/.."
mkdir -p .build/tests
xcrun swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
  apple/Tests/CodecComparison.swift -o .build/tests/compare-codecs
exec .build/tests/compare-codecs "$@"

#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/lower-latency-tests"
mkdir -p "$build_dir/module-cache"

cargo build --locked --offline --release -p eightremote-core
swift_flags=(-parse-as-library -swift-version 5 -target arm64-apple-macosx15.0
             -module-cache-path "$build_dir/module-cache")
policy_sources=(apple/Shared/*.swift apple/MacHost/HostCapture.swift apple/MacHost/HostVideoEncoder.swift
                apple/Tests/LowerLatencyPolicyProbe.swift target/release/libeightremote_core.a)
xcrun swiftc "${swift_flags[@]}" "${policy_sources[@]}" -o "$build_dir/policy-release"
xcrun swiftc -D DEBUG "${swift_flags[@]}" "${policy_sources[@]}" -o "$build_dir/policy-debug"

for binary in "$build_dir/policy-debug" "$build_dir/policy-release"; do
    env -u EIGHTREMOTE_ENCODER_REALTIME "$binary" preference
    EIGHTREMOTE_ENCODER_REALTIME=false "$binary" preference
done
EIGHTREMOTE_ENCODER_REALTIME=0 "$build_dir/policy-debug" nonrealtime
EIGHTREMOTE_ENCODER_REALTIME=1 "$build_dir/policy-debug" realtime
EIGHTREMOTE_ENCODER_REALTIME=0 "$build_dir/policy-release" preference
EIGHTREMOTE_ENCODER_REALTIME=1 "$build_dir/policy-release" preference

for interval in 0 2 10 30 invalid; do
    EIGHTREMOTE_ENCODER_REALTIME=invalid EIGHTREMOTE_KEYFRAME_SECONDS="$interval" "$build_dir/policy-debug" preference
    EIGHTREMOTE_ENCODER_REALTIME=invalid EIGHTREMOTE_KEYFRAME_SECONDS="$interval" "$build_dir/policy-release" preference
done

env -u EIGHTREMOTE_ENCODER_REALTIME -u EIGHTREMOTE_KEYFRAME_SECONDS \
    bash scripts/test-hardware.sh --lower-latency-encoder

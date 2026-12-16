#!/usr/bin/env bash
# The look of the apps' status lines: which tone (idle, working, live, attention) each state gets.
# The tone rules match the sessions' own words, so this also fails when a session stops writing them.
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build/status-tone-tests"
mkdir -p "$build_dir/module-cache"

while IFS='|' read -r file words; do
    grep -qF -- "$words" "$file" || { echo "FAIL $file no longer contains: $words" >&2; exit 1; }
done <<'WORDS'
apple/MacHost/HostSession.swift|func stop(reason: String = "Sharing off")
apple/MacHost/HostSession.swift|"Pairing reset. Start Sharing to create a new invite."
apple/MacHost/HostSession.swift|"Streaming main display"
apple/MacHost/EightRemoteHostApp.swift|return !session.canCapture ? "Grant required permissions below, then start sharing."
apple/Viewer/MobileHost.swift|func stop() { stop(message: "Stopped") }
apple/Viewer/MobileHost.swift|"Sharing this app (view only)"
WORDS

xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path "$build_dir/module-cache" \
    apple/UI/EightRemoteStyle.swift apple/Tests/StatusToneProbe.swift -o "$build_dir/status-tone"
"$build_dir/status-tone"

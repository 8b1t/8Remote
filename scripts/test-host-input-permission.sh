#!/bin/bash
# Remote input: which macOS list holds the permission, and every gate asks the same question.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
session=apple/MacHost/HostSession.swift
app=apple/MacHost/EightRemoteHostApp.swift
{
  printf 'import ApplicationServices\nimport Foundation\n'
  sed -n '/^\/\/ BEGIN HostInputPermission$/,/^\/\/ END HostInputPermission$/p' "$session"
} > "$scratch/HostInputPermission.swift"
grep -q 'enum HostInputPermission' "$scratch/HostInputPermission.swift" || { echo "FAIL $session has no HostInputPermission region" >&2; exit 1; }
while IFS='|' read -r file words; do
    grep -qF -- "$words" "$file" || { echo "FAIL $file no longer contains: $words" >&2; exit 1; }
done <<'WORDS'
apple/MacHost/HostSession.swift|@Published private(set) var canControl = HostInputPermission.granted()
apple/MacHost/HostSession.swift|let controlAllowed = HostInputPermission.granted()
apple/MacHost/HostSession.swift|let allowed = enabled && sharing && canControl && HostInputPermission.granted()
apple/MacHost/HostSession.swift|if !HostInputPermission.granted() {
apple/MacHost/HostSession.swift|guard HostInputPermission.granted() else {
apple/MacHost/EightRemoteHostApp.swift|permissionRow(HostInputPermission.listName(), granted: session.canControl,
apple/MacHost/EightRemoteHostApp.swift|purpose: HostInputPermission.guidance(),
apple/MacHost/EightRemoteHostApp.swift|pane: HostInputPermission.settingsPane())
apple/MacHost/EightRemoteHostApp.swift|Text("Needs \(HostInputPermission.listName()) permission.")
WORDS
# Outside the region only the two Debug-only scroll-trial guards may still ask for Accessibility trust alone.
outside=$(sed '/^\/\/ BEGIN HostInputPermission$/,/^\/\/ END HostInputPermission$/d' "$session" | grep -c 'AXIsProcessTrusted()' || true)
[ "$outside" = 2 ] || { echo "FAIL expected 2 Debug-only AXIsProcessTrusted() checks outside the region, found $outside" >&2; exit 1; }
cp apple/Tests/HostInputPermissionProbe.swift "$scratch/main.swift"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 \
  "$scratch/HostInputPermission.swift" "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe"

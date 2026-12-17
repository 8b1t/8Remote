#!/bin/bash
# Which scene phases keep the Viewer's connection (the policy), and that each platform's branch of the scene
# handler passes its own platform to it. On iOS a system alert (first-run Local Network question) keeps it.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
app=apple/Viewer/EightRemoteViewerApp.swift
{
  printf 'import SwiftUI\n'
  sed -n '/^\/\/ BEGIN ViewerScenePolicy$/,/^\/\/ END ViewerScenePolicy$/p' "$app"
} > "$scratch/ViewerScenePolicy.swift"
grep -q 'enum ViewerScenePolicy' "$scratch/ViewerScenePolicy.swift" || { echo "FAIL $app has no ViewerScenePolicy region" >&2; exit 1; }
# The scene handler must pass iOS: true in its iOS branch and iOS: false in the other, and setSceneActive may be
# called nowhere else in the file.
python3 -I - "$app" <<'PY2' || exit 1
import re, sys
text = open(sys.argv[1]).read()
handler = re.search(r"\.onChange\(of: phase, initial: true\) \{ _, phase in\n(.*?)\n            \}\n", text, re.S)
if not handler:
    sys.exit("FAIL no .onChange(of: phase, initial: true) handler")
body = handler.group(1)
branch = re.search(r"#if os\(iOS\)\n(.*?)\n\s*#else\n(.*?)\n\s*#endif", body, re.S)
if not branch:
    sys.exit("FAIL the scene handler has no #if os(iOS) / #else branch")
ios, other = branch.group(1), branch.group(2)
if "session.setSceneActive(ViewerScenePolicy.keepsConnection(phase, iOS: true))" not in ios:
    sys.exit("FAIL the iOS branch does not pass iOS: true")
if "session.setSceneActive(ViewerScenePolicy.keepsConnection(phase, iOS: false))" not in other:
    sys.exit("FAIL the Mac branch does not pass iOS: false")
if text.count("setSceneActive(") != 2:
    sys.exit(f"FAIL setSceneActive is called {text.count('setSceneActive(')} times in the file, expected the two branches")
PY2
cp apple/Tests/ViewerScenePolicyProbe.swift "$scratch/main.swift"
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 \
  "$scratch/ViewerScenePolicy.swift" "$scratch/main.swift" -o "$scratch/probe"
"$scratch/probe"

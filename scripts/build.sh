#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache .build/logs
cargo build --release --locked --offline --workspace
if [ ! -f EightRemote.xcodeproj/project.pbxproj ]; then
  if command -v xcodegen >/dev/null 2>&1; then
    xcodegen generate --spec project.yml
  else
    printf 'XcodeGen is required to generate the missing project.\n' >&2
    exit 1
  fi
fi
for scheme in EightRemoteHost EightRemoteViewerMac; do
  # Keep the host's ordinary development executable layout for local TCC continuity.
  swift_optimization=-O
  if [ "$scheme" = EightRemoteHost ]; then swift_optimization=-Onone; fi
  xcodebuild -project EightRemote.xcodeproj -scheme "$scheme" -configuration Debug \
    -destination 'generic/platform=macOS' -derivedDataPath .build/DerivedData \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO SWIFT_OPTIMIZATION_LEVEL="$swift_optimization" \
    CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" build > ".build/logs/$scheme.log" 2>&1 || {
      tail -n 70 ".build/logs/$scheme.log"; exit 1;
    }
  printf '%s build succeeded\n' "$scheme"
done
xcodebuild -project EightRemote.xcodeproj -scheme EightRemoteViewer -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO SWIFT_OPTIMIZATION_LEVEL=-O \
  CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" build > .build/logs/EightRemoteViewer.log 2>&1 || {
    tail -n 70 .build/logs/EightRemoteViewer.log; exit 1;
  }
printf 'EightRemoteViewer iOS SDK build succeeded (unsigned; not installed)\n'

#!/usr/bin/env bash
# A released viewer leaves no record of a session on the device. Development builds keep the performance numbers of the
# last five minutes in the caches folder, where scripts/inspect-pipeline.sh reads them.
# Runs the real viewer session, built once as a released app and once as a development build, each with a home folder of
# its own. It tries to reach a Mac that is not there: the record begins with the attempt.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/viewer-record"
rm -rf "$build_dir/home-released" "$build_dir/home-development"
mkdir -p "$build_dir/home-released" "$build_dir/home-development"
cat > "$build_dir/main.swift" <<'SWIFT'
import Foundation

enum ViewerRoutePersistence {
    static func update(pairing: SavedHost, routes: [LocalRouteCandidate], updatedAt: Date) async {}
}
Task { @MainActor in
    let session = ViewerSession()
    // Nobody listens on port 9 of this Mac.
    session.connect(ConnectionInvite(host: "127.0.0.1", port: 9, key: Data(repeating: 7, count: 32)).url)
    try? await Task.sleep(nanoseconds: 700_000_000)
    guard !session.connected else { print("FAIL: connected to a Mac that is not there"); exit(1) }
    session.disconnect()
    try? await Task.sleep(nanoseconds: 700_000_000)
    exit(0)
}
RunLoop.main.run()
SWIFT
shared=(); for f in apple/Shared/*.swift; do [[ $f == */RustCore.swift ]] || shared+=("$f"); done
viewer=(); for f in apple/Viewer/*.swift; do [[ $f == */EightRemoteViewerApp.swift ]] || viewer+=("$f"); done
build() { # name, flags
    local name=$1; shift
    xcrun swiftc "$@" -Onone -wmo -num-threads 4 -swift-version 5 -suppress-warnings -target arm64-apple-macosx15.0 \
        -module-cache-path "$build_dir/module-cache-$name" "${shared[@]}" "${viewer[@]}" "$build_dir/main.swift" \
        -o "$build_dir/$name"
}
build released & released=$!
build development -D DEBUG & development=$!
wait "$released"
wait "$development"
left() { find "$build_dir/home-$1" -type f ! -path '*/Library/Preferences/*' | sed "s#^$build_dir/home-$1/##"; }
for name in released development; do CFFIXED_USER_HOME="$build_dir/home-$name" "$build_dir/$name"; done
record=Library/Caches/8Remote/live-pipeline-telemetry.json
[[ "$(left development)" == *"$record"* ]] || { echo "FAIL: a development build no longer keeps $record"; exit 1; }
if [[ -n "$(left released)" ]]; then echo "FAIL: a released viewer leaves on the device: $(left released)"; exit 1; fi
if LC_ALL=C grep -aq 'live-pipeline-telemetry' "$build_dir/released"; then echo 'FAIL: a released viewer still knows the file'; exit 1; fi
echo 'viewer record: only development builds keep one'

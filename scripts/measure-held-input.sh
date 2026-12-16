#!/usr/bin/env bash
# Measures whether keys and a mouse button that a process posted as pressed, the Host's way, stay held
# after that process is killed with SIGKILL (as a crash or Force Quit ends the Host). See
# apple/Tests/HeldInputProbe.swift. This is not a test: `run` POSTS REAL INPUT on this Mac (a left click
# into the probe's own window, Shift and F20), so it needs the owner's consent and an Accessibility
# grant that the owner gives the probe app themselves.
#
#   build     builds the probe app once; it refuses to replace an existing one, whose grant is tied
#             to its code hash, unless given --rebuild
#   check     says whether the probe app may post events (posts nothing)
#   request   shows the system's own Accessibility request for the probe app, then waits up to ten
#             minutes until the owner has turned it on (posts nothing)
#   run --post-real-input
#             runs the measurement: about ten seconds in which nobody may use the keyboard or mouse
#
# The probe app is started with `open`, so that macOS checks its own grant, not the grant of whatever
# started this script.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."
folder="$PWD/.build/held-input"
app="$folder/8Remote Input Hold Probe.app"
mode="${1:-}"

launch() {
    local output="$folder/launch-output.txt"
    rm -f "$output"
    open -W -n --stdout "$output" --stderr "$output" "$app" --args "$@"
    cat "$output"
}

case "$mode" in
build)
    if [ -e "$app" ] && [ "${2:-}" != "--rebuild" ]; then
        echo "The probe app exists already; a rebuild would void its Accessibility grant. Use: build --rebuild" >&2
        exit 1
    fi
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$folder/results"
    xcrun swiftc -parse-as-library -swift-version 5 -O apple/Tests/HeldInputProbe.swift \
        -o "$app/Contents/MacOS/HeldInputProbe"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>HeldInputProbe</string>
    <key>CFBundleIdentifier</key><string>com.eightremote.probe.input-hold</string>
    <key>CFBundleName</key><string>8Remote Input Hold Probe</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
</dict>
</plist>
PLIST
    codesign --force --sign - --identifier com.eightremote.probe.input-hold "$app"
    codesign -dvvv "$app" 2>&1 | grep -E '^(Identifier|CDHash)='
    ;;
check)
    launch --check
    ;;
request)
    launch --request
    ;;
run)
    if [ "${2:-}" != "--post-real-input" ]; then
        echo "run posts real input on this Mac. Use: run --post-real-input (only with the owner's consent)" >&2
        exit 1
    fi
    [ -d "$app" ] || { echo "Build the probe app first." >&2; exit 1; }
    mkdir -p "$folder/results"
    result="$folder/results/held-input-$(date -u +%Y%m%dT%H%M%SZ).json"
    launch --measure --out "$result"
    # `open -W` returns at once if it cannot find the app's process; the probe writes its result last.
    for _ in $(seq 1 300); do [ -f "$result" ] && break; sleep 0.1; done
    [ -f "$result" ] || { echo "FAIL the probe wrote no result" >&2; exit 1; }
    python3 - "$result" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
names = {value: key for key, value in result['eventTypes'].items()}
keys = {value: key for key, value in result['keyCodes'].items()}
print('macOS', result['macOS'], '| granted', result['granted'])
for sample in result['samples']:
    held = [key for key in sorted(sample) if key not in ('phase', 't') and sample[key]]
    print(f"  {sample['phase']:<36} held: {', '.join(held) or 'nothing'}")
for event in result['events']:
    name = names.get(event['type'], str(event['type']))
    key = keys.get(event.get('keyCode'), event.get('keyCode', ''))
    when = 'after kill' if event['afterKill'] else 'before kill'
    print(f"  event {event['t']:>8.3f} s {when:<11} {name:<16} {key!s:<6} flags {event['flags']:#x}"
          f" from pid {event.get('sourcePID')} state {event.get('sourceState')}")
for note in result['notes']:
    print('  note:', note)
print('Result:', sys.argv[1].split('/.build/')[-1] if '/.build/' in sys.argv[1] else sys.argv[1])
PY
    ;;
*)
    sed -n '2,16p' "$0" >&2
    exit 2
    ;;
esac

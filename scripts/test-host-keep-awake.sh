#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-keep-awake"
mkdir -p "$build_dir/module-cache"
for name in $(env | sed -n 's/^\(EIGHTREMOTE_[A-Z0-9_]*\)=.*/\1/p'); do unset "$name"; done

cargo build --locked --offline --release -p eightremote-core
for configuration in release debug; do
    flags=()
    [ "$configuration" = debug ] && flags=(-D DEBUG)
    xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 ${flags[@]+"${flags[@]}"} \
        -module-cache-path "$build_dir/module-cache" \
        apple/Shared/*.swift apple/MacHost/{HostCapture,HostInput,HostSession,HostVideoEncoder}.swift \
        apple/Tests/HostKeepAwakeProbe.swift target/release/libeightremote_core.a \
        -o "$build_dir/probe-$configuration"
    "$build_dir/probe-$configuration"
done

python3 - apple/MacHost/HostSession.swift apple/MacHost/EightRemoteHostApp.swift <<'PY'
import re, sys
from pathlib import Path

def fold(text):
    return re.sub(r'\s+', ' ', re.sub(r'//[^\n]*', '', text))

session = fold(Path(sys.argv[1]).read_text())
app = fold(Path(sys.argv[2]).read_text())

if session.count('final class HostKeepAwake ') != 1:
    sys.exit('FAIL: HostKeepAwake must be defined once in HostSession.swift')
for piece in (
    '@Published private(set) var sharing = false { didSet { updateKeepAwake() } }',
    '@Published private(set) var isQuitting = false { didSet { updateKeepAwake() } }',
    '@Published private(set) var keepAwake = UserDefaults.standard.bool(forKey: "keepAwake")',
    'func setKeepAwake(_ enabled: Bool) {',
    'keepAwakeAssertion.setActive(keepAwake && sharing && !isQuitting)',
):
    if piece not in session:
        sys.exit(f'FAIL: missing in HostSession.swift: {piece}')

view_start = app.index('Text("Keep Mac awake while sharing")')
view_toggle_end = app.index('.disabled(session.isQuitting)', view_start)
view_block = app[view_start:view_toggle_end]
for piece in (
    'Toggle("Keep Mac awake while sharing", isOn: Binding( get: { session.keepAwake }, set: { session.setKeepAwake($0) } ))',
):
    if piece not in view_block:
        sys.exit(f'FAIL: HostView keep-awake toggle wiring mismatch: {piece}')
if 'session.sharing' in view_block:
    sys.exit('FAIL: HostView keep-awake toggle must not be disabled by session.sharing')

menu_start = app.index('Toggle("Keep Mac Awake While Sharing"')
menu_end = app.index('.disabled(session.isQuitting)', menu_start)
menu_block = app[menu_start:menu_end]
for piece in (
    'get: { session.keepAwake }',
    'set: { session.setKeepAwake($0) }',
):
    if piece not in menu_block:
        sys.exit(f'FAIL: HostMenuBarMenu keep-awake toggle wiring mismatch: {piece}')

print('PASS host keep-awake source wiring check')
PY

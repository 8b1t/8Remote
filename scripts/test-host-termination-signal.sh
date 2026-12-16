#!/usr/bin/env bash
# Checks the Host's SIGTERM handling: the signal takes the ordinary quit path, which releases held
# remote input and clears a copied invite, instead of ending the process at once. A quit that does not
# end, a main thread that does not run, or a second SIGTERM still end the process as SIGTERM would have.
# The probe runs HostTerminationSignal in child processes of its own and signals only those; their quit
# path clears a copy on a private named pasteboard, never the general one, and nothing posts input.
# The wiring into the app is pinned as source text; a text check notices a change of form, not of
# behaviour, and says so.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-termination-signal"
mkdir -p "$build_dir"
app=apple/MacHost/EightRemoteHostApp.swift
session=apple/MacHost/HostSession.swift
{
    printf 'import AppKit\n'
    sed -n '/^\/\/ BEGIN HostTerminationSignal$/,/^\/\/ END HostTerminationSignal$/p' "$app"
    sed -n '/^\/\/ BEGIN HostInvitePasteboard$/,/^\/\/ END HostInvitePasteboard$/p' "$session"
} > "$build_dir/Signal.swift"
if ! grep -q 'enum HostTerminationSignal' "$build_dir/Signal.swift"; then
    echo "FAIL $app has no HostTerminationSignal section" >&2
    exit 1
fi
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Signal.swift" \
    apple/Tests/HostTerminationSignalProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

python3 - "$app" "$session" <<'PY'
import re, sys
from pathlib import Path

app = Path(sys.argv[1]).read_text()
session = Path(sys.argv[2]).read_text()

def body(source, signature):
    start = source.index(signature)
    opening = source.index('{', start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]

def fold(text):
    return re.sub(r'\s+', ' ', re.sub(r'//[^\n]*', '', text))

def changed(what, detail):
    print(f'FAIL the source no longer has the form pinned here for {what}. {detail}', file=sys.stderr)
    print('     This is a check of text, not of behaviour: if the behaviour is unchanged, update the piece in '
          'scripts/test-host-termination-signal.sh.', file=sys.stderr)
    sys.exit(1)

def ordered(what, text, *pieces):
    position = 0
    for piece in pieces:
        found = text.find(piece, position)
        if found < 0:
            changed(what, f'Missing, or out of order: {piece}')
        position = found + len(piece)

if app.count('enum HostTerminationSignal ') != 1:
    changed('the signal handling', 'HostTerminationSignal has to be defined once.')
section = app[app.index('// BEGIN HostTerminationSignal'):app.index('// END HostTerminationSignal')]
outside = app.replace(section, '') + session
for call in ('signal(SIG', 'sigaction(', 'makeSignalSource('):
    if call in outside:
        changed('the signal handling', f'Something outside HostTerminationSignal handles signals: {call}')

delegate = fold(body(app, 'private final class HostAppDelegate: NSObject, NSApplicationDelegate {'))
ordered('the delegate', delegate, 'let session = HostSession()', 'private var terminationSignal: DispatchSourceSignal?')
start = app.index('    func applicationDidFinishLaunching(')
launch = fold(app[start:app.index('\n    }\n', start)])
# The handler is installed at every launch, before anything can return, and asks AppKit to quit.
ordered('the launch', launch,
        'HostLifecycleLog.record(.launched)',
        'terminationSignal = HostTerminationSignal.install { '
        'HostLifecycleLog.record(.terminationSignal) NSApp.terminate(nil) }')
if launch[:launch.index('terminationSignal = ')].count('return') != 0:
    changed('the launch', 'It can return before the SIGTERM handler is installed.')
if app.count('HostTerminationSignal.install') != 1:
    changed('the launch', 'HostTerminationSignal is installed more than once.')

# The quit path the signal takes releases held input: the quit handler reaches beginQuitDrain() (pinned in
# scripts/test-invite-pasteboard.sh), which stops sharing unless a stop is already waiting for the Viewer,
# and stopSharing() reaches stop() on both of its branches; stop() and tearDownCandidate() release input
# (pinned whole in scripts/test-system-stop-wiring.sh).
quit = fold(body(session, '    func beginQuitDrain() {'))
ordered('quitting', quit, 'clearCopiedInvite()', 'guard !isQuitting else { return }', 'isQuitting = true',
        'if gracefulPeerStop == nil { stopSharing() }')
stopping = fold(body(session, '    func stopSharing() {'))
ordered('Stop Sharing', stopping, 'guard authenticated, let channel, let candidateID else { stop() return }',
        'self.channel = nil', 'stop()')
print('Host termination signal wiring pinned')
PY

#!/usr/bin/env bash
# Checks how Copy Invite treats the clipboard: the invite carries the nspasteboard.org
# concealed and transient markers, and is cleared after two minutes or at quit unless
# something else was copied since. A Host that ends without its quit path leaves a record
# of its copy, and the next launch clears the copy if that Host has ended and nothing was
# copied since in the same login session. The probe works on a private named pasteboard
# and a temporary folder, never on the general pasteboard or the Host's record folder.
# The wiring into HostSession and the app is pinned as source text; a text check notices
# a change of form, not of behaviour, and says so.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/invite-pasteboard"
mkdir -p "$build_dir"
session=apple/MacHost/HostSession.swift
{
    printf 'import AppKit\n'
    sed -n '/^\/\/ BEGIN HostInvitePasteboard$/,/^\/\/ END HostInvitePasteboard$/p' "$session"
} > "$build_dir/Pasteboard.swift"
if ! grep -q 'enum HostInvitePasteboard' "$build_dir/Pasteboard.swift"; then
    echo "FAIL $session has no HostInvitePasteboard section" >&2
    exit 1
fi
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Pasteboard.swift" \
    apple/Tests/InvitePasteboardProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

python3 - "$session" apple/MacHost/EightRemoteHostApp.swift <<'PY'
import re, sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()

def body(signature):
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
          'scripts/test-invite-pasteboard.sh.', file=sys.stderr)
    sys.exit(1)

def ordered(what, text, *pieces):
    position = 0
    for piece in pieces:
        found = text.find(piece, position)
        if found < 0:
            changed(what, f'Missing, or out of order: {piece}')
        position = found + len(piece)

if source.count('enum HostInvitePasteboard ') != 1:
    changed('the pasteboard type', 'HostInvitePasteboard has to be defined once.')
writes = re.findall(r'NSPasteboard\.general\.(?:setString|setData|setPropertyList|writeObjects|declareTypes|addTypes'
                    r'|clearContents|prepareForNewContents)', source)
if writes:
    changed('the only clipboard write', 'HostSession writes the general pasteboard outside HostInvitePasteboard: '
            + ', '.join(writes))

copy = fold(body('    func copyInvite() {'))
ordered('Copy Invite', copy,
        'guard let invite else { return }',
        'clearCopiedInvite()',
        'guard let written = HostInvitePasteboard.write(invite.url, to: .general) else { return }',
        # Without its record a crash would leave the copy for good: no record, no copy.
        'guard HostInvitePasteboard.saveOwnRecord(changeCount: written) else { '
        'HostInvitePasteboard.clear(.general, ifStill: written) return }',
        'copiedInviteChangeCount = written',
        'Task.sleep(until: .now + .seconds(HostInvitePasteboard.lifetimeSeconds), clock: .continuous)',
        'guard !Task.isCancelled',
        'clearCopiedInvite()')

clear = fold(body('    private func clearCopiedInvite() {'))
ordered('the clearing', clear,
        'inviteClipboardClear?.cancel()',
        'if let copiedInviteChangeCount { ',
        'HostInvitePasteboard.clear(.general, ifStill: copiedInviteChangeCount)',
        'HostInvitePasteboard.removeOwnRecord() }',
        'copiedInviteChangeCount = nil')
for call, count in (('HostInvitePasteboard.saveOwnRecord(', 1), ('HostInvitePasteboard.removeOwnRecord(', 1),
                    ('HostInvitePasteboard.clearLeftovers(', 0), ('HostInvitePasteboard.save(', 0)):
    if source.count(call) != count:
        changed('the copy record', f'HostSession calls {call} {source.count(call)} times, expected {count}.')

quit = fold(body('    func beginQuitDrain() {'))
ordered('quitting', quit, 'clearCopiedInvite()')
# The app's quit handler reaches beginQuitDrain() before it can answer.
app = Path(sys.argv[2]).read_text()
start = app.index('    func applicationShouldTerminate(')
terminate = fold(app[start:app.index('\n    }\n', start)])
ordered('the quit handler', terminate,
        'guard quitTimer == nil else { return .terminateLater }',
        'session.beginQuitDrain()',
        'return .terminateNow')
if terminate[:terminate.index('session.beginQuitDrain()')].count('return') != 1:
    changed('the quit handler', 'It can return before session.beginQuitDrain(), so a quit could keep the copied invite.')
# Every launch, whatever the role, clears a copy that an ended Host left behind, before anything else can copy.
start = app.index('    func applicationDidFinishLaunching(')
launch = fold(app[start:app.index('\n    }\n', start)])
ordered('the launch', launch,
        'HostLifecycleLog.record(.launched)',
        'let leftovers = HostInvitePasteboard.clearLeftovers(.general)')
if launch[:launch.index('HostInvitePasteboard.clearLeftovers(')].count('return') != 0:
    changed('the launch', 'It can return before the leftover copy is cleared.')
if app.count('HostInvitePasteboard.') != 1:
    changed('the launch', 'The app file uses HostInvitePasteboard elsewhere than at launch.')
print('Copy Invite clipboard handling pinned')
PY

#!/usr/bin/env bash
# Checks that the Host accepts direct connections only from private sources:
# loopback, RFC 1918, 100.64.0.0/10, link-local and IPv6 unique-local. One-shot
# sharing listens on every interface, so the check runs before the handshake. The
# policy runs in a probe. Its use in both TCP accept paths is pinned as source text;
# a text check notices a change of form, not of behaviour, and says so.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/peer-address-policy"
mkdir -p "$build_dir"
session=apple/MacHost/HostSession.swift
{
    printf 'import Foundation\nimport Network\n'
    sed -n '/^\/\/ BEGIN HostPeerAddressPolicy$/,/^\/\/ END HostPeerAddressPolicy$/p' "$session"
} > "$build_dir/Policy.swift"
if ! grep -q 'enum HostPeerAddressPolicy' "$build_dir/Policy.swift"; then
    echo "FAIL $session has no HostPeerAddressPolicy section" >&2
    exit 1
fi
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Policy.swift" \
    apple/Tests/PeerAddressPolicyProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

python3 - "$session" <<'PY'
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
          'scripts/test-peer-address-policy.sh.', file=sys.stderr)
    sys.exit(1)

def ordered(what, text, *pieces):
    position = 0
    for piece in pieces:
        found = text.find(piece, position)
        if found < 0:
            changed(what, f'Missing, or out of order: {piece}')
        position = found + len(piece)

if source.count('enum HostPeerAddressPolicy ') != 1:
    changed('the policy type', 'HostPeerAddressPolicy has to be defined once.')
handlers = source.count('newConnectionHandler = {')
if handlers != 3:
    changed('the accept paths', f'Three newConnectionHandler sites are expected (two TCP, one Debug QUIC group); found {handlers}.')

primary = fold(body('    private func installTCPConnectionHandler(_ listener: NWListener, display: SCDisplay, sessionID id: UUID) {'))
ordered('the primary listener', primary,
        'guard HostPeerAddressPolicy.allows(connection.endpoint) else {',
        'self.refuseOutsidePeer(connection, reusable: invite.persistentID != nil)',
        'return',
        'self.openChannel(connection, invite: invite, display: display, sessionID: id)')

local = fold(body('    private func bindLocalRouteListener('))
ordered('the local route listeners', local,
        'listener.newConnectionHandler = {',
        'guard HostPeerAddressPolicy.allows(connection.endpoint) else {',
        'self.refuseOutsidePeer(connection, reusable: true)',
        'return',
        'self.openChannel(connection, invite: invite, display: display, sessionID: id, localRoute: route)')

refusal = fold(body('    private func refuseOutsidePeer('))
ordered('the refusal', refusal, 'connection.cancel()', 'state = waitingForViewerState(reusable: reusable)')

# One-shot sharing advertises this Mac's address and starts only when it is private.
start = fold(body('    func start(requireExistingSavedIdentity: Bool = false) {'))
ordered('the start of one-shot sharing', start,
        'let address = localAddress',
        'if !requestedRelay && reusableEndpoint == nil && address == "Unavailable" {',
        'if !requestedRelay && reusableEndpoint == nil && !HostPeerAddressPolicy.allows(literal: address) {',
        'state = "This Mac',
        'return',
        'sharing = true')
print('Peer address checks pinned in both TCP accept paths and at the start of one-shot sharing')
PY

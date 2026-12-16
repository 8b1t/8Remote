#!/usr/bin/env bash
# Checks the encoder progress watch: a capture whose encoder holds submitted frames
# without any callback for the limit fails closed, so the Viewer never keeps remote
# input over a frozen picture. The policy runs in a probe. Its wiring into
# HostCapture is pinned as source text; a text check notices a change of form, not
# of behaviour, and says so.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/encoder-progress-watch"
mkdir -p "$build_dir"
capture=apple/MacHost/HostCapture.swift
{
    printf 'import Foundation\n'
    sed -n '/^\/\/ BEGIN HostEncoderProgressWatch$/,/^\/\/ END HostEncoderProgressWatch$/p' "$capture"
} > "$build_dir/Watch.swift"
if ! grep -q 'struct EncoderProgressWatch' "$build_dir/Watch.swift"; then
    echo "FAIL $capture has no HostEncoderProgressWatch section" >&2
    exit 1
fi
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Watch.swift" \
    apple/Tests/EncoderProgressWatchProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

python3 - "$capture" <<'PY'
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
          'scripts/test-encoder-progress-watch.sh.', file=sys.stderr)
    sys.exit(1)

def ordered(what, text, *pieces):
    position = 0
    for piece in pieces:
        found = text.find(piece, position)
        if found < 0:
            changed(what, f'Missing, or out of order: {piece}')
        position = found + len(piece)

if source.count('struct EncoderProgressWatch ') != 1:
    changed('the watch type', 'EncoderProgressWatch has to be defined once.')
if len(re.findall(r'private var encoderProgress = EncoderProgressWatch\(\)', source)) != 1:
    changed('the watch state', 'HostCapture has to hold one encoderProgress.')
# Only the pinned places feed the watch or add a pending frame: another one could trip a healthy
# session (a frame added without a submission) or hide a silent encoder (progress on capture).
for piece, expected in [('pendingEncodes.append(', 1), ('encoderProgress.submitted(', 1),
                        ('encoderProgress.progressed(', 2), ('encoderProgress.stall(', 1)]:
    if source.count(piece) != expected:
        changed('the places that feed the watch', f'{piece} occurs {source.count(piece)} times; {expected} expected.')
if re.search(r'encoderProgress\s*=', source.replace('private var encoderProgress = EncoderProgressWatch()', '', 1)):
    changed('the watch state', 'encoderProgress is replaced somewhere; only the pinned calls may change it.')

encode = fold(body('    private func encode(_ frame: RawFrame, with encoder: VTCompressionSession) {'))
ordered('a submission', encode,
        'encoderProgress.submitted(at: DispatchTime.now().uptimeNanoseconds, idleBefore: pendingEncodes.isEmpty)',
        'pendingEncodes.append(timestamp)')
ordered('a handled callback', encode,
        'guard !self.stopped, !self.failed, self.pendingEncodes.contains(timestamp), '
        'self.completedEncodes[timestamp] == nil else { return }',
        'self.encoderProgress.progressed(at: handledAt)',
        'self.completedEncodes[timestamp] = {')
ordered('a frame the encoder dropped at submission', encode,
        '} else if encodeFlags.contains(.frameDropped) {',
        'encoderProgress.progressed(at: DispatchTime.now().uptimeNanoseconds)',
        'completedEncodes[timestamp] = { [weak self] in self?.discardDroppedEncode(timestamp) }')

metrics = fold(body('    private func publishMetrics() {'))
ordered('the once-a-second check', metrics,
        'guard !stopped, !failed else { return }',
        'failTransport("Viewer stopped acknowledging decoded video")',
        'if let stalled = encoderProgress.stall(at: now.uptimeNanoseconds, pending: pendingEncodes.count) { '
        'failCapture(.encodeStalled, details: FailureDetails(stalledMilliseconds: Int(stalled / 1_000_000))) '
        'return }')

stages = fold(body('    private enum FailureStage: Int {'))
ordered('the failure stage', stages, 'case encodeStalled', 'case .encodeStalled: return "')
print('Encoder progress watch wiring pinned')
PY

#!/usr/bin/env bash
# Checks HostInput when macOS cannot create an event: a press that fails is not
# recorded as held, a release that fails stays held for releaseAll to try again,
# text is posted as a pair or not at all, and execute reports the failure so the
# session can turn remote input off. HostInput's own execute, releaseAll, key and
# mouse are copied into a harness whose event factories can fail and whose post()
# only records (the event, its flags, click state, autorepeat, text and location): the probe
# posts no event anywhere. How the session and the window react is pinned as source
# text; a text check notices a change of form, not of behaviour.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-input-failure"
mkdir -p "$build_dir"
python3 - apple/MacHost/HostInput.swift "$build_dir/InputHarness.swift" <<'PY'
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()

def block(signature):
    try:
        start = source.index(signature)
    except ValueError:
        print(f'FAIL HostInput.swift no longer has: {signature.strip()}', file=sys.stderr)
        sys.exit(1)
    opening = source.index('{', start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end].replace('private func ', 'func ').replace('private enum ', 'enum ') \
        .replace('private struct ', 'struct ')

discardable = '    @discardableResult\n'
copied = [
    block('struct ScrollQuantizer {'),
    block('    private struct Click {'),
    block('    private enum MousePhase {'),
    block('    private enum Posting {'),
    discardable + block('    func execute(_ message: InputMessage, repeatedBackspace: Bool = false) -> Bool {'),
    discardable + block('    func releaseAll() -> Bool {'),
    block('    private func resetScrollCarry() {'),
    discardable + block('    private func key(code: UInt16, pressed: Bool, flags: CGEventFlags, autorepeat: Bool = false) -> Posting {'),
    discardable + block('    private func mouse(button: Int, phase: MousePhase, flags: CGEventFlags) -> Posting {'),
]
harness = '''import AppKit

struct InputMessage {
    var v = 1
    var seq: UInt64 = 1
    var kind: String
    var x: Double?
    var y: Double?
    var button: Int?
    var keyCode: UInt16?
    var text: String?
    var dx: Double?
    var dy: Double?
    var modifiers: UInt64?
    init(kind: String, x: Double? = nil, y: Double? = nil, button: Int? = nil, keyCode: UInt16? = nil,
         text: String? = nil, dy: Double? = nil, modifiers: UInt64? = nil) {
        self.kind = kind; self.x = x; self.y = y; self.button = button
        self.keyCode = keyCode; self.text = text; self.dy = dy; self.modifiers = modifiers
    }
}

''' + copied[0] + '''

final class InputHarness {
    let source: CGEventSource? = nil
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    var nonzeroScrollEvents = 0
    var roundedZeroScrollEvents = 0
    var scrollQuantizer = ScrollQuantizer()
    var scrollAnchor: CGPoint?
    var scrollModifiers: UInt64?
    var lastScrollTime: TimeInterval?
    var mouseRemX = 0.0
    var mouseRemY = 0.0
    var keys = Set<UInt16>()
    var backspaceDownOnWire = false
    var buttons: [Int] = []
    var point = CGPoint.zero
    var lastClick: Click?
    var activeClickCounts: [Int: Int] = [:]
    var failing: Set<String> = []
    var posted: [String] = []
    struct Detail { var flags: CGEventFlags; var clicks: Int64; var autorepeat: Int64; var text: String; var location: CGPoint }
    var details: [Detail] = []

    // A modifier key code makes a flagsChanged event, so the edge is tagged here.
    func keyboardEvent(code: UInt16, down: Bool) -> CGEvent? {
        guard !failing.contains("key \\(code) \\(down ? "down" : "up")"),
              let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return nil }
        event.setIntegerValueField(.eventSourceUserData, value: down ? 1 : 2)
        return event
    }

    func mouseEvent(_ type: CGEventType, button: CGMouseButton) -> CGEvent? {
        failing.contains(Self.describe(type)) ? nil
            : CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    }

    func scrollEvent(vertical: Int32, horizontal: Int32) -> CGEvent? {
        failing.contains("scroll") ? nil
            : CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0)
    }

    func post(_ event: CGEvent) {
        var length = 0
        var units = [UniChar](repeating: 0, count: 64)
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
        details.append(Detail(flags: event.flags, clicks: event.getIntegerValueField(.mouseEventClickState),
                              autorepeat: event.getIntegerValueField(.keyboardEventAutorepeat),
                              text: String(utf16CodeUnits: units, count: length), location: event.location))
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let edge = event.getIntegerValueField(.eventSourceUserData)
            posted.append("key \\(code) \\(edge == 1 ? "down" : edge == 2 ? "up" : "untagged")")
        case .scrollWheel:
            posted.append("scroll")
        default:
            posted.append(Self.describe(event.type))
        }
    }

    static func describe(_ type: CGEventType) -> String {
        switch type {
        case .mouseMoved: return "move"
        case .leftMouseDown: return "mouse 0 down"
        case .leftMouseUp: return "mouse 0 up"
        case .leftMouseDragged: return "mouse 0 drag"
        case .rightMouseDown: return "mouse 1 down"
        case .rightMouseUp: return "mouse 1 up"
        case .rightMouseDragged: return "mouse 1 drag"
        case .otherMouseDown: return "mouse 2 down"
        case .otherMouseUp: return "mouse 2 up"
        case .otherMouseDragged: return "mouse 2 drag"
        default: return "other \\(type.rawValue)"
        }
    }

''' + '\n\n'.join(copied[1:]) + '\n}\n'
Path(sys.argv[2]).write_text(harness)
PY
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/InputHarness.swift" \
    apple/Tests/HostInputFailureProbe.swift -o "$build_dir/probe"
# The probe must not post input or move the pointer: refuse to run a build that links
# any of the listed calls that do, and stop if the check itself cannot run.
symbols=$(nm -u "$build_dir/probe")
forbidden='_CGEvent(Tap)?Post|_CGPost|_CGWarpMouseCursorPosition|_CGDisplayMoveCursorToPoint|_IOHIDPostEvent|_IOHIDSetMouseLocation'
listed=0
grep -E "$forbidden" <<<"$symbols" || listed=$?
if [ "$listed" -ne 1 ]; then
    echo "FAIL the input probe links a listed call that posts input or moves the pointer, or the check failed; it was not run" >&2
    exit 1
fi
"$build_dir/probe"

python3 - apple/MacHost/HostInput.swift apple/MacHost/HostSession.swift apple/MacHost/EightRemoteHostApp.swift <<'PY'
import re, sys
from pathlib import Path

def fold(text):
    return re.sub(r'\s+', ' ', re.sub(r'//[^\n]*', '', text))

def changed(what, detail):
    print(f'FAIL the source no longer has the form pinned here for {what}. {detail}', file=sys.stderr)
    print('     This is a check of text, not of behaviour: if the behaviour is unchanged, update the piece in '
          'scripts/test-host-input-failure.sh.', file=sys.stderr)
    sys.exit(1)

def ordered(what, text, *pieces):
    position = 0
    for piece in pieces:
        found = text.find(piece, position)
        if found < 0:
            changed(what, f'Missing, or out of order: {piece}')
        position = found + len(piece)

host_input = fold(Path(sys.argv[1]).read_text())
# Outside Debug, every event HostInput creates goes through the factories, and every post through post().
plain = re.sub(r'#if DEBUG.*?#endif', ' ', Path(sys.argv[1]).read_text(), flags=re.S)
direct = re.findall(r'CGEvent\((?:keyboardEventSource|mouseEventSource|scrollWheelEvent2Source):', plain)
if len(direct) != 3:
    changed('the event factories', f'Expected the three factories to be the only keyboard/mouse/scroll CGEvent creators; found {len(direct)}.')
posts = re.findall(r'\.post\(tap:', plain)
if len(posts) != 1:
    changed('the single post', f'Expected post(_:) to be the only .post(tap:) call outside Debug; found {len(posts)}.')
ordered('the production seams', host_input,
        'private func keyboardEvent(code: UInt16, down: Bool) -> CGEvent? { CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) }',
        'private func mouseEvent(_ type: CGEventType, button: CGMouseButton) -> CGEvent? { CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) }',
        'private func scrollEvent(vertical: Int32, horizontal: Int32) -> CGEvent? { CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) }',
        'private func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }')

session = fold(Path(sys.argv[2]).read_text())
ordered('the session turning remote input off', session,
        'if input?.execute(decoded, repeatedBackspace: repeatedBackspace) == false { '
        'setControlEnabled(false) inputEventFailed = true return }')
ordered('the note clearing when input is allowed again', session,
        'func setControlEnabled(_ enabled: Bool) {',
        'controlEnabled = allowed',
        'if allowed, inputEventFailed { inputEventFailed = false }')
ordered('the note clearing when sharing starts', session,
        'func start(requireExistingSavedIdentity: Bool = false) {',
        'if inputEventFailed { inputEventFailed = false }',
        'sharing = true')
window = fold(Path(sys.argv[3]).read_text())
ordered('the window saying why remote input is off', window,
        'Text("Allow remote input")',
        '} else if session.inputEventFailed && !session.controlEnabled {',
        'Text("Turned off: macOS could not create a keyboard or mouse event.")',
        'Toggle("Allow remote input"')
print('Host input failure wiring pinned')
PY

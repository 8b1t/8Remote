#!/usr/bin/env bash
# The Mac Host takes input on two routes. Clicks and keys come over TCP under one strict count; moves and
# scrolls may come over UDP, where the device counts separately, starting at 1, and datagrams can get lost.
# This runs HostSession's own receiveInput and receiveUDPInput, with the real input guard and the Rust
# library, against that numbering. Nothing is posted anywhere: execute() only records.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/host-udp-input"
mkdir -p "$build_dir/module-cache"
cargo build --locked --offline --release -p eightremote-core
python3 - apple/MacHost/HostSession.swift "$build_dir/main.swift" <<'PY'
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()

def block(signature):
    if source.count(signature) != 1:
        sys.exit(f'FAIL HostSession.swift no longer has exactly one: {signature.strip()}')
    start = source.index(signature)
    opening = source.index(' {\n', start) + 1
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end].replace('private func ', 'func ')

Path(sys.argv[2]).write_text('''import Foundation

final class HostInputDelivery {
    typealias Ticket = Int
    func isActive() -> Bool { true }
    func permitsPosting(_ ticket: Ticket) -> Bool { true }
}
enum HostInputPermission { static func granted() -> Bool { true } }
struct Timing { mutating func add(from: UInt64, to: UInt64 = 0) {} }
struct InputSample { var mainWait = Timing(), handling = Timing(), scrolls = 0 }
final class Capture { func noteRemotePointerEvent() {} }
final class Input {
    var executed: [InputMessage] = []
    func observeValidatedInput(_ message: InputMessage) -> Bool { false }
    func execute(_ message: InputMessage, repeatedBackspace: Bool) -> Bool { executed.append(message); return true }
}

final class Session {
    let inputGuard = HostInputGuard()
    let input: Input? = Input()
    let capture: Capture? = Capture()
    var candidateID: UUID? = UUID()
    var inputSample = InputSample()
    var authenticated = true, controlEnabled = true, hasSentFrame = true, canControl = true, inputEventFailed = false
    var actualExecutedInputs = 0
    var stopReason: String?
    func stop(reason: String) { stopReason = stopReason ?? reason }
    func setControlEnabled(_ enabled: Bool) { controlEnabled = enabled }
    func checkCapturedDisplay() -> Bool { true }

''' + block('    private func receiveInput(_ data: Data, receivedAt: UInt64,') + '\n\n'
    + block('    private func receiveUDPInput(_ data: Data, receivedAt: UInt64) {') + '''

    // The device: ViewerSession.sendNext numbers TCP input, dispatchMoveOrRelativeMove numbers UDP input.
    var sequence: UInt64 = 1, udpInputSeq: UInt64 = 1
    func tcp(_ message: InputMessage) {
        var message = message; message.seq = sequence; sequence += 1
        receiveInput(try! JSONEncoder().encode(message), receivedAt: 0, delivery: HostInputDelivery(), ticket: 0)
    }
    func udp(_ message: InputMessage, lost: Bool = false) {
        var message = message; message.seq = udpInputSeq; udpInputSeq += 1
        if !lost { receiveUDPInput(try! JSONEncoder().encode(message), receivedAt: 0) }
    }
}

func check(_ condition: Bool, _ what: String) {
    guard condition else { print("FAIL \\\\(what)"); exit(1) }
}
let move = InputMessage(kind: "move", seq: 0, x: 0.5, y: 0.5)
let down = InputMessage(kind: "down", seq: 0, x: 0.5, y: 0.5, button: 0)
let up = InputMessage(kind: "up", seq: 0, x: 0.5, y: 0.5, button: 0)

for earlier in [0, 5, 300] {
    let session = Session()
    _ = session.inputGuard.begin()
    for _ in 0..<earlier { session.tcp(move) }
    for number in 0..<200 { session.udp(move, lost: number % 50 == 20) }
    session.udp(InputMessage(kind: "relativeMove", seq: 0, dx: 3, dy: -1))
    session.udp(InputMessage(kind: "scroll", seq: 0, dx: 0, dy: 12))
    let kinds = session.input!.executed.dropFirst(earlier).map(\\\\.kind)
    check(kinds == Array(repeating: "move", count: 196) + ["relativeMove", "scroll"],
          "after \\\\(earlier) TCP inputs only \\\\(kinds.count) of 198 UDP inputs that arrived were used")
    session.tcp(down); session.udp(move); session.tcp(up)
    check(session.stopReason == nil, "a click after UDP moves stopped sharing: \\\\(session.stopReason ?? "")")
    check(session.input!.executed.suffix(3).map(\\\\.kind) == ["down", "move", "up"], "the click did not get through")

    let before = session.input!.executed.count
    for held in [down, up, InputMessage(kind: "keyDown", seq: 0, keyCode: 0), InputMessage(kind: "text", seq: 0, text: "a"),
                 InputMessage(kind: "releaseAll", seq: 0)] { session.udp(held) }
    session.receiveUDPInput(Data(#"{"v":1,"seq":9000,"kind":"move","x":0.5,"y":0.5,"extra":1}"#.utf8), receivedAt: 0)
    session.receiveUDPInput(Data(#"{"v":1,"seq":9001,"kind":"move","x":0.5,"y":0.5,"y":0.6}"#.utf8), receivedAt: 0)
    check(session.input!.executed.count == before && session.stopReason == nil, "UDP let through more than moves and scrolls")

    session.sequence -= 1
    session.tcp(move)
    check(session.stopReason == "Viewer sent invalid input", "a repeated TCP number was accepted")
    session.inputGuard.end()
    session.udp(move)
    check(session.input!.executed.count == before, "input was accepted after the session ended")
}
print("Mac Host UDP input: moves and scrolls keep their own count, clicks and keys stay strict")
'''.replace('\\\\', '\\'))
PY
xcrun swiftc -swift-version 5 -suppress-warnings -target arm64-apple-macosx15.0 -module-cache-path "$build_dir/module-cache" \
    apple/Shared/Protocol.swift apple/Shared/RustCore.swift "$build_dir/main.swift" \
    target/release/libeightremote_core.a -o "$build_dir/probe"
"$build_dir/probe"

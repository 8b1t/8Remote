import AppKit

/// No global input: every keyboard CGEvent is intercepted before posting.
@main
struct HostBackspaceProbe {
    @MainActor static func main() {
        let input = HostInput(bounds: CGRect(x: 0, y: 0, width: 10, height: 10))
        var events: [(CGEventType, Int64, Int64)] = []
        input.debugKeyPosted = {
            events.append(($0.type, $0.getIntegerValueField(.keyboardEventKeycode),
                           $0.getIntegerValueField(.keyboardEventAutorepeat)))
        }
        func deliver(_ kind: String, _ code: UInt16? = nil, flags: UInt64 = 0, allowed: Bool = true) {
            let message = InputMessage(kind: kind, seq: 1, keyCode: code, modifiers: flags)
            let repeated = input.observeValidatedInput(message)
            if allowed { input.execute(message, repeatedBackspace: repeated) }
        }
        deliver("keyDown", 51)
        deliver("keyDown", 51)
        precondition(events.count == 2 && events[0].2 == 0 && events[1].2 == 1)
        input.releaseAll() // Permission revocation releases posted keys, preserves wire hold.
        let revokedCount = events.count
        deliver("keyDown", 51)
        precondition(events.count == revokedCount)
        deliver("keyUp", 51)
        deliver("keyDown", 51, allowed: false) // Initial press denied.
        deliver("keyDown", 51)
        precondition(events.count == revokedCount)
        deliver("keyUp", 51)
        deliver("keyDown", 51)
        precondition(events.count == revokedCount + 1)
        deliver("keyDown", 0)
        deliver("keyUp", 0)
        let chordCount = events.count
        deliver("keyDown", 51)
        precondition(events.count == chordCount + 1) // Preserve a native peer’s own OS repeat events.
        deliver("releaseAll")
        deliver("keyDown", 51, flags: 0x00100000)
        let shortcutCount = events.count
        deliver("keyDown", 51, flags: 0x00100000)
        precondition(events.count == shortcutCount + 1)
        deliver("keyUp", 51)
        deliver("keyDown", 0)
        deliver("keyDown", 0)
        precondition(events.suffix(2).allSatisfy { $0.1 == 0 && $0.2 == 0 })
        input.releaseAll()
        print("HostBackspaceProbe passed: repeat metadata, denied initial, revocation, native peer repeats, wire releaseAll, other-key baseline; no global events posted")
    }
}

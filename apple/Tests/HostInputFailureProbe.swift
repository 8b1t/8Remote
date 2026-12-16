import AppKit

// Drives HostInput's own execute/releaseAll/key/mouse text inside a harness whose
// event factories can fail and whose post() only records. Nothing reaches the HID tap.
@main
struct HostInputFailureProbe {
    static func message(_ kind: String, key: UInt16? = nil, button: Int? = nil, text: String? = nil,
                        x: Double? = nil, y: Double? = nil, dy: Double? = nil,
                        modifiers: CGEventFlags? = nil) -> InputMessage {
        InputMessage(kind: kind, x: x, y: y, button: button, keyCode: key, text: text, dy: dy,
                     modifiers: modifiers?.rawValue)
    }

    static func main() {
        // A press macOS cannot create is not recorded as held, and is reported.
        var input = InputHarness()
        input.failing = ["key 4 down"]
        precondition(!input.execute(message("keyDown", key: 4)))
        precondition(input.keys.isEmpty && input.posted.isEmpty)

        // A release macOS cannot create stays held, so releaseAll can try it again.
        input = InputHarness()
        precondition(input.execute(message("keyDown", key: 4)))
        input.failing = ["key 4 up"]
        precondition(!input.execute(message("keyUp", key: 4)))
        precondition(input.keys == [4])
        precondition(!input.releaseAll())
        precondition(input.keys == [4])
        input.failing = []
        precondition(input.releaseAll())
        precondition(input.keys.isEmpty && input.posted == ["key 4 down", "key 4 up"])

        // The same for a mouse button: a failed press is not held, a failed release stays held.
        input = InputHarness()
        input.failing = ["mouse 0 down"]
        precondition(!input.execute(message("down", button: 0, x: 0.5, y: 0.5)))
        precondition(input.buttons.isEmpty && input.activeClickCounts.isEmpty && input.posted.isEmpty)
        input = InputHarness()
        precondition(input.execute(message("down", button: 1, x: 0.5, y: 0.5)))
        input.failing = ["mouse 1 up"]
        precondition(!input.execute(message("up", button: 1)))
        precondition(input.buttons == [1] && input.activeClickCounts[1] == 1)
        input.failing = []
        precondition(input.releaseAll())
        precondition(input.buttons.isEmpty && input.activeClickCounts.isEmpty)
        precondition(input.posted == ["mouse 1 down", "mouse 1 up"])

        // releaseAll keeps only what it could not release, and still releases the rest.
        input = InputHarness()
        precondition(input.execute(message("keyDown", key: 55)) && input.execute(message("keyDown", key: 4)))
        precondition(input.execute(message("down", button: 0, x: 0.2, y: 0.2)))
        input.failing = ["key 55 up"]
        precondition(!input.releaseAll())
        precondition(input.keys == [55] && input.buttons.isEmpty)
        precondition(input.posted.suffix(2) == ["key 4 up", "mouse 0 up"])

        // A releaseAll the Viewer sends reports a release macOS cannot create, and keeps it held.
        input = InputHarness()
        precondition(input.execute(message("down", button: 0, x: 0.5, y: 0.5)))
        precondition(input.execute(message("keyDown", key: 55)))
        input.failing = ["mouse 0 up"]
        precondition(!input.execute(message("releaseAll")))
        precondition(input.buttons == [0] && input.keys.isEmpty)
        input.failing = []
        precondition(input.releaseAll())
        precondition(input.buttons.isEmpty)
        precondition(input.posted == ["mouse 0 down", "key 55 down", "key 55 up", "mouse 0 up"])
        precondition(input.execute(message("releaseAll")))

        // Text is posted as a pair or not at all, and carries its characters.
        input = InputHarness()
        input.failing = ["key 0 up"]
        precondition(!input.execute(message("text", text: "a")))
        precondition(input.posted.isEmpty && input.keys.isEmpty)
        input.failing = []
        precondition(input.execute(message("text", text: "hi")))
        precondition(input.posted == ["key 0 down", "key 0 up"])
        precondition(input.details.map(\.text) == ["hi", "hi"])

        // Moves, drags and scrolls hold nothing, so a missing event is skipped, not reported.
        input = InputHarness()
        input.failing = ["move", "scroll"]
        precondition(input.execute(message("move", x: 0.1, y: 0.1)))
        precondition(input.execute(message("scroll", x: 0.1, y: 0.1, dy: 3)))
        precondition(input.posted.isEmpty)
        input.failing = []
        precondition(input.execute(message("move", x: 0.2, y: 0.2, modifiers: .maskAlternate)))
        precondition(input.posted == ["move"] && input.details.last?.flags.contains(.maskAlternate) == true)
        input.posted = []
        precondition(input.execute(message("scroll", x: 0.1, y: 0.1, dy: 3, modifiers: .maskControl)))
        precondition(input.posted == ["scroll"] && input.details.last?.flags.contains(.maskControl) == true)
        precondition(input.details.last?.location == CGPoint(x: 0.1 * 999, y: 0.1 * 999), "a scroll lands where the pointer is")
        precondition(input.execute(message("down", button: 0, x: 0.5, y: 0.5)))
        input.failing = ["mouse 0 drag"]
        precondition(input.execute(message("move", x: 0.6, y: 0.5)))
        precondition(input.posted == ["scroll", "mouse 0 down"] && input.buttons == [0])

        // A repeated Backspace that macOS cannot create leaves the first press held for releaseAll.
        input = InputHarness()
        precondition(input.execute(message("keyDown", key: 51)))
        precondition(input.execute(message("keyDown", key: 51), repeatedBackspace: true))
        precondition(input.details.map(\.autorepeat) == [0, 1])
        input.failing = ["key 51 down"]
        precondition(!input.execute(message("keyDown", key: 51), repeatedBackspace: true))
        precondition(input.keys == [51])
        input.failing = []
        precondition(input.releaseAll() && input.keys.isEmpty)
        precondition(input.posted == ["key 51 down", "key 51 down", "key 51 up"])

        // Ordinary input is unchanged: presses and releases in order, with their modifiers and
        // click counts, and nothing left held.
        input = InputHarness()
        precondition(input.execute(message("keyDown", key: 56)) && input.execute(message("keyDown", key: 0, modifiers: .maskShift)))
        precondition(input.details.last?.flags.contains(.maskShift) == true)
        precondition(input.execute(message("keyUp", key: 0)) && input.execute(message("keyUp", key: 56)))
        precondition(input.execute(message("down", button: 0, x: 0.5, y: 0.5, modifiers: .maskCommand)))
        precondition(input.details.last?.flags.contains(.maskCommand) == true)
        precondition(input.execute(message("move", x: 0.6, y: 0.5)))
        precondition(input.execute(message("up", button: 0)))
        // The pointer moved about 100 px since the first press: a new single click, then a double click.
        precondition(input.execute(message("down", button: 0)) && input.execute(message("up", button: 0)))
        precondition(input.execute(message("down", button: 0)) && input.execute(message("up", button: 0)))
        precondition(input.posted == ["key 56 down", "key 0 down", "key 0 up", "key 56 up",
                                      "mouse 0 down", "mouse 0 drag", "mouse 0 up", "mouse 0 down", "mouse 0 up",
                                      "mouse 0 down", "mouse 0 up"])
        precondition(input.details.suffix(4).map(\.clicks) == [1, 1, 2, 2], "a second click at the same point is a double click")
        precondition(input.keys.isEmpty && input.buttons.isEmpty)
        precondition(input.execute(message("releaseAll")))
        print("Host input failure handling passed")
    }
}

import AppKit

// Malformed diagnostic opt-in must close every ordinary/global input path.
@main
struct HostTypingGuardProbe {
    @MainActor static func main() {
        setenv("EIGHTREMOTE_TYPING_TEST_PID", "invalid", 1)
        let input = HostInput(bounds: CGRect(x: 0, y: 0, width: 10, height: 10))
        var intercepted = 0
        input.debugKeyPosted = { _ in intercepted += 1 }
        precondition(input.typingBenchmarkRunID == nil)
        for kind in ["keyDown", "keyUp", "text", "move", "down", "up", "scroll", "releaseAll"] {
            input.execute(InputMessage(kind: kind, seq: 1, x: 0.5, y: 0.5, button: 0, keyCode: 0, text: "disposable", dx: 1, dy: 1))
        }
        input.releaseAll()
        precondition(intercepted == 0)
        for sequence: UInt64 in [1, 104, 192, 0x7fffffff] {
            let tag = Int64(sequence << 32) | ScrollResponseMarker.eventSourceTag(runID: 50102)
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: sequence % 2 == 1)!
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            let readback = event.getIntegerValueField(.eventSourceUserData)
            precondition(readback == tag && UInt64(readback) >> 32 == sequence)
            precondition(readback & 0xffffffff == ScrollResponseMarker.eventSourceTag(runID: 50102))
        }
        print("HostTypingGuardProbe passed: malformed opt-in closes posting; positive sequence/tag CGEvent readback")
    }
}

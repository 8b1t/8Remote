import AppKit
import ApplicationServices
import Foundation

struct ScrollQuantizer {
    private var x = 0.0
    private var y = 0.0

    // Input validation bounds each finite delta to ±1000 before this step.
    mutating func quantize(dx: Double, dy: Double) -> (horizontal: Int32, vertical: Int32) {
        x += dx
        y += dy
        let horizontal = Int32(x.rounded(.toNearestOrEven))
        let vertical = Int32(y.rounded(.toNearestOrEven))
        x -= Double(horizontal)
        y -= Double(vertical)
        return (horizontal, vertical)
    }
}

@MainActor
final class HostInput {
    #if DEBUG
    var debugKeyPosted: ((CGEvent) -> Void)?
    var debugScrollPosted: ((Int32, Int32, UInt64, UInt64) -> Void)?
    var debugScrollRunID: UInt16?
    var debugScrollTargetPID: pid_t?
    #endif
    #if DEBUG
    // Presence of any test option closes the global posting path, even if malformed.
    private var typingInputSequence: UInt64 = 0
    private var typingGuardReason: UInt64 = 0
    private var typingRows: [[String: UInt64]] = []
    private var omittedTypingRows = 0
    private var typingWriteScheduled = false
    private static let typingWriter = DispatchQueue(label: "8Remote.typing-host-report")
    // Numeric phases: 1 validated, 2 execute, 3 denied, 4 postToPid called.
    // Reasons: 0 allowed; 1 config; 2 dead/missing PID; 3 executable;
    // 4 window snapshot; 5 fixture title; 6 input shape; 7 event; 8 tag readback.
    private func traceTyping(_ sequence: UInt64, phase: UInt64, reason: UInt64 = 0, tag: UInt64 = 0, edge: UInt64 = 0) {
        guard typingTestRequested, configuredTypingRunID != nil else { return }
        if typingRows.count < 1024 {
            typingRows.append(["sequence": sequence, "phase": phase, "reason": reason,
                               "timeNs": DispatchTime.now().uptimeNanoseconds, "tag": tag, "edge": edge])
        } else { omittedTypingRows += 1 }
        guard !typingWriteScheduled else { return }
        typingWriteScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, let run = self.configuredTypingRunID else { return }
            self.typingWriteScheduled = false
            let report: [String: Any] = ["version": 1, "runID": Int(run), "rows": self.typingRows,
                                       "omittedRows": self.omittedTypingRows]
            Self.typingWriter.async {
                do {
                    let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("8Remote")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
                        .write(to: directory.appendingPathComponent("typing-host.json"), options: .atomic)
                } catch { /* Missing evidence cannot establish a posted event. */ }
            }
        }
    }
    private let typingTestRequested = ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("EIGHTREMOTE_TYPING_TEST_") || $0 == "EIGHTREMOTE_TYPING_BENCHMARK_RUN" }
    private var configuredTypingRunID: UInt16? {
        guard typingTestRequested, let text = ProcessInfo.processInfo.environment["EIGHTREMOTE_TYPING_BENCHMARK_RUN"],
              let run = UInt16(text), run > 0, String(run) == text else { return nil }
        return run
    }
    var typingBenchmarkRunID: UInt16? {
        guard let run = configuredTypingRunID, typingTarget(run: run) != nil else { return nil }
        return run
    }
    private func typingTarget(run: UInt16) -> pid_t? {
        let env = ProcessInfo.processInfo.environment
        typingGuardReason = 1
        guard let raw = env["EIGHTREMOTE_TYPING_TEST_PID"], let pid = Int32(raw), pid > 1,
              String(pid) == raw, let path = env["EIGHTREMOTE_TYPING_TEST_EXECUTABLE"], path.hasPrefix("/") else { return nil }
        typingGuardReason = 2
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        typingGuardReason = 3
        guard app.executableURL?.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path else { return nil }
        typingGuardReason = 4
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        typingGuardReason = 5
        guard windows.contains(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid &&
                  ($0[kCGWindowName as String] as? String) == "8Remote Typing Fixture \(run)" }) else { return nil }
        typingGuardReason = 0
        return pid
    }
    #endif
    private let source = CGEventSource(stateID: .privateState)
    private let bounds: CGRect
    private(set) var nonzeroScrollEvents = 0
    private(set) var roundedZeroScrollEvents = 0
    private var scrollQuantizer = ScrollQuantizer()
    private var scrollAnchor: CGPoint?
    private var scrollModifiers: UInt64?
    private var lastScrollTime: TimeInterval?
    private var mouseRemX = 0.0
    private var mouseRemY = 0.0
    private var keys = Set<UInt16>()
    private var backspaceDownOnWire = false
    private var buttons: [Int] = []
    private var point = CGPoint.zero
    private var lastClick: Click?
    private var activeClickCounts: [Int: Int] = [:]

    private struct Click {
        let button: Int
        let time: TimeInterval
        let point: CGPoint
        let count: Int
    }

    init(bounds: CGRect) {
        self.bounds = bounds
        point = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    // Call once after validation, before any authorization/posting guard.
    func observeValidatedInput(_ message: InputMessage) -> Bool {
        #if DEBUG
        traceTyping(message.seq, phase: 1, edge: message.kind == "keyDown" ? 1 : message.kind == "keyUp" ? 2 : message.kind == "releaseAll" ? 3 : 0)
        #endif
        // A local release (e.g. permission revocation) clears posted keys but not
        // the peer's physical hold. Only fresh wire transitions can re-arm it.
        if message.kind == "releaseAll" || (message.kind == "keyUp" && message.keyCode == 51) {
            backspaceDownOnWire = false
        } else if message.kind == "keyDown", message.keyCode == 51 {
            let duplicate = backspaceDownOnWire
            backspaceDownOnWire = true
            return duplicate
        }
        return false
    }

    @discardableResult
    func execute(_ message: InputMessage, repeatedBackspace: Bool = false) -> Bool {
        #if DEBUG
        if typingTestRequested {
            typingInputSequence = message.seq
            traceTyping(message.seq, phase: 2, edge: message.kind == "keyDown" ? 1 : message.kind == "keyUp" ? 2 : message.kind == "releaseAll" ? 3 : 0)
            guard message.seq < 0x80000000, configuredTypingRunID != nil,
                  message.kind == "releaseAll" ||
                    ((message.kind == "keyDown" || message.kind == "keyUp") && message.keyCode == 0 && message.modifiers ?? 0 == 0) else {
                traceTyping(message.seq, phase: 3, reason: 6)
                return true
            }
        }
        #endif
        let flags = CGEventFlags(rawValue: message.modifiers ?? 0)
        if let x = message.x, let y = message.y {
            point = CGPoint(x: bounds.minX + x * max(0, bounds.width - 1),
                            y: bounds.minY + y * max(0, bounds.height - 1))
        }
        if message.kind != "scroll" { resetScrollCarry() }
        switch message.kind {
        case "move":
            mouseRemX = 0
            mouseRemY = 0
            if let button = buttons.last {
                mouse(button: button, phase: .drag, flags: flags)
            } else if let event = mouseEvent(.mouseMoved, button: .left) {
                event.flags = flags
                post(event)
            }
        case "relativeMove":
            mouseRemX += message.dx ?? 0
            mouseRemY += message.dy ?? 0
            let ix = Int64(mouseRemX.rounded(.towardZero))
            let iy = Int64(mouseRemY.rounded(.towardZero))
            mouseRemX -= Double(ix)
            mouseRemY -= Double(iy)
            guard ix != 0 || iy != 0 else { return true }
            let maxX = bounds.minX + max(0, bounds.width - 1)
            let maxY = bounds.minY + max(0, bounds.height - 1)
            point = CGPoint(x: min(max(point.x + CGFloat(ix), bounds.minX), maxX),
                            y: min(max(point.y + CGFloat(iy), bounds.minY), maxY))
            let event: CGEvent?
            if let button = buttons.last {
                let (mb, mt): (CGMouseButton, CGEventType) = switch button {
                case 1: (.right, .rightMouseDragged)
                case 2: (.center, .otherMouseDragged)
                default: (.left, .leftMouseDragged)
                }
                event = mouseEvent(mt, button: mb)
            } else {
                event = mouseEvent(.mouseMoved, button: .left)
            }
            if let event {
                event.flags = flags
                event.setIntegerValueField(.mouseEventDeltaX, value: ix)
                event.setIntegerValueField(.mouseEventDeltaY, value: iy)
                post(event)
            }
        case "down":
            if message.x != nil && message.y != nil {
                mouseRemX = 0
                mouseRemY = 0
            }
            guard let button = message.button, !buttons.contains(button) else { return true }
            let now = ProcessInfo.processInfo.systemUptime
            let count: Int
            if let lastClick, lastClick.button == button, now - lastClick.time <= NSEvent.doubleClickInterval,
               hypot(point.x - lastClick.point.x, point.y - lastClick.point.y) <= 4 {
                count = lastClick.count + 1
            } else {
                count = 1
            }
            activeClickCounts[button] = count
            guard mouse(button: button, phase: .down, flags: flags) != .failed else {
                // Never pressed, so never held; the session turns remote input off.
                activeClickCounts.removeValue(forKey: button)
                lastClick = nil
                return false
            }
            lastClick = Click(button: button, time: now, point: point, count: count)
            buttons.append(button)
        case "up":
            if message.x != nil && message.y != nil {
                mouseRemX = 0
                mouseRemY = 0
            }
            guard let button = message.button, buttons.contains(button) else { return true }
            // A release macOS could not create stays held, so releaseAll tries it again.
            guard mouse(button: button, phase: .up, flags: flags) != .failed else { return false }
            buttons.removeAll { $0 == button }
            activeClickCounts.removeValue(forKey: button)
        case "keyDown", "keyUp":
            guard let code = message.keyCode else { return true }
            let pressed = message.kind == "keyDown"
            if pressed {
                if code == 51, repeatedBackspace {
                    guard keys.contains(code) else { return true }
                }
                guard key(code: code, pressed: true, flags: flags,
                          autorepeat: code == 51 && repeatedBackspace) != .failed else { return false }
                keys.insert(code)
            } else {
                guard keys.contains(code) else { return true }
                guard key(code: code, pressed: false, flags: flags) != .failed else { return false }
                keys.remove(code)
            }
        case "text":
            guard let text = message.text else { return true }
            let units = Array(text.utf16)
            guard !units.isEmpty else { return true }
            // Both halves exist before either is posted: never a press without its release.
            guard let down = keyboardEvent(code: 0, down: true),
                  let up = keyboardEvent(code: 0, down: false) else { return false }
            for event in [down, up] {
                units.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                }
                post(event)
            }
        case "scroll":
            let now = ProcessInfo.processInfo.systemUptime
            if scrollAnchor != point || scrollModifiers != flags.rawValue ||
                lastScrollTime.map({ now - $0 > 0.25 }) != false {
                resetScrollCarry()
            }
            scrollAnchor = point
            scrollModifiers = flags.rawValue
            lastScrollTime = now
            let (horizontal, vertical) = scrollQuantizer.quantize(dx: message.dx ?? 0, dy: message.dy ?? 0)
            guard vertical != 0 || horizontal != 0 else {
                roundedZeroScrollEvents += 1
                return true
            }
            guard let event = scrollEvent(vertical: vertical, horizontal: horizontal) else { return true }
            event.location = point
            event.flags = flags
            #if DEBUG
            if let pid = debugScrollTargetPID {
                guard let runID = debugScrollRunID, runID > 0, message.seq > 0,
                      message.seq <= UInt64(UInt32.max) else { return true }
                let tag = Int64(bitPattern: message.seq << 32) | ScrollResponseMarker.eventSourceTag(runID: runID)
                event.setIntegerValueField(.eventSourceUserData, value: tag)
                let postStart = DispatchTime.now().uptimeNanoseconds
                event.postToPid(pid)
                debugScrollPosted?(horizontal, vertical, postStart, DispatchTime.now().uptimeNanoseconds)
                nonzeroScrollEvents += 1
                return true
            }
            if debugScrollPosted != nil, let runID = debugScrollRunID, runID > 0 {
                event.setIntegerValueField(.eventSourceUserData, value: ScrollResponseMarker.eventSourceTag(runID: runID))
            }
            let postStart = debugScrollPosted == nil ? nil : DispatchTime.now().uptimeNanoseconds
            #endif
            post(event)
            #if DEBUG
            if let postStart {
                debugScrollPosted?(horizontal, vertical, postStart, DispatchTime.now().uptimeNanoseconds)
            }
            #endif
            nonzeroScrollEvents += 1
        case "releaseAll":
            // The Viewer has forgotten its presses: a release that fails here is reported too.
            guard releaseAll() else { return false }
        default:
            break
        }
        return true
    }

    func takeScrollMetrics() -> (nonzero: Int, roundedZero: Int) {
        let counts = (nonzeroScrollEvents, roundedZeroScrollEvents)
        nonzeroScrollEvents = 0
        roundedZeroScrollEvents = 0
        return counts
    }

    private func resetScrollCarry() {
        scrollQuantizer = ScrollQuantizer()
        scrollAnchor = nil
        scrollModifiers = nil
        lastScrollTime = nil
    }

    /// Releases every held key and button. A release macOS could not create stays
    /// recorded, so a later releaseAll tries it again, and the result is false.
    @discardableResult
    func releaseAll() -> Bool {
        resetScrollCarry()
        mouseRemX = 0
        mouseRemY = 0
        lastClick = nil
        var released = true
        for code in keys.sorted() {
            if key(code: code, pressed: false, flags: []) == .failed {
                released = false
            } else {
                keys.remove(code)
            }
        }
        for button in buttons.reversed() {
            if mouse(button: button, phase: .up, flags: []) == .failed {
                released = false
            } else {
                buttons.removeAll { $0 == button }
                activeClickCounts.removeValue(forKey: button)
            }
        }
        return released
    }

    @discardableResult
    private func key(code: UInt16, pressed: Bool, flags: CGEventFlags, autorepeat: Bool = false) -> Posting {
        let event = keyboardEvent(code: code, down: pressed)
        event?.flags = flags
        if autorepeat { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        #if DEBUG
        if typingTestRequested {
            // Revalidate exact process and fixture window once per posted edge.
            guard let run = configuredTypingRunID, let pid = typingTarget(run: run) else {
                traceTyping(typingInputSequence, phase: 3, reason: typingGuardReason)
                return .withheld
            }
            guard let event else { traceTyping(typingInputSequence, phase: 3, reason: 7); return .failed }
            let tag = Int64(typingInputSequence << 32) | ScrollResponseMarker.eventSourceTag(runID: run)
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            guard event.getIntegerValueField(.eventSourceUserData) == tag else {
                traceTyping(typingInputSequence, phase: 3, reason: 8)
                return .withheld
            }
            event.postToPid(pid)
            traceTyping(typingInputSequence, phase: 4, tag: UInt64(tag), edge: pressed ? 1 : 2)
            return .posted
        }
        if let debugKeyPosted, let event {
            debugKeyPosted(event)
            return .posted
        }
        #endif
        guard let event else { return .failed }
        post(event)
        return .posted
    }

    @discardableResult
    private func mouse(button: Int, phase: MousePhase, flags: CGEventFlags) -> Posting {
        let mouseButton: CGMouseButton
        let type: CGEventType
        switch (button, phase) {
        case (0, .down): (mouseButton, type) = (.left, .leftMouseDown)
        case (0, .up): (mouseButton, type) = (.left, .leftMouseUp)
        case (0, .drag): (mouseButton, type) = (.left, .leftMouseDragged)
        case (1, .down): (mouseButton, type) = (.right, .rightMouseDown)
        case (1, .up): (mouseButton, type) = (.right, .rightMouseUp)
        case (1, .drag): (mouseButton, type) = (.right, .rightMouseDragged)
        case (2, .down): (mouseButton, type) = (.center, .otherMouseDown)
        case (2, .up): (mouseButton, type) = (.center, .otherMouseUp)
        case (2, .drag): (mouseButton, type) = (.center, .otherMouseDragged)
        default: return .withheld
        }
        guard let event = mouseEvent(type, button: mouseButton) else { return .failed }
        event.flags = flags
        if let clicks = activeClickCounts[button] {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        }
        post(event)
        return .posted
    }

    // Every keyboard, mouse and scroll event outside Debug is created and posted here.
    private func keyboardEvent(code: UInt16, down: Bool) -> CGEvent? {
        CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
    }

    private func mouseEvent(_ type: CGEventType, button: CGMouseButton) -> CGEvent? {
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    }

    private func scrollEvent(vertical: Int32, horizontal: Int32) -> CGEvent? {
        CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0)
    }

    private func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }

    private enum MousePhase {
        case down, up, drag
    }

    /// `withheld`: deliberately not posted (a Debug test guard, or no such button).
    /// `failed`: macOS could not create the event.
    private enum Posting {
        case posted, withheld, failed
    }
}

import AppKit

// Measures whether keys and a mouse button that a process posted as pressed stay held after that
// process is killed with SIGKILL, as a crash or Force Quit ends the Host. It posts the Host's way
// (HostInput): a private-state CGEventSource, the same event factories, the HID event tap.
//
// It posts real input, so it runs only through scripts/measure-held-input.sh, with the owner's
// consent and an Accessibility grant the owner gives themselves. It posts only into its own window,
// only the left button, Shift and F20, and only while that window is in front and topmost where it
// clicks; it releases them itself at the end and says so if they could not be released.
//
// The app (the observer) owns the window and records what reaches it and what macOS reports as held.
// A child process of the same executable (the poster) presses and never releases; the observer
// kills it and keeps watching.
@main
struct HeldInputProbe {
    static let shift: CGKeyCode = 56
    static let f20: CGKeyCode = 90

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "--check":
            print(CGPreflightPostEventAccess() ? "granted" : "not granted")
            exit(0)
        case "--request":
            Requester.run()
        case "--poster" where arguments.count == 5:
            guard let observer = pid_t(arguments[1]), let window = Int(arguments[2]),
                  let x = Double(arguments[3]), let y = Double(arguments[4]) else { exit(2) }
            Poster.run(observer: observer, window: window, point: CGPoint(x: x, y: y))
        case "--measure" where arguments.count == 3 && arguments[1] == "--out":
            let observer = Observer(output: URL(fileURLWithPath: arguments[2]))
            let application = NSApplication.shared
            application.setActivationPolicy(.regular)
            application.delegate = observer
            application.run()
            exit(0)
        default:
            FileHandle.standardError.write(Data("usage: --check | --request | --measure --out FILE\n".utf8))
            exit(2)
        }
    }

    /// The first on-screen window, front to back, that contains the point (screen coordinates, origin
    /// at the top left), below the screen saver's level; its owner and number.
    static func topmostWindow(at point: CGPoint) -> (owner: pid_t, number: Int)? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer < 1000,
                  let boundsInfo = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo), bounds.contains(point),
                  let owner = window[kCGWindowOwnerPID as String] as? pid_t,
                  let number = window[kCGWindowNumber as String] as? Int else { continue }
            return (owner, number)
        }
        return nil
    }

    static func say(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

/// Shows the system's own Accessibility request, which only the owner answers, then waits up to ten
/// minutes for the grant, with no window and no Dock icon. Each check runs in a fresh child process,
/// whose grant is this app's, so that no answer cached in this process can hide the grant.
enum Requester {
    static func run() -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
        let deadline = Date().addingTimeInterval(600)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            if granted() {
                HeldInputProbe.say("granted")
                exit(0)
            }
            if Date() >= deadline {
                HeldInputProbe.say("not granted within 10 minutes")
                exit(1)
            }
        }
        application.run()
        exit(1)
    }

    static func granted() -> Bool {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--check"]
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        let answer = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return answer.trimmingCharacters(in: .whitespacesAndNewlines) == "granted"
    }
}

/// Presses and never releases, as a Host would that dies with input held.
enum Poster {
    static func run(observer: pid_t, window: Int, point: CGPoint) -> Never {
        // A full application connection to the window server, as the Host has.
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        // HostInput's source and factories.
        let source = CGEventSource(stateID: .privateState)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == observer,
              let top = HeldInputProbe.topmostWindow(at: point), top.owner == observer, top.number == window else {
            HeldInputProbe.say("refused")
            exit(3)
        }
        guard let click = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point,
                                  mouseButton: .left),
              let shift = CGEvent(keyboardEventSource: source, virtualKey: HeldInputProbe.shift, keyDown: true),
              let f20 = CGEvent(keyboardEventSource: source, virtualKey: HeldInputProbe.f20, keyDown: true) else {
            HeldInputProbe.say("no-event")
            exit(4)
        }
        click.flags = []
        click.setIntegerValueField(.mouseEventClickState, value: 1)
        shift.flags = .maskShift
        f20.flags = .maskShift
        for event in [click, shift, f20] { event.post(tap: .cghidEventTap) }
        HeldInputProbe.say("posted")
        // Held until the observer kills this process. If the observer is gone, end after 30 s.
        Thread.sleep(forTimeInterval: 30)
        exit(5)
    }
}

/// Swallows key events, so nothing beeps and no text is typed anywhere.
final class TargetView: NSView {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {}
    override func keyUp(with event: NSEvent) {}
    override func flagsChanged(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
}

final class Observer: NSObject, NSApplicationDelegate {
    private let output: URL
    private var window: NSWindow!
    private var monitor: Any?
    private var poster: Process?
    private var posterOutput = ""
    private var events: [[String: Any]] = []
    private var samples: [[String: Any]] = []
    private var notes: [String] = []
    private var killedAt: TimeInterval?
    private var point = CGPoint.zero
    private let started = ProcessInfo.processInfo.systemUptime
    private let source = CGEventSource(stateID: .privateState)
    private var finished = false

    init(output: URL) {
        self.output = output
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard CGPreflightPostEventAccess() else {
            notes.append("not granted: nothing was posted")
            return finish()
        }
        let frame = NSRect(x: 0, y: 0, width: 440, height: 220)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "8Remote input hold probe"
        window.level = .floating
        window.isReleasedWhenClosed = false
        // So that the probe move arrives as a move, or as a drag if the button is still held.
        window.acceptsMouseMovedEvents = true
        let view = TargetView(frame: frame)
        let label = NSTextField(wrappingLabelWithString:
            "Measuring whether macOS releases input held by a process that dies.\n\n" +
            "Please do not use the keyboard, mouse or trackpad until this window closes (about 10 seconds).")
        label.isSelectable = false
        // The upper part only: the click lands below it, on the view that ignores it.
        label.frame = NSRect(x: 24, y: 110, width: frame.width - 48, height: 90)
        view.addSubview(label)
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            self?.record(event)
            return event
        }
        // Below the label, in the window server's coordinates (origin at the top left of the main display).
        let below = window.convertPoint(toScreen: view.convert(NSPoint(x: frame.width / 2, y: 50), to: nil))
        let height = NSScreen.screens.first?.frame.height ?? 0
        point = CGPoint(x: below.x.rounded(), y: (height - below.y).rounded())
        after(0.8) { self.press() }
    }

    private func now() -> Double {
        let time = ProcessInfo.processInfo.systemUptime
        return ((killedAt.map { time - $0 } ?? time - started) * 1000).rounded() / 1000
    }

    private func record(_ event: NSEvent) {
        var row: [String: Any] = ["t": now(), "afterKill": killedAt != nil, "type": event.type.rawValue,
                                  "flags": event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue]
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type) { row["keyCode"] = Int(event.keyCode) }
        if let cg = event.cgEvent {
            row["sourcePID"] = cg.getIntegerValueField(.eventSourceUnixProcessID)
            row["sourceState"] = cg.getIntegerValueField(.eventSourceStateID)
        }
        if events.count < 200 { events.append(row) }
    }

    private func sample(_ phase: String) {
        func key(_ state: CGEventSourceStateID, _ code: CGKeyCode) -> Bool { CGEventSource.keyState(state, key: code) }
        samples.append([
            "phase": phase, "t": now(),
            "combinedShift": key(.combinedSessionState, HeldInputProbe.shift),
            "combinedF20": key(.combinedSessionState, HeldInputProbe.f20),
            "combinedLeft": CGEventSource.buttonState(.combinedSessionState, button: .left),
            "combinedShiftFlag": CGEventSource.flagsState(.combinedSessionState).contains(.maskShift),
            "hidShift": key(.hidSystemState, HeldInputProbe.shift),
            "hidF20": key(.hidSystemState, HeldInputProbe.f20),
            "hidLeft": CGEventSource.buttonState(.hidSystemState, button: .left),
            "hidShiftFlag": CGEventSource.flagsState(.hidSystemState).contains(.maskShift),
            "appKitShift": NSEvent.modifierFlags.contains(.shift),
            "appKitLeft": NSEvent.pressedMouseButtons & 1 != 0,
        ])
    }

    private func heldNow() -> Bool {
        CGEventSource.keyState(.combinedSessionState, key: HeldInputProbe.shift) ||
        CGEventSource.keyState(.combinedSessionState, key: HeldInputProbe.f20) ||
        CGEventSource.buttonState(.combinedSessionState, button: .left) ||
        NSEvent.modifierFlags.contains(.shift) || NSEvent.pressedMouseButtons & 1 != 0
    }

    private func press() {
        sample("before")
        guard !heldNow() else {
            notes.append("refused: something was already held before the probe pressed anything")
            return finish()
        }
        guard NSApp.isActive, window.isKeyWindow,
              let top = HeldInputProbe.topmostWindow(at: point), top.owner == getpid(), top.number == window.windowNumber else {
            notes.append("refused: the probe window was not in front, key and topmost where it would click")
            return finish()
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--poster", String(getpid()), String(window.windowNumber),
                             String(Double(point.x)), String(Double(point.y))]
        process.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            DispatchQueue.main.async { self?.posterOutput += text }
        }
        do {
            try process.run()
        } catch {
            notes.append("the poster could not be started")
            return finish()
        }
        poster = process
        waitForPresses(deadline: now() + 3)
    }

    private func pressesArrived() -> Bool {
        let types = events.compactMap { $0["type"] as? UInt }
        let keys = events.compactMap { $0["keyCode"] as? Int }
        return types.contains(NSEvent.EventType.leftMouseDown.rawValue) &&
            keys.contains(Int(HeldInputProbe.shift)) && keys.contains(Int(HeldInputProbe.f20))
    }

    private func waitForPresses(deadline: Double) {
        if posterOutput.contains("refused") || posterOutput.contains("no-event") {
            notes.append("the poster posted nothing: \(posterOutput.trimmingCharacters(in: .whitespacesAndNewlines))")
            return finish()
        }
        guard pressesArrived() else {
            guard now() < deadline else {
                notes.append("not every press reached the probe window within 3 s; the poster said: " +
                             posterOutput.trimmingCharacters(in: .whitespacesAndNewlines))
                return killPoster(then: { self.release() })
            }
            return after(0.02) { self.waitForPresses(deadline: deadline) }
        }
        sample("held, poster alive")
        after(0.5) {
            self.sample("held, poster alive, 0.5 s")
            self.killPoster { self.watch() }
        }
    }

    private func killPoster(then next: @escaping () -> Void) {
        guard let poster, poster.isRunning else { return next() }
        // Times from here on count from the kill, so that nothing macOS sends at the poster's end is
        // filed before it.
        killedAt = ProcessInfo.processInfo.systemUptime
        kill(poster.processIdentifier, SIGKILL)
        poster.waitUntilExit()
        notes.append("poster ended \(now()) s after the kill: reason \(poster.terminationReason.rawValue), " +
                     "status \(poster.terminationStatus)")
        next()
    }

    private func watch() {
        for delay in [0.05, 0.25, 1.0, 3.0] {
            after(delay) { self.sample("after kill \(delay) s") }
        }
        // One move posted afterwards from a fresh private source, without flags or buttons: does macOS
        // add the dead poster's Shift or button to it?
        after(3.1) { self.post(.mouseMoved, button: .left, at: CGPoint(x: self.point.x + 1, y: self.point.y)) }
        after(3.6) {
            self.sample("after the probe move")
            self.release()
        }
    }

    private func post(_ type: CGEventType, button: CGMouseButton, at location: CGPoint) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                                  mouseButton: button) else { return }
        event.flags = []
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: 1) }
        event.post(tap: .cghidEventTap)
    }

    /// Releases from this process what the poster pressed, if macOS still reports any of it held or
    /// the probe move came back as a drag or with Shift, so that nothing stays held after the probe.
    private func release() {
        let marker = events.count
        let moveTypes: Set<UInt> = [NSEvent.EventType.mouseMoved.rawValue, NSEvent.EventType.leftMouseDragged.rawValue]
        let leaked = events.contains { row in
            (row["afterKill"] as? Bool) == true && moveTypes.contains(row["type"] as? UInt ?? 0) &&
            ((row["type"] as? UInt) == NSEvent.EventType.leftMouseDragged.rawValue ||
             ((row["flags"] as? UInt ?? 0) & NSEvent.ModifierFlags.shift.rawValue) != 0)
        }
        guard heldNow() || leaked else {
            notes.append("nothing held before the probe's own release, so it posted none")
            return finish()
        }
        notes.append("still held before the probe's own release" + (leaked ? " (the probe move showed it)" : ""))
        post(.leftMouseUp, button: .left, at: point)
        for code in [HeldInputProbe.f20, HeldInputProbe.shift] {
            if let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
                event.flags = []
                event.post(tap: .cghidEventTap)
            }
        }
        after(0.5) {
            self.sample("after the probe's own release")
            self.notes.append("events at the probe's own release: \(self.events.count - marker)")
            if self.heldNow() {
                self.notes.append("STILL HELD after the probe's own release: the owner should press and release Shift and click once")
            }
            self.finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        if let poster, poster.isRunning {
            kill(poster.processIdentifier, SIGKILL)
            poster.waitUntilExit()
        }
        if let monitor { NSEvent.removeMonitor(monitor) }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let result: [String: Any] = [
            "version": 1,
            "macOS": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            "granted": CGPreflightPostEventAccess(),
            "eventTypes": ["leftMouseDown": 1, "leftMouseUp": 2, "mouseMoved": 5, "leftMouseDragged": 6,
                           "keyDown": 10, "keyUp": 11, "flagsChanged": 12],
            "keyCodes": ["shift": Int(HeldInputProbe.shift), "f20": Int(HeldInputProbe.f20)],
            "observerPID": Int(getpid()),
            "posterPID": Int(poster?.processIdentifier ?? 0),
            "times": "seconds; after the poster was killed when afterKill is true, else since launch",
            "samples": samples,
            "events": events,
            "notes": notes,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output, options: .atomic)
        }
        window?.orderOut(nil)
        NSApp.terminate(nil)
    }

    private func after(_ seconds: Double, _ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

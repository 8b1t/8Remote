// Disposable AppKit text fixture; no global event monitoring or posting.
import AppKit
import Foundation

final class FixtureArrivalTrace {
    static let shared = FixtureArrivalTrace()
    private var monitor: Any?
    var traceRunID: UInt16 = 0
    var arrivals: [[String: Any]] = []
    var omittedArrivals = 0
    func install(for run: UInt16) {
        traceRunID = run
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.observe(event)
            return event
        }
    }
    private func observe(_ event: NSEvent) {
        if (event.type == .keyDown || event.type == .keyUp),
           let raw = event.cgEvent?.getIntegerValueField(.eventSourceUserData), raw > 0,
           raw & 0xffffffff == ScrollResponseMarker.eventSourceTag(runID: traceRunID) {
            if arrivals.count < 256 {
                arrivals.append(["sequence": UInt64(raw) >> 32,
                    "arrivalNs": DispatchTime.now().uptimeNanoseconds,
                    "down": event.type == .keyDown, "keyCode": Int(event.keyCode),
                    "repeated": event.isARepeat, "tag": UInt64(raw)])
            } else { omittedArrivals += 1 }
            // Observe normal AppKit dispatch independently of the text responder.
            // Never forward directly or manufacture an event.
        }
    }
}
final class FixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
final class TestTextView: NSTextView {
    var changed: (() -> Void)?
    var received: ((Bool, Bool, Bool) -> Void)?
    var expectedDown = true
    var runID: UInt16 = 0
    var firstSequence: UInt64?
    var lastSequence: UInt64?
    var unrelatedEvents = 0
    var lastReceivedNs: UInt64 = 0
    func tagged(_ event: NSEvent) -> Bool {
        guard let raw = event.cgEvent?.getIntegerValueField(.eventSourceUserData), raw > 0,
              raw & 0xffffffff == ScrollResponseMarker.eventSourceTag(runID: runID) else { unrelatedEvents += 1; return false }
        return true
    }
    func sequenceValid(_ event: NSEvent) -> Bool {
        guard let raw = event.cgEvent?.getIntegerValueField(.eventSourceUserData), raw > 0,
              raw & 0xffffffff == ScrollResponseMarker.eventSourceTag(runID: runID) else { return false }
        let seq = UInt64(raw) >> 32
        guard seq > 0 else { return false }
        let valid = lastSequence.map { seq == $0 + 1 } ?? true
        if firstSequence == nil { firstSequence = seq }
        lastSequence = seq
        return valid
    }
    override func keyDown(with event: NSEvent) {
        guard tagged(event) else { return }
        lastReceivedNs = DispatchTime.now().uptimeNanoseconds
        let sequenceOK = sequenceValid(event)
        let valid = event.keyCode == 0 && expectedDown && !event.isARepeat && sequenceOK
        let before = string
        if valid { super.keyDown(with: event) }
        received?(true, valid, string.count == before.count + 1 && string != before)
        expectedDown = false
    }
    override func keyUp(with event: NSEvent) {
        guard tagged(event) else { return }
        lastReceivedNs = DispatchTime.now().uptimeNanoseconds
        let sequenceOK = sequenceValid(event)
        let valid = event.keyCode == 0 && !expectedDown && sequenceOK
        received?(false, valid, false)
        expectedDown = true
    }
    override func didChangeText() { super.didChangeText(); changed?() }
}
final class FixtureView: NSView {
    let runID: UInt16
    let editor = TestTextView()
    let output: URL?
    var keyDownCount = 0
    var keyUpCount = 0
    var changedCount = 0
    var orderErrors = 0
    private var edges: [[String: Any]] = []
    private var draws: [[String: Any]] = []
    private var lastDrawOrdinal: Int?
    private var motionTimer: Timer?
    private var motionTick = 0
    init(frame: NSRect, runID: UInt16, output: URL?) {
        self.runID = runID
        self.output = output
        super.init(frame: frame)
        editor.runID = runID
        motionTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.motionTick += 1
            self?.needsDisplay = true
        }
        editor.frame = CGRect(x: 40, y: 70, width: frame.width - 80, height: frame.height * 0.35)
        editor.autoresizingMask = [.width, .height]
        editor.font = .monospacedSystemFont(ofSize: 28, weight: .regular)
        editor.textColor = .white
        editor.backgroundColor = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1)
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        addSubview(editor)
        editor.changed = { [weak self] in
            self?.needsDisplay = true
        }
        editor.received = { [weak self] down, valid, changed in
            guard let self else { return }
            if down { self.keyDownCount += 1 } else { self.keyUpCount += 1 }
            if changed { self.changedCount += 1 }
            if !valid { self.orderErrors += 1 }
            if self.edges.count < 192 {
                self.edges.append(["sequence": self.editor.lastSequence ?? 0,
                    "receivedNs": self.editor.lastReceivedNs,
                    "handledNs": DispatchTime.now().uptimeNanoseconds,
                    "down": down, "valid": valid, "changed": changed,
                    "changedOrdinal": self.changedCount])
            }
            self.needsDisplay = true
            self.save()
        }
    }
    required init?(coder: NSCoder) { nil }
    func markerRect() -> CGRect? {
        guard let window, let main = NSScreen.screens.first else { return nil }
        let screen = main.frame
        let n = ScrollResponseMarker.normalizedRect
        let onScreen = CGRect(x: screen.minX + n.minX * screen.width,
                              y: screen.maxY - n.maxY * screen.height,
                              width: n.width * screen.width, height: n.height * screen.height)
        let local = convert(window.convertFromScreen(onScreen), from: nil)
        return window.frame.contains(onScreen) && bounds.contains(local) ? local : nil
    }
    func save() {
        guard let output else { return }
        let report: [String: Any] = [
            "version": 1, "runID": Int(runID), "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "initialCharacterCount": 0, "remainingCharacterCount": editor.string.count,
            "receivedKeyDownCount": keyDownCount, "receivedKeyUpCount": keyUpCount,
            "eventsChangingText": changedCount, "orderErrors": orderErrors,
            "applicationArrivals": FixtureArrivalTrace.shared.arrivals,
            "omittedApplicationArrivals": FixtureArrivalTrace.shared.omittedArrivals,
            "edges": edges, "draws": draws, "omittedEdges": max(0, keyDownCount + keyUpCount - edges.count),
            "unrelatedEvents": editor.unrelatedEvents, "firstInputSequence": Int(editor.firstSequence ?? 0), "lastInputSequence": Int(editor.lastSequence ?? 0)
        ]
        do { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output, options: .atomic) }
        catch { fputs("Aggregate fixture report could not be written.\n", stderr) }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1).setFill()
        bounds.fill()
        let title = "8Remote — automated typing fixture"
        title.draw(at: CGPoint(x: 40, y: bounds.maxY - 55), withAttributes: [.font: NSFont.systemFont(ofSize: 25), .foregroundColor: NSColor.white])
        let instructions = "Disposable text only. The guarded authenticated iPad benchmark types 96 key pairs."
        instructions.draw(in: CGRect(x: 40, y: bounds.height * 0.43, width: bounds.width - 80, height: 90), withAttributes: [.font: NSFont.systemFont(ofSize: 19), .foregroundColor: NSColor.white])
        // Deterministic continuously moving text workload, identical in each trial.
        let motion = CGRect(x: 40, y: bounds.height * 0.57, width: bounds.width - 80, height: 120)
        NSGraphicsContext.saveGraphicsState()
        motion.clip()
        for row in 0..<5 {
            let line = String(repeating: "0123456789 abcdef — 8Remote motion text     ", count: 12)
            line.draw(at: CGPoint(x: motion.minX - CGFloat(motionTick % 600), y: motion.minY + CGFloat(row * 24)),
                      withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 19, weight: .regular), .foregroundColor: NSColor.white])
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let rect = markerRect() else { return }
        let value = UInt16(max(0, min(96, changedCount)) * 3)
        let bits = ScrollResponseMarker.cells(runID: runID, verticalPixels: value)
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.setShouldAntialias(false)
        NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1).setFill()
        rect.fill()
        NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1).setFill()
        let w = rect.width / CGFloat(ScrollResponseMarker.columns)
        let h = rect.height / CGFloat(ScrollResponseMarker.rows)
        for i in bits.indices where bits[i] {
            CGRect(x: rect.minX + CGFloat(i % ScrollResponseMarker.columns) * w,
                   y: rect.maxY - CGFloat(i / ScrollResponseMarker.columns + 1) * h, width: w, height: h).fill()
        }
        context?.restoreGState()
        if lastDrawOrdinal != changedCount, draws.count < 97 {
            lastDrawOrdinal = changedCount
            draws.append(["ordinal": changedCount, "drawNs": DispatchTime.now().uptimeNanoseconds])
            // Persist after AppKit leaves draw; these timestamps mark marker
            // drawing, not compositor delivery or screen capture.
            DispatchQueue.main.async { [weak self] in self?.save() }
        }
    }
}
final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
@main
struct NativeTypingFixture {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard (2...3).contains(args.count), let runID = UInt16(args[1]), runID > 0, String(runID) == args[1] else {
            fputs("Usage: backspace-text-fixture RUN_ID [AGGREGATE_JSON_PATH]\n", stderr)
            exit(2)
        }
        let app = NSApplication.shared
        FixtureArrivalTrace.shared.install(for: runID)
        app.setActivationPolicy(.regular)
        guard let screen = NSScreen.screens.first else { exit(2) }
        let delegate = Delegate()
        app.delegate = delegate
        let window = FixtureWindow(contentRect: screen.visibleFrame.insetBy(dx: 12, dy: 20), styleMask: [.titled, .closable], backing: .buffered, defer: false, screen: screen)
        window.title = "8Remote Typing Fixture \(runID)"
        window.colorSpace = .sRGB
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        let view = FixtureView(frame: window.contentLayoutRect, runID: runID, output: args.count == 3 ? URL(fileURLWithPath: args[2]) : nil)
        window.contentView = view
        window.layoutIfNeeded()
        guard view.markerRect() != nil else { fputs("Marker is outside the full-capture geometry.\n", stderr); exit(2) }
        window.makeFirstResponder(view.editor)
        view.save()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        // The diagnostic window cannot remain above normal windows indefinitely.
        Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { _ in
            view.save()
            window.close()
        }
        app.run()
    }
}

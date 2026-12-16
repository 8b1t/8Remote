// Disposable physical-Backspace fixture. No event posting or global monitoring.
// Build from repository root (compile only; no windows are opened):
// swiftc -D DEBUG apple/Shared/Protocol.swift scripts/native-backspace-fixture.swift -o /tmp/8remote-backspace-fixture -framework AppKit
// Run explicitly with the viewer measurement run ID (1...65535), optionally
// followed by an aggregate JSON path. Launch focuses only this fixture's text view.
// JSON contains numeric counts and synchronous AppKit handling durations only;
// these durations exclude input acquisition, network delivery and presentation.

import AppKit
import Foundation

final class FixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
final class TestTextView: NSTextView {
    var changed: (() -> Void)?
    var received: ((Int, UInt64) -> Void)?
    override func keyDown(with event: NSEvent) {
        let before = string.count
        let start = DispatchTime.now().uptimeNanoseconds
        super.keyDown(with: event)
        if event.keyCode == 51 {
            received?(max(0, before - string.count), DispatchTime.now().uptimeNanoseconds - start)
        }
    }
    override func didChangeText() {
        super.didChangeText()
        changed?()
    }
}
final class FixtureView: NSView {
    let runID: UInt16
    let editor = TestTextView()
    let output: URL?
    var keyDownCount = 0
    var changedCount = 0
    var totalNs: UInt64 = 0
    var maximumNs: UInt64 = 0
    init(frame: NSRect, runID: UInt16, output: URL?) {
        self.runID = runID
        self.output = output
        super.init(frame: frame)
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
        editor.string = String(repeating: "1234567890abcdef", count: 6)
        editor.setSelectedRange(NSRange(location: 96, length: 0))
        addSubview(editor)
        editor.changed = { [weak self] in
            self?.needsDisplay = true
        }
        editor.received = { [weak self] deleted, ns in
            guard let self else { return }
            self.keyDownCount += 1
            if deleted > 0 {
                self.changedCount += 1
                self.totalNs += ns
                self.maximumNs = max(self.maximumNs, ns)
            }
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
        let report: [String: Double] = [
            "version": 1, "runID": Double(runID), "initialCharacterCount": 96,
            "remainingCharacterCount": Double(editor.string.count),
            "deletedCharacterCount": Double(max(0, 96 - editor.string.count)),
            "receivedBackspaceKeyDownCount": Double(keyDownCount),
            "backspaceEventsChangingText": Double(changedCount),
            "meanKeyDownToSynchronousTextChangeMs": changedCount == 0 ? 0 : Double(totalNs) / Double(changedCount) / 1e6,
            "maxKeyDownToSynchronousTextChangeMs": Double(maximumNs) / 1e6
        ]
        do { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output, options: .atomic) }
        catch { fputs("Aggregate fixture report could not be written.\n", stderr) }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1).setFill()
        bounds.fill()
        let title = "8Remote — Backspace proba (96 probnih znakova)"
        title.draw(at: CGPoint(x: 40, y: bounds.maxY - 55), withAttributes: [.font: NSFont.systemFont(ofSize: 25), .foregroundColor: NSColor.white])
        let instructions = "Na iPadu kratko pritisni Backspace, pa ga drži oko 2 sekunde i pusti.\nKursor je na kraju probnog teksta. Merenje je već uključeno."
        instructions.draw(in: CGRect(x: 40, y: bounds.height * 0.43, width: bounds.width - 80, height: 90), withAttributes: [.font: NSFont.systemFont(ofSize: 19), .foregroundColor: NSColor.white])
        guard let rect = markerRect() else { return }
        let count = editor.string.count
        let value = UInt16(max(0, min(96, 96 - count)) * 3)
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
    }
}
final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
@main
struct NativeBackspaceFixture {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard (2...3).contains(args.count), let runID = UInt16(args[1]), runID > 0, String(runID) == args[1] else {
            fputs("Usage: backspace-text-fixture RUN_ID [AGGREGATE_JSON_PATH]\n", stderr)
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        guard let screen = NSScreen.screens.first else { exit(2) }
        let delegate = Delegate()
        app.delegate = delegate
        let window = FixtureWindow(contentRect: screen.visibleFrame.insetBy(dx: 12, dy: 20), styleMask: [.titled, .closable], backing: .buffered, defer: false, screen: screen)
        window.title = "8Remote Backspace — samo probni tekst"
        window.colorSpace = .sRGB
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
        app.run()
    }
}

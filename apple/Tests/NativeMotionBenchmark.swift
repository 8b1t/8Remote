import AppKit
import CoreText
import Darwin
import ImageIO
import QuartzCore

private let finalMarkerRefreshTimes: [TimeInterval] = [45.2, 45.45, 45.7, 46.2, 46.7, 47.2, 47.7]
// Spacing of the screen changes that --idle-refresh-at makes after the scroll has ended.
private let idleRefreshOffsets: [TimeInterval] = [0, 0.25, 0.5, 1.0, 1.5, 2.0, 2.5]

// Camera-readable copy of the scroll step, read by scripts/analyze-glass-video.py from a phone
// clip of the Mac and the iPad. Test-only pixels: not a wire-protocol extension and not a
// presentation clock. The layout must stay equal to that script's reference drawing
// (scripts/test-optical-marker.sh compares them).
enum OpticalMarker {
    static let columns = 4
    static let rows = 8
    // Placement on the main display, top-left origin; the module is a share of the display width.
    // The strip is clear of the benchmark text and tiles on the Mac and, on the iPad, of the
    // Viewer's centred control panels.
    static let normalizedLeft: CGFloat = 0.835
    static let normalizedTop: CGFloat = 0.22
    static let normalizedModule: CGFloat = 0.0375
    static let margin: CGFloat = 0.25
    static let tagFraction: CGFloat = 0.8
    static let cellInset: CGFloat = 0.1
    // ArUco DICT_4X4_50 ids 0-3 with their black border, rows top to bottom, 1 = white.
    static let tags: [[UInt8]] = [
        [0b000000, 0b010110, 0b001010, 0b000110, 0b000100, 0b000000],
        [0b000000, 0b000000, 0b011110, 0b010010, 0b010100, 0b000000],
        [0b000000, 0b000110, 0b000110, 0b000100, 0b011010, 0b000000],
        [0b000000, 0b010010, 0b010010, 0b001000, 0b001100, 0b000000]
    ]
    static let tagSlots: [(column: CGFloat, row: CGFloat)] = [(0, 0), (2, 0), (0, 6), (2, 6)]

    /// The 16 cells in reading order, true = white: W L0 L1 B / G0-G3 / G4-G7 / B L2 L3 W.
    /// G is the Gray code of the step modulo 256, so one cell changes per step.
    static func cells(step: Int, label: Int) -> [Bool] {
        let value = step & 255
        let code = value ^ (value >> 1)
        var result = [true, label & 1 != 0, label & 2 != 0, false]
        for bit in 0..<8 { result.append(code >> bit & 1 != 0) }
        result += [false, label & 4 != 0, label & 8 != 0, true]
        return result
    }

    /// The 4 x 8 module area, without its white margin, on a display of this size (top-left origin).
    static func frame(displayWidth: CGFloat, displayHeight: CGFloat) -> CGRect {
        let module = (displayWidth * normalizedModule).rounded()
        return CGRect(x: (displayWidth * normalizedLeft).rounded(), y: (displayHeight * normalizedTop).rounded(),
                      width: module * CGFloat(columns), height: module * CGFloat(rows))
    }

    /// Draws into a context whose y axis points up; `block` is the module area in that context.
    static func draw(in context: CGContext, block: CGRect, step: Int, label: Int) {
        let module = block.width / CGFloat(columns)
        func square(_ column: CGFloat, _ row: CGFloat, _ size: CGFloat) -> CGRect {
            let left = (block.minX + column * module).rounded()
            let right = (block.minX + (column + size) * module).rounded()
            let top = (block.maxY - row * module).rounded()
            let bottom = (block.maxY - (row + size) * module).rounded()
            return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
        }
        context.saveGState()
        context.setShouldAntialias(false)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(block.insetBy(dx: -(margin * module).rounded(), dy: -(margin * module).rounded()))
        context.setFillColor(gray: 0, alpha: 1)
        for (tag, slot) in zip(tags, tagSlots) {
            let bit = 2 * tagFraction / 6
            for (row, bits) in tag.enumerated() {
                for column in 0..<6 where bits & (1 << (5 - column)) == 0 {
                    context.fill(square(slot.column + 1 - tagFraction + CGFloat(column) * bit,
                                        slot.row + 1 - tagFraction + CGFloat(row) * bit, bit))
                }
            }
        }
        for (index, white) in cells(step: step, label: label).enumerated() where !white {
            context.fill(square(CGFloat(index % columns) + cellInset, CGFloat(2 + index / columns) + cellInset,
                                1 - 2 * cellInset))
        }
        context.restoreGState()
    }

    /// Writes the marker alone, 40 pixels per module, for the comparison with the analyser.
    static func writeImage(to url: URL, step: Int, label: Int) -> Bool {
        let module: CGFloat = 40
        let pad = (margin * module).rounded()
        let size = CGSize(width: CGFloat(columns) * module + 2 * pad, height: CGFloat(rows) * module + 2 * pad)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        draw(in: context, block: CGRect(x: pad, y: pad, width: CGFloat(columns) * module, height: CGFloat(rows) * module),
             step: step, label: label)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}

private final class FixtureCommandTrace {
    struct Stamp: Encodable {
        let pixels: UInt16
        let uptimeNs: UInt64
    }

    struct Report: Encodable {
        let version = 1
        let runID: UInt16
        let complete: Bool
        let finalPixels: UInt16
        let applied: [Stamp]
        let drawn: [Stamp]
    }

    let destination: URL
    private var applied: [Stamp] = []
    private var drawn: [Stamp] = []

    init(destination: URL) {
        self.destination = destination
    }

    func didApply(_ pixels: UInt16) {
        guard pixels > (applied.last?.pixels ?? 0) else { return }
        applied.append(Stamp(pixels: pixels, uptimeNs: DispatchTime.now().uptimeNanoseconds))
    }

    func didDraw(_ pixels: UInt16) {
        guard pixels > (drawn.last?.pixels ?? 0) else { return }
        drawn.append(Stamp(pixels: pixels, uptimeNs: DispatchTime.now().uptimeNanoseconds))
    }

    func finish(runID: UInt16, pixels: UInt16, valid: Bool) throws {
        let complete = valid && pixels > 0 && applied.last?.pixels == pixels && drawn.last?.pixels == pixels
        let report = Report(runID: runID, complete: complete, finalPixels: pixels, applied: applied, drawn: drawn)
        try JSONEncoder().encode(report).write(to: destination, options: .withoutOverwriting)
    }
}

@MainActor
final class MotionView: NSView {
    private let duration: TimeInterval
    private let remoteScroll: Bool
    private let markerRunID: UInt16?
    private let commandTrace: FixtureCommandTrace?
    private let finalMarkerRefresh: Bool
    private let floatingTest: Bool
    private let opticalLabel: Int?
    private let idleRefreshStart: TimeInterval?
    private var idleRefreshUptimes: [TimeInterval] = []
    private let drawPause: (period: TimeInterval, length: TimeInterval)?
    private var heldScrollDY = 0.0
    private var heldScrollRelease = false
    private var drawPauses = 0
    /// Capture studies without remote input: the fixture generates its own three-pixel steps.
    private let selfScroll: (hz: Double, seconds: TimeInterval)?
    private var selfScrollTimer: DispatchSourceTimer?
    private var selfScrollSteps = 0
    private var finalMarkerRefreshPhase = 0
    private var markerPixels: UInt16 = 0
    private var markerInvalid = false
    private var firstScroll: TimeInterval?
    private var fixtureFrontmostAtFirstScroll = false
    private var lastScroll: TimeInterval?
    private var firstScrollDraw: TimeInterval?
    private var lastScrollDraw: TimeInterval?
    private var otherScrollEvents = 0
    private var lastTargetedScrollSequence: UInt64 = 0
    private var scrollEvents = 0
    private var activationRequests = 0
    private var scrollDX = 0.0
    private var scrollDY = 0.0
    private var scrollGaps = 0
    private var drawGaps = 0
    private var maximumScrollGap = 0.0
    private var maximumDrawGap = 0.0
    private var finished = false
    private var start: CFTimeInterval?
    private var previous: CFTimeInterval?
    private var link: CADisplayLink?
    private var updates = 0
    private var distinctDraws = 0
    private var lastDrawn = 0
    private var gaps = 0
    private var maxGap = 0.0
    private let paragraph = (0..<80).map { row in
        MotionView.makeTextLine(String(format: "%02d  |  A deterministic line of benchmark text.  %08X",
                                      row, UInt32(row) &* 2_654_435_761))
    }
    private let counterDigits = (0...9).map { MotionView.makeTextLine(String($0)) }
    private let motionTitle = MotionView.makeTextLine("Synthetic motion benchmark   |   Update ")
    private let scrollTitle = MotionView.makeTextLine("Synthetic remote-scroll benchmark   |   Event ")

    private static func makeTextLine(_ string: String) -> CTLine {
        let font = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): NSColor.white.cgColor
        ]))
    }

    private func drawText(_ line: CTLine, x: CGFloat, y: CGFloat, in context: CGContext) {
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(line, nil, &descent, nil)
        context.textPosition = CGPoint(x: x, y: y + descent)
        CTLineDraw(line, context)
    }

    init(frame: NSRect, duration: TimeInterval, remoteScroll: Bool = false, markerRunID: UInt16? = nil,
         commandTraceURL: URL? = nil, finalMarkerRefresh: Bool = false, floatingTest: Bool = false,
         opticalLabel: Int? = nil, idleRefreshStart: TimeInterval? = nil,
         drawPause: (period: TimeInterval, length: TimeInterval)? = nil,
         selfScroll: (hz: Double, seconds: TimeInterval)? = nil) {
        self.duration = duration
        self.remoteScroll = remoteScroll
        self.commandTrace = commandTraceURL.map(FixtureCommandTrace.init(destination:))
        self.markerRunID = markerRunID
        self.finalMarkerRefresh = finalMarkerRefresh
        self.floatingTest = floatingTest
        self.opticalLabel = opticalLabel
        self.idleRefreshStart = idleRefreshStart
        self.drawPause = drawPause
        self.selfScroll = selfScroll
        super.init(frame: frame)
        if remoteScroll && !floatingTest {
            let button = NSButton(title: "Activate Scroll Test", target: self, action: #selector(activateScrollTest))
            button.bezelStyle = .rounded
            button.sizeToFit()
            button.frame.origin = NSPoint(x: max(12, bounds.maxX - button.frame.width - 12),
                                          y: max(0, bounds.maxY - button.frame.height - 8))
            button.autoresizingMask = [.minXMargin, .minYMargin]
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { nil }

    @objc private func activateScrollTest() {
        guard remoteScroll, !floatingTest, !finished, let window else { return }
        activationRequests += 1
        window.makeKeyAndOrderFront(self)
        NSApp.activate(ignoringOtherApps: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else if remoteScroll {
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.window != nil, self.firstScroll == nil else { return }
                self.finishRemoteScroll()
            }
            if selfScroll != nil, selfScrollTimer == nil, selfScrollSteps == 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startSelfScroll() }
            }
        } else if link == nil {
            let link = displayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        let time = link.timestamp
        if start == nil { start = time }
        guard let start else { return }
        if let previous {
            let gap = time - previous
            maxGap = max(maxGap, gap)
            if gap > 0.025 { gaps += 1 }
        }
        previous = time
        if time - start >= duration {
            link.invalidate()
            let summary: [String: Double] = [
                "callbackSeconds": time - start,
                "motionUpdates": Double(updates),
                "distinctDraws": Double(distinctDraws),
                "motionUpdatesPerSecond": Double(updates) / (time - start),
                "distinctDrawsPerSecond": Double(distinctDraws) / (time - start),
                "callbackGapsOver25ms": Double(gaps),
                "maximumCallbackGapMs": maxGap * 1000
            ]
            if let json = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) {
                print(String(decoding: json, as: UTF8.self))
            }
            NSApp.terminate(nil)
            return
        }
        updates += 1
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard remoteScroll else {
            super.scrollWheel(with: event)
            return
        }
        guard !finished else { return }
        if commandTrace != nil, let markerRunID {
            let expected = ScrollResponseMarker.eventSourceTag(runID: markerRunID)
            let actual = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
            if floatingTest {
                let sequence = UInt64(bitPattern: actual) >> 32
                guard actual & 0xFFFF_FFFF == expected, sequence > lastTargetedScrollSequence else {
                    otherScrollEvents += 1
                    return
                }
                lastTargetedScrollSequence = sequence
            } else if actual != expected {
                otherScrollEvents += 1
                return
            }
        }
        let dx = Double(event.scrollingDeltaX)
        let dy = Double(event.scrollingDeltaY)
        let now = ProcessInfo.processInfo.systemUptime
        if let firstScroll, now - firstScroll >= duration {
            finishRemoteScroll()
            return
        }
        guard let step = scrollAfterDrawPause(dx: dx, dy: dy, now: now) else { return }
        applyScroll(dx: dx, dy: step, now: now)
    }

    /// One three-pixel step per timer tick, through the same path as a remote scroll event.
    private func startSelfScroll() {
        guard let selfScroll, window != nil, !finished, selfScrollTimer == nil else { return }
        let total = Int((selfScroll.hz * selfScroll.seconds).rounded())
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: 1 / selfScroll.hz, leeway: .microseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard !self.finished, self.selfScrollSteps < total else {
                    self.selfScrollTimer?.cancel()
                    self.selfScrollTimer = nil
                    return
                }
                self.selfScrollSteps += 1
                let now = ProcessInfo.processInfo.systemUptime
                guard let step = self.scrollAfterDrawPause(dx: 0, dy: 3, now: now) else { return }
                self.applyScroll(dx: 0, dy: step, now: now)
            }
        }
        selfScrollTimer = timer
        timer.activate()
    }

    /// Capture-stall study: in every period, steps that arrive during the pause window are held
    /// and applied together when it ends, as after a short link outage. The page then stays
    /// still for the length of the pause, and the draw before it is a "last update before a pause".
    /// Returns the scroll to apply now, or nil while this step is held.
    private func scrollAfterDrawPause(dx: Double, dy: Double, now: TimeInterval) -> Double? {
        guard let drawPause, let firstScroll, dx == 0, dy.isFinite, dy > 0 else { return dy }
        let phase = (now - firstScroll).truncatingRemainder(dividingBy: drawPause.period)
        guard phase < drawPause.length else {
            let total = dy + heldScrollDY
            heldScrollDY = 0
            return total
        }
        heldScrollDY += dy
        if !heldScrollRelease {
            heldScrollRelease = true
            drawPauses += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + (drawPause.length - phase)) { [weak self] in
                guard let self else { return }
                self.heldScrollRelease = false
                guard !self.finished, self.heldScrollDY > 0 else { return }
                let total = self.heldScrollDY
                self.heldScrollDY = 0
                self.applyScroll(dx: 0, dy: total, now: ProcessInfo.processInfo.systemUptime)
            }
        }
        return nil
    }

    private func applyScroll(dx: Double, dy: Double, now: TimeInterval) {
        if markerRunID != nil, !markerInvalid {
            let cumulative = scrollDY + dy
            if dx == 0, dy.isFinite, dy >= 0, dy.truncatingRemainder(dividingBy: 3) == 0,
               cumulative.isFinite, (0...8_400).contains(cumulative),
               cumulative.truncatingRemainder(dividingBy: 3) == 0 {
                markerPixels = UInt16(cumulative)
            } else {
                markerInvalid = true
                needsDisplay = true
            }
        }
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return }
        if firstScroll == nil {
            firstScroll = now
            fixtureFrontmostAtFirstScroll = fixtureIsFrontmost
            if finalMarkerRefresh {
                // Only the explicit 45-second diagnostic adds a visual tail. Marker,
                // scroll counters and first-draw timestamps retain their original meaning.
                for (index, delay) in finalMarkerRefreshTimes.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, !self.finished else { return }
                        self.finalMarkerRefreshPhase = index % 3 + 1
                        self.needsDisplay = true
                    }
                }
            }
            if let idleRefreshStart {
                // A few small screen changes while the page is still: they show whether capture
                // still follows the display after the gesture. Marker and counters are untouched.
                for (index, offset) in idleRefreshOffsets.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + idleRefreshStart + offset) { [weak self] in
                        guard let self, !self.finished else { return }
                        self.finalMarkerRefreshPhase = index % 3 + 1
                        self.idleRefreshUptimes.append(ProcessInfo.processInfo.systemUptime)
                        self.needsDisplay = true
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                self?.finishRemoteScroll()
            }
        }
        if let lastScroll {
            let interval = now - lastScroll
            if interval > 0.025 { scrollGaps += 1 }
            maximumScrollGap = max(maximumScrollGap, interval)
        }
        lastScroll = now
        scrollEvents += 1
        scrollDX += dx
        scrollDY += dy
        updates += 1
        if !markerInvalid { commandTrace?.didApply(markerPixels) }
        needsDisplay = true
    }

    private func finishRemoteScroll() {
        guard !finished else { return }
        finished = true
        let now = ProcessInfo.processInfo.systemUptime
        var summary: [String: Double] = [
            "scrollStarted": firstScroll == nil ? 0 : 1,
            "elapsedSeconds": firstScroll.map { now - $0 } ?? 0,
            "firstScrollUptime": firstScroll ?? 0,
            "lastScrollUptime": lastScroll ?? 0,
            "firstDistinctDrawUptime": firstScrollDraw ?? 0,
            "lastDistinctDrawUptime": lastScrollDraw ?? 0,
            "finishedUptime": now,
            "receivedScrollEvents": Double(scrollEvents),
            "activationRequests": Double(activationRequests),
            "appIsActiveAtFinish": NSApp.isActive ? 1 : 0,
            "fixtureFrontmostAtFirstScroll": fixtureFrontmostAtFirstScroll ? 1 : 0,
            "fixtureFrontmostAtFinish": fixtureIsFrontmost ? 1 : 0,
            "distinctDraws": Double(distinctDraws),
            "cumulativeScrollDX": scrollDX,
            "cumulativeScrollDY": scrollDY,
            "scrollEventGapsOver25ms": Double(scrollGaps),
            "distinctDrawGapsOver25ms": Double(drawGaps),
            "maximumScrollEventGapMs": maximumScrollGap * 1000,
            "maximumDistinctDrawGapMs": maximumDrawGap * 1000
        ]
        if floatingTest, let window, let screen = NSScreen.screens.first {
            summary["fixtureWindowAreaFraction"] = window.frame.width * window.frame.height
                / (screen.frame.width * screen.frame.height)
            summary["fixtureWindowTakesKeyboard"] = window.canBecomeKey || window.isKeyWindow
                || window.canBecomeMain || window.isMainWindow ? 1 : 0
            summary["fixtureWindowPassesPointer"] = window.ignoresMouseEvents ? 1 : 0
        }
        if drawPause != nil { summary["drawPauses"] = Double(drawPauses) }
        if selfScroll != nil { summary["selfScrollSteps"] = Double(selfScrollSteps) }
        if idleRefreshStart != nil {
            summary["idleRefreshChanges"] = Double(idleRefreshUptimes.count)
            summary["idleRefreshFirstUptime"] = idleRefreshUptimes.first ?? 0
            summary["idleRefreshLastUptime"] = idleRefreshUptimes.last ?? 0
        }
        if let markerRunID {
            do {
                if commandTrace != nil { summary["unrelatedScrollEventsIgnored"] = Double(otherScrollEvents) }
                try commandTrace?.finish(runID: markerRunID, pixels: markerPixels, valid: !markerInvalid)
            } catch {
                fputs("Could not persist the fixture command trace.\n", stderr)
                exit(1)
            }
            summary["markerRunID"] = Double(markerRunID)
            summary["finalMarkerPixels"] = Double(markerPixels)
            summary["markerInvalid"] = markerInvalid ? 1 : 0
        }
        if let json = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) {
            print(String(decoding: json, as: UTF8.self))
        }
        NSApp.terminate(nil)
    }

    func hasValidMarkerGeometry() -> Bool {
        (markerRunID == nil || markerRect() != nil) && (opticalLabel == nil || opticalMarkerRect() != nil)
    }

    private func opticalMarkerRect() -> CGRect? {
        guard let window, let main = NSScreen.screens.first else { return nil }
        let screen = main.frame
        let frame = OpticalMarker.frame(displayWidth: screen.width, displayHeight: screen.height)
        let onScreen = CGRect(x: screen.minX + frame.minX, y: screen.maxY - frame.maxY,
                              width: frame.width, height: frame.height)
        let local = convert(window.convertFromScreen(onScreen), from: nil)
        let pad = OpticalMarker.margin * local.width / CGFloat(OpticalMarker.columns)
        guard bounds.contains(local.insetBy(dx: -pad, dy: -pad)) else { return nil }
        if markerRunID != nil, let response = markerRect(), response.intersects(local.insetBy(dx: -pad, dy: -pad)) {
            return nil
        }
        return local
    }

    private var fixtureIsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    func receiveTargetedScroll(_ event: NSEvent) -> Bool {
        guard let markerRunID, let source = event.cgEvent?.getIntegerValueField(.eventSourceUserData),
              source & 0xFFFF_FFFF == ScrollResponseMarker.eventSourceTag(runID: markerRunID) else { return false }
        scrollWheel(with: event)
        return true
    }

    private func markerRect() -> CGRect? {
        guard let window, let main = NSScreen.screens.first else { return nil }
        let screen = main.frame
        let normalized = ScrollResponseMarker.normalizedRect
        let onScreen = CGRect(x: screen.minX + normalized.minX * screen.width,
                              y: screen.maxY - normalized.maxY * screen.height,
                              width: normalized.width * screen.width, height: normalized.height * screen.height)
        let local = convert(window.convertFromScreen(onScreen), from: nil)
        guard screen.contains(onScreen), window.frame.contains(onScreen), bounds.contains(local),
              local.width >= CGFloat(ScrollResponseMarker.columns), local.height >= CGFloat(ScrollResponseMarker.rows)
        else { return nil }
        return local
    }

    private func drawMarker(_ runID: UInt16) {
        guard let rect = markerRect() else {
            markerInvalid = true
            return
        }
        NSColor.black.setFill()
        rect.fill()
        guard !markerInvalid else { return }
        let bits = ScrollResponseMarker.cells(runID: runID, verticalPixels: markerPixels)
        let width = rect.width / CGFloat(ScrollResponseMarker.columns)
        let height = rect.height / CGFloat(ScrollResponseMarker.rows)
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.setShouldAntialias(false)
        NSColor.white.setFill()
        for index in bits.indices where bits[index] {
            let row = CGFloat(index / ScrollResponseMarker.columns)
            let column = CGFloat(index % ScrollResponseMarker.columns)
            CGRect(x: rect.minX + column * width, y: rect.maxY - (row + 1) * height,
                   width: width, height: height).fill()
        }
        context?.restoreGState()
    }

    override func draw(_ dirtyRect: NSRect) {
        if updates > lastDrawn {
            distinctDraws += 1
            lastDrawn = updates
            if remoteScroll {
                let now = ProcessInfo.processInfo.systemUptime
                if firstScrollDraw == nil { firstScrollDraw = now }
                if let lastScrollDraw {
                    let interval = now - lastScrollDraw
                    if interval > 0.025 { drawGaps += 1 }
                    maximumDrawGap = max(maximumDrawGap, interval)
                }
                lastScrollDraw = now
            }
        }
        NSColor(calibratedWhite: 0.10, alpha: 1).setFill()
        bounds.fill()
        let rowHeight = 28
        let period = Double(paragraph.count * rowHeight)
        let offset: Int
        if remoteScroll {
            let wrapped = scrollDY.truncatingRemainder(dividingBy: period)
            offset = Int(wrapped < 0 ? wrapped + period : wrapped)
        } else {
            offset = updates * 3
        }
        let origin = offset / rowHeight
        var y = Int(bounds.maxY) - 65 + offset % rowHeight
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity
        var line = 0
        while y > 0 {
            let row = (origin + line) % paragraph.count
            drawText(paragraph[row], x: 24, y: CGFloat(y), in: context)
            for column in 0..<12 {
                let hue = CGFloat((row * 13 + column * 77) % 360) / 360
                NSColor(hue: hue, saturation: 0.55, brightness: 0.75, alpha: 1).setFill()
                NSRect(x: max(580, Int(bounds.midX) + column * 25), y: y, width: 20, height: 18).fill()
            }
            line += 1
            y -= rowHeight
        }
        NSColor(calibratedWhite: 0.18, alpha: 1).setFill()
        NSRect(x: 0, y: bounds.maxY - 42, width: bounds.width, height: 42).fill()
        let title = remoteScroll ? scrollTitle : motionTitle
        let headerY = bounds.maxY - 34
        drawText(title, x: 24, y: headerY, in: context)
        let digitWidth = CGFloat(CTLineGetTypographicBounds(counterDigits[0], nil, nil, nil))
        let titleWidth = CGFloat(CTLineGetTypographicBounds(title, nil, nil, nil))
        for (index, digit) in String(format: "%08d", updates).enumerated() {
            guard let value = digit.wholeNumberValue else { continue }
            drawText(counterDigits[value], x: 24 + titleWidth + CGFloat(index) * digitWidth,
                     y: headerY, in: context)
        }
        if finalMarkerRefreshPhase > 0 {
            NSColor(calibratedRed: CGFloat(finalMarkerRefreshPhase) / 3,
                    green: 0.8, blue: 0.25, alpha: 1).setFill()
            NSRect(x: bounds.maxX - 28, y: bounds.maxY - 28, width: 16, height: 16).fill()
        }
        if let opticalLabel, let block = opticalMarkerRect() {
            // Same draw pass as the response marker, so both change in one frame of the Mac's screen.
            OpticalMarker.draw(in: context, block: block, step: Int(markerPixels) / 3, label: opticalLabel)
        }
        if let markerRunID {
            drawMarker(markerRunID)
            if !markerInvalid { commandTrace?.didDraw(markerPixels) }
        }
    }
}

@MainActor
private final class StaticRendererView: NSView {
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
        bounds.fill()

        let columns = 12
        let rows = 7
        let cellWidth = bounds.width / CGFloat(columns)
        let cellHeight = max(1, (bounds.height - 72) / CGFloat(rows))
        for row in 0..<rows {
            for column in 0..<columns {
                let seed = UInt32(row * columns + column + 1) &* 2_654_435_761
                let hue = CGFloat(seed % 360) / 360
                NSColor(hue: hue, saturation: 0.54, brightness: 0.62, alpha: 1).setFill()
                NSRect(x: CGFloat(column) * cellWidth, y: CGFloat(row) * cellHeight,
                       width: cellWidth, height: cellHeight).insetBy(dx: 2, dy: 2).fill()
            }
        }

        let label: NSString = "8Remote static renderer test"
        label.draw(at: NSPoint(x: 24, y: bounds.maxY - 52), withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 24, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
    }
}

// Scroll events target the guarded on-screen point without changing the owner's focus.
@MainActor
private final class FloatingScrollPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MotionAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private func awaitBenchmarkStart() -> Bool {
    print("BENCHMARK READY")
    fflush(stdout)

    let expected = Array("START\n".utf8)
    let deadline = ProcessInfo.processInfo.systemUptime + 60
    var received: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 16)
    while received.count < buffer.count {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return false }
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&input, 1, Int32((remaining * 1_000).rounded(.up)))
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0, input.revents & Int16(POLLIN) != 0 else { return false }
        let available = buffer.count - received.count
        let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, available) }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { return false }
        received.append(contentsOf: buffer.prefix(count))
        guard expected.starts(with: received) else { return false }
        if received == expected { return true }
    }
    return false
}

MainActor.assumeIsolated {
    let words = Array(CommandLine.arguments.dropFirst())
    if words.first == "--write-optical-marker" {
        // Draws the marker into an image file and exits; no window, no capture.
        guard words.count == 4, let step = Int(words[2]), step >= 0, let label = Int(words[3]), (0...15).contains(label),
              OpticalMarker.writeImage(to: URL(fileURLWithPath: words[1]), step: step, label: label) else {
            fputs("Usage: --write-optical-marker <png path> <step from 0> <label 0-15>\n", stderr)
            exit(2)
        }
        exit(0)
    }
    if words.first == "--print-optical-frame" {
        guard words.count == 3, let width = Double(words[1]), let height = Double(words[2]), width > 0, height > 0 else {
            fputs("Usage: --print-optical-frame <display width> <display height>\n", stderr)
            exit(2)
        }
        let frame = OpticalMarker.frame(displayWidth: width, displayHeight: height)
        print("{\"x\": \(frame.minX), \"y\": \(frame.minY), \"width\": \(frame.width), \"height\": \(frame.height), "
              + "\"module\": \(frame.width / CGFloat(OpticalMarker.columns))}")
        exit(0)
    }
    var arguments = words.makeIterator()
    var options: Set<String> = []
    var durationArgument: String?
    var markerRunID: UInt16?
    var commandTraceURL: URL?
    var opticalLabel: Int?
    var idleRefreshStart: TimeInterval?
    var drawPause: (period: TimeInterval, length: TimeInterval)?
    var selfScroll: (hz: Double, seconds: TimeInterval)?
    while let argument = arguments.next() {
        switch argument {
        case "--self-scroll":
            // The marker counts at most 8,400 pixels, 2,800 steps.
            guard selfScroll == nil, let first = arguments.next(), let hz = Int(first), String(hz) == first,
                  let second = arguments.next(), let seconds = Int(second), String(seconds) == second,
                  (30...120).contains(hz), (5...49).contains(seconds), hz * seconds <= 2_800 else {
                fputs("--self-scroll requires 30-120 steps per second and 5-49 seconds, at most 2800 steps.\n", stderr)
                exit(2)
            }
            selfScroll = (Double(hz), TimeInterval(seconds))
        case "--draw-pause":
            guard drawPause == nil, let first = arguments.next(), let period = Int(first), String(period) == first,
                  let second = arguments.next(), let length = Int(second), String(length) == second,
                  (200...2_000).contains(period), (60...400).contains(length), length * 2 <= period else {
                fputs("--draw-pause requires a period of 200-2000 ms and a pause of 60-400 ms, at most half the period.\n", stderr)
                exit(2)
            }
            drawPause = (TimeInterval(period) / 1_000, TimeInterval(length) / 1_000)
        case "--idle-refresh-at":
            guard idleRefreshStart == nil, let value = arguments.next(), let seconds = Int(value),
                  (31...55).contains(seconds), String(seconds) == value else {
                fputs("--idle-refresh-at requires whole seconds after the first scroll, from 31 to 55.\n", stderr)
                exit(2)
            }
            idleRefreshStart = TimeInterval(seconds)
        case "--optical-marker":
            guard opticalLabel == nil, let value = arguments.next(), let label = Int(value),
                  (0...15).contains(label), String(label) == value else {
                fputs("--optical-marker requires one canonical decimal label from 0 to 15.\n", stderr)
                exit(2)
            }
            opticalLabel = label
        case "--command-trace-file":
            guard commandTraceURL == nil, let path = arguments.next(), !path.isEmpty,
                  !path.hasPrefix("--"), !FileManager.default.fileExists(atPath: path) else {
                fputs("Expected a fresh fixture trace file path.\n", stderr)
                exit(2)
            }
            commandTraceURL = URL(fileURLWithPath: path)
        case "--response-marker":
            guard markerRunID == nil, let value = arguments.next(), let id = UInt16(value),
                  id != 0, String(id) == value else {
                fputs("--response-marker requires one canonical decimal ID from 1 to 65535.\n", stderr)
                exit(2)
            }
            markerRunID = id
        case "--static", "--remote-scroll", "--foreground-test", "--wait-for-start", "--final-marker-refresh", "--floating-test":
            guard options.insert(argument).inserted else {
                fputs("Duplicate benchmark option.\n", stderr)
                exit(2)
            }
        default:
            guard !argument.hasPrefix("--"), durationArgument == nil else {
                fputs("Unexpected benchmark argument.\n", stderr)
                exit(2)
            }
            durationArgument = argument
        }
    }
    let staticMode = options.contains("--static")
    let remoteScroll = options.contains("--remote-scroll")
    let foregroundTest = options.contains("--foreground-test")
    let waitForStart = options.contains("--wait-for-start")
    let finalMarkerRefresh = options.contains("--final-marker-refresh")
    let floatingTest = options.contains("--floating-test")
    guard !floatingTest || (remoteScroll && !foregroundTest && markerRunID != nil && commandTraceURL != nil) else {
        fputs("--floating-test requires remote scroll, response marker and command trace, and excludes --foreground-test.\n", stderr)
        exit(2)
    }
    guard !finalMarkerRefresh || (remoteScroll && (foregroundTest || floatingTest) && markerRunID != nil && commandTraceURL != nil) else {
        fputs("--final-marker-refresh requires the foreground or floating remote scroll fixture, response marker and command trace.\n", stderr)
        exit(2)
    }
    guard idleRefreshStart == nil || (remoteScroll && foregroundTest && markerRunID != nil && !finalMarkerRefresh) else {
        fputs("--idle-refresh-at requires the foreground remote scroll fixture and a response marker, without --final-marker-refresh.\n", stderr)
        exit(2)
    }
    guard drawPause == nil || (remoteScroll && (foregroundTest || (floatingTest && selfScroll != nil)) && markerRunID != nil) else {
        fputs("--draw-pause requires the foreground remote scroll fixture and a response marker.\n", stderr)
        exit(2)
    }
    guard selfScroll == nil || (remoteScroll && (foregroundTest || floatingTest) && markerRunID != nil && commandTraceURL != nil
                                && idleRefreshStart == nil && !finalMarkerRefresh) else {
        fputs("--self-scroll requires the foreground or floating remote scroll fixture, a response marker and a command trace.\n", stderr)
        exit(2)
    }
    guard opticalLabel == nil || (remoteScroll && foregroundTest && markerRunID != nil) else {
        fputs("--optical-marker requires the foreground remote scroll fixture and a response marker.\n", stderr)
        exit(2)
    }
    guard commandTraceURL == nil || (remoteScroll && markerRunID != nil) else {
        fputs("Fixture command tracing requires a remote scroll response marker.\n", stderr)
        exit(2)
    }
    guard markerRunID == nil || remoteScroll else {
        fputs("--response-marker requires --remote-scroll.\n", stderr)
        exit(2)
    }
    guard !(remoteScroll && staticMode) else {
        fputs("--remote-scroll cannot use a static image.\n", stderr)
        exit(2)
    }
    guard !waitForStart || foregroundTest || remoteScroll else {
        fputs("--wait-for-start requires --foreground-test or --remote-scroll.\n", stderr)
        exit(2)
    }
    let maximumDuration: Double = remoteScroll ? 60 : 600
    guard let duration = Double(durationArgument ?? "45"),
          duration.isFinite, (5...maximumDuration).contains(duration) else {
        fputs("Expected a duration from 5 to \(Int(maximumDuration)) seconds.\n", stderr)
        exit(2)
    }
    guard selfScroll.map({ duration >= $0.seconds + 2 }) ?? true else {
        fputs("The duration must leave at least two seconds after the self-driven scroll.\n", stderr)
        exit(2)
    }
    guard idleRefreshStart.map({ duration > $0 + (idleRefreshOffsets.last ?? 0) }) ?? true else {
        fputs("--idle-refresh-at requires a fixture lifetime that outlasts the refresh changes.\n", stderr)
        exit(2)
    }
    guard !finalMarkerRefresh || duration > (finalMarkerRefreshTimes.last ?? 45.7) else {
        fputs("--final-marker-refresh requires a fixture lifetime long enough for marker confirmation.\n", stderr)
        exit(2)
    }
    if waitForStart, !awaitBenchmarkStart() {
        fputs("Benchmark fixture did not receive START before its startup deadline.\n", stderr)
        exit(2)
    }
    let app = NSApplication.shared
    guard let screen = NSScreen.screens.first else {
        fputs("No main display is available.\n", stderr)
        exit(2)
    }
    let delegate = MotionAppDelegate()
    app.delegate = delegate
    if staticMode {
        app.setActivationPolicy(foregroundTest ? .regular : .accessory)
        let window = NSWindow(contentRect: screen.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false, screen: screen)
        window.setFrame(screen.frame, display: false)
        window.title = "8Remote static renderer test"
        window.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1)
        window.isOpaque = true
        window.hasShadow = false
        window.animationBehavior = .none
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.ignoresMouseEvents = true
        window.contentView = StaticRendererView(frame: window.contentLayoutRect)
        window.orderFrontRegardless()
        if foregroundTest { app.activate(ignoringOtherApps: true) }
        // Static content has no display link or periodic redraw.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { window.close() }
        withExtendedLifetime(delegate) { app.run() }
        return
    }
    app.setActivationPolicy(floatingTest ? .accessory : .regular)
    // The fixed response marker occupies x .10–.50 / y .16–.32 (top origin).
    // Keep its capture geometry unchanged and leave room for guarded input at (.30, .36).
    let floatingFrame = NSRect(x: screen.frame.minX + screen.frame.width * 0.09,
                               y: screen.frame.maxY - screen.frame.height * 0.39,
                               width: screen.frame.width * 0.42, height: screen.frame.height * 0.24)
    let frame = floatingTest ? floatingFrame : (foregroundTest ? screen.frame : screen.visibleFrame.insetBy(dx: 20, dy: 40))
    let window: NSWindow
    if floatingTest {
        let panel = FloatingScrollPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false, screen: screen)
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        window = panel
        window.setFrame(frame, display: false)
    } else {
        let style: NSWindow.StyleMask = foregroundTest ? [.borderless] : [.titled, .closable, .miniaturizable]
        window = NSWindow(contentRect: frame, styleMask: style, backing: .buffered,
                          defer: false, screen: screen)
        if foregroundTest { window.setFrame(screen.frame, display: false) }
    }
    if remoteScroll && (foregroundTest || floatingTest) {
        // Keep the guarded marker on the captured display when macOS manages
        // the placement of ordinary titled windows.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
    window.title = remoteScroll ? "Synthetic remote-scroll benchmark" : "Synthetic motion benchmark"
    if remoteScroll || foregroundTest {
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 1)
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = floatingTest
    }
    let view = MotionView(frame: window.contentLayoutRect, duration: duration, remoteScroll: remoteScroll,
                          markerRunID: markerRunID, commandTraceURL: commandTraceURL,
                          finalMarkerRefresh: finalMarkerRefresh, floatingTest: floatingTest,
                          opticalLabel: opticalLabel, idleRefreshStart: idleRefreshStart, drawPause: drawPause,
                          selfScroll: selfScroll)
    window.contentView = view
    window.layoutIfNeeded()
    guard view.hasValidMarkerGeometry() else {
        fputs("A marker rectangle is outside the main display's visible test content.\n", stderr)
        exit(2)
    }
    if foregroundTest || floatingTest {
        window.orderFrontRegardless()
    } else {
        window.makeKeyAndOrderFront(nil)
    }
    if !floatingTest { app.activate(ignoringOtherApps: true) }
    // PID-targeted events can arrive without a key window. Consume only this
    // fixture's events before AppKit chooses their responder.
    let monitor = floatingTest ? NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak view] event in
        let consumed = MainActor.assumeIsolated { view?.receiveTargetedScroll(event) ?? false }
        return consumed ? nil : event
    } : nil
    withExtendedLifetime(delegate) { app.run() }
    if let monitor { NSEvent.removeMonitor(monitor) }
}

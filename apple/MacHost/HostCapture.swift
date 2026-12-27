import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import OSLog
import ScreenCaptureKit
import VideoToolbox
#if DEBUG
import Accelerate
import CoreText
import IOSurface
import Network
import zlib
#endif

enum HostStreamQuality: String, CaseIterable, Identifiable {
    case bandwidthSaver = "Bandwidth Saver"
    case balanced = "Balanced"
    case sharper = "Sharper"
    case panelMatched = "iPad 1:1 (2360 × 1532)"
    case native = "Native (up to 4K)"

    var id: Self { self }

    var shortLabel: String {
        switch self {
        case .bandwidthSaver: return "720p"
        case .balanced: return "Balanced"
        case .sharper: return "Sharper"
        case .panelMatched: return "iPad 1:1"
        case .native: return "Native"
        }
    }

    func isBalanced60(at frameRate: HostFrameRate) -> Bool {
        self == .balanced && frameRate == .fps60
    }

    /// Native always uses the non-real-time encoder mode now, so the former
    /// Faster Native encoding choice no longer exists.
    func supportsFastNativeEncoder(at frameRate: HostFrameRate) -> Bool {
        false
    }

    var settings: (maxWidth: Int, maxHeight: Int, bitrate: Int) {
        switch self {
        case .bandwidthSaver: return (1280, 720, 4_000_000)
        case .balanced: return (1920, 1080, 8_000_000)
        case .sharper: return (2560, 1440, 12_000_000)
        case .panelMatched: return (2360, 1534, 16_000_000)
        case .native: return (3840, 2160, 24_000_000)
        }
    }
}

// BEGIN HostAdaptiveBitratePolicy
struct HostAdaptiveBitratePolicy {
    static let levels = [12_000_000, 9_000_000, 6_000_000, 4_000_000]
    static let windowNanoseconds: UInt64 = 250_000_000
    let levels: [Int]
    private(set) var level = 0
    private var pressuredWindows = 0
    private var healthySince: UInt64?
    private var lastEvaluation: UInt64?
    private var lastChange: UInt64?

    static func tiers(for initialBitrate: Int) -> [Int] {
        guard initialBitrate != 12_000_000 else { return levels }
        guard initialBitrate >= 4_000_000 else { return [max(2_000_000, initialBitrate)] }
        let fractions = [1.0, 0.70, 0.45, 0.25]
        var result: [Int] = []
        for fraction in fractions {
            let rounded = Int((Double(initialBitrate) * fraction / 1_000_000.0).rounded()) * 1_000_000
            let tier = max(2_000_000, min(initialBitrate, rounded))
            if result.last.map({ tier < $0 }) ?? true {
                result.append(tier)
            }
        }
        return result.isEmpty ? [initialBitrate] : result
    }

    init(initialBitrate: Int = 12_000_000) {
        levels = Self.tiers(for: initialBitrate)
    }

    mutating func evaluate(at now: UInt64, ackCount: Int, maximumACKMs: Double,
                           oldestOutstandingMs: Double, creditReplacements: Int) -> Int? {
        if let lastEvaluation,
           now < lastEvaluation || now - lastEvaluation > 2 * Self.windowNanoseconds {
            pressuredWindows = 0
            healthySince = nil
        }
        lastEvaluation = now

        let pressured = oldestOutstandingMs >= 180
            || (creditReplacements >= 2 && max(maximumACKMs, oldestOutstandingMs) >= 70)
        if pressured {
            healthySince = nil
            pressuredWindows = min(2, pressuredWindows + 1)
            if level < levels.count - 1, pressuredWindows == 2,
               lastChange.map({ now >= $0 && now - $0 >= 750_000_000 }) ?? true {
                return levels[level + 1]
            }
            return nil
        }

        pressuredWindows = 0
        guard level > 0, ackCount >= 8, maximumACKMs <= 45,
              oldestOutstandingMs <= 45, creditReplacements == 0 else {
            healthySince = nil
            return nil
        }
        if let healthySince, now >= healthySince, now - healthySince >= 8_000_000_000 {
            return levels[level - 1]
        }
        if healthySince == nil { healthySince = now }
        return nil
    }

    mutating func didApply(_ bitrate: Int, at now: UInt64) {
        guard let level = levels.firstIndex(of: bitrate) else { return }
        self.level = level
        lastChange = now
        pressuredWindows = 0
        healthySince = nil
    }
}
// END HostAdaptiveBitratePolicy

// BEGIN HostTCPFastRecoveryPolicy
// Pure state machine: observations use the host monotonic clock only.
struct HostTCPFastRecoveryPolicy {
    let baseline: Int
    private(set) var reduced = false
    private var activatedAt: UInt64?
    private var acknowledged = 0
    private var healthySince: UInt64?
    private var lastHealthyACK: UInt64?

    init(baseline: Int) { self.baseline = baseline }
    mutating func activate(at now: UInt64) { activatedAt = now }
    mutating func acknowledge(at now: UInt64, milliseconds: Double) {
        acknowledged += 1
        guard reduced else { return }
        guard milliseconds <= 45 else { healthySince = nil; lastHealthyACK = nil; return }
        if let lastHealthyACK, now < lastHealthyACK || now - lastHealthyACK > 100_000_000 {
            healthySince = nil
        }
        if healthySince == nil { healthySince = now }
        lastHealthyACK = now
    }
    mutating func evaluate(at now: UInt64, outstanding: Int, oldestMs: Double) -> Int? {
        guard let activatedAt, now >= activatedAt, now - activatedAt >= 1_000_000_000,
              acknowledged >= 30 else { return nil }
        if !reduced {
            return outstanding == 3 && oldestMs >= 50 ? baseline * 3 / 4 : nil
        }
        if oldestMs > 45 { healthySince = nil; lastHealthyACK = nil }
        guard let healthySince, let lastHealthyACK, now >= healthySince,
              now - healthySince >= 1_000_000_000, now >= lastHealthyACK,
              now - lastHealthyACK <= 100_000_000 else { return nil }
        return baseline
    }
    mutating func didApply(_ value: Int) {
        reduced = value < baseline
        healthySince = nil
        lastHealthyACK = nil
    }
}
// END HostTCPFastRecoveryPolicy

// BEGIN HostEncoderProgressWatch
/// Fails closed when the encoder holds submitted frames and answers none of them.
/// Without this the picture freezes while remote input keeps working, and the 3 s
/// ACK watchdog cannot notice: it covers only frames that were already sent.
/// Progress is a handled encoder callback, or a submission into an idle encoder.
/// Submissions queued behind a silent encoder are not progress.
struct EncoderProgressWatch {
    /// Far above a healthy encode (about 4–30 ms by size in VALIDATION.md).
    static let limitNanoseconds: UInt64 = 3_000_000_000
    private var progressNs: UInt64?

    mutating func submitted(at now: UInt64, idleBefore: Bool) {
        if idleBefore || progressNs == nil { progressNs = now }
    }

    mutating func progressed(at now: UInt64) { progressNs = now }

    /// The time without progress while frames are pending, once it reaches the limit.
    func stall(at now: UInt64, pending: Int) -> UInt64? {
        guard pending > 0, let progressNs, now >= progressNs else { return nil }
        let silent = now - progressNs
        return silent >= Self.limitNanoseconds ? silent : nil
    }
}
// END HostEncoderProgressWatch

#if DEBUG
private final class HostTCPFastRecoveryTrace {
    struct Event: Codable {
        let kind: Int // 0 trigger, 1 applied reduction, 2 applied restore, 3 first submission, 4 update failed
        let uptimeNs: UInt64
        let bitrate: Int
        let timestampUs: UInt64?
        let outstanding: Int
        let oldestMs: Double
    }
    struct Report: Codable {
        let enabled: Bool
        let benchmarkRunID: String?
        let startUptimeNs: UInt64
        let snapshotUptimeNs: UInt64
        let stopped: Bool
        let events: [Event]
        let omitted: Int
    }
    let enabled: Bool
    private let start = DispatchTime.now().uptimeNanoseconds
    private var events: [Event] = []
    private var omitted = 0
    private static let writer = DispatchQueue(label: "8Remote.tcp-fast-recovery-trace", qos: .utility)
    private static let mailbox = HostFrameTraceMailbox<Report>()
    private let generation: UInt64?
    init(enabled: Bool) {
        self.enabled = enabled
        generation = Self.mailbox.beginSession()
    }
    func record(kind: Int, at now: UInt64, bitrate: Int, timestamp: UInt64? = nil,
                outstanding: Int = 0, oldestMs: Double = 0) {
        guard events.count < 1024 else { omitted += 1; return }
        events.append(Event(kind: kind, uptimeNs: now, bitrate: bitrate, timestampUs: timestamp,
                            outstanding: outstanding, oldestMs: oldestMs))
    }
    // Snapshot only at the existing one-second metrics cadence or teardown, never per frame.
    func publish(stopped: Bool = false) {
        let report = Report(enabled: enabled,
                            benchmarkRunID: ProcessInfo.processInfo.environment["EIGHTREMOTE_TYPING_BENCHMARK_RUN"],
                            startUptimeNs: start, snapshotUptimeNs: DispatchTime.now().uptimeNanoseconds,
                            stopped: stopped, events: events, omitted: omitted)
        guard let generation, Self.mailbox.submit(report, generation: generation) else { return }
        Self.writer.async { Self.writeLatest() }
    }
    private static func writeLatest() {
        while let (generation, report) = mailbox.take() {
            guard mailbox.isCurrent(generation) else { continue }
            do {
                let directory = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                    appropriateFor: nil, create: true).appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("tcp-fast-recovery.json"), options: .atomic)
            } catch { /* Optional evidence cannot affect capture. */ }
        }
    }
}
#endif

#if DEBUG
// BEGIN HostFrameTraceBuffer
struct HostFrameTraceBuffer: Encodable {
    struct Frame: Encodable {
        let timestampUs: UInt64
        let capturedNs: UInt64
        let encodeSubmitNs: UInt64
        var encodeCallbackNs: UInt64?
        var encodeHandledNs: UInt64?
        var sendEnqueueNs: UInt64?
        var localSendCompletionNs: UInt64?
        var localSendHandledNs: UInt64?
        var decodedACKEntryNs: UInt64?
        var decodedACKValidatedNs: UInt64?
        var encodedBytes: Int?
        var keyframe: Int?
        var requestedH264Entropy: String?
        var actualH264Entropy: String?
        var h264EntropyProofStatus: String?
        var discarded = 0
        var localSendSucceeded: Int?
    }
    static let maximumFrames = 45_000
    private(set) var frames: [Frame] = []
    private var indices: [UInt64: Int] = [:]
    private(set) var omittedFrames = 0
    enum CodingKeys: String, CodingKey { case frames, omittedFrames }

    mutating func begin(timestamp: UInt64, captured: UInt64, submitted: UInt64) {
        guard indices[timestamp] == nil else { return }
        guard frames.count < Self.maximumFrames else { omittedFrames += 1; return }
        indices[timestamp] = frames.count
        frames.append(Frame(timestampUs: timestamp, capturedNs: captured, encodeSubmitNs: submitted))
    }
    mutating func update(_ timestamp: UInt64, _ body: (inout Frame) -> Void) {
        guard let index = indices[timestamp] else { return }
        body(&frames[index])
    }
}
// END HostFrameTraceBuffer

// BEGIN HostFrameTraceMailbox
final class HostFrameTraceMailbox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var exhausted = false
    private var latest: (UInt64, Value)?
    private var writing = false

    func beginSession() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard !exhausted, generation < UInt64.max else {
            exhausted = true
            latest = nil
            return nil
        }
        generation += 1
        latest = nil
        return generation
    }

    // True schedules the one global worker. Retired sessions cannot replace it.
    func submit(_ value: Value, generation requested: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !exhausted, requested == generation else { return false }
        latest = (requested, value)
        guard !writing else { return false }
        writing = true
        return true
    }

    func take() -> (UInt64, Value)? {
        lock.lock()
        defer { lock.unlock() }
        guard let snapshot = latest else {
            writing = false
            return nil
        }
        latest = nil
        return snapshot
    }

    func isCurrent(_ requested: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !exhausted && requested == generation
    }
}
// END HostFrameTraceMailbox

private final class HostFrameTrace: @unchecked Sendable {
    struct Report: Encodable {
        let version = 1
        let runID: UInt64
        let startUptimeNs: UInt64
        let snapshotUptimeNs: UInt64
        let stopped: Int
        let maximumFrames = HostFrameTraceBuffer.maximumFrames
        let trace: HostFrameTraceBuffer
    }
    var buffer = HostFrameTraceBuffer() // capture queue only
    private let start = DispatchTime.now().uptimeNanoseconds
    private let runID = UInt64.random(in: 1...UInt64.max)
    private static let writer = DispatchQueue(label: "8Remote.host-frame-trace", qos: .utility)
    private static let mailbox = HostFrameTraceMailbox<Report>()
    private let generation: UInt64?
    private var finalPublished = false // capture queue only, after initialization

    init() {
        generation = Self.mailbox.beginSession()
        publish(at: start)
    }

    func publish(at now: UInt64, stopped: Bool = false) {
        guard let generation, !finalPublished else { return }
        if stopped { finalPublished = true }
        let report = Report(runID: runID, startUptimeNs: start, snapshotUptimeNs: now,
                            stopped: stopped ? 1 : 0, trace: buffer)
        if Self.mailbox.submit(report, generation: generation) {
            Self.writer.async { Self.writeLatest() }
        }
    }

    private static func writeLatest() {
        while let (generation, report) = mailbox.take() {
            guard mailbox.isCurrent(generation) else { continue }
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("host-frame-trace.json"), options: .atomic)
            } catch { /* Optional diagnostics never fail a stream. */ }
        }
    }
}
#endif

#if DEBUG
/// Guarded-trial record of repair captures: when each was asked for, when it finished, how it
/// ended, which scroll marker value the picture showed in a scroll trial, the picture's size,
/// pixel format and whether its colour tags matched the stream's, and its content check (the
/// same checksum the capture marker trace keeps for stream pictures). Numbers only; bounded;
/// written once at stop.
struct HostCaptureRepairLog {
    static let maximumEvents = 512
    private var events: [[UInt64]] = []
    private var omitted = 0
    private let markerRun: UInt16? = ["EIGHTREMOTE_CAPTURE_MARKER_TRACE", "EIGHTREMOTE_SCROLL_COMMAND_RUN"]
        .lazy.compactMap { ProcessInfo.processInfo.environment[$0] }.first
        .flatMap { text in UInt16(text).flatMap { $0 > 0 && String($0) == text ? $0 : nil } }

    mutating func record(requestedAt: UInt64, finishedAt: UInt64, outcome: HostCapture.StreamSilenceWatch.RepairOutcome,
                         image: CVPixelBuffer?, colourMatches: Bool) {
        guard events.count < Self.maximumEvents else {
            omitted += 1
            return
        }
        // Marker value plus one, so 0 means the picture showed no marker of this run.
        let marker = markerRun.flatMap { run in image.flatMap { HostCaptureMarkerTrace.markerPixels(in: $0, runID: run) } }
        events.append([requestedAt, finishedAt, outcome.rawValue, marker.map { UInt64($0) + 1 } ?? 0,
                       UInt64(image.map(CVPixelBufferGetWidth) ?? 0), UInt64(image.map(CVPixelBufferGetHeight) ?? 0),
                       UInt64(image.map(CVPixelBufferGetPixelFormatType) ?? 0), colourMatches ? 1 : 0,
                       UInt64(image.flatMap(HostCaptureMarkerTrace.contentCheck) ?? 0)])
    }

    func publish() {
        let report: [String: Any] = ["version": 3, "omitted": omitted, "events": events]
        guard let bytes = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try bytes.write(to: directory.appendingPathComponent("host-capture-repairs.json"), options: .atomic)
            } catch { /* Optional diagnostics never fail a stream. */ }
        }
    }
}
#endif

// BEGIN HostCaptureMarkerTrace
#if DEBUG
/// Capture study: the guarded scroll fixture's marker value in every picture the capture hands
/// to the Host, read straight from the capture surface, with the picture's presentation time
/// and arrival time; every stream callback with its status; and what a picture showed that
/// the Host dropped as older than one it had accepted. It shows what ScreenCaptureKit delivered
/// and when, before any Host replacement, encoding or network. Numbers only; bounded; written
/// once at stop.
struct HostCaptureMarkerTrace {
    static let maximumRows = 65_536
    static let maximumCallbacks = 262_144
    static let maximumDropped = 4_096
    let runID: UInt16
    private var rows: [[UInt64]] = []
    private var omitted = 0
    private var callbackTimes: [UInt64] = []
    private var callbackStatuses: [UInt8] = []
    private var omittedCallbacks = 0
    private var dropped: [[UInt64]] = []
    private var omittedDropped = 0

    /// `setting` is EIGHTREMOTE_CAPTURE_MARKER_TRACE: the fixture's run number in canonical decimal.
    init?(setting: String?) {
        guard let setting, let run = UInt16(setting), run > 0, String(run) == setting else { return nil }
        runID = run
    }

    /// The marker's value in one two-plane picture. Cells are sampled like the Viewer's response
    /// tracker, without copying the plane.
    static func markerPixels(in image: CVPixelBuffer, runID: UInt16) -> UInt16? {
        guard CVPixelBufferGetPlaneCount(image) == 2,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard stride >= width,
              let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let rect = ScrollResponseMarker.normalizedRect
        let cellWidth = rect.width * Double(width) / Double(ScrollResponseMarker.columns)
        let cellHeight = rect.height * Double(height) / Double(ScrollResponseMarker.rows)
        guard cellWidth >= 8, cellHeight >= 8 else { return nil }
        var values = [UInt8](repeating: 0, count: ScrollResponseMarker.columns * ScrollResponseMarker.rows)
        for row in 0..<ScrollResponseMarker.rows {
            let y = Int(rect.minY * Double(height) + (Double(row) + 0.5) * cellHeight)
            for column in 0..<ScrollResponseMarker.columns {
                let x = Int(rect.minX * Double(width) + (Double(column) + 0.5) * cellWidth)
                guard (1..<(width - 1)).contains(x), (1..<(height - 1)).contains(y) else { return nil }
                let center = y * stride + x
                values[row * ScrollResponseMarker.columns + column] =
                    median(base[center], base[center - 1], base[center + 1], base[center - stride], base[center + stride])
            }
        }
        return ScrollResponseMarker.decode(luma: values, runID: runID)
    }

    /// Median of five, without an allocation: this runs for every cell of every captured picture.
    private static func median(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, _ e: UInt8) -> UInt8 {
        var values = (a, b, c, d, e)
        return withUnsafeMutableBytes(of: &values) { bytes in
            for index in 1..<5 {
                var position = index
                while position > 0, bytes[position - 1] > bytes[position] {
                    bytes.swapAt(position - 1, position)
                    position -= 1
                }
            }
            return bytes[2]
        }
    }

    /// A checksum of every eighth luma row of a two-plane picture, without its row padding. It
    /// tells "the picture changed" from "the same picture again", outside the marker too; a
    /// change that touches none of the checked rows is not seen.
    static func contentCheck(of image: CVPixelBuffer) -> UInt32? {
        guard CVPixelBufferGetPlaneCount(image) == 2,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard width > 0, stride >= width,
              let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var check = crc32(0, nil, 0)
        for y in Swift.stride(from: 0, to: height, by: 8) {
            check = crc32(check, base + y * stride, uInt(width))
        }
        return UInt32(truncatingIfNeeded: check)
    }

    /// One accepted picture: presentation time in microseconds, arrival in nanoseconds, the
    /// marker value plus one (0 when the picture shows no marker of this run), a reserved 0
    /// (builds that could encode a repair picture wrote 1 for one; none ever did), and the
    /// content check.
    mutating func record(image: CVPixelBuffer, timestampUs: UInt64, capturedNs: UInt64) {
        guard rows.count < Self.maximumRows else {
            omitted += 1
            return
        }
        let marker = Self.markerPixels(in: image, runID: runID).map { UInt64($0) + 1 } ?? 0
        rows.append([timestampUs, capturedNs, marker, 0, UInt64(Self.contentCheck(of: image) ?? 0)])
    }

    /// One stream callback of any kind. `status` is ScreenCaptureKit's frame status plus one
    /// (1 complete, 2 idle, 3 blank, 4 suspended, 5 started, 6 stopped), 0 when unreadable.
    mutating func noteCallback(status: UInt8, arrivedNs: UInt64) {
        guard callbackTimes.count < Self.maximumCallbacks else {
            omittedCallbacks += 1
            return
        }
        callbackTimes.append(arrivedNs)
        callbackStatuses.append(status)
    }

    /// A stream picture the Host did not accept because its presentation time was not later
    /// than the last accepted one: presentation time, arrival, marker value plus one, content check.
    mutating func recordDropped(image: CVPixelBuffer, timestampUs: UInt64, capturedNs: UInt64) {
        guard dropped.count < Self.maximumDropped else {
            omittedDropped += 1
            return
        }
        let marker = Self.markerPixels(in: image, runID: runID).map { UInt64($0) + 1 } ?? 0
        dropped.append([timestampUs, capturedNs, marker, UInt64(Self.contentCheck(of: image) ?? 0)])
    }

    func report() -> [String: Any] {
        ["version": 3, "runID": Int(runID), "omitted": omitted, "rows": rows,
         "callbacks": zip(callbackTimes, callbackStatuses).map { [$0, UInt64($1)] }, "omittedCallbacks": omittedCallbacks,
         "dropped": dropped, "omittedDropped": omittedDropped]
    }

    func publish() {
        guard let bytes = try? JSONSerialization.data(withJSONObject: report(), options: [.sortedKeys]) else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try bytes.write(to: directory.appendingPathComponent("host-capture-markers.json"), options: .atomic)
            } catch { /* Optional diagnostics never fail a stream. */ }
        }
    }
}
#endif
// END HostCaptureMarkerTrace

final class HostCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Timing: Encodable {
        private var count = 0
        private var totalMilliseconds = 0.0
        private(set) var maxMilliseconds = 0.0

        var meanMilliseconds: Double? {
            count > 0 ? totalMilliseconds / Double(count) : nil
        }

        mutating func record(from start: UInt64, to finish: UInt64) {
            record(milliseconds: Double(finish - start) / 1_000_000)
        }

        mutating func record(milliseconds: Double) {
            count += 1
            totalMilliseconds += milliseconds
            maxMilliseconds = max(maxMilliseconds, milliseconds)
        }

        private enum CodingKeys: String, CodingKey {
            case count, meanMilliseconds, maxMilliseconds
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(count, forKey: .count)
            try fields.encodeIfPresent(meanMilliseconds, forKey: .meanMilliseconds)
            if count > 0 { try fields.encode(maxMilliseconds, forKey: .maxMilliseconds) }
        }
    }

    struct Replacements: Encodable {
        var creditFull = 0
        var encodeBusy = 0
        var stagedOrSending = 0
        var other = 0
    }

    struct KeyframeSample: Encodable {
        var count = 0
        var bytes = 0
        var peakBytes = 0
        var encode = Timing()
        var captureToSend = Timing()
    }

    struct CaptureDiagnostics: Encodable {
        struct Interarrival: Encodable {
            var count = 0
            var gapsOver25Milliseconds = 0
            var maxMilliseconds = 0.0

            mutating func record(_ milliseconds: Double) {
                count += 1
                if milliseconds > 25 { gapsOver25Milliseconds += 1 }
                maxMilliseconds = max(maxMilliseconds, milliseconds)
            }
        }

        var screenCallbacks = 0
        var missingImage = 0
        var missingMetadata = 0
        var missingStatus = 0
        var complete = 0
        var idle = 0
        var blank = 0
        var suspended = 0
        var started = 0
        var stopped = 0
        var unknownStatus = 0
        var missingDisplayTime = 0
        var futureDisplayTime = 0
        var nonmonotonicDisplayTime = 0
        var invalidPTS = 0
        var nonmonotonicPTS = 0
        var completeArrival = Interarrival()
        var displayTimeArrival = Interarrival()

        mutating func recordCallback(hasImage: Bool, info: [SCStreamFrameInfo: Any]?, status: SCFrameStatus?) {
            screenCallbacks += 1
            if !hasImage { missingImage += 1 }
            guard let info else {
                missingMetadata += 1
                return
            }
            guard info[.status] is Int else {
                missingStatus += 1
                return
            }
            switch status {
            case .complete?: complete += 1
            case .idle?: idle += 1
            case .blank?: blank += 1
            case .suspended?: suspended += 1
            case .started?: started += 1
            case .stopped?: stopped += 1
            default: unknownStatus += 1
            }
        }
    }

    #if DEBUG

    /// Notices when the stream has probably not delivered the last screen update.
    ///
    /// After a change ScreenCaptureKit normally keeps calling back with idle status one or two
    /// display refreshes apart (about 8 or 17 ms on a 120 Hz panel) for seconds. On macOS 15 an
    /// update is sometimes delivered only together with the next change; when it was the last
    /// one before a still period, almost no callback of any kind follows the last frame (none
    /// or one idle callback in the cases recorded on 22-23 Nov 2026).
    ///
    /// The watch allows one repair per such silence, and only where silence means something:
    /// after this stream has shown a full idle tail at least once (four idle callbacks, each
    /// within half the silence threshold of the callback before it), and not in its first seconds.
    /// Repairs keep a minimum spacing that doubles while no healthy tail comes in between, and a
    /// ceiling per minute. Two repairs in a row that the system does not answer switch the watch
    /// off for the stream. A repair that a bound refuses is dropped, never queued.
    ///
    /// A repair is a request for a one-shot capture of the same display. Its picture is never
    /// shown or encoded: in every case recorded the request itself made the stream deliver the
    /// update. Debug builds only.
    struct StreamSilenceWatch {
        /// Idle callbacks after a frame that show a live stream settling normally.
        static let settledIdleCallbacks = 4
        static let minimumSpacingNs: UInt64 = 200_000_000
        static let maximumPerMinute = 20
        /// A frame this soon after the stream's first frame starts no episode: callbacks ran late
        /// only in the first two seconds of recorded streams.
        static let startupGraceNs: UInt64 = 3_000_000_000
        static let failuresThatSwitchOff = 2
        private static let minuteNs: UInt64 = 60_000_000_000
        /// Floor for the idle period the threshold is built from. Idle callbacks themselves
        /// come about 8 or 17 ms apart, so the threshold spans four to seven of them.
        private static let shortestIdlePeriodNs: UInt64 = 12_500_000
        private static let maximumSpacingDoublings = 8

        /// Silence after the last callback that makes a repair due: four times the capture
        /// interval, but at least 4 x 12.5 ms, plus 10 ms (60 ms at 120 and 144 fps, 76 ms at 60 fps).
        let silenceNs: UInt64
        private(set) var isSwitchedOff = false

        private var firstFrameNs: UInt64?
        private var sawIdleTail = false
        private var lastCallbackNs: UInt64 = 0
        private var idleSinceFrame = 0
        private var armed = false
        private var repairs: [UInt64] = []
        private var repairsSinceIdleTail = 0
        private var failedRepairs = 0

        init(captureIntervalNs: UInt64) {
            let idlePeriod = min(max(captureIntervalNs, Self.shortestIdlePeriodNs), 1_000_000_000)
            silenceNs = 4 * idlePeriod + 10_000_000
        }

        /// The stream delivered a frame with new content.
        mutating func streamFrame(at now: UInt64) {
            let first = firstFrameNs ?? now
            firstFrameNs = first
            lastCallbackNs = now
            idleSinceFrame = 0
            armed = now >= first && now - first >= Self.startupGraceNs
        }

        /// The stream delivered an idle callback: it is alive and the screen has not changed.
        /// Only callbacks at the stream's own cadence make a tail; a late one starts the count again.
        mutating func streamIdle(at now: UInt64) {
            guard firstFrameNs != nil, idleSinceFrame < Self.settledIdleCallbacks else { return }
            let inCadence = now >= lastCallbackNs && now - lastCallbackNs <= silenceNs / 2
            lastCallbackNs = max(lastCallbackNs, now)
            idleSinceFrame = inCadence ? idleSinceFrame + 1 : 0
            guard idleSinceFrame == Self.settledIdleCallbacks else { return }
            sawIdleTail = true
            repairsSinceIdleTail = 0
            armed = false
        }

        /// When `repairDue` should next be asked, or nil while nothing is being watched.
        func nextCheck() -> UInt64? {
            armed && sawIdleTail && !isSwitchedOff ? lastCallbackNs + silenceNs : nil
        }

        /// True at most once per silence, when it has lasted long enough and the bounds allow a repair.
        mutating func repairDue(at now: UInt64) -> Bool {
            guard armed, sawIdleTail, !isSwitchedOff,
                  now >= lastCallbackNs, now - lastCallbackNs >= silenceNs else { return false }
            armed = false
            repairs.removeAll { now >= $0 && now - $0 >= Self.minuteNs }
            let doublings = min(max(repairsSinceIdleTail, 1) - 1, Self.maximumSpacingDoublings)
            let spacing = Self.minimumSpacingNs << UInt64(doublings)
            if let last = repairs.last, now < last || now - last < spacing { return false }
            guard repairs.count < Self.maximumPerMinute else { return false }
            repairs.append(now)
            repairsSinceIdleTail += 1
            return true
        }

        /// How a repair request ended. The numbers are the ones written to the Debug repair log.
        enum RepairOutcome: UInt64 {
            /// A picture came back and the stream had still delivered nothing shown at or after the request.
            case streamStillSilent = 1
            /// The system returned no picture.
            case failed
            /// The stream delivered a frame shown at or after the request before the picture came back.
            case superseded
            /// The picture was not in the stream's size or colour format.
            case rejected
            /// Watch-only mode: the decision was logged and no capture was requested.
            case watchedOnly
            /// The system had not answered when the capture stopped.
            case unanswered

            /// The system answered the request with a picture.
            var systemAnswered: Bool { self == .streamStillSilent || self == .superseded || self == .rejected }
        }

        /// Judges the answer to a repair request. The stream stamps its frames with the time the
        /// screen showed them, on the clock the request was timed with. The picture itself is
        /// never used: this only says whether the stream delivered after being asked.
        static func repairOutcome(hasPicture: Bool, pictureMatchesStream: Bool, requestedAtNs: UInt64,
                                  newestStreamTimestampUs: UInt64?) -> RepairOutcome {
            guard hasPicture else { return .failed }
            guard pictureMatchesStream else { return .rejected }
            if let newestStreamTimestampUs, newestStreamTimestampUs >= requestedAtNs / 1_000 { return .superseded }
            return .streamStillSilent
        }

        /// How a granted repair ended. A request the system answered with no picture counts as failed.
        mutating func repairFinished(succeeded: Bool) {
            failedRepairs = succeeded ? 0 : failedRepairs + 1
            guard failedRepairs >= Self.failuresThatSwitchOff else { return }
            isSwitchedOff = true
            armed = false
        }

        /// Stop, failure, or a blank or suspended stream: nothing is watched until the next
        /// stream frame, and the startup grace runs again from it.
        mutating func reset() {
            armed = false
            idleSinceFrame = 0
            firstFrameNs = nil
        }
    }

    #endif

    struct Metrics: Encodable {
        let elapsedSeconds: Double
        let sampleSeconds: Double
        let width: Int
        let height: Int
        let configuredCaptureIntervalSeconds: Double
        let encoderFPSHint: Int
        let encoderRealTime: Int
        let maximumKeyFrameIntervalSeconds: Int
        let targetBitrate: Int
        let codec: VideoCodec
        let capturedFrames: Int
        let captureDiagnostics: CaptureDiagnostics?
        let locallySentFrames: Int
        let locallySentBytes: Int
        let replacements: Replacements
        let keyframes: KeyframeSample
        let captureFPS: Double
        let captureToEncode: Timing
        let captureToSend: Timing
        let windowServerToCallback: Timing
        let encodeCallbackToQueue: Timing
        let sentFPS: Double
        let sentMegabitsPerSecond: Double
        let meanEncodeMilliseconds: Double?
        let meanLocalSendMilliseconds: Double?
        let maximumLocalSendMilliseconds: Double?
        let encoderDepth: Int
        let peakPendingEncodes: Int
        let maximumVideoCredits: Int
        let outstandingVideoFrames: Int?
        let meanDecodedACKMilliseconds: Double?
        let maxDecodedACKMilliseconds: Double?
        let oldestOutstandingAtSampleEndMs: Double?
        let decodedACKValidation: Timing
        let rawReplacements: Int
        let totalSentFrames: UInt64
        var busySkips: Int { rawReplacements }
    }

    private enum FailureStage: Int {
        case streamStopped = 1, pixelDimensions, colorFormat, encodeSubmission, encodeCallback
        case encodedOutput, payloadLength, blockCopy, parameterSetQuery, parameterSetRead, serialization, syncMetadata
        case encodeStalled

        var message: String {
            switch self {
            case .streamStopped: return "ScreenCaptureKit stopped display capture."
            case .pixelDimensions: return "The captured frame size changed."
            case .colorFormat: return "Screen capture did not provide Rec. 709 SDR video."
            case .encodeSubmission: return "The video encoder rejected a display frame."
            case .encodeCallback: return "The video encoder reported an error."
            case .encodedOutput: return "The video encoder returned an incomplete frame."
            case .payloadLength: return "The encoded frame size is outside the supported range."
            case .blockCopy: return "Could not read the encoded video data."
            case .parameterSetQuery, .parameterSetRead: return "Could not read the video stream format."
            case .serialization: return "Could not package a video frame for delivery."
            case .syncMetadata: return "The video encoder returned invalid sync metadata."
            case .encodeStalled: return "The video encoder stopped responding. Sharing stopped and remote input was released."
            }
        }
    }

    private struct FailureDetails: Encodable {
        var osStatus: Int32?
        var errorDomainCode: Int?
        var errorCode: Int?
        var actualWidth: Int?
        var actualHeight: Int?
        var pixelFormat: OSType?
        var encodeFlags: UInt32?
        var outputPresence: Int?
        var valueLength: Int?
        var nalLength: Int32?
        var parameterSetCount: Int?
        var parameterSetIndex: Int?
        var keyframe: Int?
        var stalledMilliseconds: Int?

        static func stream(_ error: Error) -> Self {
            let error = error as NSError
            let domainCode: Int
            switch error.domain {
            case SCStreamErrorDomain: domainCode = 1
            case NSOSStatusErrorDomain: domainCode = 2
            case NSPOSIXErrorDomain: domainCode = 3
            case NSCocoaErrorDomain: domainCode = 4
            case NSMachErrorDomain: domainCode = 5
            default: domainCode = 0
            }
            return Self(errorDomainCode: domainCode, errorCode: error.code)
        }
    }

    #if DEBUG
    private var liveMediaAdmission = false
    private let liveDecodedCreditLimit = 4
    private var liveUnacknowledgedTimestamps: [UInt64]?
    private var sendingLiveCreditKeyframe = false

    /// Call before start for the separate loss-recovering media transport.
    func enableLiveMediaAdmission(decodedCredits: Bool = false) {
        queue.async {
            self.liveMediaAdmission = true
            if decodedCredits { self.liveUnacknowledgedTimestamps = [] }
        }
    }

    /// The media endpoint has validated the epoch and cumulative ordinal.
    func acknowledgeLiveDependent(through timestamp: UInt64) {
        queue.async {
            guard !self.stopped, !self.failed,
                  let index = self.liveUnacknowledgedTimestamps?.firstIndex(of: timestamp) else { return }
            self.liveUnacknowledgedTimestamps?.removeFirst(index + 1)
            self.schedulePump()
        }
    }

    private struct FailureReport: Encodable {
        let version = 1
        let stage: Int
        let elapsedSeconds: Double
        let uptimeNanoseconds: UInt64
        let configuredWidth: Int
        let configuredHeight: Int
        let details: FailureDetails
    }

    private static let writesFailureReport = ProcessInfo.processInfo.environment["EIGHTREMOTE_HOST_DIAGNOSTICS"] == "1"
    private static let failureLogger = Logger(subsystem: "com.eightremote.host", category: "capture-diagnostic")
    private static let failureReportQueue = DispatchQueue(label: "8Remote.host.capture-failure", qos: .utility)

    private static func writeFailureReport(_ report: FailureReport) {
        failureReportQueue.async {
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent("host-failure.json")
                try JSONEncoder().encode(report).write(to: file, options: .atomic)
            } catch {
                // Diagnostics must not affect fail-closed capture shutdown.
            }
        }
    }
    #endif

    private enum FeedbackState {
        case legacy, draining, accepting, active
    }

    private struct RawFrame {
        let image: CVPixelBuffer
        let presentationTime: CMTime
        let duration: CMTime
        let timestamp: UInt64
        let capturedAt: UInt64
    }

    private struct EncodedFrame {
        let packet: VideoPacket
        let capturedAt: UInt64
        let encodeMilliseconds: Double
    }

    let width: Int
    let height: Int
    private let filter: SCContentFilter
    private let displayID: CGDirectDisplayID
    private let displayRefreshHz: Double
    private var bitrate: Int
    private let frameRate: HostFrameRate

    private static func configuredEncoderDepth(quality: HostStreamQuality, frameRate: HostFrameRate) -> Int {
        #if DEBUG
        if quality == .native,
           let requested = ProcessInfo.processInfo.environment["EIGHTREMOTE_ENCODE_DEPTH"],
           ["1", "2", "3", "4", "5", "6"].contains(requested), let depth = Int(requested) {
            return depth
        }
        #endif
        return frameRate.encoderDepth
    }

    private static func configuredCreditWindow(quality: HostStreamQuality, frameRate: HostFrameRate) -> VideoCreditWindow {
        #if DEBUG
        if quality == .native,
           let requested = ProcessInfo.processInfo.environment["EIGHTREMOTE_NATIVE_CREDITS"],
           ["2", "3", "4", "5", "6"].contains(requested), let capacity = Int(requested) {
            return VideoCreditWindow(nativePipelineCapacity: capacity)
        }
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_VIDEO_CREDITS"] {
        case "2": return VideoCreditWindow(maximumCount: 2)
        case "3": return VideoCreditWindow(maximumCount: 3)
        default: break
        }
        #endif
        return VideoCreditWindow(nativePipelineCapacity: frameRate.videoCredits)
    }

    private static let machMillisecondsPerTick: Double? = {
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else { return nil }
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000
    }()

    private let queue = DispatchQueue(label: "8Remote.capture", qos: .userInteractive)
    private let udpSendQueue = DispatchQueue(label: "8Remote.udp-send", qos: .userInteractive)
    private let sendVideo: (Data, @escaping (Int?) -> Void) -> Void
    private let acceptVideoFeedback: (@escaping (Bool) -> Void) -> Void
    private let onTransportFailure: (String) -> Void
    private let onFirstFrame: () -> Void
    private let onFailure: (String) -> Void
    private let onMetrics: (Metrics) -> Void
    var onControlStatus: ((Data) -> Void)?
    var onUDPInput: ((Data, InputMessage) -> Void)?
    private var stream: SCStream?
    private static let latencyLogger = Logger(subsystem: "com.eightremote.host", category: "capture-latency")
    private let quality: HostStreamQuality
    private let testsNative300FPS: Bool
    private var lowerLatency: Bool
    private var pendingLatencyEncoder: (realTime: Bool, interval: Int)?
    private var encoderRealTime: Bool
    private var keyframeIntervalSeconds: Int
    private var activeCodec: VideoCodec
    private var pendingCodec: VideoCodec?
    var onCodecChanged: ((VideoCodec) -> Void)?
    private var encoder: VTCompressionSession?
    private var capturePhaseGate: MacCapturePhaseGate
    private let vsyncPLL: VSyncPLL
    private var highRateVSyncCaptureApplied = false
    private var udpConfig: (secret: Data, expectedPeer: UDPPeerAddress, preferredPort: UInt16)?
    private var udpRequested = false
    private var udpV2Caps: UInt16 = 0
    private var udpInputRequested = false
    private var hostTelemetryEnabled = false
    private var remoteControlActive = false
    private var udpSender: UDPMediaHostSender?
    private var udpReady = false
    private var udpEnabled = false
    private var udpLossTolerant = false
    private var udpPeerPort: UInt16 = 0
    private var udpGopID: UInt32 = 0
    private var udpPIndex: UInt32 = 0
    private var udpLastKeyframeTs: UInt64 = 0
    private var udpLastKeyframeWasUDP = false
    private var udpLastKeyframeAcked = false
    private var udpPendingTCPKeyframeTs: UInt64 = 0
    private var udpTCPKeyframeDrainDeadlineNs: UInt64 = 0
    private var udpTCPDrainWork: DispatchWorkItem?
    private var firstKeyframeSent = false
    private var needRecoveryIDR = false
    private var recoverySkipped = 0
    private var lastSentTimestamp: UInt64 = 0
    private var clearedAckTimestamp: UInt64 = 0
    private var lastAckedTimestamp: UInt64 = 0
    /// Since when the device has answered nothing that was sent over UDP, and the timer that notices it.
    private var udpUnansweredSinceNs: UInt64 = 0
    private var udpStallTimer: DispatchSourceTimer?
    /// When the device was last heard over UDP, and since when without a break.
    private var udpHeardNs: UInt64 = 0
    private var udpHeardSinceNs: UInt64 = 0
    /// Far above a normal answer (10–130 ms), and the same as the Windows Host.
    private static let udpStallMilliseconds = 400.0
    /// For a device that is not heard, and for a TCP keyframe: TCP repeats it, and a second one would only wait behind it.
    private static let udpLongStallMilliseconds = 3_000.0
    private static let udpUnansweredLimitNanoseconds: UInt64 = 9_000_000_000
    /// When a picture of more than one block last went over UDP, and until when such pictures go over TCP because one
    /// did not arrive.
    private var udpLargePictureSentNs: UInt64 = 0
    private var udpLargePicturesOverTCPUntilNs: UInt64 = 0
    private var telemetrySeq: UInt32 = 0
    private var winEncMaxMs = 0.0
    private var winCreditWaitMaxMs = 0.0
    private var winHostGapMaxMs = 0.0
    private var winLastSendAtNs: UInt64 = 0
    private var winIDRSent: UInt32 = 0
    private var winIDRSkip: UInt32 = 0
    private var winUDPPkts: UInt32 = 0
    private var winUDPMaxDg: UInt32 = 0
    private var winMaxFrameBytes: UInt32 = 0
    private var lastAckRttMs = 0.0
    private var creditWaitStartedNs: UInt64 = 0
    #if DEBUG
    private let syntheticVideo: Bool
    private let burstLimitBytes: Int?
    private let prioritizesEncoderSpeed: Bool
    private var syntheticSource: HostSyntheticNV12Source?
    private var syntheticTimer: DispatchSourceTimer?
    private var syntheticOrigin: UInt64 = 0
    private var nextSyntheticSlot: UInt64 = 0
    private var syntheticMissedSlots = 0
    private var syntheticPoolMisses = 0
    #endif
    private var metricsTimer: DispatchSourceTimer?
    private var adaptivePolicy: HostAdaptiveBitratePolicy?
    #if DEBUG
    private var fastRecovery: HostTCPFastRecoveryPolicy?
    private var fastRecoveryTrace: HostTCPFastRecoveryTrace?
    private var fastRecoveryTimer: DispatchSourceTimer?
    private var pendingFastRecoveryBitrate: Int?
    private var fastRecoveryFirstSubmission = false
    #endif
    private var adaptiveTimer: DispatchSourceTimer?
    private var adaptiveEvaluationStart: UInt64?
    private var adaptiveACKCount = 0
    private var adaptiveMaximumACKMs = 0.0
    private var adaptiveCreditReplacements = 0
    private var pendingAdaptiveBitrate: Int?
    private var metricsStart = DispatchTime.now()
    private var captureStart = DispatchTime.now()
    private var capturedFrames = 0
    private var captureDiagnostics: CaptureDiagnostics? = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_HOST_DIAGNOSTICS"] == "1" {
            return CaptureDiagnostics()
        }
        #endif
        return nil
    }()
    private var previousCompleteArrivalNs: UInt64?
    private var previousDisplayTimeTicks: UInt64?
    private var captureToEncode = Timing()
    private var captureToSend = Timing()
    private var windowServerToCallback = Timing()
    private var encodeCallbackToQueue = Timing()
    private var busySkips = 0
    private var replacements = Replacements()
    private var keyframes = KeyframeSample()
    private var sentFrames = 0
    private var sentBytes = 0
    private var encodedSamples = 0
    private var encodeMilliseconds = 0.0
    private var localSendTiming = Timing()
    private var totalSentFrames: UInt64 = 0
    #if DEBUG
    private let frameTrace: HostFrameTrace? = ProcessInfo.processInfo.environment["EIGHTREMOTE_HOST_FRAME_TRACE"] == "1" ? HostFrameTrace() : nil
    #endif
    private var stopped = false
    #if DEBUG
    private var reportedAbsentSyncAttachments = false
    #endif
    private var verifiedRec709 = false
    private var feedbackState = FeedbackState.legacy
    private let initialCreditWindow: VideoCreditWindow
    private var creditWindow: VideoCreditWindow
    private var decodedACKRoundTrip = Timing()
    private var decodedACKValidation = Timing()
    private var failed = false
    private var pumpScheduled = false
    private let encoderDepth: Int
    private var invalidatingEncodes = false
    private var peakPendingEncodes = 0
    private var pendingEncodes: [UInt64] = []
    private var encoderProgress = EncoderProgressWatch()
    private var completedEncodes: [UInt64: () -> Void] = [:]
    private var encodingTimestamp: UInt64? { pendingEncodes.first }
    private var sendingTimestamp: UInt64?
    private var sendingKeyframe = false
    private var udpLastKeyframeSentNs: UInt64 = 0
    private var encodedFrames: [EncodedFrame] = []
    private var encodedFrame: EncodedFrame? { encodedFrames.first }
    private var newestRawFrame: RawFrame?
    /// The picture last given to the encoder. A still screen delivers no new one to make a wanted keyframe from.
    private var lastRawFrame: RawFrame?
    private var lastTimestamp: UInt64?
    private var forceKeyframe = true
    private let displayBounds: CGRect
    private var activeConfiguration: SCStreamConfiguration?
    private var localCursorEnabled = false
    private let cursorLock = NSLock()
    private var lastRemotePointerNs: UInt64 = 0
    @MainActor private var cursorTimer: DispatchSourceTimer?
    @MainActor private var lastCursorReport: (x: Int, y: Int, kind: LocalCursorKind, visible: Bool)?
    @MainActor private var lastCursorShapeKey: (hotSpot: NSPoint, size: NSSize, kind: LocalCursorKind, checkedNs: UInt64)?
    var onCursorUpdate: ((LocalCursorControl) -> Void)?
    #if DEBUG
    /// The stream silence watch and its repair (see StreamSilenceWatch) are under test and exist
    /// in Debug builds only. EIGHTREMOTE_CAPTURE_REPAIR=1 asks for repair captures;
    /// EIGHTREMOTE_CAPTURE_REPAIR=watch only logs when one would have been asked for.
    private enum RepairMode { case off, watchOnly, repair }
    private let repairMode: RepairMode = {
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_CAPTURE_REPAIR"] {
        case "1": return .repair
        case "watch": return .watchOnly
        default: return .off
        }
    }()
    private var streamConfiguration: SCStreamConfiguration?
    private var silenceWatch = StreamSilenceWatch(captureIntervalNs: 0)
    private var silenceTimer: DispatchSourceTimer?
    private var repairInFlight = false
    private var repairRequestedNs: UInt64 = 0
    private var repairLog = HostCaptureRepairLog()
    private var markerTrace = HostCaptureMarkerTrace(setting: ProcessInfo.processInfo.environment["EIGHTREMOTE_CAPTURE_MARKER_TRACE"])
    #endif
    #if DEBUG
    private var qualityProbe: HostQualityProbe?
    #endif
    #if DEBUG
    let defersPeriodicKeyframes: Bool
    private var scrollKeyframeDeferral = HostVideoEncoder.ScrollKeyframeDeferral()

    func noteRemoteScrollPosted(at time: UInt64) {
        guard defersPeriodicKeyframes else { return }
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.scrollKeyframeDeferral.scrollPosted(at: time)
        }
    }
    #endif

    /// Every profile, including Balanced / 60 with Lower latency, uses the same
    /// long periodic backstop; Lower latency formerly lengthened ten seconds to thirty.
    static func keyframeInterval(quality: HostStreamQuality, frameRate: HostFrameRate, lowerLatency: Bool) -> Int {
        HostVideoEncoder.maximumKeyFrameIntervalSeconds(for: frameRate.encoderHint)
    }

    static func usesRealTimeEncoder(quality: HostStreamQuality, frameRate: HostFrameRate,
                                    lowerLatency: Bool, fastNativeEncoder: Bool = false) -> Bool {
        let lowerLatencyBalanced = lowerLatency && quality.isBalanced60(at: frameRate)
        // Native and iPad 1:1 use RealTime=false at every frame rate: on 23 Nov 2026
        // RealTime=false encoded 3024 x 1964 in ~15 ms against 22-30 ms in real-time mode,
        // and the quantizer floor caps excess bits on easy content.
        let nonRealTimeQuality = quality == .native || quality == .panelMatched
        return HostVideoEncoder.effectiveRealTime(preferredRealTime: !lowerLatencyBalanced && !nonRealTimeQuality)
    }

    init?(display: SCDisplay, quality: HostStreamQuality, frameRate: HostFrameRate,
          lowerLatency: Bool = false, adaptive: Bool = false,
          fastNativeEncoder: Bool = false, initialCodec: VideoCodec = .h264,
          tcpTransport: Bool = true, syntheticVideo: Bool = false,
          displayRefreshHz: Double? = nil,
          sendVideo: @escaping (Data, @escaping (Int?) -> Void) -> Void,
          acceptVideoFeedback: @escaping (@escaping (Bool) -> Void) -> Void,
          onTransportFailure: @escaping (String) -> Void,
          onFirstFrame: @escaping () -> Void, onFailure: @escaping (String) -> Void,
          onMetrics: @escaping (Metrics) -> Void) {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        self.filter = filter
        self.displayBounds = CGDisplayBounds(display.displayID)
        self.displayID = display.displayID
        let resolvedRefreshHz: Double
        if let displayRefreshHz, displayRefreshHz.isFinite, displayRefreshHz > 1 {
            resolvedRefreshHz = displayRefreshHz
        } else if let modeHz = CGDisplayCopyDisplayMode(display.displayID)?.refreshRate, modeHz.isFinite, modeHz > 1 {
            resolvedRefreshHz = modeHz
        } else {
            resolvedRefreshHz = 60.0
        }
        self.displayRefreshHz = resolvedRefreshHz
        self.capturePhaseGate = MacCapturePhaseGate(targetFPS: frameRate.encoderHint, displayRefreshHz: resolvedRefreshHz)
        self.vsyncPLL = VSyncPLL(targetFPS: frameRate.encoderHint, enabled: true)
        let settings = quality.settings
        let pixelScale = Double(filter.pointPixelScale)
        let pixelWidth = Double(filter.contentRect.width) * pixelScale
        let pixelHeight = Double(filter.contentRect.height) * pixelScale
        let hasPixelMetrics = pixelScale > 0 && pixelWidth.isFinite && pixelHeight.isFinite
            && pixelWidth >= 2 && pixelHeight >= 2
        let sourceWidth = hasPixelMetrics ? pixelWidth : Double(CGDisplayPixelsWide(display.displayID))
        let sourceHeight = hasPixelMetrics ? pixelHeight : Double(CGDisplayPixelsHigh(display.displayID))
        guard let size = HostVideoGeometry.outputSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                                       maxWidth: settings.maxWidth, maxHeight: settings.maxHeight) else {
            return nil
        }
        #if DEBUG
        // Fixed, opt-in comparison only; do not resize other displays or presets.
        let scrollSizeComparison = ProcessInfo.processInfo.environment["EIGHTREMOTE_NATIVE_SCROLL_SIZE"] == "2464x1600"
            && quality == .native && frameRate == .fps60
            && sourceWidth == 3024 && sourceHeight == 1964
            && size.width == 3024 && size.height == 1964
        // Exact guarded comparison size, never larger than the source: "WIDTHxHEIGHT", even values.
        let trialSize: (Int, Int)? = ProcessInfo.processInfo.environment["EIGHTREMOTE_TRIAL_SIZE"].flatMap { text in
            let parts = text.split(separator: "x", omittingEmptySubsequences: false)
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), "\(w)x\(h)" == text,
                  w % 2 == 0, h % 2 == 0, w >= 640, h >= 400,
                  Double(w) <= sourceWidth, Double(h) <= sourceHeight, !syntheticVideo else { return nil }
            return (w, h)
        }
        width = trialSize?.0 ?? (scrollSizeComparison ? 2464 : size.width)
        height = trialSize?.1 ?? (scrollSizeComparison ? 1600 : size.height)
        #else
        width = size.width
        height = size.height
        #endif
        let presetBitrate = frameRate.bitrate(base: settings.bitrate)
        self.frameRate = frameRate
        self.quality = quality
        self.lowerLatency = lowerLatency
        #if DEBUG
        self.syntheticVideo = syntheticVideo
        let captureEnvironment = ProcessInfo.processInfo.environment
        let testsNativeEncoder = quality == .native && frameRate == .fps144
            && width == 3024 && height == 1964 && !syntheticVideo
        let targetBitrate = captureEnvironment["EIGHTREMOTE_NATIVE_AVERAGE_BITRATE"].flatMap(Int.init)
        // Exact, bounded comparison target for any preset; reported as targetBitrate.
        let trialBitrate = captureEnvironment["EIGHTREMOTE_TRIAL_BITRATE"].flatMap { text in
            Int(text).flatMap { String($0) == text && (2_000_000...64_000_000).contains($0) ? $0 : nil }
        }
        if !syntheticVideo, let trialBitrate {
            bitrate = trialBitrate
        } else if testsNativeEncoder, let targetBitrate, (24_000_000...presetBitrate).contains(targetBitrate) {
            bitrate = targetBitrate
        } else {
            bitrate = presetBitrate
        }
        prioritizesEncoderSpeed = testsNativeEncoder && captureEnvironment["EIGHTREMOTE_NATIVE_SPEED_PRIORITY"] == "1"
        let burstSetting = captureEnvironment["EIGHTREMOTE_NATIVE_BURST_LIMIT_BYTES"].flatMap(Int.init)
        if testsNativeEncoder,
           let burstSetting, (200_000...900_000).contains(burstSetting) {
            burstLimitBytes = burstSetting
        } else {
            burstLimitBytes = nil
        }
        if syntheticVideo { captureDiagnostics = nil }
        testsNative300FPS = !syntheticVideo && quality == .native && frameRate == .fps144
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_CAPTURE_FPS"] == "300"
        let fastFlag = ProcessInfo.processInfo.environment["EIGHTREMOTE_TCP_FAST_RECOVERY"]
        if tcpTransport, frameRate == .fps60, quality == .balanced || quality == .native,
           fastFlag == "0" || fastFlag == "1" {
            fastRecovery = HostTCPFastRecoveryPolicy(baseline: bitrate)
            fastRecoveryTrace = HostTCPFastRecoveryTrace(enabled: fastFlag == "1")
        }
        #else
        bitrate = presetBitrate
        testsNative300FPS = false
        #endif
        if adaptive {
            adaptivePolicy = HostAdaptiveBitratePolicy(initialBitrate: bitrate)
        }
        activeCodec = initialCodec
        encoderDepth = Self.configuredEncoderDepth(quality: quality, frameRate: frameRate)
        encoderRealTime = Self.usesRealTimeEncoder(quality: quality, frameRate: frameRate,
                                                  lowerLatency: lowerLatency,
                                                  fastNativeEncoder: fastNativeEncoder)
        keyframeIntervalSeconds = Self.keyframeInterval(quality: quality, frameRate: frameRate, lowerLatency: lowerLatency)
        #if DEBUG
        // Keep independent keyframe comparisons and synthetic workloads isolated.
        // This archived experiment restores its ten-second request with the
        // twelve-second encoder fallback in place of the ordinary backstop.
        defersPeriodicKeyframes = quality == .native && !syntheticVideo
            && keyframeIntervalSeconds == HostVideoEncoder.backstopKeyFrameIntervalSeconds
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_KEYFRAME_SECONDS"] == nil
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_KEYFRAME_DEFERRAL"] == "1"
        if defersPeriodicKeyframes {
            keyframeIntervalSeconds = HostVideoEncoder.ScrollKeyframeDeferral.maximumIntervalSeconds
        }
        #endif
        let selectedCreditWindow = Self.configuredCreditWindow(quality: quality, frameRate: frameRate)
        initialCreditWindow = selectedCreditWindow
        creditWindow = selectedCreditWindow
        self.sendVideo = sendVideo
        self.acceptVideoFeedback = acceptVideoFeedback
        self.onTransportFailure = onTransportFailure
        self.onFirstFrame = onFirstFrame
        self.onFailure = onFailure
        self.onMetrics = onMetrics
        #if DEBUG
        if !syntheticVideo, captureEnvironment["EIGHTREMOTE_QUALITY_PROBE"] == "1",
           let text = captureEnvironment["EIGHTREMOTE_SCROLL_COMMAND_RUN"], let run = UInt16(text), run > 0,
           String(run) == text {
            qualityProbe = HostQualityProbe(runID: run, width: width, height: height)
        }
        #endif
    }

    private var encoderInputRate: Int {
        #if DEBUG
        if syntheticVideo { return 240 }
        #endif
        return testsNative300FPS ? 300 : frameRate.encoderHint
    }

    private var captureInterval: CMTime {
        #if DEBUG
        if syntheticVideo { return CMTime(value: 1, timescale: 240) }
        if testsNative300FPS { return CMTime(value: 1, timescale: 300) }
        // Isolate ScreenCaptureKit cadence from the encoder hint, timing, and bitrate.
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_CAPTURE_FPS"] {
        case "61": return CMTime(value: 1, timescale: 61)
        case "65": return CMTime(value: 1, timescale: 65)
        case "120": return CMTime(value: 1, timescale: 120)
        default: break
        }
        #endif
        return frameRate.captureInterval
    }

    @MainActor
    func start() async throws {
        #if DEBUG
        if syntheticVideo {
            try queue.sync {
                guard !stopped else { throw CancellationError() }
                syntheticSource = try HostSyntheticNV12Source(width: width, height: height)
                try prepareEncoder()
                startMetrics()
                startSyntheticVideo()
            }
            return
        }
        #endif
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.preservesAspectRatio = false
        configuration.captureDynamicRange = .SDR
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.itur_709
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.minimumFrameInterval = captureInterval
        // Keep room for the newest raw surface and ScreenCaptureKit delivery.
        var queueDepth = max(4, encoderDepth + 2)
        #if DEBUG
        // Capture-stall study only: the system's default pool of eight surfaces.
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_CAPTURE_QUEUE_DEPTH"] == "8" { queueDepth = 8 }
        #endif
        configuration.queueDepth = queueDepth
        configuration.showsCursor = !queue.sync(execute: { localCursorEnabled })
        let candidate = SCStream(filter: filter, configuration: configuration, delegate: self)
        try queue.sync {
            guard !stopped else { throw CancellationError() }
            try prepareEncoder()
            try candidate.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            stream = candidate
            activeConfiguration = configuration
            #if DEBUG
            streamConfiguration = configuration
            silenceWatch = StreamSilenceWatch(captureIntervalNs: UInt64(max(0, min(1, captureInterval.seconds)) * 1_000_000_000))
            #endif
            startMetrics()
        }
        try await candidate.startCapture()
        if queue.sync(execute: { stopped }) {
            try? await candidate.stopCapture()
            throw CancellationError()
        }
        if queue.sync(execute: { localCursorEnabled && !stopped && !failed }) {
            let callback = queue.sync { onCursorUpdate }
            callback?(.accepted)
            startLocalCursorObserver()
        }
    }

    func noteRemotePointerEvent() {
        cursorLock.withLock { lastRemotePointerNs = DispatchTime.now().uptimeNanoseconds }
    }

    @MainActor
    func enableLocalCursor() {
        let existing: (SCStream, SCStreamConfiguration)? = queue.sync {
            guard !stopped, !failed else { return nil }
            localCursorEnabled = true
            guard let stream, let config = activeConfiguration else { return nil }
            config.showsCursor = false
            return (stream, config)
        }
        guard let (stream, config) = existing else { return }
        Task { @MainActor [weak self] in
            try? await stream.updateConfiguration(config)
            guard let self else { return }
            let callback = self.queue.sync { (!self.stopped && !self.failed) ? self.onCursorUpdate : nil }
            guard let callback else { return }
            callback(.accepted)
            self.startLocalCursorObserver()
        }
    }

    @MainActor
    private static let cursorImageTable: [(Data, LocalCursorKind)] = [
        (NSCursor.arrow, .arrow),
        (NSCursor.iBeam, .iBeam),
        (NSCursor.pointingHand, .pointingHand),
        (NSCursor.openHand, .openHand),
        (NSCursor.closedHand, .closedHand),
        (NSCursor.crosshair, .crosshair),
        (NSCursor.resizeLeftRight, .resizeEW),
        (NSCursor.resizeUpDown, .resizeNS),
    ].compactMap { cursor, kind in
        cursor.image.tiffRepresentation.map { ($0, kind) }
    }

    @MainActor
    private func startLocalCursorObserver() {
        guard cursorTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(66))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.pollLocalCursor() }
        }
        cursorTimer = timer
        timer.resume()
    }

    @MainActor
    private func pollLocalCursor() {
        let callback = queue.sync { (!stopped && !failed) ? onCursorUpdate : nil }
        guard let callback, displayBounds.width > 0, displayBounds.height > 0 else { return }
        let location = NSEvent.mouseLocation
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let cgPoint = CGPoint(x: location.x, y: primaryHeight - location.y)
        let rawNX = (cgPoint.x - displayBounds.minX) / displayBounds.width
        let rawNY = (cgPoint.y - displayBounds.minY) / displayBounds.height
        let visible = (0.0...1.0).contains(rawNX) && (0.0...1.0).contains(rawNY)
        let nx = min(1.0, max(0.0, rawNX))
        let ny = min(1.0, max(0.0, rawNY))
        let qx = Int((nx * Double(width)).rounded())
        let qy = Int((ny * Double(height)).rounded())

        let now = DispatchTime.now().uptimeNanoseconds
        let kind: LocalCursorKind
        if let current = NSCursor.currentSystem {
            let hotSpot = current.hotSpot
            let size = current.image.size
            if let cached = lastCursorShapeKey,
               cached.hotSpot == hotSpot, cached.size == size,
               now >= cached.checkedNs, now - cached.checkedNs < 250_000_000 {
                kind = cached.kind
            } else {
                let resolved: LocalCursorKind
                if let currentTiff = current.image.tiffRepresentation,
                   let matched = Self.cursorImageTable.first(where: { $0.0 == currentTiff })?.1 {
                    resolved = matched
                } else {
                    resolved = .arrow
                }
                lastCursorShapeKey = (hotSpot, size, resolved, now)
                kind = resolved
            }
        } else {
            lastCursorShapeKey = nil
            kind = .arrow
        }

        let lastRemote = cursorLock.withLock { lastRemotePointerNs }
        let movedByMac = lastCursorReport.map { abs(qx - $0.x) > 2 || abs(qy - $0.y) > 2 } ?? true
        let changedMeta = lastCursorReport.map { $0.kind != kind || $0.visible != visible } ?? true
        guard lastCursorReport == nil || changedMeta || (movedByMac && now > lastRemote && now - lastRemote > 150_000_000) else { return }
        lastCursorReport = (qx, qy, kind, visible)
        callback(.state(x: Float(nx), y: Float(ny), kind: kind, visible: visible))
    }

    private func prepareEncoder() throws {
        #if DEBUG
        let limit = burstLimitBytes
        let preferSpeed = prioritizesEncoderSpeed
        #else
        let limit: Int? = nil
        let preferSpeed = false
        #endif
        do {
            encoder = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: bitrate,
                                                     frameRate: encoderInputRate, codec: activeCodec,
                                                     signalRec709: true, realTime: encoderRealTime,
                                                     keyframeIntervalSeconds: keyframeIntervalSeconds,
                                                     burstLimitBytes: limit, prioritizeSpeed: preferSpeed)
        } catch where activeCodec == .hevc {
            Self.latencyLogger.error("hevcPrepareFailed=1 fallbackCodec=h264")
            activeCodec = .h264
            encoder = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: bitrate,
                                                     frameRate: encoderInputRate, codec: .h264,
                                                     signalRec709: true, realTime: encoderRealTime,
                                                     keyframeIntervalSeconds: keyframeIntervalSeconds,
                                                     burstLimitBytes: limit, prioritizeSpeed: preferSpeed)
        }
        if activeCodec == .hevc {
            onCodecChanged?(.hevc)
        }
        if let encoder {
            Self.latencyLogger.notice("minimumFrameQP=\(HostVideoEncoder.appliedMinimumFrameQP(encoder) ?? 0) codec=\(self.activeCodec.label)")
        }
        #if DEBUG
        if let limit { Self.latencyLogger.notice("nativeBurstLimitVerified=\(limit)") }
        if preferSpeed { Self.latencyLogger.notice("nativeEncoderSpeedPriorityVerified=1") }
        #endif
    }

    #if DEBUG
    private func startSyntheticVideo() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        syntheticOrigin = DispatchTime.now().uptimeNanoseconds
        syntheticTimer = timer
        timer.setEventHandler { [weak self] in self?.generateSyntheticFrame() }
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: syntheticOrigin), leeway: .microseconds(100))
        timer.resume()
    }

    private func generateSyntheticFrame() {
        guard !stopped, !failed, let source = syntheticSource, let timer = syntheticTimer else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now - syntheticOrigin
        let slot = elapsed / 1_000_000_000 * 240 + elapsed % 1_000_000_000 * 240 / 1_000_000_000
        let next = slot + 1
        let deadline = syntheticOrigin + next / 240 * 1_000_000_000
            + ((next % 240) * 1_000_000_000 + 239) / 240
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .microseconds(100))
        guard slot >= nextSyntheticSlot else { return }
        syntheticMissedSlots += Int(slot - nextSyntheticSlot)
        nextSyntheticSlot = next
        do {
            guard let image = try source.frame(ordinal: slot) else {
                syntheticPoolMisses += 1
                return
            }
            capturedFrames += 1
            acceptRawFrame(image, pts: CMTime(value: Int64(slot), timescale: 240),
                           duration: CMTime(value: 1, timescale: 240), capturedAt: now)
        } catch {
            failCapture(.streamStopped, message: "Synthetic 240 fps source could not generate a frame")
        }
    }
    #endif

    func stop() {
        queue.async {
            #if DEBUG
            self.syntheticTimer?.cancel()
            if self.syntheticTimer != nil {
                Self.latencyLogger.notice("synthetic240 missedSlots=\(self.syntheticMissedSlots) poolMisses=\(self.syntheticPoolMisses)")
            }
            self.syntheticTimer = nil
            self.syntheticSource = nil
            self.frameTrace?.publish(at: DispatchTime.now().uptimeNanoseconds, stopped: true)
            #endif
            #if DEBUG
            self.fastRecoveryTrace?.publish(stopped: true)
            self.fastRecoveryTimer?.cancel()
            self.fastRecoveryTimer = nil
            #endif
            #if DEBUG
            self.qualityProbe?.finish()
            self.qualityProbe = nil
            #endif
            self.stopped = true
            self.onCursorUpdate = nil
            self.onCodecChanged = nil
            self.onControlStatus = nil
            self.onUDPInput = nil
            self.udpSender?.close()
            self.udpSender = nil
            self.udpConfig = nil
            self.udpRequested = false
            self.udpReady = false
            self.udpEnabled = false
            self.udpLossTolerant = false
            self.udpLastKeyframeSentNs = 0
            self.lastAckedTimestamp = 0
            self.udpUnansweredSinceNs = 0
            self.clearUDPKeyFrameDrainLocked()
            self.highRateVSyncCaptureApplied = false
            self.capturePhaseGate.active = false
            self.capturePhaseGate.reset()
            self.vsyncPLL.reset()
            self.pendingCodec = nil
            self.activeConfiguration = nil
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.cursorTimer?.cancel()
                    self?.cursorTimer = nil
                    self?.lastCursorReport = nil
                    self?.lastCursorShapeKey = nil
                }
            }
            #if DEBUG
            self.silenceWatch.reset()
            self.silenceTimer?.cancel()
            self.silenceTimer = nil
            if self.repairMode != .off {
                if self.repairInFlight {
                    self.repairLog.record(requestedAt: self.repairRequestedNs, finishedAt: DispatchTime.now().uptimeNanoseconds,
                                          outcome: .unanswered, image: nil, colourMatches: false)
                }
                self.repairLog.publish()
            }
            self.markerTrace?.publish()
            #endif
            self.newestRawFrame = nil
            self.lastRawFrame = nil
            self.encodedFrames.removeAll()
            self.pendingEncodes.removeAll()
            self.completedEncodes.removeAll()
            self.sendingTimestamp = nil
            self.sendingKeyframe = false
            self.creditWindow = self.initialCreditWindow
            self.metricsTimer?.cancel()
            self.metricsTimer = nil
            self.adaptiveTimer?.cancel()
            self.adaptiveTimer = nil
            self.pendingAdaptiveBitrate = nil
            if let stream = self.stream {
                self.stream = nil
                stream.stopCapture { _ in }
            }
            if let encoder = self.encoder {
                self.encoder = nil
                VTCompressionSessionInvalidate(encoder)
            }
        }
    }

    #if DEBUG
    /// A media loss abandons the entire dependent cohort. The current local send
    /// finishes normally; callbacks from older encoder submissions are drained
    /// before the next capture is submitted with ForceKeyFrame.
    func requestRecoveryKeyframe() {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.encodedFrames.removeAll()
            self.liveUnacknowledgedTimestamps?.removeAll(keepingCapacity: true)
            self.forceKeyframe = true
            self.invalidatingEncodes = !self.pendingEncodes.isEmpty
            self.drainEncodedCallbacks()
            self.pump()
        }
    }
    #endif

    /// Safe from the UI queue. Requests coalesce before admission resumes; a failed
    /// replacement keeps the working encoder and is retried only on a new request.
    func setLowerLatency(_ enabled: Bool) {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.lowerLatency = enabled
            guard self.quality.isBalanced60(at: self.frameRate) else {
                Self.latencyLogger.notice("lowerLatencyFreshness=\(enabled)")
                self.schedulePump()
                return
            }
            let realTime = Self.usesRealTimeEncoder(quality: self.quality, frameRate: self.frameRate, lowerLatency: enabled)
            let interval = Self.keyframeInterval(quality: self.quality, frameRate: self.frameRate, lowerLatency: enabled)
            self.pendingLatencyEncoder = realTime == self.encoderRealTime && interval == self.keyframeIntervalSeconds
                ? nil : (realTime, interval)
            self.schedulePump()
        }
    }

    func setCodec(_ codec: VideoCodec) {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            if self.encoder == nil {
                self.activeCodec = codec
                self.pendingCodec = nil
                return
            }
            self.pendingCodec = codec == self.activeCodec ? nil : codec
            self.schedulePump()
        }
    }

    private func applyPendingCodecIfDrained() {
        guard let targetCodec = pendingCodec, pendingEncodes.isEmpty,
              encodedFrames.isEmpty, sendingTimestamp == nil,
              feedbackState != .active || creditWindow.count == 0 else { return }
        pendingCodec = nil
        guard targetCodec != activeCodec else { return }
        guard let oldEncoder = encoder else {
            activeCodec = targetCodec
            return
        }
        do {
            let replacement = try HostVideoEncoder.makeEncoder(
                width: width, height: height, bitrate: bitrate,
                frameRate: encoderInputRate, codec: targetCodec, signalRec709: true,
                realTime: encoderRealTime, keyframeIntervalSeconds: keyframeIntervalSeconds)
            encoder = replacement
            activeCodec = targetCodec
            forceKeyframe = true
            VTCompressionSessionInvalidate(oldEncoder)
            if targetCodec == .hevc { onCodecChanged?(.hevc) }
            Self.latencyLogger.notice("codecSwap=applied codec=\(targetCodec.label)")
        } catch {
            Self.latencyLogger.error("codecSwap=prepareFailed retainedCodec=\(self.activeCodec.label)")
        }
    }

    private func applyLowerLatencyEncoderIfDrained() {
        guard let (realTime, interval) = pendingLatencyEncoder, pendingEncodes.isEmpty,
              encodedFrames.isEmpty, sendingTimestamp == nil,
              feedbackState != .active || creditWindow.count == 0 else { return }
        pendingLatencyEncoder = nil
        // A request before start updates the initial configuration without provisioning.
        guard let oldEncoder = encoder else {
            encoderRealTime = realTime
            keyframeIntervalSeconds = interval
            return
        }
        do {
            // Only one replacement is provisioned, on the capture queue, after the
            // old reference chain and negotiated decoded credits have drained.
            let replacement = try HostVideoEncoder.makeEncoder(
                width: width, height: height, bitrate: bitrate,
                frameRate: encoderInputRate, codec: activeCodec, signalRec709: true,
                realTime: realTime, keyframeIntervalSeconds: interval)
            encoder = replacement
            encoderRealTime = realTime
            keyframeIntervalSeconds = interval
            forceKeyframe = true
            VTCompressionSessionInvalidate(oldEncoder)
            Self.latencyLogger.notice("lowerLatencyEncoderSwap=applied realTime=\(realTime) interval=\(interval)")
        } catch {
            Self.latencyLogger.error("lowerLatencyEncoderSwap=prepareFailed retainedPreviousEncoder=1")
        }
    }

    static func freshnessAdmissionThresholdMilliseconds(for frameRate: HostFrameRate) -> Double {
        max(35, 2_000 / Double(frameRate.encoderHint))
    }

    func requestVideoFeedback() {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            guard self.feedbackState == .legacy else {
                self.failTransport("Viewer repeated the video feedback request")
                return
            }
            self.feedbackState = .draining
            self.pump()
        }
    }

    func configureUDPV2(requestedCaps: UInt16) {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            let accepted = requestedCaps & UDPMediaV2Control.capMacHostBase
            self.udpV2Caps = accepted
            if accepted != 0 && self.udpEnabled {
                self.creditWindow.setUDPCapacity(self.frameRate.encoderHint > 60 ? 8 : 6)
            }
            self.udpSender?.enableV2(caps: accepted)
            self.emitControlStatus(UDPMediaV2Control.accepted(caps: accepted).encode())
            Self.latencyLogger.notice("udpMedia=v2 accepted=\(accepted)")
        }
    }

    func enableUDPMedia(secret: Data, expectedPeer: UDPPeerAddress, preferredPort: UInt16) {
        queue.async {
            guard !self.stopped, !self.failed, secret.count == 32 else { return }
            self.udpConfig = (secret: secret, expectedPeer: expectedPeer, preferredPort: preferredPort)
            self.udpRequested = true
            if self.firstKeyframeSent {
                self.setupUDPOfferLocked()
            }
        }
    }

    func enableUDPInput() {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.udpInputRequested = true
            if let sender = self.udpSender {
                let handler = self.onUDPInput
                sender.setOnInput(handler)
            }
            self.emitControlStatus(UDPInputControl.accepted.encode())
            Self.latencyLogger.notice("udpInput=accepted")
        }
    }

    func enableHostTelemetry() {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.hostTelemetryEnabled = true
        }
    }

    func setRemoteControlActive(_ active: Bool) {
        queue.async {
            guard !self.stopped else { return }
            self.remoteControlActive = active
        }
    }

    func requestUDPKeyframe() {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.udpSender?.markLossEvent()
            let now = DispatchTime.now().uptimeNanoseconds
            self.pictureLostLocked(at: now)
            if self.sendingKeyframe || self.forceKeyframe || self.encodedFrames.contains(where: { $0.packet.isKeyframe }) {
                return
            }
            if self.udpLastKeyframeSentNs > 0 && now >= self.udpLastKeyframeSentNs {
                let cooldownNs: UInt64 = self.udpLastKeyframeAcked ? 60_000_000 : 250_000_000
                if now - self.udpLastKeyframeSentNs < cooldownNs {
                    return
                }
            }
            self.clearUDPKeyFrameDrainLocked()
            self.needRecoveryIDR = true
            self.recoverySkipped = 0
            self.forceKeyframe = true
            if self.udpLossTolerant {
                if self.lastSentTimestamp > self.clearedAckTimestamp {
                    self.clearedAckTimestamp = self.lastSentTimestamp
                }
                self.creditWindow.clearOutstanding()
            }
            self.encodedFrames.removeAll()
            self.invalidatingEncodes = !self.pendingEncodes.isEmpty
            self.drainEncodedCallbacks()
            self.pump()
        }
    }

    /// A link that did not carry a picture of several blocks would lose the next one too, and each costs a keyframe.
    /// TCP is slower but gets it there.
    private func pictureLostLocked(at now: UInt64) {
        guard udpLargePictureSentNs > 0, now < udpLargePictureSentNs + 500_000_000 else { return }
        udpLargePictureSentNs = 0
        udpLargePicturesOverTCPUntilNs = now + 10_000_000_000
        Self.latencyLogger.notice("udpMedia=largePicturesOverTCP")
    }

    func disableUDPMediaFromPeer() {
        queue.async {
            guard !self.stopped, !self.failed else { return }
            self.downgradeUDPToTCPLocked(notifyPeer: false)
        }
    }

    private func emitControlStatus(_ data: Data) {
        onControlStatus?(data)
    }

    private func setupUDPOfferLocked() {
        guard !stopped, !failed, udpSender == nil, let config = udpConfig else { return }
        guard let sessionID = try? randomBytes(count: 16) else { return }
        guard let sender = try? UDPMediaHostSender(
            secret: config.secret,
            sessionID: sessionID,
            expectedPeer: config.expectedPeer,
            preferredPort: config.preferredPort,
            onConfirmed: { [weak self] peerPort in
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped, !self.failed, self.udpSender != nil else { return }
                    self.udpPeerPort = peerPort
                    self.udpReady = true
                    self.forceKeyframe = true
                    Self.latencyLogger.notice("udpMedia=confirmed port=\(peerPort)")
                    self.pump()
                }
            }
        ) else {
            Self.latencyLogger.error("udpMedia=bindFailed")
            return
        }
        sender.setOptions(addParity: true, paceBatches: true)
        sender.setTargetBitrate(bitrate)
        if udpV2Caps != 0 {
            sender.enableV2(caps: udpV2Caps)
        }
        sender.setHandlers(
            onDecodedAck: { [weak self] timestampUs in
                self?.acknowledgeUDPDecodedFrame(timestampUs: timestampUs)
            },
            onVSync: { [weak self] arrivalToVsyncUs, periodUs in
                guard let self else { return }
                self.vsyncPLL.observe(
                    arrivalToVsyncUs: arrivalToVsyncUs,
                    periodUs: periodUs,
                    nowNs: DispatchTime.now().uptimeNanoseconds
                )
            },
            onInput: udpInputRequested ? onUDPInput : nil
        )
        udpSender = sender
        if let offer = try? UDPMediaControl.offer(port: sender.localPort, sessionID: sessionID).encode() {
            emitControlStatus(offer)
            Self.latencyLogger.notice("udpMedia=offer port=\(sender.localPort) v2Caps=\(self.udpV2Caps)")
        }
    }

    private func clearUDPKeyFrameDrainLocked() {
        udpPendingTCPKeyframeTs = 0
        udpTCPKeyframeDrainDeadlineNs = 0
        udpTCPDrainWork?.cancel()
        udpTCPDrainWork = nil
    }

    private func downgradeUDPToTCPLocked(notifyPeer: Bool) {
        let sender = udpSender
        udpSender = nil
        sender?.close()
        let wasActive = udpEnabled || udpReady || udpLossTolerant
        // The device decides when to try UDP again. An offer it did not ask for finds it still on TCP: it would
        // throw the UDP pictures away and the picture would freeze.
        udpRequested = false
        udpEnabled = false
        udpReady = false
        udpLossTolerant = false
        udpPeerPort = 0
        sendingKeyframe = false
        udpUnansweredSinceNs = 0
        clearUDPKeyFrameDrainLocked()
        if lastSentTimestamp > clearedAckTimestamp {
            clearedAckTimestamp = lastSentTimestamp
        }
        creditWindow.clearOutstanding()
        creditWindow.setUDPCapacity(initialCreditWindow.maximumCount)
        encodedFrames.removeAll()
        invalidatingEncodes = !pendingEncodes.isEmpty
        drainEncodedCallbacks()
        needRecoveryIDR = true
        recoverySkipped = 0
        forceKeyframe = true
        restoreNormalCaptureIntervalLocked()
        if notifyPeer, let msg = try? UDPMediaControl.disable.encode() {
            emitControlStatus(msg)
        }
        if wasActive {
            Self.latencyLogger.notice("udpMedia=downgrade notify=\(notifyPeer ? 1 : 0)")
        }
        schedulePump()
    }

    private func enableHighRateVSyncCaptureLocked() {
        guard !stopped, !failed, !capturePhaseGate.vblankLocked, !highRateVSyncCaptureApplied,
              udpEnabled, (udpV2Caps & UDPMediaV2Control.capVSyncLock) != 0,
              let stream, let config = activeConfiguration else { return }
        #if DEBUG
        if syntheticVideo { return }
        #endif
        highRateVSyncCaptureApplied = true
        let highTimescale = Int32(min(240, max(124, Int(displayRefreshHz.rounded()) + 4)))
        let highInterval = CMTime(value: 1, timescale: highTimescale)
        capturePhaseGate.reset()
        capturePhaseGate.active = false
        Task { @MainActor [weak self] in
            config.minimumFrameInterval = highInterval
            do {
                try await stream.updateConfiguration(config)
                self?.queue.async { [weak self] in
                    guard let self, !self.stopped, !self.failed,
                          self.highRateVSyncCaptureApplied, self.udpEnabled else { return }
                    self.capturePhaseGate.reset()
                    self.capturePhaseGate.active = true
                    Self.latencyLogger.notice("udpMedia=vsyncGate active=1 hz=\(self.displayRefreshHz)")
                }
            } catch {
                self?.queue.async { [weak self] in
                    self?.highRateVSyncCaptureApplied = false
                    self?.capturePhaseGate.active = false
                }
            }
        }
    }

    private func restoreNormalCaptureIntervalLocked() {
        let wasApplied = highRateVSyncCaptureApplied
        highRateVSyncCaptureApplied = false
        capturePhaseGate.active = false
        capturePhaseGate.reset()
        vsyncPLL.reset()
        guard wasApplied, !stopped, let stream, let config = activeConfiguration else { return }
        let normalInterval = captureInterval
        Task { @MainActor in
            config.minimumFrameInterval = normalInterval
            try? await stream.updateConfiguration(config)
        }
    }

    private func acknowledgeUDPDecodedFrame(timestampUs: UInt64) {
        let started = DispatchTime.now().uptimeNanoseconds
        queue.async { [weak self] in
            guard let self, !self.stopped, !self.failed,
                  self.feedbackState == .active, self.udpLossTolerant else { return }
            if started > self.udpHeardNs + 200_000_000 { self.udpHeardSinceNs = started }
            self.udpHeardNs = started
            self.acknowledgeLossTolerantLocked(timestampUs: timestampUs, started: started, rejectFuture: false)
        }
    }

    private func acknowledgeLossTolerantLocked(timestampUs: UInt64, started: UInt64, rejectFuture: Bool) {
        if timestampUs == 0 { return }
        if let highest = creditWindow.highestSentTimestamp, timestampUs > highest {
            if rejectFuture {
                failTransport("Viewer sent an invalid video acknowledgement")
            }
            return
        }
        guard timestampUs > clearedAckTimestamp,
              let oldest = creditWindow.oldestTimestamp,
              timestampUs >= oldest else {
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard let result = try? creditWindow.acknowledgeUpTo(timestampUs: timestampUs, at: now) else {
            return
        }
        // A keyframe that came over TCP says nothing about UDP.
        if udpLastKeyframeWasUDP || timestampUs != udpLastKeyframeTs { udpUnansweredSinceNs = 0 }
        lastAckedTimestamp = max(lastAckedTimestamp, timestampUs)
        if udpLastKeyframeTs > 0 && timestampUs >= udpLastKeyframeTs {
            udpLastKeyframeAcked = true
        }
        if udpPendingTCPKeyframeTs > 0 && timestampUs >= udpPendingTCPKeyframeTs {
            clearUDPKeyFrameDrainLocked()
        }
        lastAckRttMs = result.elapsedMs
        decodedACKRoundTrip.record(milliseconds: result.elapsedMs)
        if adaptiveTimer != nil {
            adaptiveACKCount += result.popped
            adaptiveMaximumACKMs = max(adaptiveMaximumACKMs, result.elapsedMs)
        }
        schedulePump()
        decodedACKValidation.record(from: started, to: DispatchTime.now().uptimeNanoseconds)
    }

    func acknowledgeDecodedFrame(timestampUs: UInt64) {
        let started = DispatchTime.now().uptimeNanoseconds
        queue.sync {
            guard !stopped, !failed else { return }
            guard feedbackState == .active else {
                failTransport("Viewer acknowledged video before feedback was accepted")
                return
            }
            if udpLossTolerant {
                acknowledgeLossTolerantLocked(timestampUs: timestampUs, started: started, rejectFuture: true)
                return
            }
            if clearedAckTimestamp > 0 {
                if let highest = creditWindow.highestSentTimestamp, timestampUs > highest {
                    failTransport("Viewer sent an invalid video acknowledgement")
                    return
                }
                if timestampUs <= clearedAckTimestamp
                    || creditWindow.oldestTimestamp.map({ timestampUs < $0 }) ?? true {
                    return
                }
            }
            do {
                let elapsed = try creditWindow.acknowledge(timestampUs: timestampUs,
                                                           at: DispatchTime.now().uptimeNanoseconds)
                udpUnansweredSinceNs = 0
                lastAckedTimestamp = max(lastAckedTimestamp, timestampUs)
                #if DEBUG
                frameTrace?.buffer.update(timestampUs) {
                    $0.decodedACKEntryNs = started
                    $0.decodedACKValidatedNs = DispatchTime.now().uptimeNanoseconds
                }
                #endif
                #if DEBUG
                fastRecovery?.acknowledge(at: DispatchTime.now().uptimeNanoseconds, milliseconds: elapsed)
                #endif
                lastAckRttMs = elapsed
                decodedACKRoundTrip.record(milliseconds: elapsed)
                if adaptiveTimer != nil {
                    adaptiveACKCount += 1
                    adaptiveMaximumACKMs = max(adaptiveMaximumACKMs, elapsed)
                }
                schedulePump()
                decodedACKValidation.record(from: started, to: DispatchTime.now().uptimeNanoseconds)
            } catch {
                failTransport("Viewer sent an invalid video acknowledgement")
            }
        }
    }

    private func schedulePump() {
        guard !pumpScheduled else { return }
        pumpScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.pumpScheduled = false
            self.pump()
        }
    }

    private func failTransport(_ reason: String) {
        guard !failed else { return }
        failed = true
        sendingKeyframe = false
        newestRawFrame = nil
        lastRawFrame = nil
        encodedFrames.removeAll()
        pendingEncodes.removeAll()
        completedEncodes.removeAll()
        onTransportFailure(reason)
    }

    private func failCapture(_ stage: FailureStage, details: @autoclosure () -> FailureDetails = FailureDetails(),
                             message: String? = nil) {
        guard !failed else { return }
        failed = true
        sendingKeyframe = false
        newestRawFrame = nil
        lastRawFrame = nil
        encodedFrames.removeAll()
        pendingEncodes.removeAll()
        completedEncodes.removeAll()
        #if DEBUG
        if Self.writesFailureReport {
            let now = DispatchTime.now().uptimeNanoseconds
            Self.writeFailureReport(FailureReport(
                stage: stage.rawValue,
                elapsedSeconds: Double(now - captureStart.uptimeNanoseconds) / 1_000_000_000,
                uptimeNanoseconds: now, configuredWidth: width, configuredHeight: height, details: details()
            ))
        }
        #endif
        onFailure(message ?? stage.message)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard !self.stopped else { return }
            let streamError = error as NSError
            let systemStopped = streamError.domain == SCStreamErrorDomain
                && streamError.code == SCStreamError.Code.systemStoppedStream.rawValue
            self.failCapture(.streamStopped, details: .stream(error),
                             message: systemStopped ? "macOS stopped screen capture. Start Sharing to try again." : nil)
        }
    }

    private func isRec709SDR(_ image: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && (CVBufferCopyAttachment(image, kCVImageBufferColorPrimariesKey, nil) as? String)
                == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
            && (CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil) as? String)
                == (kCVImageBufferTransferFunction_ITU_R_709_2 as String)
            && (CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil) as? String)
                == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        let capturedAt = DispatchTime.now().uptimeNanoseconds
        let capturedTicks = mach_absolute_time()
        guard type == .screen, !stopped, !failed, encoder != nil else { return }
        let image = sampleBuffer.imageBuffer
        #if DEBUG
        guard image != nil || captureDiagnostics != nil || repairMode != .off || markerTrace != nil else { return }
        #else
        guard image != nil || captureDiagnostics != nil else { return }
        #endif
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        let frameInfo = attachments?.first
        let status = (frameInfo?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        captureDiagnostics?.recordCallback(hasImage: image != nil, info: frameInfo, status: status)
        #if DEBUG
        markerTrace?.noteCallback(status: status.map { UInt8(clamping: $0.rawValue + 1) } ?? 0, arrivedNs: capturedAt)
        #endif
        guard let image, let frameInfo, status == .complete else {
            #if DEBUG
            if repairMode != .off {
                // Blank, suspended, stopped or unreadable: nothing is watched until frames return.
                if status == .idle { silenceWatch.streamIdle(at: capturedAt) } else { silenceWatch.reset() }
            }
            #endif
            return
        }

        capturedFrames += 1
        let displayedTicks = (frameInfo[.displayTime] as? NSNumber)?.uint64Value
        if let scale = Self.machMillisecondsPerTick, let displayedTicks,
           displayedTicks > 0, displayedTicks <= capturedTicks {
            windowServerToCallback.record(milliseconds: Double(capturedTicks - displayedTicks) * scale)
        }
        if captureDiagnostics != nil {
            recordCaptureArrival(callbackNs: capturedAt, callbackTicks: capturedTicks, displayedTicks: displayedTicks)
        }
        let actualWidth = CVPixelBufferGetWidth(image)
        let actualHeight = CVPixelBufferGetHeight(image)
        guard actualWidth == width, actualHeight == height else {
            failCapture(.pixelDimensions, details: FailureDetails(actualWidth: actualWidth, actualHeight: actualHeight,
                                                                  pixelFormat: CVPixelBufferGetPixelFormatType(image)))
            return
        }
        if !verifiedRec709 {
            guard isRec709SDR(image) else {
                failCapture(.colorFormat, details: FailureDetails(pixelFormat: CVPixelBufferGetPixelFormatType(image)))
                return
            }
            verifiedRec709 = true
        }
        #if DEBUG
        if repairMode != .off {
            silenceWatch.streamFrame(at: capturedAt)
            scheduleSilenceCheck()
        }
        #endif
        if !capturePhaseGate.vblankLocked && capturePhaseGate.active {
            let (adjNs, _, _) = vsyncPLL.adjustment(nowNs: capturedAt)
            capturePhaseGate.setPhaseOffset(ns: adjNs)
            guard capturePhaseGate.shouldAdmit(capturedAtNs: capturedAt) else { return }
        }
        acceptRawFrame(image, pts: sampleBuffer.presentationTimeStamp,
                       duration: frameRate.encodeDuration(sampleDuration: sampleBuffer.duration), capturedAt: capturedAt)
    }

    #if DEBUG
    /// Capture queue. One timer follows the watch's deadline; every stream frame moves it.
    private func scheduleSilenceCheck() {
        guard let deadline = silenceWatch.nextCheck() else { return }
        let fresh = silenceTimer == nil
        let timer = silenceTimer ?? DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        if fresh {
            timer.setEventHandler { [weak self] in self?.checkStreamSilence() }
            silenceTimer = timer
        }
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(1))
        if fresh { timer.activate() }
    }

    private func checkStreamSilence() {
        guard !stopped, !failed, encoder != nil else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if silenceWatch.repairDue(at: now) {
            requestRepairFrame(at: now)
        } else {
            // An idle callback moved the deadline, or the stream has settled.
            scheduleSilenceCheck()
        }
    }

    /// One request for a one-shot capture of the same display, with the stream's own filter and
    /// configuration, under the Screen Recording permission the stream already holds. The
    /// request is the repair: it makes the stream deliver. The returned picture is examined for
    /// the log and then dropped; it is never shown or encoded. If the system never answers,
    /// `repairInFlight` stays set, no further repair is asked, and the request is logged as
    /// unanswered at stop.
    private func requestRepairFrame(at now: UInt64) {
        guard !repairInFlight, let configuration = streamConfiguration else { return }
        // A sleeping display has nothing to repair and must not be touched.
        guard CGDisplayIsAsleep(displayID) == 0 else { return }
        guard repairMode == .repair else {
            repairLog.record(requestedAt: now, finishedAt: now, outcome: .watchedOnly, image: nil, colourMatches: false)
            return
        }
        repairInFlight = true
        repairRequestedNs = now
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration) { [weak self] sample, _ in
            nonisolated(unsafe) let image = sample?.imageBuffer
            self?.queue.async { self?.finishRepairFrame(image, requestedAt: now) }
        }
    }

    private func finishRepairFrame(_ image: CVPixelBuffer?, requestedAt: UInt64) {
        // After stop the request has been logged as unanswered and the log is written.
        guard !stopped else { return }
        repairInFlight = false
        let now = DispatchTime.now().uptimeNanoseconds
        let colourMatches = image.map(isRec709SDR) ?? false
        let matches = image.map {
            CVPixelBufferGetWidth($0) == width && CVPixelBufferGetHeight($0) == height
                && CVPixelBufferGetPlaneCount($0) == 2 && CVPixelBufferGetIOSurface($0) != nil
        } == true && colourMatches
        let outcome = StreamSilenceWatch.repairOutcome(hasPicture: image != nil, pictureMatchesStream: matches,
                                                       requestedAtNs: requestedAt, newestStreamTimestampUs: lastTimestamp)
        silenceWatch.repairFinished(succeeded: outcome.systemAnswered)
        repairLog.record(requestedAt: requestedAt, finishedAt: now, outcome: outcome, image: image, colourMatches: colourMatches)
    }
    #endif

    private func acceptRawFrame(_ image: CVPixelBuffer, pts: CMTime, duration: CMTime, capturedAt: UInt64) {
        let microseconds = CMTimeConvertScale(pts, timescale: 1_000_000, method: .roundTowardZero)
        guard microseconds.isNumeric, microseconds.value >= 0 else {
            captureDiagnostics?.invalidPTS += 1
            return
        }
        let timestamp = UInt64(microseconds.value)
        if let lastTimestamp, timestamp <= lastTimestamp {
            captureDiagnostics?.nonmonotonicPTS += 1
            #if DEBUG
            markerTrace?.recordDropped(image: image, timestampUs: timestamp, capturedNs: capturedAt)
            #endif
            return
        }
        lastTimestamp = timestamp
        #if DEBUG
        markerTrace?.record(image: image, timestampUs: timestamp, capturedNs: capturedAt)
        #endif
        if newestRawFrame != nil {
            busySkips += 1
            if feedbackState == .active && creditWindow.isFull {
                replacements.creditFull += 1
                if adaptiveTimer != nil { adaptiveCreditReplacements += 1 }
            } else if encodingTimestamp != nil {
                replacements.encodeBusy += 1
            } else if encodedFrame != nil || sendingTimestamp != nil {
                replacements.stagedOrSending += 1
            } else {
                replacements.other += 1
            }
        }
        newestRawFrame = RawFrame(image: image, presentationTime: pts, duration: duration,
                                  timestamp: timestamp, capturedAt: capturedAt)
        pump()
    }

    private func recordCaptureArrival(callbackNs: UInt64, callbackTicks: UInt64, displayedTicks: UInt64?) {
        if let previousCompleteArrivalNs, callbackNs >= previousCompleteArrivalNs {
            captureDiagnostics?.completeArrival.record(Double(callbackNs - previousCompleteArrivalNs) / 1_000_000)
        }
        previousCompleteArrivalNs = callbackNs
        guard let displayedTicks, displayedTicks > 0 else {
            captureDiagnostics?.missingDisplayTime += 1
            return
        }
        guard displayedTicks <= callbackTicks else {
            captureDiagnostics?.futureDisplayTime += 1
            return
        }
        if let previousDisplayTimeTicks {
            guard displayedTicks > previousDisplayTimeTicks else {
                captureDiagnostics?.nonmonotonicDisplayTime += 1
                return
            }
            if let scale = Self.machMillisecondsPerTick {
                captureDiagnostics?.displayTimeArrival.record(Double(displayedTicks - previousDisplayTimeTicks) * scale)
            }
        }
        previousDisplayTimeTicks = displayedTicks
    }

    private func pump() {
        guard !stopped, !failed else { return }
        if sendingTimestamp == nil, !(feedbackState == .active && creditWindow.isFull), let frame = encodedFrame {
            var waitForTCPKeyframeDrain = false
            if !frame.packet.isKeyframe && udpPendingTCPKeyframeTs > 0 {
                if DispatchTime.now().uptimeNanoseconds >= udpTCPKeyframeDrainDeadlineNs {
                    clearUDPKeyFrameDrainLocked()
                } else {
                    waitForTCPKeyframeDrain = true
                }
            }
            if !waitForTCPKeyframeDrain {
                encodedFrames.removeFirst()
                send(frame)
                guard !failed else { return }
            }
        }

        applyPendingCodecIfDrained()
        applyLowerLatencyEncoderIfDrained()
        applyAdaptiveBitrateIfPossible()
        #if DEBUG
        applyFastRecoveryBitrateIfPossible()
        #endif
        switch feedbackState {
        case .legacy:
            #if DEBUG
            if !liveMediaAdmission { guard sendingTimestamp == nil else { return } }
            #else
            guard sendingTimestamp == nil else { return }
            #endif
        case .draining:
            guard pendingEncodes.isEmpty, encodedFrames.isEmpty, sendingTimestamp == nil else { return }
            feedbackState = .accepting
            acceptVideoFeedback { [weak self] sent in
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped, !self.failed,
                          self.feedbackState == .accepting else { return }
                    guard sent else {
                        self.failTransport("Could not accept video feedback")
                        return
                    }
                    self.feedbackState = .active
                    self.startAdaptiveTimer()
                    #if DEBUG
                    self.startFastRecoveryTimer()
                    #endif
                    self.pump()
                }
            }
            return
        case .accepting:
            return
        case .active:
            if creditWindow.isFull || (udpLossTolerant
                && !creditWindow.hasRoom(staged: encodedFrames.reduce(0) { $0 + $1.packet.avcc.count })) {
                if creditWaitStartedNs == 0 {
                    creditWaitStartedNs = DispatchTime.now().uptimeNanoseconds
                }
                return
            }
            if creditWaitStartedNs > 0 {
                let waitNow = DispatchTime.now().uptimeNanoseconds
                if waitNow >= creditWaitStartedNs {
                    winCreditWaitMaxMs = max(winCreditWaitMaxMs, Double(waitNow - creditWaitStartedNs) / 1_000_000)
                }
                creditWaitStartedNs = 0
            }
        }
        // Continue sending all staged dependent pictures while a VT replacement
        // drains. Only new raw submissions pause; one newest capture is retained.
        guard pendingLatencyEncoder == nil, pendingCodec == nil else { return }
        guard !(udpPendingTCPKeyframeTs > 0 && !encodedFrames.isEmpty) else { return }
        if lowerLatency, !udpLossTolerant, !quality.isBalanced60(at: frameRate), feedbackState == .active,
           let oldest = creditWindow.oldestAgeMilliseconds(at: DispatchTime.now().uptimeNanoseconds),
           oldest > Self.freshnessAdmissionThresholdMilliseconds(for: frameRate) {
            return
        }
        // Credits include sent frames; pending encodes and staged outputs reserve
        // the remaining slots before entering VideoToolbox. Never grow a hidden queue.
        guard !invalidatingEncodes else { return }
        let depth = activeEncoderDepth
        guard depth > 1 || encodedFrames.isEmpty,
              pendingEncodes.count < depth,
              !forceKeyframe || (pendingEncodes.isEmpty && encodedFrames.isEmpty && sendingTimestamp == nil),
              let encoder, newestRawFrame != nil || (forceKeyframe && lastRawFrame != nil) else { return }
        if feedbackState == .active {
            guard creditWindow.count + pendingEncodes.count + encodedFrames.count < creditWindow.maximumCount else { return }
        } else {
            #if DEBUG
            let capacity = liveUnacknowledgedTimestamps != nil ? liveDecodedCreditLimit
                : (liveMediaAdmission ? creditWindow.maximumCount : 1)
            // A dependent frame being sent already occupies a receipt credit.
            let reserved = liveUnacknowledgedTimestamps?.count ?? (liveMediaAdmission && sendingTimestamp != nil ? 1 : 0)
            guard !sendingLiveCreditKeyframe else { return }
            #else
            let capacity = 1
            let reserved = 0
            #endif
            guard pendingEncodes.count + encodedFrames.count + reserved < capacity else { return }
        }
        guard let frame = newestRawFrame ?? lastRawFrameAgain() else { return }
        encode(frame, with: encoder)
    }

    /// The last picture once more, one microsecond later: after everything already sent and before whatever the
    /// screen shows next.
    private func lastRawFrameAgain() -> RawFrame? {
        guard let last = lastRawFrame else { return nil }
        let timestamp = max(last.timestamp, lastTimestamp ?? 0) + 1
        lastTimestamp = timestamp
        return RawFrame(image: last.image, presentationTime: CMTime(value: Int64(timestamp), timescale: 1_000_000),
                        duration: last.duration, timestamp: timestamp, capturedAt: DispatchTime.now().uptimeNanoseconds)
    }

    private var activeEncoderDepth: Int {
        #if DEBUG
        if liveMediaAdmission { return min(encoderDepth, creditWindow.maximumCount) }
        #endif
        return feedbackState == .active ? min(encoderDepth, creditWindow.maximumCount) : 1
    }

    private func encode(_ frame: RawFrame, with encoder: VTCompressionSession) {
        newestRawFrame = nil
        lastRawFrame = frame
        let timestamp = frame.timestamp
        encoderProgress.submitted(at: DispatchTime.now().uptimeNanoseconds, idleBefore: pendingEncodes.isEmpty)
        pendingEncodes.append(timestamp)
        peakPendingEncodes = max(peakPendingEncodes, pendingEncodes.count)
        #if DEBUG
        qualityProbe?.submitted(timestamp: timestamp, image: frame.image)
        #endif
        #if DEBUG
        let periodicKeyframe = defersPeriodicKeyframes && !forceKeyframe
            && scrollKeyframeDeferral.requestPeriodic(timestampUs: timestamp,
                                                       nowNs: DispatchTime.now().uptimeNanoseconds)
        // A periodic IDR preserves all admitted references. The recovery flag
        // deliberately has stronger drain/discard semantics and stays separate.
        let requestsKeyframe = forceKeyframe || periodicKeyframe
        #else
        let requestsKeyframe = forceKeyframe
        #endif
        let properties = requestsKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        var encodeFlags = VTEncodeInfoFlags()
        let capturedAt = frame.capturedAt
        let encodeStarted = DispatchTime.now().uptimeNanoseconds
        #if DEBUG
        frameTrace?.buffer.begin(timestamp: timestamp, captured: capturedAt, submitted: encodeStarted)
        #endif
        #if DEBUG
        if fastRecoveryFirstSubmission {
            fastRecoveryTrace?.record(kind: 3, at: encodeStarted, bitrate: bitrate, timestamp: timestamp)
            fastRecoveryFirstSubmission = false
        }
        #endif
        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: frame.image, presentationTimeStamp: frame.presentationTime,
            duration: frame.duration, frameProperties: properties, infoFlagsOut: &encodeFlags
        ) { [weak self] status, flags, sample in
            let callbackAt = DispatchTime.now().uptimeNanoseconds
            guard let self else { return }
            self.queue.async {
                let handledAt = DispatchTime.now().uptimeNanoseconds
                guard !self.stopped, !self.failed, self.pendingEncodes.contains(timestamp),
                      self.completedEncodes[timestamp] == nil else { return }
                self.encoderProgress.progressed(at: handledAt)
                #if DEBUG
                self.frameTrace?.buffer.update(timestamp) {
                    $0.encodeCallbackNs = callbackAt
                    $0.encodeHandledNs = handledAt
                }
                #endif
                self.completedEncodes[timestamp] = { [weak self] in
                    self?.didEncode(status: status, flags: flags, sample: sample, timestamp: timestamp,
                                    capturedAt: capturedAt, encodeMilliseconds: Double(callbackAt - encodeStarted) / 1_000_000,
                                    queueMilliseconds: Double(handledAt - callbackAt) / 1_000_000)
                }
                self.drainEncodedCallbacks()
            }
        }
        if status != noErr {
            failCapture(.encodeSubmission, details: FailureDetails(osStatus: status, encodeFlags: encodeFlags.rawValue))
        } else if encodeFlags.contains(.frameDropped) {
            encoderProgress.progressed(at: DispatchTime.now().uptimeNanoseconds)
            completedEncodes[timestamp] = { [weak self] in self?.discardDroppedEncode(timestamp) }
            drainEncodedCallbacks()
        } else {
            captureToEncode.record(from: capturedAt, to: encodeStarted)
        }
    }

    private func drainEncodedCallbacks() {
        // Callbacks may arrive out of order; consume and send strictly in source order.
        while !stopped, !failed, let timestamp = pendingEncodes.first,
              let completion = completedEncodes.removeValue(forKey: timestamp) {
            if invalidatingEncodes {
                // A dropped reference invalidates all later submissions from this
                // bounded cohort. Drain VT callbacks before forcing a new IDR.
                #if DEBUG
                frameTrace?.buffer.update(timestamp) { $0.discarded = 1 }
                #endif
                pendingEncodes.removeFirst()
            } else {
                completion()
            }
        }
        if invalidatingEncodes, pendingEncodes.isEmpty {
            invalidatingEncodes = false
            pump()
        }
    }

    private func discardDroppedEncode(_ timestamp: UInt64) {
        guard pendingEncodes.first == timestamp else { return }
        #if DEBUG
        frameTrace?.buffer.update(timestamp) { $0.discarded = 1 }
        #endif
        pendingEncodes.removeFirst()
        forceKeyframe = true
        lastRawFrame = nil // the encoder refused it; wait for the next picture from the screen
        // Preserve already encoded predecessors in source order. Later encode
        // callbacks are discarded, never sent as a broken dependent chain.
        invalidatingEncodes = !pendingEncodes.isEmpty
        if !invalidatingEncodes { pump() }
    }

    private func didEncode(status: OSStatus, flags: VTEncodeInfoFlags,
                           sample: CMSampleBuffer?, timestamp: UInt64, capturedAt: UInt64,
                           encodeMilliseconds: Double, queueMilliseconds: Double) {
        guard !stopped, !failed, encodingTimestamp == timestamp else { return }
        guard status == noErr else {
            failCapture(.encodeCallback, details: FailureDetails(osStatus: status, encodeFlags: flags.rawValue))
            return
        }
        guard !flags.contains(.frameDropped) else {
            discardDroppedEncode(timestamp)
            return
        }
        let format = sample?.formatDescription
        let buffer = sample?.dataBuffer
        guard let sample, let format, let buffer else {
            let presence = (sample == nil ? 0 : 1) | (format == nil ? 0 : 2) | (buffer == nil ? 0 : 4)
            failCapture(.encodedOutput, details: FailureDetails(encodeFlags: flags.rawValue, outputPresence: presence))
            return
        }
        guard let isKeyframe = HostVideoEncoder.keyframeFlag(for: sample) else {
            let raw = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            let attachments = raw as? [[CFString: Any]]
            let presence = 7 | (raw == nil ? 0 : 8) | (attachments == nil ? 0 : 16) | (attachments?.first == nil ? 0 : 32)
            failCapture(.syncMetadata, details: FailureDetails(encodeFlags: flags.rawValue, outputPresence: presence))
            return
        }
        #if DEBUG
        if Self.writesFailureReport, !reportedAbsentSyncAttachments,
           CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) == nil {
            reportedAbsentSyncAttachments = true
            Self.failureLogger.notice("captureEvent=1")
        }
        #endif

        encodedSamples += 1
        self.encodeMilliseconds += encodeMilliseconds
        winEncMaxMs = max(winEncMaxMs, encodeMilliseconds)
        encodeCallbackToQueue.record(milliseconds: queueMilliseconds)
        guard !forceKeyframe || isKeyframe else {
            #if DEBUG
            frameTrace?.buffer.update(timestamp) { $0.discarded = 1 }
            #endif
            pendingEncodes.removeFirst()
            pump()
            return
        }
        let length = CMBlockBufferGetDataLength(buffer)
        guard length > 0 && length <= VideoPacket.maximumBytes else {
            failCapture(.payloadLength, details: FailureDetails(valueLength: length, keyframe: isKeyframe ? 1 : 0))
            return
        }
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard copyStatus == noErr else {
            failCapture(.blockCopy, details: FailureDetails(osStatus: copyStatus, valueLength: length,
                                                           keyframe: isKeyframe ? 1 : 0))
            return
        }
        guard let extracted = extractParameterSets(in: format, keyframe: isKeyframe) else { return }

        #if DEBUG
        if defersPeriodicKeyframes, isKeyframe {
            scrollKeyframeDeferral.keyframeEncoded(timestampUs: timestamp)
        }
        #endif
        forceKeyframe = false
        let packet = VideoPacket(timestampUs: timestamp, width: UInt16(width), height: UInt16(height),
                                 isKeyframe: isKeyframe, parameterSets: extracted.parameterSets,
                                 avcc: avcc, codec: extracted.codec)
        pendingEncodes.removeFirst()
        encodedFrames.append(EncodedFrame(packet: packet, capturedAt: capturedAt, encodeMilliseconds: encodeMilliseconds))
        #if DEBUG
        qualityProbe?.encoded(sample: sample, timestamp: timestamp, keyframe: isKeyframe, bytes: length)
        #endif
        pump()
    }

    private func send(_ frame: EncodedFrame) {
        let packet = frame.packet
        let timestamp = packet.timestampUs
        if packet.isKeyframe {
            needRecoveryIDR = false
            recoverySkipped = 0
        } else if needRecoveryIDR {
            recoverySkipped += 1
            if recoverySkipped == 2 || recoverySkipped == 5 {
                forceKeyframe = true
            }
            if recoverySkipped <= 12 {
                winIDRSkip &+= 1
                schedulePump()
                return
            }
            needRecoveryIDR = false
            recoverySkipped = 0
        }
        let sendStarted = DispatchTime.now().uptimeNanoseconds
        if winLastSendAtNs > 0 && sendStarted >= winLastSendAtNs {
            winHostGapMaxMs = max(winHostGapMaxMs, Double(sendStarted - winLastSendAtNs) / 1_000_000)
        }
        winLastSendAtNs = sendStarted
        guard let payload = try? packet.encode() else {
            failCapture(.serialization, details: FailureDetails(valueLength: packet.avcc.count,
                                                                parameterSetCount: packet.parameterSets.count,
                                                                keyframe: packet.isKeyframe ? 1 : 0))
            return
        }
        winMaxFrameBytes = max(winMaxFrameBytes, UInt32(clamping: payload.count))
        if feedbackState == .active {
            do {
                try creditWindow.sent(timestampUs: timestamp, at: sendStarted, bytes: payload.count)
            } catch {
                failTransport("Could not reserve video credit")
                return
            }
        }
        lastSentTimestamp = max(lastSentTimestamp, timestamp)
        #if DEBUG
        if let outstanding = liveUnacknowledgedTimestamps {
            if packet.isKeyframe {
                liveUnacknowledgedTimestamps?.removeAll(keepingCapacity: true)
                sendingLiveCreditKeyframe = true
            } else {
                guard outstanding.count < liveDecodedCreditLimit else {
                    failTransport("Live media exceeded the decoded-credit window")
                    return
                }
                liveUnacknowledgedTimestamps?.append(timestamp)
            }
        }
        #endif
        sendingTimestamp = timestamp
        sendingKeyframe = packet.isKeyframe
        if packet.isKeyframe {
            udpLastKeyframeSentNs = sendStarted
        }
        let submittedAt = DispatchTime.now().uptimeNanoseconds
        captureToSend.record(from: frame.capturedAt, to: submittedAt)
        if packet.isKeyframe {
            winIDRSent &+= 1
            keyframes.count += 1
            keyframes.bytes += payload.count
            keyframes.peakBytes = max(keyframes.peakBytes, payload.count)
            keyframes.encode.record(milliseconds: frame.encodeMilliseconds)
            keyframes.captureToSend.record(from: frame.capturedAt, to: submittedAt)
        }
        #if DEBUG
        let entropyComparisonSize = (width == 3024 && height == 1964) || (width == 2464 && height == 1600)
        let entropyRequest = packet.isKeyframe && packet.codec == .h264 && frameTrace != nil && entropyComparisonSize
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_H264_ENTROPY"] != nil
            ? HostVideoEncoder.entropyCodingRequest(width: width, height: height) : nil
        let entropyProof = entropyRequest.map { _ in
            HostVideoEncoder.entropyCodingProof(parameterSets: packet.parameterSets, avcc: packet.avcc)
        }
        frameTrace?.buffer.update(timestamp) {
            $0.sendEnqueueNs = submittedAt
            $0.encodedBytes = payload.count
            $0.keyframe = packet.isKeyframe ? 1 : 0
            $0.requestedH264Entropy = entropyRequest
            $0.actualH264Entropy = entropyProof?.mode
            $0.h264EntropyProofStatus = entropyProof?.status
        }
        #endif
        let maxUDPKeyframeBytes = 72 * UDPMediaCodec.v2PayloadBytes
        if packet.isKeyframe, udpEnabled, (udpV2Caps & UDPMediaV2Control.capUDPKeyframe) != 0,
           payload.count <= maxUDPKeyframeBytes, let sender = udpSender, sender.isConfirmed {
            udpGopID = udpGopID == UInt32.max ? 1 : udpGopID &+ 1
            udpPIndex = 0
            udpLastKeyframeTs = timestamp
            udpLastKeyframeWasUDP = true
            udpLastKeyframeAcked = false
            let gop = udpGopID
            udpSendQueue.async { [weak self] in
                let result = sender.sendFrameV2(gopID: gop, frameIndex: 0, rawPacket: payload, isKeyframe: true)
                let completedAt = DispatchTime.now().uptimeNanoseconds
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped, !self.failed, self.sendingTimestamp == timestamp else { return }
                    switch result {
                    case .sent(let dg, _):
                        self.finishSendCompletion(timestamp: timestamp, acceptedBytes: payload.count,
                                                  completedAt: completedAt, sendStarted: sendStarted,
                                                  udpDatagrams: dg, sentOverTCP: false, keyframeOverTCP: false)
                    case .tooLarge:
                        self.udpLastKeyframeWasUDP = false
                        self.sendOverTCP(payload: payload, timestamp: timestamp, sendStarted: sendStarted, isKeyframe: true)
                    case .failed:
                        self.sendingTimestamp = nil
                        self.sendingKeyframe = false
                        self.downgradeUDPToTCPLocked(notifyPeer: true)
                    }
                }
            }
            return
        }
        if packet.isKeyframe {
            if !udpLastKeyframeWasUDP || udpLastKeyframeAcked || udpGopID == 0 {
                udpGopID = udpGopID == UInt32.max ? 1 : udpGopID &+ 1
            }
            udpPIndex = 0
            udpLastKeyframeTs = timestamp
            udpLastKeyframeWasUDP = false
            udpLastKeyframeAcked = false
            sendOverTCP(payload: payload, timestamp: timestamp, sendStarted: sendStarted, isKeyframe: true)
            return
        }
        let useV2 = udpV2Caps != 0
        let large = useV2 && payload.count > UDPMediaCodec.v2LargestPicture(caps: 0)
        let fitsUDP = !large || (sendStarted >= udpLargePicturesOverTCPUntilNs
                                 && payload.count <= UDPMediaCodec.v2LargestPicture(caps: udpV2Caps))
        if udpEnabled, udpGopID > 0, fitsUDP, let sender = udpSender, sender.isConfirmed {
            if large { udpLargePictureSentNs = sendStarted }
            udpPIndex = udpPIndex == UInt32.max ? 1 : udpPIndex &+ 1
            let gop = udpGopID
            let pIdx = udpPIndex
            udpSendQueue.async { [weak self] in
                let result: UDPMediaHostSender.SendResult = useV2
                    ? sender.sendFrameV2(gopID: gop, frameIndex: pIdx, rawPacket: payload, isKeyframe: false)
                    : sender.sendPFrameV1(gopID: gop, pIndex: pIdx, rawPacket: payload)
                let completedAt = DispatchTime.now().uptimeNanoseconds
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped, !self.failed, self.sendingTimestamp == timestamp else { return }
                    switch result {
                    case .sent(let dg, _):
                        self.finishSendCompletion(timestamp: timestamp, acceptedBytes: payload.count,
                                                  completedAt: completedAt, sendStarted: sendStarted,
                                                  udpDatagrams: dg, sentOverTCP: false, keyframeOverTCP: false)
                    case .tooLarge:
                        if self.udpPIndex == pIdx && pIdx > 0 {
                            self.udpPIndex -= 1
                        }
                        self.sendOverTCP(payload: payload, timestamp: timestamp, sendStarted: sendStarted, isKeyframe: false)
                    case .failed:
                        self.sendingTimestamp = nil
                        self.sendingKeyframe = false
                        self.downgradeUDPToTCPLocked(notifyPeer: true)
                    }
                }
            }
            return
        }
        sendOverTCP(payload: payload, timestamp: timestamp, sendStarted: sendStarted, isKeyframe: false)
    }

    private func sendOverTCP(payload: Data, timestamp: UInt64, sendStarted: UInt64, isKeyframe: Bool) {
        sendVideo(payload) { [weak self] acceptedBytes in
            let completedAt = DispatchTime.now().uptimeNanoseconds
            guard let self else { return }
            self.queue.async {
                guard !self.stopped, !self.failed, self.sendingTimestamp == timestamp else { return }
                self.finishSendCompletion(timestamp: timestamp, acceptedBytes: acceptedBytes,
                                          completedAt: completedAt, sendStarted: sendStarted,
                                          udpDatagrams: 0, sentOverTCP: true, keyframeOverTCP: isKeyframe)
            }
        }
    }

    private func finishSendCompletion(timestamp: UInt64, acceptedBytes: Int?, completedAt: UInt64,
                                      sendStarted: UInt64, udpDatagrams: Int, sentOverTCP: Bool,
                                      keyframeOverTCP: Bool) {
        let elapsed = completedAt >= sendStarted ? completedAt - sendStarted : 0
        #if DEBUG
        frameTrace?.buffer.update(timestamp) {
            $0.localSendCompletionNs = completedAt
            $0.localSendHandledNs = DispatchTime.now().uptimeNanoseconds
            $0.localSendSucceeded = (acceptedBytes ?? 0) > 0 ? 1 : 0
        }
        #endif
        guard let acceptedBytes else {
            failTransport("Video delivery failed")
            return
        }
        sendingTimestamp = nil
        sendingKeyframe = false
        #if DEBUG
        sendingLiveCreditKeyframe = false
        #endif
        if acceptedBytes > 0 {
            sentFrames += 1
            localSendTiming.record(milliseconds: Double(elapsed) / 1_000_000)
            sentBytes += acceptedBytes
            if udpDatagrams > 0 {
                winUDPPkts &+= UInt32(clamping: udpDatagrams)
                winUDPMaxDg = max(winUDPMaxDg, UInt32(clamping: udpDatagrams))
            }
            if totalSentFrames < UInt64.max { totalSentFrames += 1 }
            if totalSentFrames == 1 { onFirstFrame() }
            if keyframeOverTCP {
                firstKeyframeSent = true
                if udpRequested && !udpReady && !udpEnabled && udpSender == nil {
                    setupUDPOfferLocked()
                } else if udpReady && !udpEnabled, let sender = udpSender, sender.isConfirmed {
                    udpEnabled = true
                    udpLossTolerant = true
                    startUDPStallTimer()
                    if udpV2Caps != 0 {
                        creditWindow.setUDPCapacity(frameRate.encoderHint > 60 ? 8 : 6)
                    }
                    if let activeMsg = try? UDPMediaControl.active(port: udpPeerPort).encode() {
                        emitControlStatus(activeMsg)
                    }
                    if (udpV2Caps & UDPMediaV2Control.capVSyncLock) != 0 {
                        enableHighRateVSyncCaptureLocked()
                    }
                    Self.latencyLogger.notice("udpMedia=active gop=\(self.udpGopID) v2Caps=\(self.udpV2Caps)")
                }
            }
            if udpEnabled && sentOverTCP && acceptedBytes > 24_000
                && lastAckedTimestamp < timestamp
                && !(udpLastKeyframeTs == timestamp && udpLastKeyframeAcked) {
                clearUDPKeyFrameDrainLocked()
                let drainMs = min(120, max(35, acceptedBytes / 2_500))
                udpPendingTCPKeyframeTs = timestamp
                udpTCPKeyframeDrainDeadlineNs = completedAt &+ UInt64(drainMs) * 1_000_000
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.stopped, !self.failed,
                          self.udpPendingTCPKeyframeTs == timestamp else { return }
                    self.clearUDPKeyFrameDrainLocked()
                    self.pump()
                }
                udpTCPDrainWork = work
                queue.asyncAfter(deadline: .now() + .milliseconds(drainMs), execute: work)
            }
        }
        pump()
    }

    #if DEBUG
    private func startFastRecoveryTimer() {
        guard fastRecovery != nil, creditWindow.maximumCount == 3 else {
            fastRecovery = nil
            return
        }
        fastRecovery?.activate(at: DispatchTime.now().uptimeNanoseconds)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.failed, self.feedbackState == .active else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let oldest = self.creditWindow.oldestAgeMilliseconds(at: now) ?? 0
            if self.pendingFastRecoveryBitrate == nil,
               let proposed = self.fastRecovery?.evaluate(at: now, outstanding: self.creditWindow.count, oldestMs: oldest) {
                self.fastRecoveryTrace?.record(kind: 0, at: now, bitrate: proposed,
                                              outstanding: self.creditWindow.count, oldestMs: oldest)
                if self.fastRecoveryTrace?.enabled == true {
                    self.pendingFastRecoveryBitrate = proposed
                } else {
                    // Shadow follows the same state transitions without touching VideoToolbox.
                    self.fastRecovery?.didApply(proposed)
                }
            }
            self.applyFastRecoveryBitrateIfPossible()
        }
        fastRecoveryTimer = timer
        timer.resume()
    }

    private func applyFastRecoveryBitrateIfPossible() {
        guard pendingEncodes.isEmpty, encodedFrames.isEmpty, let encoder,
              let proposed = pendingFastRecoveryBitrate else { return }
        pendingFastRecoveryBitrate = nil
        let confirmed = HostVideoEncoder.updateBitrate(proposed, previous: bitrate, encoder: encoder)
        let now = DispatchTime.now().uptimeNanoseconds
        guard let confirmed else {
            fastRecoveryTrace?.record(kind: 4, at: now, bitrate: proposed)
            fastRecoveryTimer?.cancel()
            fastRecoveryTimer = nil
            return
        }
        bitrate = confirmed
        fastRecovery?.didApply(confirmed)
        fastRecoveryTrace?.record(kind: fastRecovery?.reduced == true ? 1 : 2, at: now, bitrate: confirmed)
        fastRecoveryFirstSubmission = true
    }
    #endif

    private func startAdaptiveTimer() {
        #if DEBUG
        guard fastRecoveryTrace?.enabled != true else { return }
        #endif
        guard adaptivePolicy != nil, adaptiveTimer == nil else { return }
        let interval = DispatchTimeInterval.nanoseconds(Int(HostAdaptiveBitratePolicy.windowNanoseconds))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let now = DispatchTime.now()
        adaptiveEvaluationStart = now.uptimeNanoseconds
        timer.schedule(deadline: now + interval, repeating: interval, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.evaluateAdaptiveBitrate() }
        adaptiveTimer = timer
        timer.resume()
    }

    private func evaluateAdaptiveBitrate() {
        guard !stopped, !failed, feedbackState == .active, adaptivePolicy != nil,
              let intervalStart = adaptiveEvaluationStart else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        // A delayed queue must not treat timer coalescing as healthy throughput.
        let validHealthWindow = now - intervalStart <= 2 * HostAdaptiveBitratePolicy.windowNanoseconds
        adaptiveEvaluationStart = now
        pendingAdaptiveBitrate = adaptivePolicy?.evaluate(
            at: now, ackCount: validHealthWindow ? adaptiveACKCount : 0,
            maximumACKMs: adaptiveMaximumACKMs,
            oldestOutstandingMs: creditWindow.oldestAgeMilliseconds(at: now) ?? 0,
            creditReplacements: adaptiveCreditReplacements)
        adaptiveACKCount = 0
        adaptiveMaximumACKMs = 0
        adaptiveCreditReplacements = 0
        applyAdaptiveBitrateIfPossible()
    }

    private func applyAdaptiveBitrateIfPossible() {
        guard encodingTimestamp == nil, encodedFrame == nil,
              let encoder, let proposed = pendingAdaptiveBitrate else { return }
        pendingAdaptiveBitrate = nil
        let confirmed = HostVideoEncoder.updateBitrate(proposed, previous: bitrate, encoder: encoder)
        if let confirmed {
            bitrate = confirmed
            udpSender?.setTargetBitrate(confirmed)
            adaptivePolicy?.didApply(confirmed, at: DispatchTime.now().uptimeNanoseconds)
        } else {
            adaptivePolicy = nil
            adaptiveTimer?.cancel()
            adaptiveTimer = nil
        }
    }

    private func startMetrics() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        metricsStart = .now()
        captureStart = metricsStart
        timer.schedule(deadline: metricsStart + .seconds(1))
        timer.setEventHandler { [weak self] in self?.publishMetrics() }
        metricsTimer = timer
        timer.resume()
    }

    private func startUDPStallTimer() {
        udpStallTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.recoverUnansweredUDP() }
        udpStallTimer = timer
        timer.resume()
    }

    /// Pictures sent over UDP can be lost together with everything the device could tell about them, for
    /// instance while its Wi-Fi radio is away. Nobody asks for a keyframe then, so the Host sends one by itself.
    /// The device repeats its last answer every 80 ms. While it is not heard, its radio is away: perhaps nothing is
    /// lost, and a keyframe would only get stuck in TCP. What came meanwhile is answered within 0.1 s of its return.
    private func recoverUnansweredUDP() {
        guard !stopped, !failed, udpLossTolerant else {
            udpStallTimer?.cancel()
            udpStallTimer = nil
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let heard = now < udpHeardNs + 200_000_000 && now > udpHeardSinceNs + 100_000_000
        let limit = heard && (udpLastKeyframeWasUDP || udpLastKeyframeAcked)
            ? Self.udpStallMilliseconds : Self.udpLongStallMilliseconds
        guard let oldest = creditWindow.oldestAgeMilliseconds(at: now), oldest >= limit else { return }
        if udpUnansweredSinceNs == 0 { udpUnansweredSinceNs = now - UInt64(oldest * 1_000_000) }
        guard now - udpUnansweredSinceNs < Self.udpUnansweredLimitNanoseconds else {
            downgradeUDPToTCPLocked(notifyPeer: true)
            return
        }
        pictureLostLocked(at: now)
        clearedAckTimestamp = max(clearedAckTimestamp, lastSentTimestamp)
        creditWindow.clearOutstanding()
        clearUDPKeyFrameDrainLocked()
        needRecoveryIDR = true
        recoverySkipped = 0
        forceKeyframe = true
        encodedFrames.removeAll()
        invalidatingEncodes = !pendingEncodes.isEmpty
        drainEncodedCallbacks()
        pump()
        Self.latencyLogger.notice("udpMedia=unansweredRecover ms=\(Int(oldest))")
    }

    private func publishMetrics() {
        let now = DispatchTime.now()
        guard !stopped, !failed else { return }
        #if DEBUG
        fastRecoveryTrace?.publish()
        #endif
        let oldestOutstanding = creditWindow.oldestAgeMilliseconds(at: now.uptimeNanoseconds)
        let ackTimeoutMs = udpLossTolerant ? 14_000.0 : 3_000.0
        if let oldestOutstanding, oldestOutstanding >= ackTimeoutMs {
            failTransport("Viewer stopped acknowledging decoded video")
            return
        }
        if let stalled = encoderProgress.stall(at: now.uptimeNanoseconds, pending: pendingEncodes.count) {
            failCapture(.encodeStalled, details: FailureDetails(stalledMilliseconds: Int(stalled / 1_000_000)))
            return
        }
        let elapsed = now.uptimeNanoseconds - metricsStart.uptimeNanoseconds
        guard elapsed >= 1_000_000_000 else {
            metricsTimer?.schedule(deadline: metricsStart + .seconds(1))
            return
        }
        let duration = Double(elapsed) / 1_000_000_000
        let elapsedSeconds = Double(now.uptimeNanoseconds - captureStart.uptimeNanoseconds) / 1_000_000_000
        var maximumCredits = creditWindow.maximumCount
        var outstandingVideoFrames = feedbackState == .active ? creditWindow.count : nil
        #if DEBUG
        if let liveUnacknowledgedTimestamps {
            maximumCredits = liveDecodedCreditLimit
            outstandingVideoFrames = liveUnacknowledgedTimestamps.count
        }
        #endif
        onMetrics(Metrics(elapsedSeconds: elapsedSeconds, sampleSeconds: duration,
                          width: width, height: height, configuredCaptureIntervalSeconds: captureInterval.seconds,
                          encoderFPSHint: HostVideoEncoder.expectedFrameRate(for: encoderInputRate),
                          encoderRealTime: encoderRealTime ? 1 : 0,
                          maximumKeyFrameIntervalSeconds: keyframeIntervalSeconds,
                          targetBitrate: bitrate,
                          codec: activeCodec,
                          capturedFrames: capturedFrames, captureDiagnostics: captureDiagnostics,
                          locallySentFrames: sentFrames, locallySentBytes: sentBytes,
                          replacements: replacements, keyframes: keyframes,
                          captureFPS: Double(capturedFrames) / duration,
                          captureToEncode: captureToEncode, captureToSend: captureToSend,
                          windowServerToCallback: windowServerToCallback, encodeCallbackToQueue: encodeCallbackToQueue,
                          sentFPS: Double(sentFrames) / duration,
                          sentMegabitsPerSecond: Double(sentBytes) * 8 / duration / 1_000_000,
                          meanEncodeMilliseconds: encodedSamples > 0 ? encodeMilliseconds / Double(encodedSamples) : nil,
                          meanLocalSendMilliseconds: localSendTiming.meanMilliseconds,
                          maximumLocalSendMilliseconds: sentFrames > 0 ? localSendTiming.maxMilliseconds : nil,
                          encoderDepth: activeEncoderDepth,
                          peakPendingEncodes: peakPendingEncodes,
                          maximumVideoCredits: maximumCredits,
                          outstandingVideoFrames: outstandingVideoFrames,
                          meanDecodedACKMilliseconds: decodedACKRoundTrip.meanMilliseconds,
                          maxDecodedACKMilliseconds: decodedACKRoundTrip.meanMilliseconds == nil ? nil : decodedACKRoundTrip.maxMilliseconds,
                          oldestOutstandingAtSampleEndMs: oldestOutstanding,
                          decodedACKValidation: decodedACKValidation,
                          rawReplacements: busySkips, totalSentFrames: totalSentFrames))
        if hostTelemetryEnabled {
            let rtxSent = udpSender?.drainV2Stats().rtxSent ?? 0
            let vsyncState: (adjNs: Int64, adjUs: Int32, locked: Bool) = capturePhaseGate.vblankLocked
                ? (0, 0, false) : vsyncPLL.adjustment(nowNs: now.uptimeNanoseconds)
            let round1: (Double) -> Double = { ($0.isFinite && $0 >= 0) ? ($0 * 10).rounded() / 10 : 0 }
            let cwMax = creditWaitStartedNs > 0 && now.uptimeNanoseconds >= creditWaitStartedNs
                ? max(winCreditWaitMaxMs, Double(now.uptimeNanoseconds - creditWaitStartedNs) / 1_000_000)
                : winCreditWaitMaxMs
            telemetrySeq &+= 1
            let sample = HostTelemetrySample(
                v: 1,
                seq: telemetrySeq,
                fps: round1(Double(sentFrames) / duration),
                capAvgMs: round1(captureToEncode.meanMilliseconds ?? 0),
                capMaxMs: round1(captureToEncode.maxMilliseconds),
                encAvgMs: round1(encodedSamples > 0 ? encodeMilliseconds / Double(encodedSamples) : 0),
                encMaxMs: round1(winEncMaxMs),
                sendMaxMs: round1(sentFrames > 0 ? localSendTiming.maxMilliseconds : 0),
                creditWaitMaxMs: round1(cwMax),
                hostGapMaxMs: round1(winHostGapMaxMs),
                ackRttMs: round1(lastAckRttMs),
                out: feedbackState == .active ? creditWindow.count : 0,
                brMbps: round1(Double(bitrate) / 1_000_000.0),
                udp: udpEnabled,
                gpuPrio: false,
                noNew: UInt32(clamping: busySkips),
                idrSent: winIDRSent,
                idrSkip: winIDRSkip,
                udpPkts: winUDPPkts,
                udpMaxDg: winUDPMaxDg,
                maxKB: (winMaxFrameBytes + 1023) / 1024,
                allowIn: remoteControlActive,
                keysRx: nil,
                inErr: nil,
                dispHz: round1(displayRefreshHz),
                vblankLock: capturePhaseGate.vblankLocked,
                udpV2: udpEnabled && udpV2Caps != 0,
                rtxSent: rtxSent,
                encDirect: true,
                rpiSent: 0,
                vsyncAdjUs: vsyncState.adjUs,
                vsyncLock: vsyncState.locked
            )
            if let encoded = try? HostTelemetryControl.sample(sample).encode() {
                emitControlStatus(encoded)
            }
        }
        winEncMaxMs = 0
        winCreditWaitMaxMs = 0
        winHostGapMaxMs = 0
        winIDRSent = 0
        winIDRSkip = 0
        winUDPPkts = 0
        winUDPMaxDg = 0
        winMaxFrameBytes = 0
        metricsStart = now
        capturedFrames = 0
        if captureDiagnostics != nil { captureDiagnostics = CaptureDiagnostics() }
        captureToEncode = Timing()
        captureToSend = Timing()
        windowServerToCallback = Timing()
        encodeCallbackToQueue = Timing()
        sentFrames = 0
        sentBytes = 0
        encodedSamples = 0
        encodeMilliseconds = 0
        localSendTiming = Timing()
        decodedACKRoundTrip = Timing()
        decodedACKValidation = Timing()
        busySkips = 0
        replacements = Replacements()
        keyframes = KeyframeSample()
        metricsTimer?.schedule(deadline: now + .seconds(1))
    }

    private func extractParameterSets(in format: CMFormatDescription, keyframe: Bool)
        -> (codec: VideoCodec, parameterSets: [Data])? {
        let subType = CMFormatDescriptionGetMediaSubType(format)
        let codec: VideoCodec
        if subType == kCMVideoCodecType_HEVC {
            codec = .hevc
        } else if subType == kCMVideoCodecType_H264 {
            codec = .h264
        } else {
            failCapture(.parameterSetQuery, details: FailureDetails(osStatus: kVTFormatDescriptionChangeNotSupportedErr,
                                                                    keyframe: keyframe ? 1 : 0))
            return nil
        }
        var count = 0
        var nalLength: Int32 = 0
        let status: OSStatus = codec == .hevc
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength)
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength)
        let minimumCount = codec == .hevc ? 3 : 2
        guard status == noErr, nalLength == 4, (minimumCount...4).contains(count) else {
            failCapture(.parameterSetQuery, details: FailureDetails(osStatus: status, nalLength: nalLength,
                                                                    parameterSetCount: count, keyframe: keyframe ? 1 : 0))
            return nil
        }
        guard keyframe else { return (codec, []) }

        var sets: [Data] = []
        for index in 0..<count {
            var bytes: UnsafePointer<UInt8>?
            var length = 0
            let status: OSStatus = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &bytes,
                    parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &bytes,
                    parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let bytes, (1...Int(UInt16.max)).contains(length) else {
                failCapture(.parameterSetRead, details: FailureDetails(osStatus: status,
                                                                      outputPresence: bytes == nil ? 0 : 1,
                                                                      valueLength: length, nalLength: nalLength,
                                                                      parameterSetCount: count, parameterSetIndex: index,
                                                                      keyframe: 1))
                return nil
            }
            sets.append(Data(bytes: bytes, count: length))
        }
        return (codec, sets)
    }
}

#if DEBUG
/// The capture queue owns the source. Core Video recycles a buffer only after
/// the pending frame and VideoToolbox have both released it.
private final class HostSyntheticNV12Source {
    private static let capacity = 6
    private let width: Int
    private let height: Int
    private let pool: CVPixelBufferPool
    private let allocationLimit = [kCVPixelBufferPoolAllocationThresholdKey: capacity] as CFDictionary
    private var initializedSurfaces: Set<IOSurfaceID> = []

    init(width: Int, height: Int) throws {
        guard (480...3840).contains(width), (240...2160).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            throw RemoteError.invalid("Unsupported synthetic frame dimensions.")
        }
        self.width = width
        self.height = height
        var candidate: CVPixelBufferPool?
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: Self.capacity,
            kCVPixelBufferPoolMaximumBufferAgeKey: 0
        ]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        guard CVPixelBufferPoolCreate(nil, poolAttributes as CFDictionary,
                                      pixelAttributes as CFDictionary, &candidate) == kCVReturnSuccess,
              let candidate else { throw RemoteError.invalid("Could not allocate the synthetic frame pool.") }
        pool = candidate
        var warm: [CVPixelBuffer] = []
        for ordinal in 0..<Self.capacity {
            guard let buffer = try frame(ordinal: UInt64(ordinal)) else {
                throw RemoteError.invalid("Could not prewarm the synthetic frame pool.")
            }
            warm.append(buffer)
        }
        withExtendedLifetime(warm) {}
    }

    func frame(ordinal: UInt64) throws -> CVPixelBuffer? {
        var candidate: CVPixelBuffer?
        let result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocationLimit, &candidate)
        if result == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard result == kCVReturnSuccess, let image = candidate,
              let surface = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue(),
              CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
            throw RemoteError.invalid("Could not write a synthetic frame.")
        }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1) else {
            throw RemoteError.invalid("Synthetic frame planes are missing.")
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let surfaceID = IOSurfaceGetID(surface)
        if !initializedSurfaces.contains(surfaceID) {
            guard initializedSurfaces.count < Self.capacity else {
                throw RemoteError.invalid("Synthetic surface pool changed unexpectedly.")
            }
            try initialize(luma: luma, stride: stride, chroma: chroma,
                           chromaStride: CVPixelBufferGetBytesPerRowOfPlane(image, 1))
            initializedSurfaces.insert(surfaceID)
        }
        CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        // The binary marker changes on every scheduled slot, even when the
        // moving block returns to an earlier position.
        for row in 112..<120 {
            for bit in 0..<64 {
                let lumaCode: Int32 = (ordinal >> bit) & 1 == 0 ? 16 : 235
                memset(luma.advanced(by: row * stride + 32 + bit * 4), lumaCode, 4)
            }
        }
        let band = min(width - 64, 768)
        let blockOffset = Int(ordinal % UInt64(band - 48)) + 32
        for row in 144..<176 {
            let line = luma.advanced(by: row * stride)
            memset(line.advanced(by: 32), 48, band)
            memset(line.advanced(by: blockOffset), 220, 48)
        }
        return image
    }

    private func initialize(luma: UnsafeMutableRawPointer, stride: Int,
                            chroma: UnsafeMutableRawPointer, chromaStride: Int) throws {
        memset(luma, 96, stride * height)
        memset(chroma, 128, chromaStride * (height / 2))
        guard let context = CGContext(data: luma, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw RemoteError.invalid("Could not label the synthetic video.")
        }
        context.setFillColor(gray: 16.0 / 255.0, alpha: 1)
        context.fill(CGRect(x: 16, y: height - 88, width: 432, height: 64))
        let title = NSAttributedString(string: "SYNTHETIC 240 FPS", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo-Bold" as CFString, 32, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 235.0 / 255.0, alpha: 1)
        ])
        context.textPosition = CGPoint(x: 28, y: height - 68)
        CTLineDraw(CTLineCreateWithAttributedString(title), context)
    }
}
// BEGIN HostTransportReplay
/// Sends a bounded synthetic fixture through the same encrypted channel as display video.
final class HostTransportReplay: @unchecked Sendable {
    struct Configuration: @unchecked Sendable {
        let fixture: TransportReplayFixture
        let seconds: Int

        static func load(path: String, seconds rawSeconds: String?) throws -> Self {
            guard path.hasPrefix("/"), !path.utf8.contains(0) else {
                throw RemoteError.invalid("Invalid transport replay path.")
            }
            let seconds: Int
            if let rawSeconds {
                guard let value = Int(rawSeconds), (10...45).contains(value), String(value) == rawSeconds else {
                    throw RemoteError.invalid("Invalid transport replay duration.")
                }
                seconds = value
            } else {
                seconds = 30
            }
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            guard descriptor >= 0 else { throw RemoteError.invalid("Could not open the transport replay fixture.") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_size > 0, metadata.st_size <= TransportReplayFixture.maximumBytes else {
                throw RemoteError.invalid("Invalid transport replay fixture file.")
            }
            var data = Data()
            while true {
                let remaining = TransportReplayFixture.maximumBytes + 1 - data.count
                guard remaining > 0 else { throw RemoteError.invalid("Transport replay fixture is too large.") }
                guard let chunk = try handle.read(upToCount: min(remaining, 256 * 1024)), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            let fixture = try TransportReplayFixture.decode(data)
            guard let first = fixture.packets.first, first.isKeyframe else {
                throw RemoteError.invalid("Transport replay fixture must start with a sync frame.")
            }
            return Configuration(fixture: fixture, seconds: seconds)
        }
    }

    private enum Stage { case new, waitingRequest, waitingReady, offering, draining, finishing, done }

    private enum Failure: Int {
        case success = 0, invalidMessage, negotiationTimeout, sendFailure, drainTimeout, disconnected, invalidPacket
    }

    private struct Frame: Encodable {
        let timestampUs: UInt64
        let bytes: Int
        let keyframe: Bool
        let sendUptimeNs: UInt64
        var localSendDoneUptimeNs: UInt64?
        var ackUptimeNs: UInt64?
    }

    private struct Skips: Encodable {
        var schedulerLate = 0
        var localSendBusy = 0
        var creditsFull = 0
        var senderAdmissionFailed = 0

        var total: Int { schedulerLate + localSendBusy + creditsFull + senderAdmissionFailed }
    }

    private struct Report: Encodable {
        let version = 1
        let runID: UInt64
        let fixtureSHA256: String
        let seconds: Int
        let framesPerSecond = 60
        let maximumCredits = 3
        let directLAN: Bool
        let transportKind: Int
        let complete: Bool
        let failureCode: Int
        let startUptimeNs: UInt64
        let endUptimeNs: UInt64
        let offered: Int
        let skipped: Int
        let skipReasons: Skips
        let sent: Int
        let acknowledged: Int
        let frames: [Frame]
    }

    // Serializing all Debug replay candidates also orders their final atomic reports.
    private static let queue = DispatchQueue(label: "8Remote.transport-replay", qos: .userInteractive)
    private let configuration: Configuration
    private let runID = UInt64.random(in: 1...UInt64.max)
    private let directLAN: Bool
    private let transportKind: Int
    private let reportURL: URL?
    private let networkReportURL: URL?
    private weak var channel: SecureChannel?
    private let finished: (Bool) -> Void
    private var stage = Stage.new
    private var networkSampler: HostTransportNetworkSampler?
    private var timer: DispatchSourceTimer?
    private var credits = VideoCreditWindow(maximumCount: 3)
    private var frames: [Frame] = []
    private var acknowledged = 0
    private var offered = 0
    private var skips = Skips()
    private var sending = false
    private var startNs: UInt64 = 0
    private var drainDeadlineNs: UInt64 = 0
    private var frameLimit: Int { configuration.seconds * 60 }
    private var fixtureSHA256: String { configuration.fixture.digest.map { String(format: "%02x", $0) }.joined() }

    init(configuration: Configuration, directLAN: Bool, channel: SecureChannel, transportKind: Int = 0,
         reportURL: URL? = nil,
         networkReportURL: URL? = nil, finished: @escaping (Bool) -> Void) {
        self.configuration = configuration
        precondition(transportKind == 0 || transportKind == 1)
        self.directLAN = directLAN
        self.transportKind = transportKind
        self.reportURL = reportURL
        self.networkReportURL = networkReportURL
        self.channel = channel
        self.finished = finished
    }

    func authorized() {
        Self.queue.sync {
            guard stage == .new else { return }
            stage = .waitingRequest
            frames.reserveCapacity(frameLimit)
            let timer = DispatchSource.makeTimerSource(queue: Self.queue)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.schedule(deadline: .now() + .seconds(5))
            timer.resume()
        }
    }

    func receive(_ message: ChannelMessage) {
        let now = DispatchTime.now().uptimeNanoseconds
        // The channel serializes receives. Synchronous admission prevents a message backlog.
        Self.queue.sync {
            guard stage != .done, stage != .new else { return }
            // SecureChannel answers pings internally and forwards heartbeat replies.
            if case .pong = message { return }
            guard case .status(let bytes) = message, let control = try? TransportReplayControl.decode(bytes) else {
                end(.invalidMessage)
                return
            }
            switch control {
            case .request where stage == .waitingRequest:
                stage = .waitingReady
                schedule(after: 5)
                sendStatus(.begin(runID: runID, frameLimit: UInt32(frameLimit), framesPerSecond: 60,
                                  fixtureSHA256: configuration.fixture.digest))
            case .ready where stage == .waitingReady:
                stage = .offering
                startNs = now
                if transportKind == 0,
                   ProcessInfo.processInfo.environment["EIGHTREMOTE_TRANSPORT_NETWORK_METRICS"] == "1" {
                    let sampler = HostTransportNetworkSampler(
                        runID: runID, fixtureSHA256: fixtureSHA256, startNs: now, reportURL: networkReportURL
                    ) { [weak channel] in
                        channel?.startDebugDataTransferReport()
                    }
                    networkSampler = sampler
                    sampler.start()
                }
                timer?.schedule(deadline: .now(), leeway: .microseconds(100))
            case .ack(let timestamp) where stage == .offering || stage == .draining:
                guard acknowledged < frames.count, frames[acknowledged].timestampUs == timestamp,
                      (try? credits.acknowledge(timestampUs: timestamp, at: now)) != nil else {
                    end(.invalidMessage)
                    return
                }
                frames[acknowledged].ackUptimeNs = now
                acknowledged += 1
                finishIfDrained()
            default:
                end(.invalidMessage)
            }
        }
    }

    func cancel() {
        Self.queue.async {
            if self.stage == .new { self.stage = .done; return }
            self.end(.disconnected)
        }
    }

    private func schedule(after seconds: Int) {
        timer?.schedule(deadline: .now() + .seconds(seconds))
    }

    private func tick() {
        switch stage {
        case .waitingRequest, .waitingReady:
            end(.negotiationTimeout)
        case .draining, .finishing:
            end(.drainTimeout)
        case .offering:
            offer(at: DispatchTime.now().uptimeNanoseconds)
        case .new, .done:
            break
        }
    }

    private func offer(at now: UInt64) {
        let elapsedNs = now - startNs
        let currentSlot = min(frameLimit, Int(elapsedNs * 60 / 1_000_000_000))
        if currentSlot > offered {
            skips.schedulerLate += currentSlot - offered
            offered = currentSlot
        }
        // A timer delivery can be early. Only offer the current slot, never replay
        // the missed slots above or offer the same nominal slot twice.
        if offered == currentSlot && offered < frameLimit {
            offered += 1
            if sending {
                skips.localSendBusy += 1
            } else if credits.isFull {
                skips.creditsFull += 1
            } else {
                sendFrame(slot: offered)
            }
        }
        guard stage == .offering else { return }
        if offered == frameLimit {
            stage = .draining
            drainDeadlineNs = now + 3_000_000_000
            timer?.schedule(deadline: DispatchTime(uptimeNanoseconds: drainDeadlineNs))
            finishIfDrained()
        } else {
            // Round up so the deadline falls inside the next slot. The fixed origin
            // keeps callback lateness from accumulating across the run.
            let deadline = startNs + (UInt64(offered) * 1_000_000_000 + 59) / 60
            timer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .microseconds(100))
        }
    }

    private func sendFrame(slot: Int) {
        guard let channel else {
            skips.senderAdmissionFailed += 1
            end(.disconnected)
            return
        }
        let frameIndex = frames.count
        var packet = configuration.fixture.packets[frameIndex % configuration.fixture.packets.count]
        packet.timestampUs = UInt64(slot) * 1_000_000 / 60
        guard let payload = try? packet.encode() else {
            skips.senderAdmissionFailed += 1
            end(.invalidPacket)
            return
        }
        let sendNs = DispatchTime.now().uptimeNanoseconds
        guard (try? credits.sent(timestampUs: packet.timestampUs, at: sendNs)) != nil else {
            skips.senderAdmissionFailed += 1
            end(.invalidPacket)
            return
        }
        sending = true
        frames.append(Frame(timestampUs: packet.timestampUs, bytes: payload.count,
                            keyframe: packet.isKeyframe, sendUptimeNs: sendNs))
        channel.send(.video(payload)) { [weak self] success in
            let completedNs = DispatchTime.now().uptimeNanoseconds
            Self.queue.async { [weak self] in
                guard let self, self.stage == .offering || self.stage == .draining else { return }
                guard success else { self.end(.sendFailure); return }
                self.frames[frameIndex].localSendDoneUptimeNs = completedNs
                self.sending = false
                self.finishIfDrained()
            }
        }
    }

    private func finishIfDrained() {
        guard stage == .draining, !sending, credits.count == 0, acknowledged == frames.count else { return }
        guard DispatchTime.now().uptimeNanoseconds < drainDeadlineNs else { end(.drainTimeout); return }
        guard !frames.isEmpty else { end(.invalidPacket); return }
        stage = .finishing
        sendStatus(.finish(UInt32(frames.count)), finishing: true)
    }

    private func sendStatus(_ control: TransportReplayControl, finishing: Bool = false) {
        guard let channel else { end(.disconnected); return }
        channel.send(.status(control.encode())) { [weak self] success in
            Self.queue.async { [weak self] in
                guard let self, self.stage != .done else { return }
                guard success else { self.end(.sendFailure); return }
                if finishing { self.end(.success) }
            }
        }
    }

    private func end(_ failure: Failure) {
        guard stage != .done else { return }
        stage = .done
        timer?.cancel()
        timer = nil
        if failure != .success { channel?.close() }
        let endNs = DispatchTime.now().uptimeNanoseconds
        networkSampler?.stop(endNs: endNs, replayComplete: failure == .success)
        networkSampler = nil
        let report = Report(runID: runID, fixtureSHA256: fixtureSHA256,
                            seconds: configuration.seconds, directLAN: directLAN, transportKind: transportKind,
                            complete: failure == .success, failureCode: failure.rawValue,
                            startUptimeNs: startNs, endUptimeNs: endNs,
                            offered: offered, skipped: skips.total, skipReasons: skips, sent: frames.count,
                            acknowledged: acknowledged, frames: frames)
        let written: Bool
        do {
            let url: URL
            if let reportURL {
                url = reportURL
            } else {
                url = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
                    .appendingPathComponent("8Remote", isDirectory: true)
                    .appendingPathComponent("transport-host.json")
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(report).write(to: url, options: .atomic)
            written = true
        } catch {
            written = false
        }
        finished(failure == .success && written)
    }
}
/// Optional per-window Network.framework counters, with a separate bounded queue.
private final class HostTransportNetworkSampler: @unchecked Sendable {
    private enum Failure: Int { case none = 0, finalTimeout, sampleLimit, invalidReport }

    private struct Sample: Encodable {
        let windowStartNs: UInt64
        let collectRequestNs: UInt64
        let callbackNs: UInt64
        let durationSeconds: Double
        let sentApplicationByteCount: UInt64
        let receivedApplicationByteCount: UInt64
        let sentTransportByteCount: UInt64
        let receivedTransportByteCount: UInt64
        let retransmittedTransportByteCount: UInt64
        let receivedDuplicateByteCount: UInt64
        let receivedOutOfOrderByteCount: UInt64
        let smoothedRTTSeconds: Double
        let minimumRTTSeconds: Double
        let rttVarianceSeconds: Double
        let pathCount: Int

        init?(report: NWConnection.DataTransferReport, start: UInt64, request: UInt64, callback: UInt64) {
            let path = report.aggregatePathReport
            guard [report.duration, path.transportSmoothedRTT, path.transportMinimumRTT,
                   path.transportRTTVariance].allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
            windowStartNs = start
            collectRequestNs = request
            callbackNs = callback
            durationSeconds = report.duration
            sentApplicationByteCount = path.sentApplicationByteCount
            receivedApplicationByteCount = path.receivedApplicationByteCount
            sentTransportByteCount = path.sentTransportByteCount
            receivedTransportByteCount = path.receivedTransportByteCount
            retransmittedTransportByteCount = path.retransmittedTransportByteCount
            receivedDuplicateByteCount = path.receivedTransportDuplicateByteCount
            receivedOutOfOrderByteCount = path.receivedTransportOutOfOrderByteCount
            smoothedRTTSeconds = path.transportSmoothedRTT
            minimumRTTSeconds = path.transportMinimumRTT
            rttVarianceSeconds = path.transportRTTVariance
            pathCount = min(report.pathReports.count, 255)
        }
    }

    private struct Report: Encodable {
        let version = 1
        let runID: UInt64
        let fixtureSHA256: String
        let startUptimeNs: UInt64
        let endUptimeNs: UInt64
        let replayComplete: Bool
        let complete: Bool
        let failureCode: Int
        let collectionSkippedTicks: Int
        let uncoveredNanoseconds: UInt64
        let samples: [Sample]
    }

    private static let queue = DispatchQueue(label: "8Remote.transport-network-metrics", qos: .utility)
    private static var newestRunID: UInt64?
    private static let maximumSamples = 200
    private let runID: UInt64
    private let fixtureSHA256: String
    private let startNs: UInt64
    private let reportURL: URL?
    private let startReport: () -> NWConnection.PendingDataTransferReport?
    private var timer: DispatchSourceTimer?
    private var window: (start: UInt64, report: NWConnection.PendingDataTransferReport)?
    private var collecting = false
    private var end: (time: UInt64, replayComplete: Bool)?
    private var failure = Failure.none
    private var written = false
    private var skippedTicks = 0
    private var samples: [Sample] = []

    init(runID: UInt64, fixtureSHA256: String, startNs: UInt64, reportURL: URL?,
         startReport: @escaping () -> NWConnection.PendingDataTransferReport?) {
        self.runID = runID
        self.fixtureSHA256 = fixtureSHA256
        self.startNs = startNs
        self.reportURL = reportURL
        self.startReport = startReport
    }

    func start() {
        Self.queue.async {
            Self.newestRunID = self.runID
            self.samples.reserveCapacity(Self.maximumSamples)
            self.openWindow()
            guard self.failure == .none else { return }
            let timer = DispatchSource.makeTimerSource(queue: Self.queue)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250),
                           leeway: .milliseconds(5))
            self.timer = timer
            timer.resume()
        }
    }

    func stop(endNs: UInt64, replayComplete: Bool) {
        Self.queue.async {
            guard self.end == nil else { return }
            self.end = (endNs, replayComplete)
            self.stopTimer()
            if self.window != nil {
                self.collect()
            } else if !self.collecting {
                self.writeReport()
            }
            guard !self.written else { return }
            Self.queue.asyncAfter(deadline: .now() + .milliseconds(400)) {
                guard !self.written else { return }
                self.failure = .finalTimeout
                self.writeReport()
            }
        }
    }

    private func tick() {
        guard end == nil, failure == .none else { return }
        if collecting {
            skippedTicks += 1
        } else {
            collect()
        }
    }

    private func openWindow() {
        let started = DispatchTime.now().uptimeNanoseconds
        guard let pending = startReport() else {
            failure = .invalidReport
            stopTimer()
            return
        }
        window = (started, pending)
    }

    private func collect() {
        guard !collecting, let window else { return }
        self.window = nil
        collecting = true
        let requested = DispatchTime.now().uptimeNanoseconds
        window.report.collect(queue: Self.queue) { [weak self] report in
            guard let self, !self.written else { return }
            self.collecting = false
            let callback = DispatchTime.now().uptimeNanoseconds
            if let sample = Sample(report: report, start: window.start, request: requested, callback: callback) {
                self.samples.append(sample)
            } else {
                self.failure = .invalidReport
                self.stopTimer()
            }
            if self.end != nil {
                self.writeReport()
            } else if self.samples.count == Self.maximumSamples {
                self.failure = .sampleLimit
                self.stopTimer()
            } else if self.failure == .none {
                self.openWindow()
            }
        }
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func writeReport() {
        guard !written, let end else { return }
        written = true
        guard Self.newestRunID == runID else { return }
        var coveredNs: UInt64 = 0
        for sample in samples {
            let clippedStart = max(startNs, sample.windowStartNs)
            let clippedEnd = min(end.time, sample.collectRequestNs)
            if clippedEnd > clippedStart { coveredNs += clippedEnd - clippedStart }
        }
        // The request window is a local coverage bound, not a reconstruction of
        // exact kernel report boundaries. No sample claims unobserved intervals.
        let durationNs = end.time - startNs
        let report = Report(runID: runID, fixtureSHA256: fixtureSHA256, startUptimeNs: startNs,
                            endUptimeNs: end.time, replayComplete: end.replayComplete,
                            complete: failure == .none, failureCode: failure.rawValue,
                            collectionSkippedTicks: skippedTicks,
                            uncoveredNanoseconds: durationNs - min(durationNs, coveredNs), samples: samples)
        do {
            let url: URL
            if let reportURL {
                url = reportURL
            } else {
                url = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
                    .appendingPathComponent("8Remote", isDirectory: true)
                    .appendingPathComponent("transport-network.json")
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(report).write(to: url, options: .atomic)
        } catch {
            // A diagnostics write must never affect the replay connection or outcome.
        }
    }
}
// END HostTransportReplay
#endif

#if DEBUG
// BEGIN HostQualityProbe
/// Guarded-trial diagnostic only. It decodes the Host's own sent stream on a private
/// queue and compares it with the captured source. It keeps numeric luma PSNR for
/// sampled frames, and the luma of the last frame that still shows this run's
/// synthetic fixture marker. A frame without that marker is never stored.
final class HostQualityProbe: @unchecked Sendable {
    private struct Row: Encodable {
        let timestampUs: UInt64
        let keyframe: Int
        let bytes: Int
        let markerPixels: Int
        let psnrY: Double
    }

    private struct Report: Encodable {
        let version = 2
        let runID: Int
        let width: Int
        let height: Int
        let decodedFrames: Int
        let decodeErrors: Int
        let sourcesSkipped: Int
        let markerFrames: Int
        let sampled: [Row]
        let final: Row?
    }

    private let queue = DispatchQueue(label: "8Remote.host.quality-probe", qos: .utility)
    private let runID: UInt16
    private let width: Int
    private let height: Int
    // Capture-queue state. The encoder already retains these surfaces until its callback.
    private var sources: [UInt64: CVPixelBuffer] = [:]
    private let pendingLock = NSLock()
    private var pending = 0
    // Probe-queue state.
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var decodedFrames = 0
    private var decodeErrors = 0
    private var sourcesSkipped = 0
    private var markerFrames = 0
    private var rows: [Row] = []
    private var last: (source: Data, decoded: CVPixelBuffer, timestamp: UInt64, keyframe: Bool, bytes: Int, marker: UInt16)?
    private var finished = false

    init(runID: UInt16, width: Int, height: Int) {
        self.runID = runID
        self.width = width
        self.height = height
    }

    /// Capture queue.
    func submitted(timestamp: UInt64, image: CVPixelBuffer) {
        sources[timestamp] = image
        if sources.count > 8, let oldest = sources.keys.min() { sources.removeValue(forKey: oldest) }
    }

    /// Capture queue, for a frame that will be sent. The luma is copied here, so the
    /// probe never holds a capture surface beyond the encoder's own lifetime.
    func encoded(sample: CMSampleBuffer, timestamp: UInt64, keyframe: Bool, bytes: Int) {
        let surface = sources.removeValue(forKey: timestamp)
        for key in sources.keys where key < timestamp { sources.removeValue(forKey: key) }
        pendingLock.lock()
        let skip = pending >= 8
        pending += 1
        pendingLock.unlock()
        let source = skip ? nil : surface.flatMap { Self.luma($0, width: width, height: height) }
        nonisolated(unsafe) let item = sample
        queue.async { [self] in
            process(sample: item, source: source, skipped: skip, timestamp: timestamp, keyframe: keyframe, bytes: bytes)
            pendingLock.lock()
            pending -= 1
            pendingLock.unlock()
        }
    }

    func finish() {
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            var final: Row?
            let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("8Remote/quality-probe", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let last, let decoded = Self.luma(last.decoded, width: width, height: height),
               let psnr = Self.psnr(last.source, decoded, width: width, height: height) {
                final = Row(timestampUs: last.timestamp, keyframe: last.keyframe ? 1 : 0, bytes: last.bytes,
                            markerPixels: Int(last.marker), psnrY: psnr)
                try? last.source.write(to: directory.appendingPathComponent("final-source.y"), options: .atomic)
                try? decoded.write(to: directory.appendingPathComponent("final-decoded.y"), options: .atomic)
            }
            let report = Report(runID: Int(runID), width: width, height: height, decodedFrames: decodedFrames,
                                decodeErrors: decodeErrors, sourcesSkipped: sourcesSkipped, markerFrames: markerFrames,
                                sampled: rows, final: final)
            if let data = try? JSONEncoder().encode(report) {
                try? data.write(to: directory.appendingPathComponent("quality-probe.json"), options: .atomic)
            }
            last = nil
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
        }
    }

    private func process(sample: CMSampleBuffer, source: Data?, skipped: Bool, timestamp: UInt64,
                         keyframe: Bool, bytes: Int) {
        guard !finished else { return }
        guard let decoded = decode(sample) else {
            decodeErrors += 1
            return
        }
        decodedFrames += 1
        guard let source else {
            if skipped { sourcesSkipped += 1 }
            return
        }
        guard CVPixelBufferGetWidth(decoded) == width, CVPixelBufferGetHeight(decoded) == height,
              let marker = Self.marker(source, runID: runID, width: width, height: height) else { return }
        markerFrames += 1
        last = (source, decoded, timestamp, keyframe, bytes, marker)
        if markerFrames % 5 == 0, rows.count < 2_000, let decodedLuma = Self.luma(decoded, width: width, height: height),
           let psnr = Self.psnr(source, decodedLuma, width: width, height: height) {
            rows.append(Row(timestampUs: timestamp, keyframe: keyframe ? 1 : 0, bytes: bytes,
                            markerPixels: Int(marker), psnrY: psnr))
        }
    }

    private func decode(_ sample: CMSampleBuffer) -> CVPixelBuffer? {
        guard let description = sample.formatDescription else { return nil }
        if format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: description) }) ?? true {
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary
            var created: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                                               imageBufferAttributes: attributes, outputCallback: nil,
                                               decompressionSessionOut: &created) == noErr, let created else { return nil }
            session = created
            format = description
        }
        guard let session else { return nil }
        nonisolated(unsafe) var result: CVPixelBuffer?
        var info = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &info) {
            status, _, image, _, _ in
            if status == noErr { result = image }
        }
        return status == noErr ? result : nil
    }

    /// Tightly packed luma rows (width x height bytes).
    private static func luma(_ buffer: CVPixelBuffer, width: Int, height: Int) -> Data? {
        guard CVPixelBufferGetPlaneCount(buffer) == 2, CVPixelBufferGetWidthOfPlane(buffer, 0) == width,
              CVPixelBufferGetHeightOfPlane(buffer, 0) == height,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard stride >= width,
              let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        if stride == width { return Data(bytes: base, count: width * height) }
        var data = Data(capacity: width * height)
        for y in 0..<height { data.append(base + y * stride, count: width) }
        return data
    }

    /// Same cell sampling as the Viewer's response tracker.
    private static func marker(_ luma: Data, runID: UInt16, width: Int, height: Int) -> UInt16? {
        guard luma.count == width * height else { return nil }
        let rect = ScrollResponseMarker.normalizedRect
        let cellWidth = rect.width * Double(width) / Double(ScrollResponseMarker.columns)
        let cellHeight = rect.height * Double(height) / Double(ScrollResponseMarker.rows)
        guard cellWidth >= 8, cellHeight >= 8 else { return nil }
        return luma.withUnsafeBytes { raw -> UInt16? in
            let base = raw.bindMemory(to: UInt8.self)
            var values: [UInt8] = []
            for row in 0..<ScrollResponseMarker.rows {
                let y = Int(rect.minY * Double(height) + (Double(row) + 0.5) * cellHeight)
                for column in 0..<ScrollResponseMarker.columns {
                    let x = Int(rect.minX * Double(width) + (Double(column) + 0.5) * cellWidth)
                    guard (1..<(width - 1)).contains(x), (1..<(height - 1)).contains(y) else { return nil }
                    let center = y * width + x
                    let cross = [base[center], base[center - 1], base[center + 1], base[center - width], base[center + width]]
                    values.append(cross.sorted()[2])
                }
            }
            return ScrollResponseMarker.decode(luma: values, runID: runID)
        }
    }

    private static func psnr(_ first: Data, _ second: Data, width: Int, height: Int) -> Double? {
        let count = width * height
        guard first.count == count, second.count == count else { return nil }
        return first.withUnsafeBytes { rawA -> Double in
            second.withUnsafeBytes { rawB -> Double in
                let a = rawA.bindMemory(to: UInt8.self).baseAddress!
                let b = rawB.bindMemory(to: UInt8.self).baseAddress!
                var rowA = [Float](repeating: 0, count: width)
                var rowB = [Float](repeating: 0, count: width)
                var total = 0.0
                for y in 0..<height {
                    vDSP_vfltu8(a + y * width, 1, &rowA, 1, vDSP_Length(width))
                    vDSP_vfltu8(b + y * width, 1, &rowB, 1, vDSP_Length(width))
                    vDSP_vsub(rowB, 1, rowA, 1, &rowA, 1, vDSP_Length(width))
                    var sum: Float = 0
                    vDSP_svesq(rowA, 1, &sum, vDSP_Length(width))
                    total += Double(sum)
                }
                let mse = total / Double(count)
                return mse <= 0 ? 99 : 10 * log10(255 * 255 / mse)
            }
        }
    }
}
// END HostQualityProbe
#endif

#if DEBUG
import Combine
import Foundation
import Network

struct DebugDatagramConfiguration {
    let host: String
    let port: NWEndpoint.Port
    let secret: Data
    let runID: Data
    let seconds: Int

    init(environment: [String: String], allowLoopbackForTesting: Bool = false) throws {
        guard environment["EIGHTREMOTE_DATAGRAM_PROBE"] == "1", let rawHost = environment["EIGHTREMOTE_DATAGRAM_HOST"],
              let host = LocalRouteAddress.normalized(rawHost) ?? (allowLoopbackForTesting && rawHost == "127.0.0.1" ? rawHost : nil),
              let rawPort = environment["EIGHTREMOTE_DATAGRAM_PORT"], let port = UInt16(rawPort), port > 0,
              let secret = environment["EIGHTREMOTE_DATAGRAM_SECRET"].flatMap({ Data(base64Encoded: $0) }), secret.count == 32,
              let run = environment["EIGHTREMOTE_DATAGRAM_RUN_ID"], run.count == 32,
              let seconds = environment["EIGHTREMOTE_DATAGRAM_SECONDS"].flatMap(Int.init), (10...310).contains(seconds) else {
            throw RemoteError.invalid("Invalid private datagram test configuration.")
        }
        var bytes = Data()
        for index in stride(from: 0, to: run.count, by: 2) {
            let a = run.index(run.startIndex, offsetBy: index), b = run.index(a, offsetBy: 2)
            guard let value = UInt8(run[a..<b], radix: 16) else { throw RemoteError.invalid("Invalid datagram run identifier.") }
            bytes.append(value)
        }
        self.host = host; self.port = NWEndpoint.Port(rawValue: port)!
        self.secret = secret; self.runID = bytes; self.seconds = seconds
    }
}

// BEGIN DebugDatagramPacer
enum DebugDatagramPacer {
    static func slot(elapsedNanoseconds: UInt64, limit: Int) -> Int {
        min(limit, Int(elapsedNanoseconds / 1_000_000_000) * 60
            + Int((elapsedNanoseconds % 1_000_000_000) * 60 / 1_000_000_000))
    }

    static func deadlineOffset(nextSlot: Int) -> UInt64 {
        (UInt64(nextSlot) * 1_000_000_000 + 59) / 60
    }
}
// END DebugDatagramPacer

struct DebugDatagramCompletionLedger {
    private(set) var completed: Set<Int> = []
    private(set) var completedKeyframes = 0
    private(set) var outOfOrderCompletions = 0
    private var highest = 0

    mutating func record(logicalID: Int, keyframe: Bool, limit: Int) -> Bool {
        guard (1...limit).contains(logicalID), completed.insert(logicalID).inserted else { return false }
        if logicalID < highest { outOfOrderCompletions += 1 }
        highest = max(highest, logicalID)
        if keyframe { completedKeyframes += 1 }
        return true
    }

    func missing(sentFrames: Int) -> (ids: [Int], omitted: Int) {
        guard sentFrames > 0 else { return ([], 0) }
        let all = (1...sentFrames).filter { !completed.contains($0) }
        return (Array(all.prefix(64)), max(0, all.count - 64))
    }
}

final class DebugDatagramEndpoint: @unchecked Sendable {
    private let queue = DispatchQueue(label: "8Remote.datagram-test", qos: .userInteractive)
    private let io = DispatchQueue(label: "8Remote.datagram-report", qos: .utility)
    private let configuration: DebugDatagramConfiguration
    private let environment: [String: String]
    private let fixture: TransportReplayFixture?
    private let output: URL
    private var connection: NWConnection?
    private var listener: NWListener?
    private var peers: [NWConnection] = []
    private var timer: DispatchSourceTimer?
    private var pacer: DispatchSourceTimer?
    private var sealer: DebugDatagramCodec.Sealer
    private var opener: DebugDatagramCodec.Opener
    private var assembly = DebugDatagramCodec.Reassembler()
    private struct Control: Codable, Equatable {
        let version: Int
        let kind: Int
        let runID: String
        let fixtureSHA256: String
        let sentFrames: Int
        let sentFragments: Int
    }
    private var started = DispatchTime.now().uptimeNanoseconds
    private var measurementStarted: UInt64?
    private var finishReceivedAt: UInt64?
    private var finishControl: Control?
    private var fixtureDigest = ""
    private var sentFragments = 0
    private var finishingAt: UInt64?
    private var finishRepeats = 0
    private var lastFinishSend: UInt64 = 0
    private var authenticated = false
    private var stopped = false
    private var offered = 0, skipped = 0, sent = 0, received = 0, fragments = 0, rejected = 0, bytes = 0
    private var inFlight = 0
    private var lastHello: UInt64 = 0
    private var lastReport: UInt64 = 0
    private var firstCompleteReceipt: UInt64?
    private var preReadyDrops = 0
    private var sendFailures = 0
    private var lastReceipt: UInt64?
    private var completionLedger = DebugDatagramCompletionLedger()
    private var gapMaximum = 0.0
    private var gaps = 0
    private var latestReport: Data?
    private var writing = false

    init(configuration: DebugDatagramConfiguration, environment: [String: String],
         fixture: TransportReplayFixture?, reportURL: URL) throws {
        self.configuration = configuration; self.environment = environment; self.fixture = fixture; output = reportURL
        fixtureDigest = fixture?.digest.map { String(format: "%02x", $0) }.joined() ?? ""
        sealer = try .init(secret: configuration.secret, runID: configuration.runID,
                           direction: fixture == nil ? .viewerToHost : .hostToViewer)
        opener = try .init(secret: configuration.secret, runID: configuration.runID,
                           direction: fixture == nil ? .hostToViewer : .viewerToHost)
    }

    func start() throws {
        let parameters = try fixture == nil ? QuicReplayTransport.clientParameters(environment: environment) :
            QuicReplayTransport.serverParameters(environment: environment)
        guard let quic = parameters.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options else {
            throw RemoteError.invalid("QUIC unavailable.")
        }
        quic.isDatagram = true; quic.maxDatagramFrameSize = 1200
        if fixture != nil {
            parameters.requiredLocalEndpoint = .hostPort(host: .init(configuration.host), port: configuration.port)
            if configuration.host != "127.0.0.1" { parameters.prohibitedInterfaceTypes = [.cellular, .loopback, .other] }
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] peer in
                guard let self, self.connection == nil, !self.stopped else { peer.cancel(); return }
                self.attach(peer)
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.end(complete: false) }
            }
            listener.start(queue: queue)
        } else {
            let peer = NWConnection(host: .init(configuration.host), port: configuration.port, using: parameters)
            queue.async { self.attach(peer) }
        }
        queue.async {
            self.started = DispatchTime.now().uptimeNanoseconds
            self.report(complete: false)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer; timer.resume()
        }
    }

    var isStopped: Bool { queue.sync { stopped } }

    func stop() { queue.async { self.end(complete: false) } }

    private func attach(_ peer: NWConnection) {
        connection = peer
        peer.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer, !self.stopped else { return }
            switch state {
            case .ready:
                guard let metadata = peer.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                      metadata.usableDatagramFrameSize >= 1188 else { self.end(complete: false); return }
                self.receive(peer)
            case .failed:
                if self.fixture != nil || self.finishReceivedAt == nil { self.end(complete: false) }
            default: break
            }
        }
        peer.start(queue: queue)
    }

    private func receive(_ peer: NWConnection) {
        peer.receiveMessage { [weak self, weak peer] data, _, complete, error in
            guard let self, let peer, !self.stopped else { return }
            guard error == nil, complete, let data else {
                if self.fixture != nil || self.finishReceivedAt == nil { self.end(complete: false) }
                return
            }
            do {
                let fragment = try self.opener.open(data)
                self.fragments += 1; self.bytes += data.count
                if fragment.frameID == 1 {
                    guard fragment.count == 1, fragment.payload.count <= 256 else { throw DebugDatagramCodec.Failure.invalid }
                    let control = try JSONDecoder().decode(Control.self, from: fragment.payload)
                    guard control.version == 1, control.runID == self.runIDHex else { throw DebugDatagramCodec.Failure.invalid }
                    if self.fixture != nil {
                        guard control.kind == 1, control.fixtureSHA256.isEmpty,
                              control.sentFrames == 0, control.sentFragments == 0 else { throw DebugDatagramCodec.Failure.invalid }
                        if !self.authenticated {
                            self.authenticated = true
                            self.measurementStarted = DispatchTime.now().uptimeNanoseconds
                            self.startPacer()
                        }
                        self.sendControl(kind: 2)
                    } else if control.kind == 2 {
                        guard control.fixtureSHA256.count == 64,
                              control.fixtureSHA256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                              control.sentFrames == 0, control.sentFragments == 0 else { throw DebugDatagramCodec.Failure.invalid }
                        if self.authenticated {
                            guard self.fixtureDigest == control.fixtureSHA256 else { throw DebugDatagramCodec.Failure.invalid }
                        } else {
                            self.fixtureDigest = control.fixtureSHA256
                            self.authenticated = true
                            self.measurementStarted = DispatchTime.now().uptimeNanoseconds
                        }
                    } else if control.kind == 3 {
                        guard self.authenticated, control.fixtureSHA256 == self.fixtureDigest,
                              control.sentFrames > 0, control.sentFrames <= self.configuration.seconds * 60,
                              control.sentFrames >= self.received, control.sentFragments >= control.sentFrames,
                              control.sentFragments <= control.sentFrames * 1840 else { throw DebugDatagramCodec.Failure.invalid }
                        if let previous = self.finishControl {
                            guard previous == control else { throw DebugDatagramCodec.Failure.invalid }
                        } else {
                            self.finishControl = control
                            self.finishReceivedAt = DispatchTime.now().uptimeNanoseconds
                        }
                    } else { throw DebugDatagramCodec.Failure.invalid }
                } else if self.fixture == nil, self.authenticated,
                          fragment.frameID >= 2, fragment.frameID <= UInt64(self.configuration.seconds * 60 + 1),
                          let packet = try self.assembly.assemble(fragment, at: DispatchTime.now().uptimeNanoseconds) {
                    let decoded = try VideoPacket.decode(packet)
                    guard self.completionLedger.record(logicalID: Int(fragment.frameID - 1),
                                                       keyframe: decoded.isKeyframe,
                                                       limit: self.configuration.seconds * 60) else {
                        throw DebugDatagramCodec.Failure.invalid
                    }
                    guard fragment.frameID - 1 <= UInt64(self.configuration.seconds * 60) else {
                        throw DebugDatagramCodec.Failure.invalid
                    }
                    let now = DispatchTime.now().uptimeNanoseconds
                    if let previous = self.lastReceipt {
                        let gap = Double(now - previous) / 1_000_000
                        self.gapMaximum = max(self.gapMaximum, gap); if gap > 25 { self.gaps += 1 }
                    }
                    self.firstCompleteReceipt = self.firstCompleteReceipt ?? now
                    self.lastReceipt = now; self.received += 1
                } else if !self.authenticated {
                    self.preReadyDrops += 1
                }
            } catch { self.rejected += 1 }
            self.receive(peer)
        }
    }

    private func send(_ datagrams: [Data], index: Int = 0, finished: @escaping () -> Void) {
        guard !stopped, let connection else { finished(); return }
        guard index < datagrams.count else { finished(); return }
        guard datagrams[index].count <= 1188 else { rejected += 1; finished(); return }
        connection.send(content: datagrams[index], contentContext: .init(identifier: "fixture", expiration: 50),
                        isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.sendFailures += 1 }
            self.send(datagrams, index: index + 1, finished: finished)
        })
    }

    private var runIDHex: String { configuration.runID.map { String(format: "%02x", $0) }.joined() }

    private func sendControl(kind: Int) {
        let control = Control(version: 1, kind: kind, runID: runIDHex,
                              fixtureSHA256: kind == 1 ? "" : fixtureDigest,
                              sentFrames: kind == 3 ? sent : 0,
                              sentFragments: kind == 3 ? sentFragments : 0)
        guard let data = try? JSONEncoder().encode(control),
              let parts = try? sealer.seal(frameID: 1, payload: data) else { return }
        send(parts) {}
    }

    private func tick() {
        guard !stopped else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        do { try assembly.expire(at: now) }
        catch { end(complete: false); return }
        guard let origin = measurementStarted else {
            if now - started >= 8_000_000_000 { end(complete: false); return }
            if fixture == nil, connection?.state == .ready, now - lastHello >= 300_000_000 {
                lastHello = now; sendControl(kind: 1)
            }
            return
        }
        let elapsed = Double(now - origin) / 1e9
        if fixture == nil {
            if let finishReceivedAt, now - finishReceivedAt >= 1_000_000_000 {
                end(complete: finishControl.map {
                    received > 0 && received <= $0.sentFrames
                } == true)
                return
            }
            if elapsed >= Double(configuration.seconds) + 5 { end(complete: false); return }
        } else if fixture != nil {
            if elapsed >= Double(configuration.seconds) {
                let limit = configuration.seconds * 60
                if offered < limit { skipped += limit - offered; offered = limit }
                if inFlight == 0 {
                    finishingAt = finishingAt ?? now
                    if finishRepeats < 3, now - lastFinishSend >= 150_000_000 {
                        lastFinishSend = now; finishRepeats += 1; sendControl(kind: 3)
                    }
                    if let finishingAt, now - finishingAt >= 500_000_000 {
                        end(complete: finishRepeats == 3); return
                    }
                } else if elapsed >= Double(configuration.seconds) + 2 { end(complete: false); return }
            }
        }
        if now - lastReport >= 1_000_000_000 { lastReport = now; report(complete: false) }
    }

    private func startPacer() {
        guard pacer == nil, fixture != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.offerVideo() }
        pacer = timer
        timer.schedule(deadline: .now(), leeway: .microseconds(100))
        timer.resume()
    }

    private func offerVideo() {
        guard !stopped, let origin = measurementStarted, let fixture else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let limit = configuration.seconds * 60
        let current = DebugDatagramPacer.slot(elapsedNanoseconds: now - origin, limit: limit)
        if current > offered { skipped += current - offered; offered = current }
        if offered == current, offered < limit {
            offered += 1
            if inFlight >= 3 { skipped += 1 }
            else {
                var packet = fixture.packets[sent % fixture.packets.count]
                packet.timestampUs = UInt64(offered) * 1_000_000 / 60
                if let payload = try? packet.encode(), let parts = try? sealer.seal(frameID: UInt64(sent + 2), payload: payload) {
                    sent += 1; sentFragments += parts.count; inFlight += 1
                    send(parts) { self.inFlight -= 1 }
                } else { skipped += 1 }
            }
        }
        if offered < limit {
            pacer?.schedule(deadline: DispatchTime(uptimeNanoseconds: origin + DebugDatagramPacer.deadlineOffset(nextSlot: offered)),
                            leeway: .microseconds(100))
        } else {
            pacer?.cancel()
            pacer = nil
        }
    }

    private func end(complete: Bool) {
        guard !stopped else { return }
        stopped = true; timer?.cancel(); timer = nil; pacer?.cancel(); pacer = nil
        connection?.cancel(); listener?.cancel(); peers.forEach { $0.cancel() }
        report(complete: complete)
    }

    private func report(complete: Bool) {
        let missing = stopped && fixture == nil ? completionLedger.missing(sentFrames: finishControl?.sentFrames ?? 0) : (ids: [], omitted: 0)
        let report: [String: Any] = [
            "version": 2, "runID": configuration.runID.map { String(format: "%02x", $0) }.joined(),
            "complete": complete, "active": !stopped, "seconds": configuration.seconds,
            "elapsedSeconds": Double(DispatchTime.now().uptimeNanoseconds - (measurementStarted ?? started)) / 1e9,
            "fixtureSHA256": fixtureDigest, "finishReceived": finishControl != nil,
            "expectedSentFrames": finishControl?.sentFrames ?? 0,
            "expectedSentFragments": finishControl?.sentFragments ?? 0, "sentFragments": sentFragments,
            "authenticated": authenticated, "offeredSlots": offered, "skippedSlots": skipped,
            "sentFrames": sent, "completedFrames": received, "receivedFragments": fragments,
            "missingLogicalFrameIDs": missing.ids, "missingFrameIDsOmitted": missing.omitted,
            "completedKeyframes": completionLedger.completedKeyframes,
            "outOfOrderCompletions": completionLedger.outOfOrderCompletions,
            "preReadyDrops": preReadyDrops, "localSendFailures": sendFailures,
            "receiptSpanSeconds": firstCompleteReceipt.flatMap { first in lastReceipt.map { Double($0 - first) / 1e9 } } ?? 0,
            "receivedBytes": bytes, "rejectedDatagrams": rejected, "partialFrames": assembly.partialFrameCount,
            "expiredFrames": assembly.expiredFrameCount, "maximumReceiptGapMs": gapMaximum, "receiptGapsOver25Ms": gaps]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        latestReport = data
        guard !writing else { return }
        writing = true
        writeNext()
    }

    private func writeNext() {
        guard let data = latestReport else { writing = false; return }
        latestReport = nil
        io.async {
            try? FileManager.default.createDirectory(at: self.output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: self.output, options: .atomic)
            self.queue.async { self.writeNext() }
        }
    }
}

@MainActor
final class DebugDatagramTransportClient: ObservableObject {
    @Published private(set) var state = "Idle"
    private var endpoint: DebugDatagramEndpoint?
    static var reportURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("8Remote/datagram-probe.json")
    }

    func start(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard endpoint == nil else { return }
        let config = try DebugDatagramConfiguration(environment: environment)
        let endpoint = try DebugDatagramEndpoint(configuration: config, environment: environment,
                                                fixture: nil, reportURL: Self.reportURL)
        self.endpoint = endpoint
        try endpoint.start()
        state = "Synthetic QUIC datagram test — no screen or input"
    }

    func stop() { endpoint?.stop(); endpoint = nil; state = "Stopped" }
}
#endif

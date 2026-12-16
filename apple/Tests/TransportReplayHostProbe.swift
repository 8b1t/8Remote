import Foundation
import Network

@main
struct TransportReplayHostProbe {
    enum Trial: String {
        case valid, wrongAck, incompatible
    }

    struct Report: Decodable {
        struct Skips: Decodable {
            let schedulerLate: Int
            let localSendBusy: Int
            let creditsFull: Int
            let senderAdmissionFailed: Int
        }

        struct Frame: Decodable {
            let timestampUs: UInt64
            let sendUptimeNs: UInt64
            let localSendDoneUptimeNs: UInt64?
            let ackUptimeNs: UInt64?
        }

        let version: Int
        let runID: UInt64
        let fixtureSHA256: String
        let offered: Int
        let skipped: Int
        let complete: Bool
        let failureCode: Int
        let startUptimeNs: UInt64
        let endUptimeNs: UInt64
        let sent: Int
        let acknowledged: Int
        let skipReasons: Skips
        let frames: [Frame]
    }

    struct NetworkReport: Decodable {
        struct Sample: Decodable {
            let windowStartNs: UInt64
            let collectRequestNs: UInt64
            let callbackNs: UInt64
            let durationSeconds: Double
            let sentApplicationByteCount: UInt64
            let receivedApplicationByteCount: UInt64
            let pathCount: Int
        }

        let version: Int
        let runID: UInt64
        let fixtureSHA256: String
        let startUptimeNs: UInt64
        let endUptimeNs: UInt64
        let replayComplete: Bool
        let complete: Bool
        let failureCode: Int
        let uncoveredNanoseconds: UInt64
        let samples: [Sample]
    }

    final class Receiver: @unchecked Sendable {
        private let queue = DispatchQueue(label: "transport-replay.probe.receiver")
        private let trial: Trial
        private let fixture: TransportReplayFixture
        private var received: [UInt64] = []
        private var held: [UInt64] = []
        private var holding = false
        private var runID: UInt64?
        private var done = false
        private(set) var maximumHeld = 0
        let finished = DispatchSemaphore(value: 0)

        init(trial: Trial, fixture: TransportReplayFixture) {
            self.trial = trial
            self.fixture = fixture
        }

        func handle(_ message: ChannelMessage, viewer: SecureChannel) {
            queue.sync {
                switch message {
                case .status(let bytes):
                    guard let control = try? TransportReplayControl.decode(bytes) else {
                        preconditionFailure("Unexpected receiver status")
                    }
                    switch control {
                    case .begin(let id, let limit, let fps, let digest):
                        precondition(runID == nil && id != 0 && limit == 600 && fps == 60 && digest == fixture.digest)
                        runID = id
                        viewer.send(.status(TransportReplayControl.ready.encode()))
                    case .finish(let count):
                        precondition(trial == .valid && !done && !holding && Int(count) == received.count)
                        done = true
                        finished.signal()
                    default:
                        preconditionFailure("Unexpected replay control")
                    }
                case .video(let data):
                    guard let packet = try? VideoPacket.decode(data) else {
                        preconditionFailure("Malformed fixture packet")
                    }
                    precondition(runID != nil && received.count < 600)
                    precondition(received.last.map { packet.timestampUs > $0 } ?? true)
                    let template = fixture.packets[received.count % fixture.packets.count]
                    precondition(packet.avcc == template.avcc && packet.isKeyframe == template.isKeyframe)
                    received.append(packet.timestampUs)
                    switch trial {
                    case .wrongAck:
                        precondition(received.count == 1)
                        viewer.send(.status(TransportReplayControl.ack(packet.timestampUs + 1).encode()))
                    case .valid:
                        if received.count == 30 {
                            holding = true
                            queue.asyncAfter(deadline: .now() + .milliseconds(95)) { [weak self, weak viewer] in
                                guard let self, let viewer else { return }
                                self.holding = false
                                for timestamp in self.held {
                                    viewer.send(.status(TransportReplayControl.ack(timestamp).encode()))
                                }
                                self.held.removeAll()
                            }
                        }
                        if holding {
                            held.append(packet.timestampUs)
                            maximumHeld = max(maximumHeld, held.count)
                            precondition(held.count <= 3)
                        } else {
                            viewer.send(.status(TransportReplayControl.ack(packet.timestampUs).encode()))
                        }
                    case .incompatible:
                        preconditionFailure("Non-opt-in viewer received fixture media")
                    }
                case .pong:
                    break
                default:
                    preconditionFailure("Unexpected channel message")
                }
            }
        }

        func snapshot() -> (UInt64?, [UInt64], Int) {
            queue.sync { (runID, received, maximumHeld) }
        }
    }

    private static func wait(_ semaphore: DispatchSemaphore, seconds: Int, reason: String) throws {
        guard semaphore.wait(timeout: .now() + .seconds(seconds)) == .success else {
            throw RemoteError.invalid(reason)
        }
    }

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let packets = (0...2).map { index in
            let keyframe = index == 0
            let sets: [Data] = keyframe ? [Data([0x67]), Data([0x68])] : []
            let nal: [UInt8] = [0, 0, 0, 2, keyframe ? 0x65 : 0x41, UInt8(index)]
            return VideoPacket(timestampUs: UInt64(index + 1), width: 16, height: 16,
                               isKeyframe: keyframe, parameterSets: sets, avcc: Data(nal))
        }
        let fixture = try TransportReplayFixture(packets: packets)
        let fixtureURL = directory.appendingPathComponent("fixture.bin")
        try fixture.encode().write(to: fixtureURL)
        let configuration = try HostTransportReplay.Configuration.load(path: fixtureURL.path, seconds: "10")
        let identifiers = try [Trial.valid, .wrongAck, .incompatible].map {
            try run($0, configuration: configuration, directory: directory)
        }
        precondition(Set(identifiers).count == 3)
    }

    private static func run(_ trial: Trial, configuration: HostTransportReplay.Configuration, directory: URL) throws -> UInt64 {
        let url = directory.appendingPathComponent(trial.rawValue + ".json")
        let networkURL = directory.appendingPathComponent(trial.rawValue + "-network.json")
        let socketQueue = DispatchQueue(label: "transport-replay.probe.listener")
        let parameters = SecureChannel.tcpParameters()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let receiver = Receiver(trial: trial, fixture: configuration.fixture)
        let listening = DispatchSemaphore(value: 0)
        let hostFinished = DispatchSemaphore(value: 0)
        let secret = Data(repeating: 0x74, count: 32)
        var host: SecureChannel?
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.signal() }
        }
        listener.newConnectionHandler = { connection in
            guard host == nil else { connection.cancel(); return }
            let channel = SecureChannel(connection: connection, role: .host, secret: secret)
            host = channel
            let replay = HostTransportReplay(configuration: configuration, directLAN: false, channel: channel,
                                             reportURL: url, networkReportURL: networkURL) { complete in
                precondition(complete == (trial == .valid))
                hostFinished.signal()
            }
            channel.onReady = { replay.authorized() }
            channel.onMessage = { replay.receive($0) }
            channel.onClose = { _ in replay.cancel() }
            channel.start()
        }
        listener.start(queue: socketQueue)
        defer { listener.cancel(); socketQueue.sync { host?.close() } }
        try wait(listening, seconds: 3, reason: "Listener did not become ready.")
        guard let port = listener.port else { throw RemoteError.invalid("Loopback port unavailable.") }
        let viewer = SecureChannel(
            connection: NWConnection(host: "127.0.0.1", port: port, using: SecureChannel.tcpParameters()),
            role: .viewer, secret: secret)
        defer { viewer.close() }
        viewer.onReady = { [weak viewer] in
            let request = trial == .incompatible ? VideoFeedback.request.encode() : TransportReplayControl.request.encode()
            viewer?.send(.status(request))
        }
        viewer.onMessage = { [weak viewer] message in
            if let viewer { receiver.handle(message, viewer: viewer) }
        }
        viewer.start()
        try wait(hostFinished, seconds: trial == .valid ? 15 : 5, reason: "No host replay result.")
        if trial == .valid {
            try wait(receiver.finished, seconds: 3, reason: "Viewer did not receive replay completion.")
        }
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: url))
        let expectedDigest = configuration.fixture.digest.map { String(format: "%02x", $0) }.joined()
        precondition(report.version == 1 && report.runID != 0 && report.fixtureSHA256 == expectedDigest)
        precondition(report.offered == report.sent + report.skipped && report.frames.count == report.sent)
        let skips = report.skipReasons
        precondition(skips.schedulerLate + skips.localSendBusy + skips.creditsFull + skips.senderAdmissionFailed
                     == report.skipped && skips.senderAdmissionFailed == 0)
        let (observedID, timestamps, maximumHeld) = receiver.snapshot()
        switch trial {
        case .valid:
            precondition(report.complete && report.failureCode == 0 && report.offered == 600)
            precondition(report.endUptimeNs - report.startUptimeNs >= 9_950_000_000
                         && report.endUptimeNs - report.startUptimeNs <= 13_050_000_000)
            precondition(report.runID == observedID && report.sent == report.acknowledged && report.sent > 500)
            precondition(skips.creditsFull > 0 && maximumHeld == 3)
            precondition(report.frames.map(\.timestampUs) == timestamps)
            var firstUnacknowledged = 0
            for (index, frame) in report.frames.enumerated() {
                guard let localDone = frame.localSendDoneUptimeNs, let ack = frame.ackUptimeNs else {
                    preconditionFailure("Complete report lacks send completion or receipt ACK")
                }
                precondition(localDone >= frame.sendUptimeNs && ack >= frame.sendUptimeNs)
                while firstUnacknowledged < index,
                      let previousAck = report.frames[firstUnacknowledged].ackUptimeNs, previousAck <= frame.sendUptimeNs {
                    firstUnacknowledged += 1
                }
                precondition(index - firstUnacknowledged < 3)
                if index > 0 {
                    precondition(report.frames[index - 1].localSendDoneUptimeNs! <= frame.sendUptimeNs)
                }
            }
        case .wrongAck:
            precondition(!report.complete && report.failureCode == 1 && report.acknowledged == 0)
            precondition(report.sent >= 1 && report.sent <= 3 && report.runID == observedID)
        case .incompatible:
            precondition(!report.complete && report.failureCode == 1 && report.startUptimeNs == 0)
            precondition(report.offered == 0 && report.sent == 0 && report.acknowledged == 0 && observedID == nil)
        }
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_TRANSPORT_NETWORK_METRICS"] == "1" {
            if trial == .valid { try checkNetworkReport(at: networkURL, host: report) }
            if trial == .incompatible { precondition(!FileManager.default.fileExists(atPath: networkURL.path)) }
        } else {
            precondition(!FileManager.default.fileExists(atPath: networkURL.path))
        }
        print("PASS \(trial.rawValue): offered \(report.offered), sent \(report.sent), received \(report.acknowledged), credit skips \(skips.creditsFull)")
        return report.runID
    }

    private static func checkNetworkReport(at url: URL, host: Report) throws {
        let deadline = DispatchTime.now() + .seconds(2)
        while !FileManager.default.fileExists(atPath: url.path) && DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let network = try JSONDecoder().decode(NetworkReport.self, from: Data(contentsOf: url))
        precondition(network.version == 1 && network.runID == host.runID && network.fixtureSHA256 == host.fixtureSHA256)
        precondition(network.startUptimeNs == host.startUptimeNs && network.endUptimeNs == host.endUptimeNs)
        precondition(network.replayComplete && network.complete && network.failureCode == 0)
        precondition((20...200).contains(network.samples.count))
        var previousCallback = network.startUptimeNs
        var coverage: UInt64 = 0
        var sent: UInt64 = 0
        var received: UInt64 = 0
        for sample in network.samples {
            precondition(previousCallback <= sample.windowStartNs && sample.windowStartNs <= sample.collectRequestNs
                         && sample.collectRequestNs <= sample.callbackNs)
            precondition(sample.durationSeconds.isFinite && sample.durationSeconds >= 0 && (0...255).contains(sample.pathCount))
            previousCallback = sample.callbackNs
            let coveredEnd = min(network.endUptimeNs, sample.collectRequestNs)
            if coveredEnd > sample.windowStartNs { coverage += coveredEnd - sample.windowStartNs }
            sent += sample.sentApplicationByteCount
            received += sample.receivedApplicationByteCount
        }
        precondition(coverage + network.uncoveredNanoseconds == network.endUptimeNs - network.startUptimeNs)
        precondition(sent > 0 && received > 0)
        print("PASS NWConnection transfer reports: \(network.samples.count) windows, sent \(sent) bytes, received \(received) bytes")
    }
}

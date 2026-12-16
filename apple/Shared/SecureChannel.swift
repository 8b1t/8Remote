import Foundation
import Network

enum ChannelMessage {
    case video(Data), input(Data), status(Data), ping(Data), pong(Data), ready, disconnect
    var byteCount: Int {
        switch self {
        case .video(let d), .input(let d), .status(let d), .ping(let d), .pong(let d): return d.count + 1
        case .ready, .disconnect: return 1
        }
    }
    var payload: Data {
        switch self {
        case .video(let data): return Data([1]) + data
        case .input(let data): return Data([2]) + data
        case .status(let data): return Data([3]) + data
        case .ping(let data): return Data([4]) + data
        case .pong(let data): return Data([5]) + data
        case .ready: return Data([6])
        case .disconnect: return Data([7])
        }
    }
    static func parse(_ payload: Data) throws -> Self {
        guard let type = payload.first else { throw RemoteError.invalid("Empty message.") }
        let data = Data(payload.dropFirst())
        switch type {
        case 1: guard data.count <= VideoPacket.maximumBytes else { throw RemoteError.invalid("Video limit.") }; return .video(data)
        case 2: guard data.count <= 4096 else { throw RemoteError.invalid("Input limit.") }; return .input(data)
        case 3: guard data.count <= 65536 else { throw RemoteError.invalid("Status limit.") }; return .status(data)
        case 4: guard data.count <= 128 else { throw RemoteError.invalid("Ping limit.") }; return .ping(data)
        case 5: guard data.count <= 128 else { throw RemoteError.invalid("Pong limit.") }; return .pong(data)
        case 6: guard data.isEmpty else { throw RemoteError.invalid("Invalid ready.") }; return .ready
        case 7: guard data.isEmpty else { throw RemoteError.invalid("Invalid disconnect.") }; return .disconnect
        default: throw RemoteError.invalid("Unknown message.")
        }
    }
}

// BEGIN SecureInputReceivePause
/// Queue-confined, monotonic deadline for one paused authenticated host input read.
struct SecureInputReceivePause {
    enum Completion: Equatable { case ignored, resume, expired }
    static let maximumStallNs: UInt64 = 250_000_000
    private var pending: (token: UInt64, startedNs: UInt64)?
    private var retired = false

    mutating func begin(token: UInt64, now: UInt64) -> Bool {
        guard !retired, pending == nil else { return false }
        pending = (token, now)
        return true
    }

    mutating func complete(token: UInt64, now: UInt64) -> Completion {
        guard !retired, let pending, pending.token == token else { return .ignored }
        self.pending = nil
        guard now >= pending.startedNs,
              now - pending.startedNs < Self.maximumStallNs else { return .expired }
        return .resume
    }

    mutating func expire(token: UInt64, now: UInt64) -> Bool {
        guard !retired, let pending, pending.token == token,
              now >= pending.startedNs, now - pending.startedNs >= Self.maximumStallNs else { return false }
        self.pending = nil
        return true
    }

    mutating func retire() { retired = true; pending = nil }
}
// END SecureInputReceivePause

#if DEBUG
/// Opt-in numeric evidence only. The lock covers caller-side send admission and snapshots;
/// no event writes to disk. A full trace stops recording and counts omitted rows.
private final class ChannelTrace: @unchecked Sendable {
    private static let maximumRows = 65_536
    struct Report: Encodable {
        let schema = 1
        let runID: String
        let channelID: String
        let side: Int
        let configuredServiceClass: UInt64
        let sessionID: String
        let startedNs: UInt64
        let snapshotNs: UInt64
        let closed: Int
        let capacity = ChannelTrace.maximumRows
        let dropped: UInt64
        let rows: [[UInt64]]
    }
    private struct InputSequence: Decodable { let seq: UInt64 }
    let runID: String
    let channelID = UUID().uuidString
    let side: Int
    private let lock = NSLock()
    private let startedNs = DispatchTime.now().uptimeNanoseconds
    private var sessionID = ""
    private var configuredServiceClass: UInt64 = 255
    private var closed = 0
    private var serial: UInt64 = 0
    private var rows: [[UInt64]] = []
    private var dropped: UInt64 = 0
    init?(side: Int, serviceClass: NWParameters.ServiceClass) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["EIGHTREMOTE_CHANNEL_TRACE"] == "1",
              let run = environment["EIGHTREMOTE_CHANNEL_TRACE_RUN_ID"],
              run.utf8.count == 32, run.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.runID = run; self.side = side
        switch serviceClass {
        case .bestEffort: configuredServiceClass = 0
        case .responsiveData: configuredServiceClass = 1
        case .interactiveVideo: configuredServiceClass = 2
        default: configuredServiceClass = 255
        }
        rows.reserveCapacity(Self.maximumRows)
    }
    func authenticate(nonce: Data) {
        lock.lock(); defer { lock.unlock() }
        // Public handshake nonce suffix; never derived from the session secret.
        sessionID = nonce.suffix(16).map { String(format: "%02x", $0) }.joined()
    }
    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        closed = 1
        return !sessionID.isEmpty
    }
    func nextID() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        serial += 1; return serial
    }
    static func key(_ message: ChannelMessage) -> (UInt64, UInt64)? {
        switch message {
        case .input(let data):
            guard let input = try? JSONDecoder().decode(InputSequence.self, from: data) else { return nil }
            return (1, input.seq)
        case .status(let data):
            guard case .decoded(let timestamp) = try? VideoFeedback.decode(data) else { return nil }
            return (2, timestamp)
        default: return nil
        }
    }
    func record(_ event: UInt64, id: UInt64, key: (UInt64, UInt64), at: UInt64 = DispatchTime.now().uptimeNanoseconds, value: UInt64 = 0) {
        lock.lock(); defer { lock.unlock() }
        guard rows.count < Self.maximumRows else { dropped += 1; return }
        rows.append([event, id, key.0, key.1, at, value])
    }
    func snapshot() -> Data? {
        lock.lock()
        let report = Report(runID: runID, channelID: channelID, side: side, configuredServiceClass: configuredServiceClass, sessionID: sessionID, startedNs: startedNs, snapshotNs: DispatchTime.now().uptimeNanoseconds, closed: closed, dropped: dropped, rows: rows)
        lock.unlock()
        return try? JSONEncoder().encode(report)
    }
}
#endif

#if DEBUG && os(iOS)
import Darwin
import UIKit

/// Independent, opt-in ICMPv6 observations. No echo payload or peer address is persisted.
/// All socket work and samples belong to the diagnostic queue, never the channel queue.
private final class ChannelEchoProbe: @unchecked Sendable {
    struct Sample: Encodable {
        let sequence: UInt64
        let scheduledNs: UInt64
        let sendEntryNs: UInt64
        let sendReturnNs: UInt64
        let sendErrno: UInt64
        var replyNs: UInt64 = 0
        var replyCount: UInt64 = 0
    }
    struct Report: Encodable {
        let schema = 1
        let runID: String
        let startedNs: UInt64
        let stoppedNs: UInt64
        let stopReason: UInt64
        let interfaceVerified: Int
        let configuredIntervalNs: UInt64 = 200_000_000
        let maximumDurationNs: UInt64 = 38_000_000_000
        let samples: [Sample]
    }
    private let runID: String
    private let peer: Data
    private weak var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.eightremote.channel-echo", qos: .utility)
    private let nonce = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
    private let identifier = UInt16.random(in: .min ... .max)
    private var fd: Int32 = -1
    private var reader: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var endTimer: DispatchSourceTimer?
    private var backgroundObserver: NSObjectProtocol?
    private var startedNs: UInt64 = 0
    private var samples: [Sample] = []
    private var interfaceVerified = false
    private var finished = false

    init?(connection: NWConnection, runID: String) {
        guard ProcessInfo.processInfo.environment["EIGHTREMOTE_CHANNEL_ECHO"] == "1",
              case .hostPort(let host, _) = connection.endpoint,
              case .ipv6(let address) = host,
              address.rawValue.count == 16, let first = address.rawValue.first,
              first & 0xfe == 0xfc,
              Self.validPath(connection, peer: address.rawValue) else { return nil }
        self.connection = connection; self.runID = runID; self.peer = address.rawValue
        samples.reserveCapacity(190)
    }
    private static func validPath(_ connection: NWConnection, peer: Data) -> Bool {
        guard let path = connection.currentPath, path.status == .satisfied,
              path.usesInterfaceType(.wifi), !path.usesInterfaceType(.other),
              !path.usesInterfaceType(.cellular),
              path.availableInterfaces.contains(where: { $0.name == "en0" && $0.type == .wifi }),
              case .hostPort(let host, _) = path.remoteEndpoint,
              case .ipv6(let address) = host, address.rawValue == peer else { return false }
        return true
    }
    func start() {
        queue.async { [self] in
            guard !finished else { return }
            startedNs = DispatchTime.now().uptimeNanoseconds
            guard let connection, Self.validPath(connection, peer: peer) else { finish(3); return }
            let index = if_nametoindex("en0")
            guard index != 0 else { finish(2); return }
            fd = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_ICMPV6)
            guard fd >= 0 else { finish(2); return }
            var bound = index
            guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &bound, socklen_t(MemoryLayout.size(ofValue: bound))) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { finish(2); return }
            var confirmed: UInt32 = 0
            var optionLength = socklen_t(MemoryLayout.size(ofValue: confirmed))
            guard getsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &confirmed, &optionLength) == 0,
                  confirmed == index else { finish(2); return }
            interfaceVerified = true
            var destination = sockaddr_in6()
            destination.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            destination.sin6_family = sa_family_t(AF_INET6)
            _ = withUnsafeMutableBytes(of: &destination.sin6_addr) { peer.copyBytes(to: $0) }
            let connected = withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard connected == 0 else { finish(2); return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let descriptor = fd
            // Dispatch retains ownership until all pending read-source work retires.
            source.setCancelHandler { Darwin.close(descriptor) }
            source.setEventHandler { [weak self] in self?.receive() }
            reader = source; source.resume()
            let tick = DispatchSource.makeTimerSource(queue: queue)
            tick.setEventHandler { [weak self] in self?.sendNext() }
            timer = tick; tick.schedule(deadline: .now()); tick.resume()
            let end = DispatchSource.makeTimerSource(queue: queue)
            end.setEventHandler { [weak self] in self?.finish(0) }
            endTimer = end; end.schedule(deadline: .now() + .seconds(38)); end.resume()
            backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                                       object: nil, queue: nil) { [weak self] _ in
                self?.stop(reason: 4)
            }
        }
    }
    func stop(reason: UInt64 = 1) { queue.async { [self] in finish(reason) } }
    private var nextScheduledNs: UInt64 = 0
    private func sendNext() {
        guard !finished else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - startedNs < 38_000_000_000, samples.count < 190 else { finish(0); return }
        guard let connection, Self.validPath(connection, peer: peer) else { finish(3); return }
        let sequence = UInt16(samples.count)
        // Kernel supplies the IPv6 checksum, following Apple's SimplePing datagram API.
        var packet = [UInt8](repeating: 0, count: 32)
        packet[0] = 128
        packet[4] = UInt8(identifier >> 8); packet[5] = UInt8(identifier & 255)
        packet[6] = UInt8(sequence >> 8); packet[7] = UInt8(sequence & 255)
        packet.replaceSubrange(8..<24, with: nonce)
        for byte in 0..<8 { packet[24 + byte] = UInt8((now >> ((7 - byte) * 8)) & 255) }
        let sent = packet.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        let failure = sent == packet.count ? UInt64(0) : UInt64(max(1, errno))
        let returned = DispatchTime.now().uptimeNanoseconds
        samples.append(Sample(sequence: UInt64(sequence), scheduledNs: nextScheduledNs == 0 ? startedNs : nextScheduledNs,
                              sendEntryNs: now, sendReturnNs: returned, sendErrno: failure))
        // One shot timer, no catch-up traffic after scheduling delays.
        nextScheduledNs = returned + 200_000_000
        timer?.schedule(deadline: .now() + .milliseconds(200))
    }
    private func receive() {
        guard !finished else { return }
        // Bound per-callback drain work; unexpected traffic cannot spin indefinitely.
        for _ in 0..<32 {
            var bytes = [UInt8](repeating: 0, count: 256)
            var source = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let count = bytes.withUnsafeMutableBytes { buffer in
                withUnsafeMutablePointer(to: &source) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, buffer.baseAddress, buffer.count, 0, $0, &length)
                    }
                }
            }
            let received = DispatchTime.now().uptimeNanoseconds
            if count < 0 {
                if errno != EAGAIN && errno != EWOULDBLOCK { finish(2) }
                return
            }
            let addressMatches = withUnsafeBytes(of: source.sin6_addr) { Data($0) == peer }
            guard count == 32, source.sin6_family == AF_INET6, addressMatches,
                  bytes[0] == 129, bytes[1] == 0,
                  bytes[4] == UInt8(identifier >> 8), bytes[5] == UInt8(identifier & 255),
                  Array(bytes[8..<24]) == nonce else { continue }
            let sequence = Int(bytes[6]) * 256 + Int(bytes[7])
            guard sequence < samples.count, samples[sequence].sendErrno == 0 else { continue }
            let echoedTime = bytes[24..<32].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard echoedTime == samples[sequence].sendEntryNs, received >= echoedTime else { continue }
            if samples[sequence].replyNs == 0 { samples[sequence].replyNs = received }
            samples[sequence].replyCount += 1
        }
    }
    private func finish(_ reason: UInt64) {
        guard !finished else { return }
        finished = true
        timer?.cancel(); timer = nil
        endTimer?.cancel(); endTimer = nil
        if let reader {
            fd = -1
            reader.cancel()
            self.reader = nil
        } else if fd >= 0 {
            // Setup failed before ownership transferred to a DispatchSourceRead.
            Darwin.close(fd); fd = -1
        }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        backgroundObserver = nil
        let report = Report(runID: runID, startedNs: startedNs, stoppedNs: DispatchTime.now().uptimeNanoseconds,
                            stopReason: reason, interfaceVerified: interfaceVerified ? 1 : 0, samples: samples)
        // Final-only write, after probe traffic stops. No per-packet file operations.
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let folder = cache.appendingPathComponent("8Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(report).write(to: folder.appendingPathComponent("channel-echo-viewer.json"), options: .atomic)
        } catch { /* Diagnostic failure never closes or changes the streaming session. */ }
    }
}
#endif

/// All mutable connection and cryptographic state belongs to queue.
/// The caller sets callbacks before start; callbacks execute on queue.
final class SecureChannel {
    enum Role { case host, viewer }
    enum CloseKind { case local, peerStopped, transport, protocolViolation }
    var onReady: (() -> Void)?
    var onRelayReady: (() -> Void)?
    var onMessage: ((ChannelMessage) -> Void)?
    /// Host-only authenticated input consumer. Return true only when reads must pause;
    /// then complete once the bounded backlog drains. Completion may come from any queue.
    var onHostInput: ((Data, @escaping (Bool) -> Void) -> Bool)?
    /// Final host-side retirement/epoch check immediately before resuming a paused read.
    var onHostInputReadResume: (() -> Bool)?
    /// Observes authenticated pings; the ordinary echo still happens for old peers.
    var onPing: ((Data) -> Void)?
    /// Optional bounded video consumer. Resume once decoding finishes; outbound
    /// input remains available while the next inbound frame is paused.
    var onVideo: ((Data, @escaping (Bool) -> Void) -> Void)?
    #if DEBUG
    struct VideoReceiveTiming {
        let headerNanoseconds: UInt64
        let bodyNanoseconds: UInt64
        let decryptNanoseconds: UInt64
        let headerCompletedUptimeNs: UInt64
        let bodyCompletedUptimeNs: UInt64
    }

    /// Invoked on the channel queue before handing authenticated video to its consumer.
    var onVideoReceiveTiming: ((VideoReceiveTiming) -> Void)?
    #endif
    var onClose: ((String) -> Void)?
    var onCloseClassified: ((CloseKind, String) -> Void)?
    var onRTT: ((Double) -> Void)?
    #if DEBUG
    private let channelTrace: ChannelTrace?
    #endif
    #if DEBUG && os(iOS)
    private var channelEcho: ChannelEchoProbe?
    #endif
    private let connection: NWConnection
    private let role: Role
    private let secret: Data
    private let relayPrelude: String?
    private let incrementalLargeReads: Bool
    private let queue = DispatchQueue(label: "com.eightremote.secure-channel", qos: .userInteractive)
    private var closed = false
    private var started = false
    private var ready = false
    private var transportReady = false
    private var relayRegistered = false
    private var pendingVideoDelivery: UUID?
    #if DEBUG
    // Experimental viewer-only lookahead: one authenticated message, never a second consumer.
    var debugVideoPrefetch = false
    private var prefetchedMessage: (() -> Void)?
    private var encryptedReadInFlight = false
    #endif
    private var inputReceivePause = SecureInputReceivePause()
    private var inputReceiveTimer: DispatchSourceTimer?
    private var inputReceiveToken: UInt64 = 0
    private var viewerNonce = Data()
    #if DEBUG
    // Set only on the primary, explicitly selected pinned live QUIC connection before start().
    var exportsLiveMedia = false
    private let mediaLock = NSLock()
    private var mediaBinding: (key: Data, run: String)?
    private var mediaAuthenticated = false

    func liveMediaEnvironment(address: String, basePort: UInt16) throws -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        guard environment["EIGHTREMOTE_LIVE_MEDIA"] == "1",
              environment["EIGHTREMOTE_TEST_QUIC"] == "1",
              environment["EIGHTREMOTE_TEST_QUIC_LIVE"] == "1",
              let address = LocalRouteAddress.normalized(address), basePort > 0, basePort < UInt16.max - 1,
              let binding = mediaLock.withLock({ mediaAuthenticated ? mediaBinding : nil }) else {
            throw RemoteError.invalid("Live media requires an authenticated private QUIC session.")
        }
        environment["EIGHTREMOTE_QUIC_MEDIA_PROBE"] = "1"
        environment["EIGHTREMOTE_DATAGRAM_HOST"] = address
        environment["EIGHTREMOTE_DATAGRAM_PORT"] = String(basePort + 1)
        environment["EIGHTREMOTE_DATAGRAM_RUN_ID"] = binding.run
        environment["EIGHTREMOTE_DATAGRAM_SECRET"] = binding.key.base64EncodedString()
        environment["EIGHTREMOTE_DATAGRAM_SECONDS"] = "310"
        return environment
    }
    #endif
    private var encryptor: CipherDirection?
    private var decryptor: CipherDirection?
    private var outstandingBytes = 0
    private var outstandingMessages = 0
    private let admissionLock = NSLock()
    private var admittedMessages = 0
    private var admittedBytes = 0
    private var heartbeat: DispatchSourceTimer?
    private var pendingHeartbeatPing: (payload: Data, sentAt: UInt64)?
    private var lastAuthenticatedReceive = DispatchTime.now().uptimeNanoseconds
    private let maximumFrame = 8 * 1024 * 1024

    #if DEBUG
    static let tcpAckStretchingDisabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_TCP_MORE_ACKS"] != "0"

    /// Exact-connection counters for an explicitly opted-in synthetic replay.
    /// No packet contents, credentials or endpoint descriptions are collected.
    func startDebugDataTransferReport() -> NWConnection.PendingDataTransferReport {
        connection.startDataTransferReport()
    }
    #endif

    private var channelTraceEnabled: Bool {
        #if DEBUG
        return channelTrace != nil
        #else
        return false
        #endif
    }

    #if DEBUG
    private static let traceWriter = DispatchQueue(label: "com.eightremote.channel-trace-writer", qos: .utility)

    /// Safe from any queue. Snapshot encoding and one atomic write occur off the channel queue.
    /// Call after the physical gesture and its response window, before closing the session.
    func writeDebugChannelTraceSnapshot(completion: ((Bool) -> Void)? = nil) {
        guard let trace = channelTrace else { completion?(false); return }
        Self.traceWriter.async {
            do {
                guard let data = trace.snapshot() else { completion?(false); return }
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: directory.appendingPathComponent("channel-trace-\(trace.side == 1 ? "host" : "viewer").json"), options: .atomic)
                completion?(true)
            } catch { completion?(false) }
        }
    }
    #endif

    static let interactiveVideoRequested: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["EIGHTREMOTE_INTERACTIVE_VIDEO"] == "1"
        #else
        return false
        #endif
    }()

    static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        #if DEBUG
        if tcpAckStretchingDisabled {
            tcp.disableAckStretching = true
        }
        #else
        tcp.disableAckStretching = true
        #endif
        let parameters = NWParameters(tls: nil, tcp: tcp)
        if interactiveVideoRequested { parameters.serviceClass = .interactiveVideo }
        #if DEBUG
        // Explicit trial selection takes precedence over the legacy video-only flag.
        if let trialClass = QuicReplayTransport.trialServiceClass(environment: ProcessInfo.processInfo.environment) {
            parameters.serviceClass = trialClass
        }
        #endif
        return parameters
    }

    init(connection: NWConnection, role: Role, secret: Data, relayPrelude: String? = nil,
         traceDiagnostics: Bool = true, incrementalLargeReads: Bool = false) {
        #if DEBUG
        channelTrace = traceDiagnostics
            ? ChannelTrace(side: role == .host ? 1 : 2, serviceClass: connection.parameters.serviceClass)
            : nil
        #endif
        self.incrementalLargeReads = incrementalLargeReads
        self.connection = connection; self.role = role; self.secret = secret; self.relayPrelude = relayPrelude
    }
    func start() {
        queue.async { [weak self] in
            guard let self, !self.started, !self.closed else { return }
            self.started = true
            guard self.secret.count == 32 else { self.fail("Invalid session key."); return }
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    guard !self.transportReady else { return }
                    self.transportReady = true
                    self.beginTransport()
                case .failed: self.fail("Connection failed. Check the address and network.", kind: .transport)
                case .cancelled: self.fail("Disconnected.", kind: .local)
                default: break
                }
            }
            self.connection.start(queue: self.queue)
            let timeout: Double = self.relayPrelude != nil && self.role == .host ? 140 : 45
            self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, !self.ready else { return }
                self.fail("Connection or authentication timed out.", kind: .transport)
            }
        }
    }
    func close() { queue.async { self.fail("Disconnected.", kind: .local) } }
    func send(_ message: ChannelMessage, completion: ((Bool) -> Void)? = nil) {
        #if DEBUG
        let traceKey = channelTrace == nil ? nil : ChannelTrace.key(message)
        let traceID = traceKey == nil ? 0 : channelTrace?.nextID() ?? 0
        if let traceKey { channelTrace?.record(1, id: traceID, key: traceKey) }
        #else
        let traceID: UInt64 = 0
        let traceKey: (UInt64, UInt64)? = nil
        #endif
        let size = message.byteCount
        admissionLock.lock()
        let accepted = admittedMessages < 256 && size <= maximumFrame && admittedBytes + size <= 16 * 1024 * 1024
        if accepted { admittedMessages += 1; admittedBytes += size }
        admissionLock.unlock()
        guard accepted else {
            queue.async { completion?(false); self.fail("Connection cannot keep up with the stream.") }
            return
        }
        queue.async {
            #if DEBUG
            if let traceKey { self.channelTrace?.record(2, id: traceID, key: traceKey) }
            #endif
            let done: (Bool) -> Void = { success in
                self.admissionLock.lock()
                self.admittedMessages -= 1; self.admittedBytes -= size
                self.admissionLock.unlock()
                completion?(success)
            }
            guard !self.closed, self.ready else { done(false); return }
            switch message {
            case .video where self.role != .host, .input where self.role != .viewer, .ready:
                done(false); self.fail("Invalid message direction."); return
            default: break
            }
            self.sendEncrypted(message, traceID: traceID, traceKey: traceKey, completion: done)
        }
    }
    private func beginTransport() {
        if let prelude = relayPrelude {
            guard prelude.utf8.count <= 512, prelude.hasSuffix("\n"), prelude.hasPrefix("8REMOTE1 ") else { fail("Invalid relay configuration."); return }
            connection.send(content: Data(prelude.utf8), completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if error != nil { self.fail("Relay connection failed.", kind: .transport); return }
                self.readRelayLine(Data())
            })
        } else { beginHandshake() }
    }
    private func readRelayLine(_ line: Data) {
        guard line.count <= 16 else { fail("Invalid relay response."); return }
        receiveExact(1) { [weak self] byte in
            guard let self else { return }
            let next = line + byte
            if byte.first == 10 {
                if self.role == .host, !self.relayRegistered, next == Data("WAIT\n".utf8) {
                    self.relayRegistered = true
                    self.onRelayReady?()
                    self.readRelayLine(Data())
                    return
                }
                guard next == Data("OK\n".utf8) else { self.fail("Relay rejected the session or the host is unavailable."); return }
                self.beginHandshake()
            } else { self.readRelayLine(next) }
        }
    }
    private func beginHandshake() {
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.ready else { return }
            self.fail("Authentication timed out.", kind: .transport)
        }
        do {
            if role == .viewer {
                viewerNonce = try randomBytes(count: 32)
                let message = try SessionCrypto.hello(secret: secret, nonce: viewerNonce)
                sendFrame(try JSONEncoder().encode(message)) { [weak self] success in
                    if success { self?.readHostHandshake() }
                }
            } else {
                readFrame(limit: 4096) { [weak self] bytes, _ in
                    guard let self else { return }
                    do {
                        let hello = try JSONDecoder().decode(HandshakeMessage.self, from: bytes)
                        guard SessionCrypto.verifyViewer(hello, secret: self.secret) else { throw RemoteError.invalid("Authentication failed.") }
                        self.viewerNonce = hello.nonce
                        let hostNonce = try randomBytes(count: 32)
                        let response = try SessionCrypto.response(secret: self.secret, viewerNonce: hello.nonce, hostNonce: hostNonce)
                        self.configureKeys(hostNonce: hostNonce)
                        self.sendFrame(try JSONEncoder().encode(response)) { [weak self] success in
                            if success { self?.readEncrypted() }
                        }
                    } catch { self.fail("Authentication failed.") }
                }
            }
        } catch { fail("Could not initialize secure session.") }
    }
    private func readHostHandshake() {
        readFrame(limit: 4096) { [weak self] bytes, _ in
            guard let self else { return }
            do {
                let response = try JSONDecoder().decode(HandshakeMessage.self, from: bytes)
                guard SessionCrypto.verifyHost(response, secret: self.secret, viewerNonce: self.viewerNonce) else { throw RemoteError.invalid("Authentication failed.") }
                self.configureKeys(hostNonce: response.nonce)
                self.sendEncrypted(.ready) { [weak self] success in
                    guard let self, success else { return }
                    self.ready = true
                    #if DEBUG
                    self.mediaLock.withLock { self.mediaAuthenticated = self.mediaBinding != nil }
                    #endif
                    self.startHeartbeat()
                    self.onReady?()
                    self.readEncrypted()
                }
            } catch { self.fail("Authentication failed.") }
        }
    }
    private func configureKeys(hostNonce: Data) {
        #if DEBUG
        channelTrace?.authenticate(nonce: viewerNonce)
        if exportsLiveMedia {
            let key = SessionCrypto.key(secret: secret, viewerNonce: viewerNonce, hostNonce: hostNonce,
                                        direction: "8Remote/live-media/sidecar/v1")
            let run = viewerNonce.prefix(16).map { String(format: "%02x", $0) }.joined()
            mediaLock.withLock { mediaBinding = (key.withUnsafeBytes { Data($0) }, run) }
        }
        #endif
        let sendLabel = role == .host ? SessionCrypto.hostDirection : SessionCrypto.viewerDirection
        let receiveLabel = role == .host ? SessionCrypto.viewerDirection : SessionCrypto.hostDirection
        encryptor = CipherDirection(key: SessionCrypto.key(secret: secret, viewerNonce: viewerNonce, hostNonce: hostNonce, direction: sendLabel), label: sendLabel)
        decryptor = CipherDirection(key: SessionCrypto.key(secret: secret, viewerNonce: viewerNonce, hostNonce: hostNonce, direction: receiveLabel), label: receiveLabel)
    }
    private func readEncrypted() {
        #if DEBUG
        guard !closed, !encryptedReadInFlight, prefetchedMessage == nil else { return }
        encryptedReadInFlight = true
        #endif
        #if DEBUG
        let observeVideoReceive = ready && onVideoReceiveTiming != nil
        #else
        let observeVideoReceive = false
        #endif
        #if DEBUG
        let receiveID = channelTrace?.nextID() ?? 0
        channelTrace?.record(5, id: receiveID, key: (0, 0))
        #else
        let receiveID: UInt64 = 0
        #endif
        readFrame(limit: ready ? maximumFrame : 29, measure: observeVideoReceive || channelTraceEnabled, traceReadID: receiveID) { [weak self] bytes, timing in
            guard let self, !self.closed, let decryptor = self.decryptor else { return }
            #if DEBUG
            self.encryptedReadInFlight = false
            #endif
            do {
                #if DEBUG
                let decryptStarted = timing == nil ? nil : DispatchTime.now().uptimeNanoseconds
                #endif
                let message = try ChannelMessage.parse(decryptor.open(bytes))
                let authenticatedAt = DispatchTime.now().uptimeNanoseconds
                #if DEBUG
                let receiveKey = self.channelTrace == nil ? nil : ChannelTrace.key(message)
                if let receiveKey, timing != nil {
                    self.channelTrace?.record(8, id: receiveID, key: receiveKey, at: authenticatedAt)
                }
                #endif
                self.lastAuthenticatedReceive = authenticatedAt
                // Authentication advances strictly in wire order. Delivery (including controls
                // and timing observers) waits behind the active video consumer.
                let deliver: () -> Void = { [weak self] in
                    guard let self, !self.closed else { return }
                    do {
                        if !self.ready {
                            guard self.role == .host, case .ready = message else { throw RemoteError.invalid("Session not authorized.") }
                            self.ready = true
                            #if DEBUG
                            self.mediaLock.withLock { self.mediaAuthenticated = self.mediaBinding != nil }
                            #endif
                            self.startHeartbeat(); self.onReady?()
                        } else {
                            switch message {
                            case .ready: throw RemoteError.invalid("Repeated authorization.")
                            case .video where self.role != .viewer: throw RemoteError.invalid("Invalid direction.")
                            case .input where self.role != .host: throw RemoteError.invalid("Invalid direction.")
                            case .input(let data) where self.role == .host && self.onHostInput != nil:
                                guard self.inputReceiveToken < UInt64.max else {
                                    self.fail("Input delivery limit reached."); return
                                }
                                self.inputReceiveToken += 1
                                let token = self.inputReceiveToken
                                let paused = self.onHostInput?(data) { [weak self] success in
                                    self?.queue.async { [weak self] in
                                        guard let self, !self.closed else { return }
                                        switch self.inputReceivePause.complete(token: token, now: DispatchTime.now().uptimeNanoseconds) {
                                        case .ignored: return
                                        case .expired: self.fail("Input delivery timed out."); return
                                        case .resume:
                                            self.inputReceiveTimer?.cancel()
                                            self.inputReceiveTimer = nil
                                            guard success, self.onHostInputReadResume?() != false else {
                                                self.fail("Input delivery stopped."); return
                                            }
                                            #if DEBUG
                                            if let receiveKey { self.channelTrace?.record(10, id: receiveID, key: receiveKey) }
                                            #endif
                                            self.readEncrypted()
                                        }
                                    }
                                } ?? false
                                if paused {
                                    let pauseStarted = DispatchTime.now().uptimeNanoseconds
                                    guard self.inputReceivePause.begin(token: token, now: pauseStarted) else {
                                        self.fail("Invalid input delivery state."); return
                                    }
                                    #if DEBUG
                                    if let receiveKey { self.channelTrace?.record(9, id: receiveID, key: receiveKey, at: pauseStarted) }
                                    #endif
                                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                                    timer.schedule(deadline: .now() + .nanoseconds(Int(SecureInputReceivePause.maximumStallNs)))
                                    timer.setEventHandler { [weak self] in
                                        guard let self, !self.closed else { return }
                                        if self.inputReceivePause.expire(token: token, now: DispatchTime.now().uptimeNanoseconds) {
                                            self.fail("Input delivery timed out.")
                                        }
                                    }
                                    self.inputReceiveTimer = timer
                                    timer.resume()
                                    return
                                }
                            case .video(let data):
                                #if DEBUG
                                if let timing, let decryptStarted {
                                    self.onVideoReceiveTiming?(VideoReceiveTiming(
                                        headerNanoseconds: timing.header,
                                        bodyNanoseconds: timing.body,
                                        decryptNanoseconds: authenticatedAt - decryptStarted,
                                        headerCompletedUptimeNs: timing.headerCompleted,
                                        bodyCompletedUptimeNs: timing.bodyCompleted
                                    ))
                                }
                                #endif
                                if let consumer = self.onVideo {
                                    let delivery = UUID()
                                    self.pendingVideoDelivery = delivery
                                    consumer(data) { [weak self] success in
                                        self?.queue.async { [weak self] in
                                            guard let self, !self.closed, self.pendingVideoDelivery == delivery else { return }
                                            self.pendingVideoDelivery = nil
                                            guard success else { self.fail("Video processing failed."); return }
                                            #if DEBUG
                                            if let held = self.prefetchedMessage {
                                                self.prefetchedMessage = nil
                                                held()
                                            } else { self.readEncrypted() }
                                            #else
                                            self.readEncrypted()
                                            #endif
                                        }
                                    }
                                    #if DEBUG
                                    if self.debugVideoPrefetch, self.role == .viewer { self.readEncrypted() }
                                    #endif
                                    return
                                }
                                self.onMessage?(message)
                            case .disconnect: self.fail("Peer disconnected.", kind: .peerStopped); return
                            case .ping(let data):
                                self.onPing?(data)
                                self.sendEncrypted(.pong(data), completion: nil)
                            case .pong(let data):
                                if let pending = self.pendingHeartbeatPing, pending.payload == data {
                                    self.pendingHeartbeatPing = nil
                                    if authenticatedAt >= pending.sentAt {
                                        self.onRTT?(Double(authenticatedAt - pending.sentAt) / 1_000_000)
                                    }
                                }
                                self.onMessage?(message)
                            default: self.onMessage?(message)
                            }
                        }
                        self.readEncrypted()
                    } catch { self.fail("Invalid or unauthenticated session message.") }
                }
                #if DEBUG
                if self.debugVideoPrefetch, self.role == .viewer, self.pendingVideoDelivery != nil {
                    self.prefetchedMessage = deliver
                } else { deliver() }
                #else
                deliver()
                #endif
            } catch { self.fail("Invalid or unauthenticated session message.") }
        }
    }
    private func sendEncrypted(_ message: ChannelMessage, traceID: UInt64 = 0, traceKey: (UInt64, UInt64)? = nil, completion: ((Bool) -> Void)?) {
        guard !closed, let encryptor else { completion?(false); return }
        do {
            let plaintext = message.payload
            _ = try ChannelMessage.parse(plaintext)
            guard plaintext.count + 28 <= maximumFrame, outstandingMessages < 256, outstandingBytes + plaintext.count + 32 <= 16 * 1024 * 1024 else {
                completion?(false); fail("Connection cannot keep up with the stream."); return
            }
            #if DEBUG
            // Public send already extracts the numeric key before queue admission.
            // Internal handshake/heartbeat messages do not carry traced keys.
            let key = traceKey
            let id = traceID == 0 ? channelTrace?.nextID() ?? 0 : traceID
            let submitted: (() -> Void)? = key.map { key in { self.channelTrace?.record(3, id: id, key: key) } }
            let processed: ((Bool) -> Void)? = key.map { key in { success in self.channelTrace?.record(4, id: id, key: key, value: success ? 1 : 0) } }
            sendFrame(try encryptor.seal(plaintext), submitted: submitted, processed: processed, completion: completion)
            #else
            sendFrame(try encryptor.seal(plaintext), completion: completion)
            #endif
        } catch { completion?(false); fail("Could not encrypt session data.") }
    }
    private func startHeartbeat() {
        #if DEBUG && os(iOS)
        if role == .viewer, relayPrelude == nil, let trace = channelTrace,
           let echo = ChannelEchoProbe(connection: connection, runID: trace.runID) {
            channelEcho = echo
            echo.start()
        }
        #endif
        lastAuthenticatedReceive = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let initialDelay: DispatchTimeInterval = onRTT == nil ? .seconds(5) : .milliseconds(500)
        let repeating: DispatchTimeInterval = onRTT == nil ? .seconds(5) : .seconds(2)
        timer.schedule(deadline: .now() + initialDelay, repeating: repeating)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed, self.ready else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now - self.lastAuthenticatedReceive < 15_000_000_000 else {
                self.fail("Peer stopped responding.", kind: .transport); return
            }
            var data = Data(); data.appendBE(now)
            self.pendingHeartbeatPing = (data, now)
            self.sendEncrypted(.ping(data), completion: nil)
        }
        heartbeat = timer
        timer.resume()
    }
    private func sendFrame(_ bytes: Data, submitted: (() -> Void)? = nil, processed: ((Bool) -> Void)? = nil, completion: ((Bool) -> Void)?) {
        guard !closed, !bytes.isEmpty, bytes.count <= maximumFrame else { completion?(false); return }
        var packet = Data(); packet.appendBE(UInt32(bytes.count)); packet.append(bytes)
        outstandingBytes += packet.count; outstandingMessages += 1
        let size = packet.count
        submitted?()
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { completion?(false); return }
            self.outstandingBytes -= size; self.outstandingMessages -= 1
            let success = error == nil && !self.closed
            processed?(success)
            completion?(success)
            if error != nil { self.fail("Sending failed.", kind: .transport) }
        })
    }
    private func readFrame(limit: Int, measure: Bool = false, traceReadID: UInt64 = 0,
                           completion: @escaping (Data, (header: UInt64, body: UInt64, requested: UInt64, headerCompleted: UInt64, bodyCompleted: UInt64)?) -> Void) {
        let headerStarted = measure ? DispatchTime.now().uptimeNanoseconds : nil
        receiveExact(4) { [weak self] header in
            let headerCompleted = measure ? DispatchTime.now().uptimeNanoseconds : nil
            guard let self else { return }
            #if DEBUG
            if traceReadID != 0 { self.channelTrace?.record(6, id: traceReadID, key: (0, 0), at: headerCompleted ?? DispatchTime.now().uptimeNanoseconds) }
            #endif
            let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0, length <= UInt32(limit) else { self.fail("Invalid frame length."); return }
            let bodyStarted = measure ? DispatchTime.now().uptimeNanoseconds : nil
            let minimumChunk = self.incrementalLargeReads && length >= 64 * 1024 ? 16 * 1024 : nil
            self.receiveExact(Int(length), minimumChunk: minimumChunk) { body in
                if let headerStarted, let headerCompleted, let bodyStarted {
                    let bodyCompleted = DispatchTime.now().uptimeNanoseconds
                    #if DEBUG
                    if traceReadID != 0 { self.channelTrace?.record(7, id: traceReadID, key: (0, 0), at: bodyCompleted) }
                    #endif
                    completion(body, (headerCompleted - headerStarted, bodyCompleted - bodyStarted, headerStarted, headerCompleted, bodyCompleted))
                } else {
                    completion(body, nil)
                }
            }
        }
    }
    private func receiveExact(_ count: Int, accumulated: Data = Data(), minimumChunk: Int? = nil,
                              completion: @escaping (Data) -> Void) {
        guard !closed else { return }
        let remaining = count - accumulated.count
        guard remaining > 0 else { completion(accumulated); return }
        let minimum = min(remaining, minimumChunk ?? remaining)
        connection.receive(minimumIncompleteLength: minimum, maximumLength: remaining) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            var result = accumulated
            if let data { result.append(data) }
            if error != nil { self.fail("Receiving failed.", kind: .transport); return }
            if result.count == count { completion(result) }
            else if complete || data?.isEmpty != false { self.fail("Connection closed.", kind: .transport) }
            else { self.receiveExact(count, accumulated: result, minimumChunk: minimumChunk, completion: completion) }
        }
    }
    private func fail(_ reason: String, kind: CloseKind = .protocolViolation) {
        guard !closed else { return }
        #if DEBUG
        // Preserve the current authenticated session when an unauthenticated retry fails.
        if channelTrace?.finish() == true { writeDebugChannelTraceSnapshot() }
        mediaLock.withLock { mediaAuthenticated = false; mediaBinding = nil }
        #endif
        #if DEBUG && os(iOS)
        channelEcho?.stop(); channelEcho = nil
        #endif
        closed = true; ready = false
        pendingVideoDelivery = nil
        #if DEBUG
        prefetchedMessage = nil
        encryptedReadInFlight = false
        #endif
        inputReceivePause.retire()
        inputReceiveTimer?.cancel(); inputReceiveTimer = nil
        heartbeat?.cancel(); heartbeat = nil
        pendingHeartbeatPing = nil
        encryptor = nil; decryptor = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onCloseClassified?(kind, reason)
        onClose?(reason)
    }
}

#if DEBUG
import Security

/// Disposable QUIC replay parameters. Existing session authentication still applies.
enum QuicReplayTransport {
    enum Mode: Equatable { case disabled, replay, live }

    static func mode(environment: [String: String], replayRequested: Bool) throws -> Mode {
        let base = environment["EIGHTREMOTE_TEST_QUIC"]
        let live = environment["EIGHTREMOTE_TEST_QUIC_LIVE"]
        guard [nil, "0", "1"].contains(base), [nil, "0", "1"].contains(live) else {
            throw RemoteError.invalid("Invalid QUIC diagnostic mode flag.")
        }
        guard base == "1" else {
            guard live != "1" else { throw RemoteError.invalid("QUIC live mode requires explicit QUIC opt-in.") }
            return .disabled
        }
        guard replayRequested != (live == "1") else {
            throw RemoteError.invalid("QUIC diagnostic requires exactly one replay or live mode.")
        }
        return replayRequested ? .replay : .live
    }

    static var requested: Bool { ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_QUIC"] == "1" }

    #if DEBUG
    static func trialServiceClass(environment: [String: String]) -> NWParameters.ServiceClass? {
        switch environment["EIGHTREMOTE_TRIAL_SERVICE_CLASS"] {
        case "bestEffort": return .bestEffort
        case "responsiveData": return .responsiveData
        case "interactiveVideo": return .interactiveVideo
        default: return nil
        }
    }

    /// Only the explicitly opted-in live stream changes its default. Replay and
    /// media/datagram probes retain their existing best-effort parameters.
    static func liveServiceClass(environment: [String: String]) throws -> NWParameters.ServiceClass? {
        let override = environment["EIGHTREMOTE_TRIAL_SERVICE_CLASS"]
        guard environment["EIGHTREMOTE_TEST_QUIC"] == "1",
              environment["EIGHTREMOTE_TEST_QUIC_LIVE"] == "1" else {
            guard override == nil else {
                throw RemoteError.invalid("A service-class trial requires explicit live QUIC mode.")
            }
            return nil
        }
        guard override != nil else { return .responsiveData }
        guard let selected = trialServiceClass(environment: environment) else {
            throw RemoteError.invalid("Invalid live QUIC service class.")
        }
        return selected
    }
    #endif

    private static func applyLiveTrialServiceClass(to parameters: NWParameters,
                                                   environment: [String: String]) throws {
        #if DEBUG
        if let serviceClass = try liveServiceClass(environment: environment) {
            parameters.serviceClass = serviceClass
        }
        #endif
    }

    static func serverParameters() throws -> NWParameters {
        try serverParameters(environment: ProcessInfo.processInfo.environment)
    }

    static func clientParameters() throws -> NWParameters {
        try clientParameters(environment: ProcessInfo.processInfo.environment)
    }

    static func serverParameters(environment: [String: String], receiveCredit: Int? = nil) throws -> NWParameters {
        #if os(macOS)
        guard environment["EIGHTREMOTE_TEST_QUIC"] == "1",
              let path = environment["EIGHTREMOTE_TEST_QUIC_IDENTITY"], path.utf8.count <= 4096,
              path.hasPrefix("/"), URL(fileURLWithPath: path).pathExtension.lowercased() == "p12" else {
            throw RemoteError.invalid("A disposable absolute QUIC identity path is required.")
        }
        let url = URL(fileURLWithPath: path)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let count = values.fileSize, (1...65_536).contains(count) else {
            throw RemoteError.invalid("Invalid disposable QUIC identity size.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 65_537) ?? Data()
        guard (1...65_536).contains(data.count) else { throw RemoteError.invalid("Invalid QUIC identity size.") }
        var imported: CFArray?
        let status = SecPKCS12Import(data as CFData,
                                    [kSecImportExportPassphrase: "fixture-only",
                                     kSecImportToMemoryOnly: true] as CFDictionary, &imported)
        guard status == errSecSuccess, let identities = imported as? [[String: Any]], identities.count == 1,
              let raw = identities[0][kSecImportItemIdentity as String],
              CFGetTypeID(raw as CFTypeRef) == SecIdentityGetTypeID() else {
            throw RemoteError.invalid("Could not import the disposable QUIC identity into memory.")
        }
        let identity = raw as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else {
            throw RemoteError.invalid("Disposable QUIC identity has no certificate.")
        }
        try validateCertificate(certificate)
        guard let securityIdentity = sec_identity_create(identity) else {
            throw RemoteError.invalid("Could not configure the disposable QUIC identity.")
        }
        let options = options(receiveCredit: receiveCredit)
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, securityIdentity)
        let parameters = NWParameters(quic: options)
        try applyLiveTrialServiceClass(to: parameters, environment: environment)
        return parameters
        #else
        throw RemoteError.invalid("The disposable QUIC replay listener requires macOS.")
        #endif
    }

    static func clientParameters(environment: [String: String], receiveCredit: Int? = nil) throws -> NWParameters {
        guard environment["EIGHTREMOTE_TEST_QUIC"] == "1",
              let encoded = environment["EIGHTREMOTE_TEST_QUIC_CERT_DER"],
              !encoded.isEmpty, encoded.utf8.count <= 10_924,
              let data = Data(base64Encoded: encoded), (1...8192).contains(data.count),
              let certificate = SecCertificateCreateWithData(nil, data as CFData) else {
            throw RemoteError.invalid("A bounded disposable QUIC certificate pin is required.")
        }
        try validateCertificate(certificate)
        let options = options(receiveCredit: receiveCredit)
        sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, "localhost")
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, supplied, complete in
            let trust = sec_trust_copy_ref(supplied).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first, SecCertificateCopyData(leaf) as Data == data else {
                complete(false)
                return
            }
            complete(evaluate(trust, anchor: certificate))
        }, DispatchQueue(label: "8Remote.quic-replay-trust"))
        let parameters = NWParameters(quic: options)
        try applyLiveTrialServiceClass(to: parameters, environment: environment)
        return parameters
    }

    private static func options(receiveCredit: Int?) -> NWProtocolQUIC.Options {
        let options = NWProtocolQUIC.Options(alpn: ["eightremote-replay-v1"])
        options.direction = .bidirectional
        options.initialMaxStreamsBidirectional = 1
        options.initialMaxStreamsUnidirectional = 0
        if let receiveCredit {
            options.initialMaxStreamDataBidirectionalLocal = receiveCredit
            options.initialMaxStreamDataBidirectionalRemote = receiveCredit
            options.initialMaxStreamDataUnidirectional = 0
            options.initialMaxData = receiveCredit
        }
        sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
        return options
    }

    private static func validateCertificate(_ certificate: SecCertificate) throws {
        guard (SecCertificateCopyData(certificate) as Data).count <= 8192 else {
            throw RemoteError.invalid("Disposable QUIC certificate exceeds its bound.")
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, "localhost" as CFString), &trust) == errSecSuccess,
              let trust, evaluate(trust, anchor: certificate) else {
            throw RemoteError.invalid("Disposable QUIC certificate is invalid for localhost.")
        }
    }

    private static func evaluate(_ trust: SecTrust, anchor: SecCertificate) -> Bool {
        guard SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, "localhost" as CFString)) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }
}
#endif

import Foundation
import Network

@main
struct QuicReplayTransportProbe {
    static func main() throws {
        try checkModes()
        guard CommandLine.arguments.count == 4 else { throw RemoteError.invalid("Supply identity and two DER certificates.") }
        let serverEnv = ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_IDENTITY": CommandLine.arguments[1]]
        let pin = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])).base64EncodedString()
        let other = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3])).base64EncodedString()
        let clientEnv = ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_CERT_DER": pin]
        for environment in [[:], ["EIGHTREMOTE_TEST_QUIC": "1"],
                            ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_CERT_DER": "?"],
                            ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_CERT_DER": Data(repeating: 0, count: 8193).base64EncodedString()]] {
            try reject { _ = try QuicReplayTransport.clientParameters(environment: environment) }
        }
        for path in ["relative.p12", "/missing.p12", CommandLine.arguments[2]] {
            try reject { _ = try QuicReplayTransport.serverParameters(environment: ["EIGHTREMOTE_TEST_QUIC": "1",
                                                                                 "EIGHTREMOTE_TEST_QUIC_IDENTITY": path]) }
        }
        try run(server: serverEnv, client: clientEnv, succeeds: true)
        try run(server: serverEnv, client: ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_CERT_DER": other], succeeds: false)
        try authenticated(server: serverEnv, client: clientEnv, wrongSecret: false)
        try authenticated(server: serverEnv, client: clientEnv, wrongSecret: true)
        print("PASS QUIC replay pin rejection, bounds, authenticated payload and wrong PSK")
    }

    private static func checkModes() throws {
        for base: String? in [nil, "0", "1", "", "true", "2"] {
            for live: String? in [nil, "0", "1", "", "true", "2"] {
                for replay in [false, true] {
                    var environment: [String: String] = [:]
                    environment["EIGHTREMOTE_TEST_QUIC"] = base
                    environment["EIGHTREMOTE_TEST_QUIC_LIVE"] = live
                    let validFlags = [nil, "0", "1"].contains(base) && [nil, "0", "1"].contains(live)
                    let enabled = base == "1"
                    let isLive = live == "1"
                    let valid = validFlags && (enabled ? replay != isLive : !isLive)
                    if valid {
                        let expected: QuicReplayTransport.Mode = enabled ? (replay ? .replay : .live) : .disabled
                        guard try QuicReplayTransport.mode(environment: environment, replayRequested: replay) == expected else {
                            throw RemoteError.invalid("QUIC mode matrix differs.")
                        }
                    } else {
                        try reject { _ = try QuicReplayTransport.mode(environment: environment, replayRequested: replay) }
                    }
                }
            }
        }
    }

    private static func reject(_ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw RemoteError.invalid("Invalid QUIC configuration was accepted.")
    }

    private static func authenticated(server: [String: String], client: [String: String], wrongSecret: Bool) throws {
        let queue = DispatchQueue(label: "quic-auth-probe")
        let bound = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let parameters = try QuicReplayTransport.serverParameters(environment: server)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let secret = Data(repeating: 0x51, count: 32)
        let payload = Data([7, 8, 9])
        var host: SecureChannel?
        var group: NWConnectionGroup?
        var admittedStreams = 0
        var authorized = false
        var delivered = false
        var rejected = false
        listener.stateUpdateHandler = { state in
            if case .ready = state { bound.signal() }
        }
        listener.newConnectionGroupHandler = { candidate in
            guard group == nil else { candidate.cancel(); return }
            group = candidate
            candidate.newConnectionHandler = { connection in
                guard host == nil else { connection.cancel(); return }
                admittedStreams += 1
                let channel = SecureChannel(connection: connection, role: .host, secret: secret)
                host = channel
                channel.onReady = {
                    guard let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                          metadata.streamIdentifier == 0 else { done.signal(); return }
                    authorized = true
                    channel.send(.video(payload))
                }
                channel.onCloseClassified = { kind, _ in
                    if kind == .protocolViolation { rejected = true; done.signal() }
                }
                channel.start()
            }
            candidate.start(queue: queue)
        }
        listener.start(queue: queue)
        defer { queue.sync { listener.cancel(); host?.close(); group?.cancel() } }
        guard bound.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            throw RemoteError.invalid("QUIC authenticated listener failed.")
        }
        let connection = NWConnection(host: "127.0.0.1", port: port,
                                      using: try QuicReplayTransport.clientParameters(environment: client))
        let viewer = SecureChannel(connection: connection, role: .viewer,
                                   secret: wrongSecret ? Data(repeating: 0x52, count: 32) : secret)
        viewer.onVideo = { data, complete in delivered = data == payload; complete(true); done.signal() }
        viewer.start()
        defer { viewer.close() }
        guard done.wait(timeout: .now() + 5) == .success else {
            throw RemoteError.invalid("QUIC authenticated test timed out.")
        }
        guard queue.sync(execute: { admittedStreams }) == 1 else {
            throw RemoteError.invalid("QUIC admitted multiple client streams.")
        }
        if wrongSecret {
            guard rejected && !authorized && !delivered else { throw RemoteError.invalid("Wrong QUIC PSK authorized.") }
        } else {
            guard authorized && delivered else { throw RemoteError.invalid("QUIC authenticated payload failed.") }
        }
    }

    private static func run(server: [String: String], client: [String: String], succeeds: Bool) throws {
        let queue = DispatchQueue(label: "quic-replay-probe")
        let bound = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let parameters = try QuicReplayTransport.serverParameters(environment: server)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var accepted: NWConnection?
        var group: NWConnectionGroup?
        var received = false
        var rejected = false
        listener.stateUpdateHandler = { state in
            if case .ready = state { bound.signal() }
            if case .failed = state { bound.signal() }
        }
        listener.newConnectionGroupHandler = { candidate in
            guard group == nil else { candidate.cancel(); return }
            group = candidate
            candidate.newConnectionHandler = { connection in
                guard accepted == nil else { connection.cancel(); return }
                accepted = connection
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { data, _, _, _ in
                    let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                    received = data == Data([1, 2, 3]) && metadata?.streamIdentifier == 0
                    done.signal()
                }
                connection.start(queue: queue)
            }
            candidate.start(queue: queue)
        }
        listener.start(queue: queue)
        defer { queue.sync { listener.cancel(); accepted?.cancel(); group?.cancel() } }
        guard bound.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            throw RemoteError.invalid("QUIC probe listener failed.")
        }
        let connection = NWConnection(host: "127.0.0.1", port: port,
                                      using: try QuicReplayTransport.clientParameters(environment: client))
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: Data([1, 2, 3]), completion: .contentProcessed { _ in })
            case .failed(let error), .waiting(let error):
                if case .tls = error { rejected = true; done.signal() }
            default: break
            }
        }
        connection.start(queue: queue)
        defer { connection.cancel() }
        _ = done.wait(timeout: .now() + 5)
        guard queue.sync(execute: { succeeds ? received : rejected && !received }) else {
            throw RemoteError.invalid("QUIC certificate authorization differed from expectation.")
        }
    }
}

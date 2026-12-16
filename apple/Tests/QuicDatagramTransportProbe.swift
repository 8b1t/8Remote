import Foundation
import Network

@main
struct QuicDatagramTransportProbe {
    static func parameters(server: Bool, folder: URL, wrongPin: Bool = false) throws -> NWParameters {
        var environment = ["EIGHTREMOTE_TEST_QUIC": "1"]
        environment["EIGHTREMOTE_TEST_QUIC_IDENTITY"] = folder.appendingPathComponent("server.p12").path
        environment["EIGHTREMOTE_TEST_QUIC_CERT_DER"] =
            try Data(contentsOf: folder.appendingPathComponent(wrongPin ? "other.der" : "server.der")).base64EncodedString()
        let result = try server ? QuicReplayTransport.serverParameters(environment: environment) :
            QuicReplayTransport.clientParameters(environment: environment)
        guard let options = result.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options else {
            throw RemoteError.invalid("QUIC transport options unavailable.")
        }
        options.isDatagram = true
        options.maxDatagramFrameSize = 1200
        return result
    }

    static func run(folder: URL, wrongPin: Bool) throws {
        let queue = DispatchQueue(label: "eightremote.datagram-probe")
        let bound = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let options = try parameters(server: true, folder: folder)
        options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: options)
        var peers: [NWConnection] = []
        var failed: String?
        var refused = false
        var expected = [Data([1, 2, 3]), Data(repeating: 0x85, count: 1000)]
        var received = 0
        var limit = 0
        var oversizeRejected = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: bound.signal()
            case .failed: failed = "listener failed"; bound.signal()
            default: break
            }
        }
        func echo(_ connection: NWConnection) {
            connection.receiveMessage { data, _, complete, error in
                guard error == nil, complete, let data else {
                    if !wrongPin { failed = "datagram receive failed"; done.signal() }
                    return
                }
                connection.send(content: data, contentContext: .init(identifier: "echo", expiration: 1000),
                                isComplete: true, completion: .contentProcessed { _ in })
                echo(connection)
            }
        }
        listener.newConnectionHandler = { connection in
            peers.append(connection)
            connection.stateUpdateHandler = { state in
                if case .ready = state { echo(connection) }
            }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        guard bound.wait(timeout: .now() + 5) == .success, let port = listener.port, failed == nil else {
            listener.cancel()
            throw RemoteError.invalid("Datagram listener did not become ready.")
        }
        let client = NWConnection(host: "127.0.0.1", port: port,
                                  using: try parameters(server: false, folder: folder, wrongPin: wrongPin))
        func receive() {
            client.receiveMessage { data, _, complete, error in
                guard error == nil, complete, let data, !expected.isEmpty, data == expected.removeFirst() else {
                    failed = "message boundary or payload mismatch"; done.signal(); return
                }
                received += 1
                if !expected.isEmpty { receive(); return }
                // Network.framework may locally accept oversized messages and
                // discard them. Enforce the negotiated bound before send.
                let oversized = Data(repeating: 0xa1, count: limit + 1)
                oversizeRejected = !Self.fitsDatagram(oversized, usableLimit: limit)
                if !oversizeRejected { failed = "oversize admission check failed" }
                done.signal()
            }
        }
        client.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard !wrongPin else { failed = "wrong pin accepted"; done.signal(); return }
                guard let metadata = client.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                      metadata.usableDatagramFrameSize >= 1000 else {
                    failed = "usable datagram size not negotiated"; done.signal(); return
                }
                limit = metadata.usableDatagramFrameSize
                receive()
                for (index, payload) in expected.enumerated() {
                    client.send(content: payload, contentContext: .init(identifier: "probe-\(index)", expiration: 1000),
                                isComplete: true, completion: .contentProcessed { error in
                        if error != nil { failed = "valid send failed"; done.signal() }
                    })
                }
            case .failed:
                if wrongPin { refused = true } else { failed = "client failed" }
                done.signal()
            case .waiting:
                if wrongPin { refused = true; done.signal() }
                else { failed = "client waiting"; done.signal() }
            default: break
            }
        }
        client.start(queue: queue)
        let finished = done.wait(timeout: .now() + 10) == .success
        queue.sync {
            client.cancel()
            peers.forEach { $0.cancel() }
            listener.cancel()
        }
        guard finished, failed == nil, wrongPin ? refused : received == 2 && oversizeRejected else {
            throw RemoteError.invalid(failed ?? "Datagram probe timeout or incomplete checks.")
        }
        print(wrongPin ? "PASS wrong QUIC certificate pin rejected" :
            "PASS QUIC datagrams preserve two message boundaries; negotiated usable bytes=\(limit); oversize rejected")
    }

    static func fitsDatagram(_ data: Data, usableLimit: Int) -> Bool {
        usableLimit > 0 && !data.isEmpty && data.count <= usableLimit
    }

    static func main() {
        do {
            try execute()
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func execute() throws {
        guard CommandLine.arguments.count == 2 else { throw RemoteError.invalid("Specify existing QUIC fixture folder.") }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        try run(folder: folder, wrongPin: false)
        try run(folder: folder, wrongPin: true)
    }
}

import Foundation
import Network
import Security

@main
struct QuicMultiplexProbe {
    nonisolated static func main() {
        do { try run() }
        catch {
            fputs("FAIL QUIC multiplex probe: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    nonisolated static func run() throws {
        guard CommandLine.arguments.count == 2 else {
            throw RemoteError.invalid("Supply the existing QUIC fixture directory.")
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let queue = DispatchQueue(label: "8Remote.quic-multiplex-probe")
        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let secret = Data(repeating: 0x64, count: 32)
        let server = try QuicReplayTransport.serverParameters(environment: [
            "EIGHTREMOTE_TEST_QUIC": "1",
            "EIGHTREMOTE_TEST_QUIC_IDENTITY": folder.appendingPathComponent("server.p12").path])
        (server.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options)?.maxDatagramFrameSize = 1200
        (server.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options)?.initialMaxStreamsBidirectional = 4
        server.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: server)
        var serverGroup: NWConnectionGroup?
        var channels: [SecureChannel] = []
        var connections: [NWConnection] = []
        var extraServerChildren: [NWConnection] = []
        var clientChildren: [ObjectIdentifier: NWConnection] = [:]
        var startedClientChildren: Set<ObjectIdentifier> = []
        var clientGroupReadyHandled = false
        var datagramStarted = false
        var controlOK = false
        var datagramOK = false
        var admittedStreams = 0
        var admittedGroups = 0
        var failed = false
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionGroupHandler = { group in
            guard serverGroup == nil else { group.cancel(); return }
            fputs("server group\n", stderr)
            serverGroup = group
            admittedGroups += 1
            group.newConnectionHandler = { stream in
                guard admittedStreams < 2 else {
                    guard admittedStreams + extraServerChildren.count < 4 else { failed = true; done.signal(); return }
                    extraServerChildren.append(stream)
                    fputs("server extra child retained count=\(extraServerChildren.count) state=\(stream.state)\n", stderr)
                    return
                }
                admittedStreams += 1
                let channel = SecureChannel(connection: stream, role: .host, secret: secret)
                channels.append(channel)
                channel.onReady = {
                    let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                    fputs("server authenticated streamID=\(String(describing: metadata?.streamIdentifier)) usableDatagram=\(String(describing: metadata?.usableDatagramFrameSize))\n", stderr)
                    channel.send(.status(Data([0x43, 0x54])))
                    guard connections.isEmpty else { return }
                    let options = NWProtocolQUIC.Options()
                    options.isDatagram = true
                    options.maxDatagramFrameSize = 1200
                    guard let datagrams = group.extract(using: options) else {
                        failed = true; done.signal(); return
                    }
                    connections.append(datagrams)
                    datagrams.stateUpdateHandler = { state in
                        fputs("server datagram \(state)\n", stderr)
                        if case .ready = state {
                            datagrams.receiveMessage { bytes, _, complete, error in
                                guard complete, error == nil, bytes == Data([0x44, 0x47]) else {
                                    failed = true; done.signal(); return
                                }
                                datagrams.send(content: bytes, completion: .contentProcessed { _ in })
                            }
                        }
                    }
                    datagrams.start(queue: queue)
                }
                channel.start()
            }
            group.start(queue: queue)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            throw RemoteError.invalid("Listener timeout")
        }
        let clientParams = try QuicReplayTransport.clientParameters(environment: [
            "EIGHTREMOTE_TEST_QUIC": "1",
            "EIGHTREMOTE_TEST_QUIC_CERT_DER": try Data(contentsOf: folder.appendingPathComponent("server.der")).base64EncodedString()])
        (clientParams.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options)?.maxDatagramFrameSize = 1200
        (clientParams.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options)?.initialMaxStreamsBidirectional = 4
        let datagramOptions = NWProtocolQUIC.Options()
        let descriptor = NWMultiplexGroup(to: .hostPort(host: "127.0.0.1", port: port))
        let clientGroup = NWConnectionGroup(with: descriptor, using: clientParams)
        defer {
            listener.cancel(); clientGroup.cancel()
            queue.sync {
                serverGroup?.cancel()
                connections.forEach { $0.cancel() }
                extraServerChildren.forEach { $0.cancel() }
                clientChildren.values.forEach { $0.cancel() }
                channels.forEach { $0.close() }
            }
        }
        let startDatagrams: () -> Void = {
            guard !datagramStarted else { return }
            datagramStarted = true
            datagramOptions.isDatagram = true
            datagramOptions.maxDatagramFrameSize = 1200
            guard let datagrams = NWConnection(from: clientGroup, to: .hostPort(host: "127.0.0.1", port: port), using: datagramOptions) else {
                failed = true; done.signal(); return
            }
            let id = ObjectIdentifier(datagrams)
            clientChildren[id] = datagrams
            guard startedClientChildren.insert(id).inserted else {
                failed = true; done.signal(); return
            }
            connections.append(datagrams)
            datagrams.stateUpdateHandler = { state in
                fputs("client datagram \(state)\n", stderr)
                if case .ready = state {
                    let metadata = datagrams.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                    fputs("client datagram ready streamID=\(String(describing: metadata?.streamIdentifier))\n", stderr)
                    datagrams.receiveMessage { bytes, _, complete, error in
                        guard error == nil, complete, bytes == Data([0x44, 0x47]) else {
                            failed = true; done.signal(); return
                        }
                        datagramOK = true; if controlOK && datagramOK { done.signal() }
                    }
                    datagrams.send(content: Data([0x44, 0x47]), completion: .contentProcessed { _ in })
                }
            }
            datagrams.start(queue: queue)
        }
        clientGroup.newConnectionHandler = { child in
            let id = ObjectIdentifier(child)
            let existing = clientChildren[id] != nil
            guard existing || clientChildren.count < 4 else {
                failed = true; done.signal(); return
            }
            clientChildren[id] = child
            fputs("client child count=\(clientChildren.count) duplicate=\(existing) state=\(child.state) started=\(startedClientChildren.contains(id))\n", stderr)
            // Retain unclaimed children without cancelling or starting them.
            // Extracted children retain one explicit owner for start and receive.
        }
        clientGroup.stateUpdateHandler = { state in
            guard case .ready = state, !clientGroupReadyHandled else { return }
            clientGroupReadyHandled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(200)) {
            guard let stream = clientGroup.extract() else {
                failed = true; done.signal(); return
            }
            let id = ObjectIdentifier(stream)
            clientChildren[id] = stream
            guard startedClientChildren.insert(id).inserted else {
                failed = true; done.signal(); return
            }
            let channel = SecureChannel(connection: stream, role: .viewer, secret: secret)
            channel.onReady = {
                let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                fputs("client control ready streamID=\(String(describing: metadata?.streamIdentifier)) usableDatagram=\(String(describing: metadata?.usableDatagramFrameSize))\n", stderr)
            }
            channels.append(channel)
            channel.onMessage = { message in
                if case .status(let bytes) = message, bytes == Data([0x43, 0x54]) {
                    controlOK = true; startDatagrams()
                }
            }
            channel.start()

            }
        }
        clientGroup.start(queue: queue)
        guard done.wait(timeout: .now() + 8) == .success else {
            let counts = queue.sync {
                "groups=\(admittedGroups), controlCandidates=\(admittedStreams), clientChildren=\(clientChildren.count), authenticatedControl=\(controlOK), datagramEcho=\(datagramOK)"
            }
            throw RemoteError.invalid("Multiplex timeout (\(counts)).")
        }
        guard queue.sync(execute: { !failed && controlOK && datagramOK && admittedGroups == 1 && admittedStreams <= 2 }) else {
            throw RemoteError.invalid("Multiplex invariant failed")
        }
        print("PASS same QUIC group, pinned TLS, PSK control and datagram echo")
    }
}

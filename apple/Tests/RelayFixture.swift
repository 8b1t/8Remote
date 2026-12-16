import Foundation
import Network

/// Starts only a disposable loopback relay, with OS-assigned port and fixture credentials.
final class RelayFixture {
    static let room = "AAAAAAAAAAAAAAAAAAAAAA"
    static let ticket = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    private final class StartupLine {
        let lock = NSLock()
        let received = DispatchSemaphore(value: 0)
        var bytes = Data()
        var complete = false

        func append(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            guard !complete else { return }
            bytes.append(data.prefix(max(0, 1024 - bytes.count)))
            if data.isEmpty || bytes.contains(10) || bytes.count == 1024 {
                complete = true
                received.signal()
            }
        }

        func value() -> String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: bytes.prefix(while: { $0 != 10 }), as: UTF8.self)
        }
    }

    private let process = Process()
    private let output = Pipe()
    let port: NWEndpoint.Port

    init() throws {
        guard let binary = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_RELAY_BINARY"] else {
            throw RemoteError.invalid("Run the network tests through their build script.")
        }
        process.executableURL = URL(fileURLWithPath: binary)
        var environment = ProcessInfo.processInfo.environment
        environment["EIGHTREMOTE_RELAY_BIND"] = "127.0.0.1:0"
        environment["EIGHTREMOTE_RELAY_MAX_ENDPOINTS"] = "8"
        environment["EIGHTREMOTE_RELAY_MAX_ROOMS"] = "4"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = output
        let startup = StartupLine()
        output.fileHandleForReading.readabilityHandler = { handle in
            startup.append(handle.availableData)
        }
        do {
            try process.run()
            guard startup.received.wait(timeout: .now() + 5) == .success else {
                throw RemoteError.invalid("Loopback relay did not start within five seconds.")
            }
            let prefix = "8Remote relay listening on 127.0.0.1:"
            let line = startup.value()
            guard line.hasPrefix(prefix), let value = UInt16(line.dropFirst(prefix.count)),
                  let port = NWEndpoint.Port(rawValue: value), value != 0 else {
                throw RemoteError.invalid("Loopback relay could not bind.")
            }
            self.port = port
            output.fileHandleForReading.readabilityHandler = nil
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            throw error
        }
    }

    func channel(role: SecureChannel.Role, secret: Data, ticket: String = RelayFixture.ticket) -> SecureChannel {
        let name = role == .host ? "host" : "viewer"
        return SecureChannel(
            connection: NWConnection(host: "127.0.0.1", port: port, using: SecureChannel.tcpParameters()), role: role, secret: secret,
            relayPrelude: "8REMOTE1 \(name) \(Self.room) \(ticket)\n"
        )
    }

    deinit {
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
}

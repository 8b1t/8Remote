import Foundation
import Network

private struct ProbeFailure: LocalizedError {
    let errorDescription: String?
    init(_ details: String) { errorDescription = details }
}

@MainActor
private final class ProbeListener {
    private let queue = DispatchQueue(label: "8Remote.listener-restart-probe")
    private let retry: InitialFixedPortRetry
    private let fixedPort: NWEndpoint.Port?
    private let retriesEnabled: Bool
    private var listener: NWListener?
    private var retiringListener: NWListener?
    private var running = false

    var accept: ((NWConnection) -> Void)?
    private(set) var port: NWEndpoint.Port?
    private(set) var failure: NWError?
    private(set) var exhausted = false
    private(set) var attempts = 0
    private(set) var conflictTimes: [ContinuousClock.Instant] = []
    private(set) var attemptTimes: [ContinuousClock.Instant] = []
    var conflicts: Int { conflictTimes.count }
    var retired: Bool { listener == nil && retiringListener == nil }

    init(port: NWEndpoint.Port? = nil, retriesEnabled: Bool = false,
         policy: InitialFixedPortRetry.Policy = .reusable) {
        fixedPort = port
        self.retriesEnabled = retriesEnabled
        retry = InitialFixedPortRetry(policy: policy)
    }

    func start() {
        running = true
        attempt()
    }

    func stop() {
        running = false
        retry.cancel()
        retire()
    }

    private func retire() {
        guard let listener else { return }
        self.listener = nil
        retiringListener = listener
        listener.cancel()
    }

    private func attempt() {
        guard running, retired else { return }
        attempts += 1
        attemptTimes.append(ContinuousClock.now)
        let parameters = SecureChannel.tcpParameters()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: fixedPort ?? .any)
        do {
            let listener = try NWListener(using: parameters, on: .any)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                DispatchQueue.main.async {
                    guard let self, let listener else { return }
                    if state == .cancelled && self.retiringListener === listener {
                        self.retiringListener = nil
                        return
                    }
                    guard self.running, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        if self.retry.expired {
                            self.exhausted = true
                            self.stop()
                        } else {
                            self.retry.cancel()
                            self.port = listener.port
                        }
                    case .waiting(let error), .failed(let error):
                        self.handle(error)
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                DispatchQueue.main.async {
                    guard let self, self.running, let accept = self.accept else {
                        connection.cancel()
                        return
                    }
                    accept(connection)
                }
            }
            listener.start(queue: queue)
        } catch {
            handle(error as? NWError ?? .posix(.EIO))
        }
    }

    private func handle(_ error: NWError) {
        if case .posix(.EADDRINUSE) = error { conflictTimes.append(ContinuousClock.now) }
        guard retriesEnabled, port == nil,
              retry.request(for: error, isRetired: { [weak self] in self?.retired == true },
                            retry: { [weak self] in self?.attempt() },
                            exhausted: { [weak self] in
                  self?.exhausted = true
                  self?.stop()
              }) else {
            failure = error
            stop()
            return
        }
        retire()
    }
}

@MainActor
private final class AuthenticatedExchange {
    private let secret = Data(repeating: 42, count: 32)
    private let marker = Data([1, 2, 3])
    private let connection: NWConnection
    private let viewer: SecureChannel
    private var accepted: NWConnection?
    private var host: SecureChannel?
    private var viewerReady = false
    private var hostReady = false
    private(set) var received = 0

    init(port: NWEndpoint.Port) {
        let connection = NWConnection(host: "127.0.0.1", port: port, using: SecureChannel.tcpParameters())
        self.connection = connection
        viewer = SecureChannel(connection: connection, role: .viewer, secret: secret)
        viewer.onReady = { [weak self] in
            DispatchQueue.main.async { self?.viewerReady = true }
        }
    }

    var ready: Bool { viewerReady && hostReady }
    var retired: Bool { connection.state == .cancelled && accepted?.state == .cancelled }

    func accept(_ connection: NWConnection) {
        accepted = connection
        let host = SecureChannel(connection: connection, role: .host, secret: secret)
        self.host = host
        host.onReady = { [weak self] in
            DispatchQueue.main.async { self?.hostReady = true }
        }
        host.onMessage = { [weak self] message in
            guard case .status(let data) = message else { return }
            DispatchQueue.main.async {
                guard let self, data == self.marker else { return }
                self.received += 1
            }
        }
        host.start()
    }

    func start() { viewer.start() }
    func send() { viewer.send(.status(marker)) }
    func close() {
        viewer.close()
        host?.close()
    }
}

@main
struct ListenerRestartProbe {
    @MainActor
    static func main() async {
        do {
            try await acceptedConnection()
            try await heldPort()
            print("PASS fixed-port listener restart policy")
        } catch {
            fputs("FAIL listener restart: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func wait(_ description: String, timeout: Duration = .seconds(4),
                             until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ProbeFailure(description) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private static func acceptedConnection() async throws {
        let original = ProbeListener()
        defer { original.stop() }
        original.start()
        try await wait("Initial loopback listener did not bind") { original.port != nil || original.failure != nil }
        guard let port = original.port else { throw ProbeFailure("Could not bind initial loopback listener") }

        let exchange = AuthenticatedExchange(port: port)
        defer { exchange.close() }
        original.accept = { exchange.accept($0) }
        exchange.start()
        try await wait("Loopback channel did not authenticate") { exchange.ready }
        exchange.send()
        try await wait("Authenticated loopback frame was not delivered") { exchange.received == 1 }
        original.stop()
        try await wait("Original listener did not cancel") { original.retired }

        let immediate = ProbeListener(port: port)
        defer { immediate.stop() }
        immediate.start()
        try await wait("Immediate fixed-port rebind did not report a state") {
            immediate.port != nil || immediate.failure != nil
        }
        if immediate.port == nil && immediate.failure != .posix(.EADDRINUSE) {
            throw ProbeFailure("Unexpected error rebinding with an accepted connection")
        }
        print(immediate.port != nil ? "OBSERVED direct rebind while accepted channel remained open"
                                     : "OBSERVED port conflict while accepted channel remained open")
        immediate.stop()
        try await wait("Immediate rebind listener did not cancel") { immediate.retired }
        exchange.send()
        try await wait("Accepted channel retired along with listener unexpectedly") { exchange.received == 2 }
        exchange.close()
        try await wait("Accepted and connecting transports did not cancel") { exchange.retired }

        let restarted = ProbeListener(port: port, retriesEnabled: true)
        defer { restarted.stop() }
        restarted.start()
        try await wait("Could not rebind after terminating accepted connection") { restarted.port != nil }
        print("PASS authenticated accepted connection retirement and fixed-port rebind")
    }

    @MainActor
    private static func checkSpacing(_ listener: ProbeListener, minimum: Duration) throws {
        let attempts = listener.attemptTimes.dropFirst()
        guard attempts.count >= 2, listener.conflictTimes.count >= attempts.count,
              zip(listener.conflictTimes, attempts).allSatisfy({ $0.0.duration(to: $0.1) >= minimum }) else {
            throw ProbeFailure("A fixed-port retry fired early after an asynchronous bind conflict")
        }
    }

    @MainActor
    private static func heldPort() async throws {
        let blocker = ProbeListener()
        defer { blocker.stop() }
        blocker.start()
        try await wait("Could not bind fixture blocking listener") { blocker.port != nil }
        guard let port = blocker.port else { throw ProbeFailure("Missing fixture port") }

        let reusablePolicy = InitialFixedPortRetry.Policy.reusable
        guard reusablePolicy.timeout == .seconds(75), reusablePolicy.retryInterval == .seconds(1) else {
            throw ProbeFailure("Reusable retry policy duration or interval changed")
        }
        let permanent = ProbeListener(port: port, retriesEnabled: true, policy: .short)
        let start = ContinuousClock.now
        defer { permanent.stop() }
        permanent.start()
        try await wait("Permanent bind conflict did not stop") { permanent.exhausted }
        guard permanent.conflicts >= 2, permanent.port == nil,
              ContinuousClock.now - start >= .seconds(3) else { throw ProbeFailure("Permanent conflict was not bounded") }
        try await wait("Permanently failed listener did not cancel") { permanent.retired }
        try checkSpacing(permanent, minimum: .milliseconds(150))

        let reusable = ProbeListener(port: port, retriesEnabled: true)
        defer { reusable.stop() }
        reusable.start()
        try await wait("Reusable fixture did not encounter two retry conflicts") { reusable.conflicts >= 3 }
        try checkSpacing(reusable, minimum: .seconds(1))
        reusable.stop()
        let reusableAttempts = reusable.attempts
        try await wait("Reusable fixture did not retire after Stop") { reusable.retired }
        try await Task.sleep(for: .milliseconds(1100))
        guard reusable.attempts == reusableAttempts, !reusable.exhausted else {
            throw ProbeFailure("Reusable retry resumed after Stop")
        }
        print("PASS 150 ms test and one-second reusable retry spacing after asynchronous bind errors")

        let canceled = ProbeListener(port: port, retriesEnabled: true, policy: .short)
        defer { canceled.stop() }
        canceled.start()
        try await wait("Stop fixture did not encounter a bind conflict") { canceled.conflicts == 1 }
        canceled.stop()
        let canceledAttempts = canceled.attempts

        let transient = ProbeListener(port: port, retriesEnabled: true, policy: .short)
        defer { transient.stop() }
        transient.start()
        try await wait("Transient fixture did not retry while blocked") { transient.conflicts >= 2 }
        blocker.stop()
        try await wait("Fixture blocker did not cancel") { blocker.retired }
        try await wait("Transient conflict did not recover") { transient.port != nil }
        try await Task.sleep(for: .milliseconds(350))
        guard transient.port == port, !transient.exhausted, canceled.attempts == canceledAttempts,
              canceled.port == nil, canceled.retired else { throw ProbeFailure("Old retry resumed after Stop") }
        print("PASS permanent conflict timeout, transient fixed-port recovery, and Stop cancellation")
    }
}

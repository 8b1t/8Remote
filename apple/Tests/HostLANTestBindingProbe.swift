import Darwin
import Foundation
import Network

@main
struct HostLANTestBindingProbe {
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if !arguments.isEmpty {
            guard arguments.count == 4, arguments[0] == "--network" else {
                throw Failure("Expected --network VPN_IPV4 LOCAL_IPV4 LOCAL_ULA.")
            }
            try await testParallelListeners(vpn: arguments[1], locals: Array(arguments.dropFirst(2)))
        }
        // Fixed LAN ports fall back once only for an actual bind conflict.
        precondition(HostLocalRouteBinding.shouldFallbackToEphemeral(error: .posix(.EADDRINUSE), alreadyEphemeral: false))
        precondition(!HostLocalRouteBinding.shouldFallbackToEphemeral(error: .posix(.EADDRINUSE), alreadyEphemeral: true))
        precondition(!HostLocalRouteBinding.shouldFallbackToEphemeral(error: .posix(.EADDRNOTAVAIL), alreadyEphemeral: false))
        precondition(!HostLocalRouteBinding.shouldFallbackToEphemeral(error: .posix(.EACCES), alreadyEphemeral: false))
        let stableV4 = HostLocalRouteBinding.preferredPort(address: "192.168.1.42", servicePort: 48732).rawValue
        let stableV6 = HostLocalRouteBinding.preferredPort(address: "fd00:1234::abcd", servicePort: 48732).rawValue
        precondition(stableV4 == 65_095 && stableV6 == 55_355)
        let active = UInt32(IFF_UP | IFF_RUNNING)
        let encounteredAddresses = [
            "192.168.1.42", "10.1.2.3", "172.16.0.1", "172.31.0.1",
            "172.32.0.1", "172.15.0.1", "192.168.001.42", "100.64.0.42",
            "169.254.1.2", "127.0.0.1", "0.0.0.0", "8.8.8.8", "::1", ""
        ]
        for (index, address) in encounteredAddresses.enumerated() {
            let selection = HostLocalRouteBinding.select(
                address, reusable: true, relay: false, interfaces: [("en0", address, active)]
            )
            precondition(selection == (index < 4 ? .endpoint(.init(address: address, interfaceName: "en0")) : .invalid), "Private IPv4 classification")
        }
        let address = encounteredAddresses[0]
        let valid = [("en12", address, active)]
        precondition(HostLocalRouteBinding.select(nil, reusable: true, relay: false, interfaces: valid) == .disabled)
        precondition(HostLocalRouteBinding.select(address, reusable: false, relay: false, interfaces: valid) == .invalid)
        precondition(HostLocalRouteBinding.select(address, reusable: true, relay: true, interfaces: valid) == .invalid)
        precondition(HostLocalRouteBinding.select(address, reusable: true, relay: false, interfaces: valid) == .endpoint(.init(address: address, interfaceName: "en12")))
        for invalid in [
            ("utun0", address, active), ("en", address, active), ("en3a", address, active),
            ("en0", address, UInt32(IFF_UP)), ("en0", address, UInt32(IFF_RUNNING)),
            ("en0", address, active | UInt32(IFF_LOOPBACK)), ("en0", "192.168.1.43", active)
        ] {
            precondition(HostLocalRouteBinding.select(address, reusable: true, relay: false, interfaces: [invalid]) == .invalid)
        }
        precondition(HostLocalRouteBinding.select(address, reusable: true, relay: false,
                                               interfaces: valid + [("en0", address, active)]) == .invalid,
                     "Ambiguous address on multiple physical interfaces must reject")
        precondition(HostLocalRouteBinding.select(address, reusable: true, relay: false, interfaces: valid + valid)
                     == .endpoint(.init(address: address, interfaceName: "en12")),
                     "Duplicate records for the same interface still identify one interface")
        precondition(HostLocalRouteBinding.select(address, reusable: true, relay: false, interfaces: []) == .invalid,
                     "Retry after local interface disappears must reject")
        let ula = "fd00:1234::abcd"
        let explicitULA = "FD00:1234:0000:0000:0000:0000:0000:ABCD"
        let ulaSelection = HostLocalRouteBinding.Selection.endpoint(.init(address: ula, interfaceName: "en0"))
        precondition(HostLocalRouteBinding.select(explicitULA, reusable: true, relay: false,
                                               interfaces: [("en0", ula, active)]) == ulaSelection)
        precondition(HostLocalRouteBinding.select(ula, reusable: true, relay: false,
                                               interfaces: [("en0", explicitULA, active)]) == ulaSelection)
        precondition(HostLocalRouteBinding.select(ula, reusable: true, relay: false,
                                               interfaces: [("utun5", explicitULA, active)]) == .invalid)
        precondition(HostLocalRouteBinding.select(ula, reusable: true, relay: false,
                                               interfaces: [("en0", "fd00:1234::abce", active)]) == .invalid)
        for invalid in ["2001:4860::8888", "fe80::1", "::ffff:192.168.1.1", "fd00::1%en0", "[fd00::1]"] {
            precondition(HostLocalRouteBinding.select(invalid, reusable: true, relay: false,
                                                   interfaces: [("en0", invalid, active)]) == .invalid)
        }
        let discovered: [(name: String, address: String, flags: UInt32)] = [
            ("en0", "192.168.4.20", active), ("en0", "fd00::4", active),
            ("en1", "fd00::2", active), ("en0", "10.5.1.7", active),
            ("en2", "fd00::7", active), ("en0", "fd00::7", active),
            ("en0", "fd00::8", active), ("en0", "2001:db8::1", active),
            ("en0", "fd00::5", UInt32(IFF_UP)), ("utun5", "fd00::1", active),
            ("en9", "10.5.1.11", active | UInt32(IFF_LOOPBACK)),
        ]
        let bounded = HostLocalRouteBinding.boundedCandidates(enabled: true, interfaces: discovered)
        precondition(bounded.map(\.address) == ["fd00::2", "fd00::4", "fd00::8", "10.5.1.7"])
        precondition(HostLocalRouteBinding.boundedCandidates(enabled: false, interfaces: discovered).isEmpty)
        let eligible = HostLocalRouteBinding.candidates(interfaces: discovered)
        precondition(eligible.count == 5 && !eligible.contains(where: { $0.address == "fd00::7" }))
        let afterRemoval = discovered.filter { $0.address != "fd00::2" }
        precondition(!HostLocalRouteBinding.candidates(interfaces: afterRemoval).contains(bounded[0]))
        print("Host LAN test binding passed exact-private IPv4/ULA, mode, interface and retry checks")
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    private static func testParallelListeners(vpn: String, locals: [String]) async throws {
        let addresses = HostLocalRouteBinding.localAddresses()
        let octets = vpn.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]),
              octets.map(String.init).joined(separator: ".") == vpn,
              addresses.contains(where: {
                  $0.address == vpn && $0.name.hasPrefix("utun") && $0.flags & UInt32(IFF_RUNNING) != 0
              }) else { throw Failure("The VPN test address is not locally assigned to an active tunnel.") }
        let candidates = HostLocalRouteBinding.candidates(interfaces: addresses)
        let endpoints = locals.compactMap { supplied in
            candidates.first { $0.address == LocalRouteAddress.normalized(supplied) }
        }
        guard endpoints.count == 2, Set(endpoints).count == 2,
              endpoints.contains(where: { $0.address.contains(":") }),
              endpoints.contains(where: { !$0.address.contains(":") }) else {
            throw Failure("The two local test addresses must be assigned private IPv4 and ULA literals.")
        }

        let primaryParameters = NWParameters.tcp
        primaryParameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(vpn), port: .any)
        let primary = try NWListener(using: primaryParameters, on: .any)
        var listeners = [primary]
        defer { listeners.forEach { $0.cancel() } }
        try await start(primary)
        guard let preferredPort = primary.port, preferredPort != .any else {
            throw Failure("Could not read the primary listener port.")
        }
        var expectedPorts = [preferredPort]
        for endpoint in endpoints {
            guard let interface = await HostLANInterfaceLookup.resolve(name: endpoint.interfaceName) else {
                throw Failure("Could not resolve the test physical interface.")
            }
            let parameters = NWParameters.tcp
            let stablePort = HostLocalRouteBinding.preferredPort(address: endpoint.address, servicePort: preferredPort.rawValue)
            HostLocalRouteBinding.configure(parameters: parameters, endpoint: endpoint, interface: interface,
                                            port: stablePort)
            let listener = try NWListener(using: parameters, on: .any)
            listeners.append(listener)
            expectedPorts.append(stablePort)
            try await start(listener)
        }
        let ports = listeners.compactMap { $0.port }
        guard ports == expectedPorts else {
            throw Failure("Exact VPN/private listeners did not keep their assigned ports.")
        }
        print("PASS concurrent exact VPN, IPv4 LAN and ULA LAN listeners on stable route ports")
    }

    private static func start(_ listener: NWListener) async throws {
        let queue = DispatchQueue(label: "auto-local.binding-probe")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completion = Completion(continuation)
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    completion.finish(.success(()))
                case .failed(let error), .waiting(let error):
                    completion.finish(.failure(error))
                case .cancelled:
                    completion.finish(.failure(Failure("Listener cancelled before readiness.")))
                default:
                    break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(2)) {
                completion.finish(.failure(Failure("Listener readiness timed out.")))
            }
        }
    }

    private final class Completion: @unchecked Sendable {
        private var continuation: CheckedContinuation<Void, Error>?

        init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }

        func finish(_ result: Result<Void, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }
}

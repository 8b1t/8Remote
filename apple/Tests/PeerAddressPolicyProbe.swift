import Foundation
import Network

@main
struct PeerAddressPolicyProbe {
    static func endpoint(_ literal: String) -> NWEndpoint {
        let host: NWEndpoint.Host
        if let v4 = IPv4Address(literal) {
            host = .ipv4(v4)
        } else if let v6 = IPv6Address(literal) {
            host = .ipv6(v6)
        } else {
            preconditionFailure("probe literal does not parse: \(literal)")
        }
        return .hostPort(host: host, port: 48732)
    }

    static func main() {
        let allowed = [
            "127.0.0.1", "10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.254",
            "192.168.0.1", "192.168.2.20", "100.64.0.1", "100.127.255.254", "169.254.10.10",
            "::1", "fc00::1", "fd7a:115c:a1e0::1", "fe80::1", "febf::1", "::ffff:192.168.1.5",
            "::ffff:100.100.1.1",
        ]
        let refused = [
            "0.0.0.0", "1.1.1.1", "8.8.8.8", "11.0.0.1", "172.15.255.255", "172.32.0.1",
            "192.167.255.255", "192.169.0.1", "100.63.255.255", "100.128.0.0", "169.253.1.1",
            "169.255.1.1", "224.0.0.1", "255.255.255.255",
            "::", "2001:4860:4860::8888", "2a00::1", "fec0::1", "ff02::1", "::ffff:8.8.8.8",
            "64:ff9b::808:808", "2002:c0a8:101::1", "::192.168.1.5",
        ]
        for literal in allowed {
            precondition(HostPeerAddressPolicy.allows(endpoint(literal)), "refused a private source: \(literal)")
        }
        for literal in refused {
            precondition(!HostPeerAddressPolicy.allows(endpoint(literal)), "allowed an outside source: \(literal)")
        }
        // A name or a service is never a peer's source address.
        precondition(!HostPeerAddressPolicy.allows(.hostPort(host: .name("viewer.local", nil), port: 48732)))
        precondition(!HostPeerAddressPolicy.allows(.service(name: "viewer", type: "_8remote._tcp", domain: "local.",
                                                            interface: nil)))
        // One-shot sharing starts only on a private address of this Mac: the same rule, from its text.
        for literal in allowed {
            precondition(HostPeerAddressPolicy.allows(literal: literal), "refused a private address of this Mac: \(literal)")
        }
        for literal in refused {
            precondition(!HostPeerAddressPolicy.allows(literal: literal), "allowed a non-private address of this Mac: \(literal)")
        }
        for text in ["Unavailable", "", "viewer.local", "192.168.1.5:48732"] {
            precondition(!HostPeerAddressPolicy.allows(literal: text), "allowed text that is not an address: \(text)")
        }
        print("Peer address policy passed: \(allowed.count) private sources allowed, \(refused.count + 2) refused,"
              + " and the same for this Mac's own address text")
    }
}

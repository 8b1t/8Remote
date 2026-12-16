import Foundation
@main
struct QuicMediaLoopbackProbe {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = root.appendingPathComponent(".build/quic-media-recovery")
        let fixture = try TransportReplayFixture.decode(Data(contentsOf: root.appendingPathComponent(".build/transport-replay/fixture.bin")))
        let inject = CommandLine.arguments.contains("--inject-loss")
        let stopEarly = CommandLine.arguments.contains("--stop-early")
        let runID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let env = ["EIGHTREMOTE_QUIC_MEDIA_PROBE": "1", "EIGHTREMOTE_TEST_QUIC": "1",
                   "EIGHTREMOTE_DATAGRAM_HOST": "127.0.0.1", "EIGHTREMOTE_DATAGRAM_PORT": "49762",
                   "EIGHTREMOTE_DATAGRAM_SECONDS": "10", "EIGHTREMOTE_MEDIA_INJECT_LOSS": inject ? "1" : "0",
                   "EIGHTREMOTE_DATAGRAM_SECRET": Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                   "EIGHTREMOTE_DATAGRAM_RUN_ID": runID,
                   "EIGHTREMOTE_TEST_QUIC_IDENTITY": root.appendingPathComponent(".build/quic-replay-test/server.p12").path,
                   "EIGHTREMOTE_TEST_QUIC_CERT_DER": try Data(contentsOf: root.appendingPathComponent(".build/quic-replay-test/server.der")).base64EncodedString()]
        let serverURL = output.appendingPathComponent("loopback-host.json"), viewerURL = output.appendingPathComponent("loopback-viewer.json")
        try? FileManager.default.removeItem(at: serverURL); try? FileManager.default.removeItem(at: viewerURL)
        let decoder = DebugQuicMediaDecoder()
        let server = try DebugQuicMediaEndpoint(environment: env, fixture: fixture, reportURL: serverURL, allowLoopbackForTesting: true)
        let viewer = try DebugQuicMediaEndpoint(environment: env, fixture: nil, reportURL: viewerURL, allowLoopbackForTesting: true, decode: decoder.decode)
        try server.start(); Thread.sleep(forTimeInterval: 0.2); try viewer.start()
        let began = Date()
        var stoppedEarly = false
        let deadline = Date().addingTimeInterval(25)
        while (!server.isStopped || !viewer.isStopped), Date() < deadline {
            if stopEarly, !stoppedEarly, Date().timeIntervalSince(began) >= 2 {
                stoppedEarly = true; viewer.stop(reason: .sceneBackground)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        server.stop(); viewer.stop(); Thread.sleep(forTimeInterval: 0.3)
        let a = try JSONSerialization.jsonObject(with: Data(contentsOf: serverURL)) as! [String: Any]
        let b = try JSONSerialization.jsonObject(with: Data(contentsOf: viewerURL)) as! [String: Any]
        if stopEarly {
            guard a["complete"] as? Bool == false, b["complete"] as? Bool == false,
                  b["endReason"] as? Int == DebugQuicMediaEndpoint.EndReason.sceneBackground.rawValue,
                  a["endReason"] as? Int == DebugQuicMediaEndpoint.EndReason.transportFailure.rawValue else {
                throw RemoteError.invalid("Incomplete diagnostic stop was misreported.")
            }
            print("PASS explicit scene-stop reason, peer shutdown and incomplete terminal reports")
            return
        }
        guard a["complete"] as? Bool == true, b["complete"] as? Bool == true,
              b["decodeErrors"] as? Int == 0, (b["dependentDecoded"] as? Int ?? 0) > 100,
              !inject || ((a["injectedLosses"] as? Int == 1) && (b["dependentAfterRecovery"] as? Int ?? 0) > 0) else {
            print("Host numeric report: \(a)"); print("Viewer numeric report: \(b)")
            throw RemoteError.invalid("QUIC media loopback failed.")
        }
        print("PASS paired QUIC connections, reliable IDR, decoded barrier, bounded dependent datagrams and hardware decode; injected loss=\(inject)")
    }
}

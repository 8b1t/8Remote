import Foundation
@main
struct QuicLiveMediaLoopbackProbe {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = root.appendingPathComponent(".build/quic-media-recovery")
        let fixture = try TransportReplayFixture.decode(Data(contentsOf: root.appendingPathComponent(".build/transport-replay/fixture.bin")))
        let inject = CommandLine.arguments.contains("--inject-loss")
        let stopEarly = CommandLine.arguments.contains("--stop-early")
        let paceDatagrams = CommandLine.arguments.contains("--pace-datagrams")
        let runID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let env = ["EIGHTREMOTE_QUIC_MEDIA_PROBE": "1", "EIGHTREMOTE_TEST_QUIC": "1",
                   "EIGHTREMOTE_DATAGRAM_HOST": "127.0.0.1", "EIGHTREMOTE_DATAGRAM_PORT": "49762",
                   "EIGHTREMOTE_DATAGRAM_SECONDS": "10", "EIGHTREMOTE_MEDIA_INJECT_LOSS": inject ? "1" : "0",
                   "EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS": paceDatagrams ? "1" : "0",
                   "EIGHTREMOTE_DATAGRAM_SECRET": Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                   "EIGHTREMOTE_DATAGRAM_RUN_ID": runID,
                   "EIGHTREMOTE_TEST_QUIC_IDENTITY": root.appendingPathComponent(".build/quic-replay-test/server.p12").path,
                   "EIGHTREMOTE_TEST_QUIC_CERT_DER": try Data(contentsOf: root.appendingPathComponent(".build/quic-replay-test/server.der")).base64EncodedString()]
        let serverURL = output.appendingPathComponent("live-loopback-host.json"), viewerURL = output.appendingPathComponent("live-loopback-viewer.json")
        try? FileManager.default.removeItem(at: serverURL); try? FileManager.default.removeItem(at: viewerURL)
        let decoder = DebugQuicMediaDecoder()
        let source = DispatchQueue(label: "test.live-source")
        var server: DebugQuicMediaEndpoint!
        var frame = 0
        var wantsKey = true
        var sending = false
        var admitted = 0, suppressed = 0
        server = try DebugQuicMediaEndpoint(environment: env, fixture: nil, reportURL: serverURL,
            allowLoopbackForTesting: true, liveSource: true, liveMode: true,
            onReady: {
                // A dependent picture before the initial IDR must advance the local
                // producer without counting as a media admission.
                server.submitLive(fixture.packets[1]) { bytes in source.async {
                    if bytes == 0 { suppressed += 1 }
                } }
            },
            requestKeyframe: { source.async { wantsKey = true } })
        let timer = DispatchSource.makeTimerSource(queue: source)
        timer.schedule(deadline: .now(), repeating: .milliseconds(17))
        timer.setEventHandler {
            guard !sending else { return }
            var packet = fixture.packets[wantsKey ? 0 : min(frame, fixture.packets.count - 1)]
            if wantsKey { frame = 0; wantsKey = false }
            frame += 1; packet.timestampUs = UInt64(DispatchTime.now().uptimeNanoseconds / 1000)
            sending = true
            server.submitLive(packet) { bytes in source.async {
                if let bytes { if bytes > 0 { admitted += 1 } else { suppressed += 1 } }
                sending = false
            } }
        }
        timer.resume()
        let viewer = try DebugQuicMediaEndpoint(environment: env, fixture: nil, reportURL: viewerURL, allowLoopbackForTesting: true, decode: decoder.decode, liveMode: true)
        try server.start(); Thread.sleep(forTimeInterval: 0.2); try viewer.start()
        let began = Date()
        var stoppedEarly = false
        let deadline = Date().addingTimeInterval(7)
        while (!server.isStopped || !viewer.isStopped), Date() < deadline {
            if stopEarly, !stoppedEarly, Date().timeIntervalSince(began) >= 2 {
                stoppedEarly = true; viewer.stop(reason: .sceneBackground)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        server.stop(); viewer.stop(); Thread.sleep(forTimeInterval: 0.3)
        let a = try JSONSerialization.jsonObject(with: Data(contentsOf: serverURL)) as! [String: Any]
        let b = try JSONSerialization.jsonObject(with: Data(contentsOf: viewerURL)) as! [String: Any]
        timer.cancel()
        guard a["complete"] as? Bool == false, b["complete"] as? Bool == false,
              a["active"] as? Bool == false, b["active"] as? Bool == false,
              a["pacesLiveDatagrams"] as? Bool == paceDatagrams,
              a["liveMode"] as? Bool == true, b["liveMode"] as? Bool == true else {
            throw RemoteError.invalid("Deliberate live stop was misreported as a completed fixture trial.")
        }
        if stopEarly {
            guard b["endReason"] as? Int == DebugQuicMediaEndpoint.EndReason.sceneBackground.rawValue,
                  a["endReason"] as? Int == DebugQuicMediaEndpoint.EndReason.transportFailure.rawValue else {
                throw RemoteError.invalid("Live scene stop did not tear down its peer.")
            }
            print("PASS live scene stop, peer teardown and incomplete terminal reports")
            return
        }
        let observed = source.sync { (admitted, suppressed) }
        guard observed.0 == (a["keyframeACKs"] as? Int ?? 0) + (a["dependentSent"] as? Int ?? 0),
              observed.1 == (a["liveLocalSuppressions"] as? Int ?? 0) + (a["injectedLosses"] as? Int ?? 0) else {
            throw RemoteError.invalid("Suppressed media was counted as an admitted send.")
        }
        guard (a["keyframeACKs"] as? Int ?? 0) >= 1,
              (b["dependentDecoded"] as? Int ?? 0) > 100,
              b["decodeErrors"] as? Int == 0,
              !inject || ((a["injectedLosses"] as? Int == 1) && (b["dependentAfterRecovery"] as? Int ?? 0) > 0) else {
            throw RemoteError.invalid("Live-source loopback counters failed.")
        }
        print("PASS live-source endpoint, decoded key barrier, dependent hardware decode, periodic reports and loss recovery")
    }
}

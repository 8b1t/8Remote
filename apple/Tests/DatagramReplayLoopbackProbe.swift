import Foundation
@main
struct DatagramReplayLoopbackProbe {
    static func main() throws {
        precondition(DebugDatagramPacer.slot(elapsedNanoseconds: 16_666_666, limit: 600) == 0)
        precondition(DebugDatagramPacer.slot(elapsedNanoseconds: 16_666_667, limit: 600) == 1)
        precondition(DebugDatagramPacer.deadlineOffset(nextSlot: 1) == 16_666_667)
        precondition(DebugDatagramPacer.slot(elapsedNanoseconds: 50_000_000, limit: 600) == 3)
        precondition(DebugDatagramPacer.slot(elapsedNanoseconds: 11_000_000_000, limit: 600) == 600)
        print("PASS fixed-origin 60Hz pacing deadlines and late-slot bounds")
        var ledger = DebugDatagramCompletionLedger()
        precondition(ledger.record(logicalID: 2, keyframe: true, limit: 100))
        precondition(ledger.record(logicalID: 1, keyframe: false, limit: 100))
        precondition(!ledger.record(logicalID: 2, keyframe: true, limit: 100))
        precondition(!ledger.record(logicalID: 101, keyframe: true, limit: 100))
        let missing = ledger.missing(sentFrames: 100)
        precondition(missing.ids == Array(3...66) && missing.omitted == 34)
        precondition(ledger.completedKeyframes == 1 && ledger.outOfOrderCompletions == 1)
        print("PASS bounded missing-frame IDs, keyframe count, duplicate and out-of-order accounting")
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = root.appendingPathComponent(".build/datagram-replay")
        var env = ["EIGHTREMOTE_DATAGRAM_PROBE":"1", "EIGHTREMOTE_TEST_QUIC":"1",
                   "EIGHTREMOTE_DATAGRAM_HOST":"127.0.0.1", "EIGHTREMOTE_DATAGRAM_PORT":"49761",
                   "EIGHTREMOTE_DATAGRAM_SECONDS":"10",
                   "EIGHTREMOTE_DATAGRAM_SECRET":Data(repeating: 0x59, count: 32).base64EncodedString(),
                   "EIGHTREMOTE_DATAGRAM_RUN_ID":String(repeating: "85", count: 16)]
        env["EIGHTREMOTE_TEST_QUIC_IDENTITY"] = root.appendingPathComponent(".build/quic-replay-test/server.p12").path
        env["EIGHTREMOTE_TEST_QUIC_CERT_DER"] = try Data(contentsOf: root.appendingPathComponent(".build/quic-replay-test/server.der")).base64EncodedString()
        let config = try DebugDatagramConfiguration(environment: env, allowLoopbackForTesting: true)
        let fixture = try TransportReplayFixture.decode(Data(contentsOf: root.appendingPathComponent(".build/transport-replay/fixture.bin")))
        let server = try DebugDatagramEndpoint(configuration: config, environment: env, fixture: fixture,
                                              reportURL: output.appendingPathComponent("server-test.json"))
        let client = try DebugDatagramEndpoint(configuration: config, environment: env, fixture: nil,
                                              reportURL: output.appendingPathComponent("client-test.json"))
        try server.start()
        Thread.sleep(forTimeInterval: 0.3)
        try client.start()
        let deadline = Date().addingTimeInterval(20)
        while (!client.isStopped || !server.isStopped), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        Thread.sleep(forTimeInterval: 0.3)
        client.stop(); server.stop()
        let report = try JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("client-test.json"))) as! [String:Any]
        guard report["complete"] as? Bool == true, (report["completedFrames"] as? Int ?? 0) > 100,
              report["finishReceived"] as? Bool == true,
              report["fixtureSHA256"] as? String == fixture.digest.map({ String(format:"%02x",$0) }).joined() else {
            throw RemoteError.invalid("Datagram loopback cohort failed: \(report)")
        }
        print("PASS authenticated fragmented fixture, ready/finish, digest binding, finite timer and complete report")
    }
}

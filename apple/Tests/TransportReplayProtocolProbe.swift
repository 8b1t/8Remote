import CryptoKit
import Foundation

@main
struct TransportReplayProtocolProbe {
    static func main() throws {
        try checkControls()
        try checkArchives()
        print("PASS transport replay control and fixture archive")
    }

    private static func checkControls() throws {
        let digest = Data(repeating: 0xa5, count: 32)
        let controls: [(TransportReplayControl, Int)] = [
            (.request, 6), (.ready, 6), (.ack(1), 14), (.ack(.max), 14),
            (.finish(1), 10), (.finish(2700), 10),
            (.begin(runID: 1, frameLimit: 600, framesPerSecond: 60, fixtureSHA256: digest), 52),
            (.begin(runID: .max, frameLimit: 2700, framesPerSecond: 60, fixtureSHA256: digest), 52)
        ]
        for (control, size) in controls {
            let bytes = control.encode()
            let decoded = try TransportReplayControl.decode(bytes)
            try require(bytes.count == size && decoded == control, "control round trip or size")
            for length in 0..<size {
                try reject("truncated control at \(length)") { try TransportReplayControl.decode(Data(bytes.prefix(length))) }
            }
            try reject("trailing control bytes") { try TransportReplayControl.decode(bytes + Data([0])) }
            for (offset, value): (Int, UInt8) in [(0, 0), (4, 2), (5, 0xff)] {
                var malformed = bytes
                malformed[offset] = value
                try reject("invalid control header or tag") { try TransportReplayControl.decode(malformed) }
            }
        }
        let invalid: [TransportReplayControl] = [
            .ack(0), .finish(0), .finish(2701),
            .begin(runID: 0, frameLimit: 600, framesPerSecond: 60, fixtureSHA256: digest),
            .begin(runID: 1, frameLimit: 599, framesPerSecond: 60, fixtureSHA256: digest),
            .begin(runID: 1, frameLimit: 2701, framesPerSecond: 60, fixtureSHA256: digest),
            .begin(runID: 1, frameLimit: 600, framesPerSecond: 59, fixtureSHA256: digest),
            .begin(runID: 1, frameLimit: 600, framesPerSecond: 60, fixtureSHA256: Data(digest.dropLast())),
            .begin(runID: 1, frameLimit: 600, framesPerSecond: 60, fixtureSHA256: digest + Data([0]))
        ]
        for control in invalid {
            try reject("invalid control values") { try TransportReplayControl.decode(control.encode()) }
        }
    }

    private static func checkArchives() throws {
        let first = packet(1, keyframe: true)
        let second = packet(2)
        let fixture = try TransportReplayFixture(packets: [first, second])
        let bytes = try fixture.encode()
        let decoded = try TransportReplayFixture.decode(bytes)
        let reencoded = try decoded.encode()
        try require(reencoded == bytes && decoded.packets.count == 2, "fixture round trip")
        try require(fixture.digest == Data(SHA256.hash(data: bytes)) && decoded.digest == fixture.digest,
                    "fixture SHA-256")
        for length in 0..<bytes.count {
            try reject("truncated archive at \(length)") { try TransportReplayFixture.decode(Data(bytes.prefix(length))) }
        }
        try reject("trailing archive bytes") { try TransportReplayFixture.decode(bytes + Data([0])) }
        for (offset, value): (Int, UInt8) in [(0, 0), (4, 2), (5, 0xff), (7, 0xff)] {
            var malformed = bytes
            malformed[offset] = value
            try reject("invalid archive magic, version, count or length") { try TransportReplayFixture.decode(malformed) }
        }
        for packets in [[], [second], [packet(1, keyframe: true, sets: [])],
                        [first, packet(2, width: 641)], [first, packet(1)], [first, packet(0)],
                        [first, packet(2, avcc: Data([0, 0, 0, 2, 0x41]))],
                        [first] + Array(repeating: second, count: TransportReplayFixture.maximumFrames),
                        [first, packet(2, avcc: oversizedNAL())]] {
            try reject("invalid packet sequence or frame size") { try TransportReplayFixture(packets: packets) }
        }
        // Bypass the validated writer to check cross-frame invariants in archive decode.
        for packets in [[second], [first, packet(2, width: 641)], [first, packet(1)]] {
            var archive = Data([0x38, 0x52, 0x46, 0x58, 1])
            archive.appendBE(UInt16(packets.count))
            for packet in packets {
                let payload = try packet.encode()
                archive.appendBE(UInt32(payload.count))
                archive.append(payload)
            }
            try reject("invalid decoded packet sequence") { try TransportReplayFixture.decode(archive) }
        }
        let longPackets = [first] + (2...1800).map { packet(UInt64($0)) }
        try reject("long archive requires explicit recovery opt-in") { try TransportReplayFixture(packets: longPackets) }
        let longArchive = try TransportReplayFixture(packets: longPackets, forMediaRecovery: true).encode()
        try reject("legacy reader preserves 600-frame limit") { try TransportReplayFixture.decode(longArchive) }
        let longDecoded = try TransportReplayFixture.decode(longArchive, forMediaRecovery: true)
        try require(longDecoded.packets.count == 1800 && longDecoded.encode() == longArchive,
                    "explicit bounded 1800-frame recovery archive round trip")
        try reject("recovery archive frame bound") {
            try TransportReplayFixture(packets: longPackets + [packet(1801)], forMediaRecovery: true)
        }
    }

    private static func packet(_ timestamp: UInt64, keyframe: Bool = false, sets: [Data]? = nil,
                               width: UInt16 = 640, avcc: Data? = nil) -> VideoPacket {
        VideoPacket(timestampUs: timestamp, width: width, height: 480, isKeyframe: keyframe,
                    parameterSets: sets ?? (keyframe ? [Data([0x67]), Data([0x68])] : []),
                    avcc: avcc ?? Data([0, 0, 0, 1, keyframe ? 0x65 : 0x41]))
    }

    private static func oversizedNAL() -> Data {
        let size = TransportReplayFixture.maximumFrameBytes
        var data = Data()
        data.appendBE(UInt32(size))
        data.append(Data(repeating: 0x41, count: size))
        return data
    }

    private static func require(_ condition: Bool, _ label: String) throws {
        guard condition else { throw RemoteError.invalid("Failed: \(label).") }
    }

    private static func reject<T>(_ label: String, _ body: () throws -> T) throws {
        do {
            _ = try body()
        } catch {
            return
        }
        throw RemoteError.invalid("Accepted \(label).")
    }
}

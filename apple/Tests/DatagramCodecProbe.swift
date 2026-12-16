import Foundation

@main
struct DatagramCodecProbe {
    typealias Codec = DebugDatagramCodec

    static func rejects(_ operation: () throws -> Void) {
        do { try operation(); preconditionFailure("Expected rejection") } catch {}
    }

    static func main() throws {
        let secret = Data(repeating: 11, count: 32)
        let session = Data(repeating: 22, count: 16)
        var sender = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer)
        var receiver = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer)
        var assembler = Codec.Reassembler()
        let payload = Data((0..<4700).map { UInt8($0 % 251) })
        let wire = try sender.seal(frameID: 1, payload: payload)
        precondition(wire.allSatisfy { $0.count <= Codec.maximumWireBytes })
        var result: Data?
        for packet in wire.reversed() {
            result = try assembler.assemble(receiver.open(packet), at: 1)
        }
        precondition(result == payload && assembler.partialFrameCount == 0)
        rejects { _ = try receiver.open(wire[0]) }
        var wrongSecret = try Codec.Opener(secret: Data(repeating: 1, count: 32), runID: session, direction: .hostToViewer)
        var wrongSession = try Codec.Opener(secret: secret, runID: Data(repeating: 1, count: 16), direction: .hostToViewer)
        var wrongDirection = try Codec.Opener(secret: secret, runID: session, direction: .viewerToHost)
        rejects { _ = try wrongSecret.open(wire[0]) }
        rejects { _ = try wrongSession.open(wire[0]) }
        rejects { _ = try wrongDirection.open(wire[0]) }
        for offset in [6, 14, 22, 24, 26, 30, 32, wire[0].count - 1] {
            var corrupted = wire[0]
            corrupted[offset] ^= 1
            var fresh = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer)
            rejects { _ = try fresh.open(corrupted) }
        }
        rejects { _ = try receiver.open(Data(wire[0].dropLast())) }
        rejects { _ = try sender.seal(frameID: 2, payload: Data()) }
        rejects { _ = try sender.seal(frameID: 2, payload: Data(count: Codec.maximumFrameBytes + 1)) }
        rejects { _ = try sender.seal(frameID: 0, payload: Data([1])) }
        var last = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer, initialSequence: .max)
        _ = try last.seal(frameID: 2, payload: Data([1]))
        rejects { _ = try last.seal(frameID: 3, payload: Data([1])) }

        let large = Data(repeating: 4, count: Codec.maximumFrameBytes)
        let fragments = try sender.seal(frameID: 2, payload: large)
        for packet in fragments {
            let output = try assembler.assemble(receiver.open(packet), at: 2)
            if let output { precondition(output == large) }
        }
        precondition(assembler.partialFrameCount == 0)
        let incomplete = try sender.seal(frameID: 3, payload: payload)
        let firstFragment = try receiver.open(incomplete[0])
        _ = try assembler.assemble(firstFragment, at: 3)
        rejects { _ = try assembler.assemble(firstFragment, at: 4) }
        let inconsistent = Codec.Fragment(frameID: firstFragment.frameID, index: 1, count: 2,
                                         totalBytes: Codec.payloadBytes + 1, payload: Data([3]))
        rejects { _ = try assembler.assemble(inconsistent, at: 4) }
        precondition(assembler.partialFrameCount == 1)
        try assembler.expire(at: 3 + Codec.expiryNanoseconds)
        precondition(assembler.partialFrameCount == 0 && assembler.expiredFrameCount == 1)
        rejects { _ = try assembler.assemble(receiver.open(incomplete[1]), at: 3 + Codec.expiryNanoseconds) }

        var now: UInt64 = 100_000_000
        for id in 4...6 {
            let packets = try sender.seal(frameID: UInt64(id), payload: large)
            _ = try assembler.assemble(receiver.open(packets[0]), at: now)
        }
        precondition(assembler.reservedBytes == 3 * Codec.maximumFrameBytes)
        let overCapacity = try sender.seal(frameID: 7, payload: payload)
        rejects { _ = try assembler.assemble(receiver.open(overCapacity[0]), at: now) }
        now += Codec.expiryNanoseconds
        try assembler.expire(at: now)
        precondition(assembler.reservedBytes == 0)
        rejects { try assembler.expire(at: now - 1) }

        // Complete two frames in reverse order without emitting any partial data.
        var freshSender = try Codec.Sealer(secret: secret, runID: session, direction: .viewerToHost)
        var freshReceiver = try Codec.Opener(secret: secret, runID: session, direction: .viewerToHost)
        var reordered = Codec.Reassembler()
        let first = try freshSender.seal(frameID: 10, payload: Data([1]))
        let second = try freshSender.seal(frameID: 11, payload: Data([2]))
        let secondOutput = try reordered.assemble(freshReceiver.open(second[0]), at: 1)
        let firstOutput = try reordered.assemble(freshReceiver.open(first[0]), at: 1)
        precondition(secondOutput == Data([2]) && firstOutput == Data([1]))

        // Foundation Data slices can retain nonzero indices.
        let backing = Data([99, 98]) + payload
        let slicedPayload = backing.dropFirst(2)
        precondition(slicedPayload.startIndex != 0)
        let slicedWire = try freshSender.seal(frameID: 12, payload: slicedPayload)
        var slicedAssembler = Codec.Reassembler()
        var slicedOutput: Data?
        for packet in slicedWire {
            let prefixed = Data([97, 96]) + packet
            let view = prefixed.dropFirst(2)
            precondition(view.startIndex != 0)
            slicedOutput = try slicedAssembler.assemble(freshReceiver.open(view), at: 1)
        }
        precondition(slicedOutput == payload)

        // An old partial expiring after a jump must not replace a recent tombstone.
        var tombstones = Codec.Reassembler()
        let partial = Codec.Fragment(frameID: 1, index: 0, count: 2,
                                     totalBytes: Codec.payloadBytes + 1, payload: Data(count: Codec.payloadBytes))
        _ = try tombstones.assemble(partial, at: 0)
        let completed = Codec.Fragment(frameID: 4097, index: 0, count: 1, totalBytes: 1, payload: Data([1]))
        _ = try tombstones.assemble(completed, at: 1)
        try tombstones.expire(at: Codec.expiryNanoseconds)
        rejects { _ = try tombstones.assemble(completed, at: Codec.expiryNanoseconds) }

        // Advance the sequence window and reject an authentic old packet.
        let old = try freshSender.seal(frameID: 12, payload: Data([3]))[0]
        for id in 13...4110 {
            let next = try freshSender.seal(frameID: UInt64(id), payload: Data([4]))[0]
            _ = try freshReceiver.open(next)
        }
        rejects { _ = try freshReceiver.open(old) }
        // Authentication failure at a high sequence must not advance the window.
        var poisonReceiver = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer)
        var highSender = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer,
                                          initialSequence: 50_000)
        var forged = try highSender.seal(frameID: 20_000, payload: Data([1]))[0]
        forged[forged.count - 1] ^= 1
        rejects { _ = try poisonReceiver.open(forged) }
        var lowSender = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer)
        let validLow = try lowSender.seal(frameID: 1, payload: Data([2]))[0]
        let admittedLow = try poisonReceiver.open(validLow)
        precondition(admittedLow.payload == Data([2]))

        // Highest-minus-4095 remains in the window, while minus-4096 is outside.
        var edgeReceiver = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer)
        var edgeHigh = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer,
                                        initialSequence: 10_000)
        _ = try edgeReceiver.open(edgeHigh.seal(frameID: 100, payload: Data([3]))[0])
        var inside = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer,
                                      initialSequence: 10_000 - 4095)
        let insideWire = try inside.seal(frameID: 101, payload: Data([4]))[0]
        _ = try edgeReceiver.open(insideWire)
        rejects { _ = try edgeReceiver.open(insideWire) }
        var outside = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer,
                                       initialSequence: 10_000 - 4096)
        let outsideWire = try outside.seal(frameID: 102, payload: Data([5]))[0]
        rejects { _ = try edgeReceiver.open(outsideWire) }

        // A new sequence sharing the old ring slot is admitted exactly once.
        var moduloReceiver = try Codec.Opener(secret: secret, runID: session, direction: .viewerToHost)
        var moduloLow = try Codec.Sealer(secret: secret, runID: session, direction: .viewerToHost)
        let moduloOld = try moduloLow.seal(frameID: 1, payload: Data([1]))[0]
        _ = try moduloReceiver.open(moduloOld)
        var moduloHigh = try Codec.Sealer(secret: secret, runID: session, direction: .viewerToHost,
                                          initialSequence: 4096)
        let moduloNew = try moduloHigh.seal(frameID: 2, payload: Data([2]))[0]
        _ = try moduloReceiver.open(moduloNew)
        rejects { _ = try moduloReceiver.open(moduloOld) }
        rejects { _ = try moduloReceiver.open(moduloNew) }

        // Opt-in parity repairs each possible single loss, including a short final shard.
        let protected = try sender.seal(frameID: 30_000, payload: payload, addParity: true)
        precondition(protected.count == wire.count + 1 && protected.allSatisfy { $0.count <= 1188 })
        var strict = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer)
        rejects { _ = try strict.open(protected.last!) }
        for offset in [22, 24, 26, 30, 32, protected.last!.count - 1] {
            var corruptedParity = protected.last!
            corruptedParity[offset] ^= 1
            var authenticatingParity = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer, permitsParity: true)
            rejects { _ = try authenticatingParity.open(corruptedParity) }
        }
        for missing in 0..<(protected.count - 1) {
            var parityReceiver = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer, permitsParity: true)
            var repair = Codec.Reassembler()
            var repaired: Data?
            // Parity first also exercises recovery when the penultimate data shard arrives.
            for index in ([protected.count - 1] + Array(0..<(protected.count - 1))).filter({ $0 != missing }) {
                repaired = try repair.assemble(parityReceiver.open(protected[index]), at: 1)
            }
            precondition(repaired == payload && repair.lastParityRecoveryFrameID == 30_000)
            precondition(repair.partialFrameCount == 0 && repair.reservedBytes == 0)
            rejects { _ = try repair.assemble(parityReceiver.open(protected[missing]), at: 2) }
            precondition(repair.lastParityRecoveryFrameID == nil)
        }
        var completeReceiver = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer, permitsParity: true)
        var completeAssembly = Codec.Reassembler()
        var completeOutput: Data?
        for packet in protected.dropLast() {
            completeOutput = try completeAssembly.assemble(completeReceiver.open(packet), at: 1)
        }
        precondition(completeOutput == payload && completeAssembly.lastParityRecoveryFrameID == nil)
        rejects { _ = try completeAssembly.assemble(completeReceiver.open(protected.last!), at: 2) }
        var twoLossReceiver = try Codec.Opener(secret: secret, runID: session, direction: .hostToViewer, permitsParity: true)
        var twoLossAssembly = Codec.Reassembler()
        for packet in protected.dropFirst(2) {
            let output = try twoLossAssembly.assemble(twoLossReceiver.open(packet), at: 1)
            precondition(output == nil && twoLossAssembly.lastParityRecoveryFrameID == nil)
        }
        try twoLossAssembly.expire(at: 1 + Codec.expiryNanoseconds)
        precondition(twoLossAssembly.partialFrameCount == 0)
        let singleProtected = try sender.seal(frameID: 30_001, payload: Data([1]), addParity: true)
        precondition(singleProtected.count == 1)
        var parityExhausted = try Codec.Sealer(secret: secret, runID: session, direction: .hostToViewer, initialSequence: .max - 1)
        rejects { _ = try parityExhausted.seal(frameID: 30_002, payload: Data(count: 1141), addParity: true) }
        // Failed reservation consumes no nonce or sequence.
        let afterReservationFailure = try parityExhausted.seal(frameID: 30_003, payload: Data([1]))
        precondition(afterReservationFailure.count == 1)

        print("PASS datagram AEAD, fragmentation, replay, reorder, expiry, capacity and exhaustion")
    }
}

#if DEBUG
import CryptoKit
import Foundation

/// Synthetic transport experiments only. Every fragment carries independent AEAD protection.
enum DebugDatagramCodec {
    static let maximumWireBytes = 1200
    static let maximumFrameBytes = 2 * 1024 * 1024
    static let maximumPartialFrames = 3
    static let expiryNanoseconds: UInt64 = 50_000_000
    static let replayWindow = 4096
    static let payloadBytes = 1140
    private static let headerBytes = 32
    private static let magic = Data([0x38, 0x52, 0x44, 0x47, 1])

    enum Direction: UInt8 { case hostToViewer = 1, viewerToHost = 2 }
    enum Failure: Error { case invalid, authentication, replay, exhausted, capacity }

    struct Fragment {
        let frameID: UInt64
        let index: Int
        let count: Int
        let totalBytes: Int
        let payload: Data
    }

    private static func key(secret: Data, runID: Data, direction: Direction) throws -> SymmetricKey {
        guard secret.count == 32, runID.count == 16 else { throw Failure.invalid }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: runID,
            info: Data("8Remote/DebugDatagram/v1/\(direction.rawValue)".utf8), outputByteCount: 32)
    }

    struct Sealer {
        private let key: SymmetricKey
        private let direction: Direction
        private var sequence: UInt64
        private var exhausted = false

        init(secret: Data, runID: Data, direction: Direction, initialSequence: UInt64 = 0) throws {
            key = try DebugDatagramCodec.key(secret: secret, runID: runID, direction: direction)
            self.direction = direction
            sequence = initialSequence
        }

        mutating func seal(frameID: UInt64, payload: Data, addParity: Bool = false) throws -> [Data] {
            guard frameID > 0, !payload.isEmpty, payload.count <= maximumFrameBytes else { throw Failure.invalid }
            let payload = Data(payload)
            let count = (payload.count + payloadBytes - 1) / payloadBytes
            let includesParity = addParity && count >= 2
            let wireCount = count + (includesParity ? 1 : 0)
            guard !exhausted, UInt64(wireCount - 1) <= UInt64.max - sequence else { throw Failure.exhausted }
            var result: [Data] = []
            result.reserveCapacity(wireCount)
            var parity = Data(count: includesParity ? payloadBytes : 0)
            for index in 0..<wireCount {
                let start = index * payloadBytes
                let part: Data
                if index == count {
                    part = parity
                } else {
                    part = payload.subdata(in: start..<min(start + payloadBytes, payload.count))
                    if includesParity {
                        DebugDatagramCodec.xor(part, into: &parity)
                    }
                }
                var header = magic
                header.append(direction.rawValue)
                append(sequence, to: &header)
                append(frameID, to: &header)
                append(UInt16(index), to: &header)
                append(UInt16(count), to: &header)
                append(UInt32(payload.count), to: &header)
                append(UInt16(part.count), to: &header)
                var nonce = Data(repeating: 0, count: 4)
                append(sequence, to: &nonce)
                let box = try ChaChaPoly.seal(part, using: key, nonce: ChaChaPoly.Nonce(data: nonce), authenticating: header)
                result.append(header + box.ciphertext + box.tag)
                if sequence == .max { exhausted = true } else { sequence += 1 }
            }
            return result
        }
    }

    struct Opener {
        private let key: SymmetricKey
        private let direction: Direction
        private let permitsParity: Bool
        private var highest: UInt64?
        private var seen = [UInt64?](repeating: nil, count: replayWindow)

        init(secret: Data, runID: Data, direction: Direction, permitsParity: Bool = false) throws {
            key = try DebugDatagramCodec.key(secret: secret, runID: runID, direction: direction)
            self.direction = direction
            self.permitsParity = permitsParity
        }

        mutating func open(_ wire: Data) throws -> Fragment {
            let wire = Data(wire)
            guard wire.count > headerBytes + 16, wire.count <= maximumWireBytes,
                  wire.prefix(5) == magic, wire[5] == direction.rawValue else { throw Failure.invalid }
            let sequence: UInt64 = read(wire, at: 6)
            let frame: UInt64 = read(wire, at: 14)
            let index = Int(read(wire, at: 22) as UInt16)
            let count = Int(read(wire, at: 24) as UInt16)
            let total = Int(read(wire, at: 26) as UInt32)
            let size = Int(read(wire, at: 30) as UInt16)
            guard frame > 0, total > 0, total <= maximumFrameBytes,
                  count == (total + payloadBytes - 1) / payloadBytes,
                  index < count || (permitsParity && count >= 2 && index == count),
                  size == (index == count ? payloadBytes : min(payloadBytes, total - index * payloadBytes)),
                  wire.count == headerBytes + size + 16 else { throw Failure.invalid }
            if let highest, sequence <= highest && highest - sequence >= UInt64(replayWindow) { throw Failure.replay }
            let slot = Int(sequence % UInt64(replayWindow))
            guard seen[slot] != sequence else { throw Failure.replay }
            var nonce = Data(repeating: 0, count: 4)
            append(sequence, to: &nonce)
            let payload: Data
            do {
                let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonce),
                    ciphertext: wire.subdata(in: headerBytes..<(wire.count - 16)), tag: wire.suffix(16))
                payload = try ChaChaPoly.open(box, using: key, authenticating: wire.prefix(headerBytes))
            } catch { throw Failure.authentication }
            let nextHighest = max(highest ?? sequence, sequence)
            highest = nextHighest
            seen[slot] = sequence
            return Fragment(frameID: frame, index: index, count: count, totalBytes: total, payload: payload)
        }
    }

    struct Reassembler {
        private struct Partial {
            let started: UInt64
            let count: Int
            let total: Int
            var fragments: [Int: Data] = [:]
            var parity: Data?
        }
        private var partials: [UInt64: Partial] = [:]
        private var highestFrame: UInt64?
        private var retired = [UInt64?](repeating: nil, count: replayWindow)
        private var lastNow: UInt64?
        private(set) var expiredFrameCount = 0
        private(set) var lastParityRecoveryFrameID: UInt64?
        var partialFrameCount: Int { partials.count }
        var reservedBytes: Int { partials.values.reduce(0) { $0 + $1.total } }

        mutating func expire(at now: UInt64) throws {
            guard lastNow.map({ now >= $0 }) ?? true else { throw Failure.invalid }
            lastNow = now
            for (id, partial) in partials where now - partial.started >= expiryNanoseconds {
                partials.removeValue(forKey: id)
                if highestFrame.map({ $0 >= id && $0 - id < UInt64(replayWindow) }) ?? true {
                    retired[Int(id % UInt64(replayWindow))] = id
                }
                if expiredFrameCount < Int.max { expiredFrameCount += 1 }
            }
        }

        mutating func assemble(_ fragment: Fragment, at now: UInt64) throws -> Data? {
            lastParityRecoveryFrameID = nil
            try expire(at: now)
            let id = fragment.frameID
            guard id > 0, fragment.totalBytes > 0, fragment.totalBytes <= maximumFrameBytes,
                  fragment.count == (fragment.totalBytes + payloadBytes - 1) / payloadBytes,
                  fragment.index >= 0, fragment.index <= fragment.count,
                  fragment.index != fragment.count || fragment.count >= 2,
                  fragment.payload.count == (fragment.index == fragment.count ? payloadBytes : min(payloadBytes, fragment.totalBytes - fragment.index * payloadBytes))
            else { throw Failure.invalid }
            if let highestFrame, id <= highestFrame && highestFrame - id >= UInt64(replayWindow) { throw Failure.replay }
            let retiredSlot = Int(id % UInt64(replayWindow))
            guard retired[retiredSlot] != id else { throw Failure.replay }
            let nextHighest = max(highestFrame ?? id, id)
            highestFrame = nextHighest
            if partials[id] == nil {
                guard partials.count < maximumPartialFrames else { throw Failure.capacity }
                partials[id] = Partial(started: now, count: fragment.count, total: fragment.totalBytes)
            }
            guard partials[id]?.count == fragment.count, partials[id]?.total == fragment.totalBytes,
                  partials[id]?.fragments[fragment.index] == nil,
                  fragment.index != fragment.count || partials[id]?.parity == nil else { throw Failure.invalid }
            // Remove the dictionary's owning reference before mutating fragments,
            // so each insertion can reuse the existing fragment dictionary.
            var partial = partials.removeValue(forKey: id)!
            if fragment.index == fragment.count { partial.parity = fragment.payload }
            else { partial.fragments[fragment.index] = fragment.payload }
            if partial.fragments.count == partial.count - 1, var recovered = partial.parity {
                let missing = (0..<partial.count).first { partial.fragments[$0] == nil }!
                for shard in partial.fragments.values {
                    DebugDatagramCodec.xor(shard, into: &recovered)
                }
                let size = min(payloadBytes, partial.total - missing * payloadBytes)
                partial.fragments[missing] = Data(recovered.prefix(size))
                lastParityRecoveryFrameID = id
            }
            if partial.fragments.count == partial.count {
                var output = Data()
                output.reserveCapacity(partial.total)
                for index in 0..<partial.count { output.append(partial.fragments[index]!) }
                partials.removeValue(forKey: id)
                retired[Int(id % UInt64(replayWindow))] = id
                return output
            }
            partials[id] = partial
            return nil
        }
    }

    /// Shards are at most payloadBytes; the target is a zero-padded parity shard.
    private static func xor(_ source: Data, into target: inout Data) {
        precondition(source.count <= target.count && target.count <= payloadBytes)
        target.withUnsafeMutableBytes { destinationBytes in
            source.withUnsafeBytes { sourceBytes in
                let destination = destinationBytes.bindMemory(to: UInt8.self)
                let input = sourceBytes.bindMemory(to: UInt8.self)
                for offset in 0..<input.count { destination[offset] ^= input[offset] }
            }
        }
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var value = value.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private static func read<T: FixedWidthInteger>(_ data: Data, at offset: Int) -> T {
        data.dropFirst(offset).prefix(MemoryLayout<T>.size).reduce(T.zero) { ($0 << 8) | T($1) }
    }
}
#endif

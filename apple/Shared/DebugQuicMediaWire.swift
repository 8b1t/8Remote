#if DEBUG
import Foundation

struct DebugQuicMediaControl: Equatable {
    enum Kind: UInt8 { case hello = 1, begin, keyAck, recover, watermark, finish, done, decoded, repairDependent }
    let kind: Kind
    let runID: Data
    let digest: Data
    let epoch: UInt64
    let ordinal: UInt64
    let counter: UInt64
    private static let prefix = Data([0x38, 0x52, 0x4d, 0x43, 2])

    func encode() throws -> Data {
        guard runID.count == 16, digest.count == 32, epoch <= 20000, ordinal <= 1799,
              counter <= 1_000_000 else { throw RemoteError.invalid("Invalid media control.") }
        var result = Self.prefix
        result.append(kind.rawValue); result.append(runID); result.append(digest)
        result.appendBE(epoch); result.appendBE(ordinal); result.appendBE(counter)
        return result
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 78, data.prefix(5) == prefix else { throw RemoteError.invalid("Invalid media control framing.") }
        var reader = ByteReader(data: data)
        _ = try reader.bytes(5)
        let raw: UInt8 = try reader.integer()
        guard let kind = Kind(rawValue: raw) else { throw RemoteError.invalid("Invalid media control kind.") }
        let result = Self(kind: kind, runID: try reader.bytes(16), digest: try reader.bytes(32),
                          epoch: try reader.integer(), ordinal: try reader.integer(), counter: try reader.integer())
        _ = try result.encode()
        return result
    }
}

/// Authenticated status payload carrying the original dependent picture bytes.
enum DebugQuicDependentRepair {
    static let maximumBodyBytes = 32 * 1024
    private static let prefix = Data([0x38, 0x52, 0x44, 0x52, 1])
    private static let headerBytes = 25

    static func matches(_ data: Data) -> Bool { data.prefix(prefix.count) == prefix }

    static func encode(epoch: UInt64, ordinal: UInt64, bytes: Data) throws -> Data {
        _ = try DebugQuicMediaObject.frameID(epoch: epoch, ordinal: ordinal)
        guard !bytes.isEmpty, bytes.count <= maximumBodyBytes else {
            throw RemoteError.invalid("Invalid dependent repair size.")
        }
        _ = try DebugQuicMediaObject.decodeDependent(bytes)
        var result = prefix
        result.appendBE(epoch); result.appendBE(ordinal)
        result.appendBE(UInt32(bytes.count)); result.append(bytes)
        return result
    }

    static func decode(_ data: Data) throws -> (epoch: UInt64, ordinal: UInt64, bytes: Data) {
        guard matches(data), data.count > headerBytes,
              data.count <= headerBytes + maximumBodyBytes else {
            throw RemoteError.invalid("Invalid dependent repair framing.")
        }
        var reader = ByteReader(data: data)
        _ = try reader.bytes(prefix.count)
        let epoch: UInt64 = try reader.integer()
        let ordinal: UInt64 = try reader.integer()
        let length: UInt32 = try reader.integer()
        guard Int(length) == reader.remaining else {
            throw RemoteError.invalid("Invalid dependent repair length.")
        }
        let bytes = try reader.bytes(reader.remaining)
        _ = try DebugQuicMediaObject.frameID(epoch: epoch, ordinal: ordinal)
        _ = try DebugQuicMediaObject.decodeDependent(bytes)
        return (epoch, ordinal, bytes)
    }
}

enum DebugQuicMediaObject {
    static let maximumBytes = 2 * 1024 * 1024
    private static let keyPrefix = Data([0x38, 0x52, 0x4d, 0x4b, 1])

    static func encodeKeyframe(epoch: UInt64, packet: VideoPacket) throws -> Data {
        guard (1...20000).contains(epoch) else { throw RemoteError.invalid("Invalid media epoch.") }
        try validateKeyframe(packet)
        let body = try packet.encode()
        guard body.count <= maximumBytes - 13 else { throw RemoteError.invalid("Media keyframe too large.") }
        var result = keyPrefix
        result.appendBE(epoch); result.append(body)
        return result
    }

    static func decodeKeyframe(_ data: Data) throws -> (epoch: UInt64, packet: VideoPacket) {
        guard data.count > 13, data.count <= maximumBytes, data.prefix(5) == keyPrefix else {
            throw RemoteError.invalid("Invalid media keyframe framing.")
        }
        var reader = ByteReader(data: data)
        _ = try reader.bytes(5)
        let epoch: UInt64 = try reader.integer()
        guard (1...20000).contains(epoch) else { throw RemoteError.invalid("Invalid media epoch.") }
        let packet = try VideoPacket.decode(reader.bytes(reader.remaining))
        try validateKeyframe(packet)
        return (epoch, packet)
    }

    static func frameID(epoch: UInt64, ordinal: UInt64) throws -> UInt64 {
        guard (1...20000).contains(epoch), (1...1799).contains(ordinal) else {
            throw RemoteError.invalid("Invalid media datagram identity.")
        }
        return epoch << 32 | ordinal
    }

    static func parseFrameID(_ value: UInt64) throws -> (epoch: UInt64, ordinal: UInt64) {
        let epoch = value >> 32, ordinal = value & 0xffff_ffff
        guard try frameID(epoch: epoch, ordinal: ordinal) == value else {
            throw RemoteError.invalid("Invalid media datagram identity.")
        }
        return (epoch, ordinal)
    }

    static func decodeDependent(_ data: Data) throws -> VideoPacket {
        guard data.count <= maximumBytes else { throw RemoteError.invalid("Media dependent frame too large.") }
        let packet = try VideoPacket.decode(data)
        guard !packet.isKeyframe, packet.parameterSets.isEmpty, !hasIDR(packet),
              packet.timestampUs > 0, packet.timestampUs <= UInt64(Int64.max) else {
            throw RemoteError.invalid("Invalid dependent media frame.")
        }
        return packet
    }

    private static func validateKeyframe(_ packet: VideoPacket) throws {
        let checked = try VideoPacket.decode(packet.encode())
        let types = Set(checked.parameterSets.compactMap { $0.first.map { $0 & 0x1f } })
        guard checked.isKeyframe, types.contains(7), types.contains(8), hasIDR(checked),
              checked.timestampUs > 0, checked.timestampUs <= UInt64(Int64.max) else {
            throw RemoteError.invalid("Media bootstrap requires SPS, PPS and IDR.")
        }
    }

    private static func hasIDR(_ packet: VideoPacket) -> Bool {
        var reader = ByteReader(data: packet.avcc)
        while reader.remaining > 0 {
            guard let count: UInt32 = try? reader.integer(), count > 0,
                  let nal = try? reader.bytes(Int(count)), let first = nal.first else { return false }
            if first & 0x1f == 5 { return true }
        }
        return false
    }
}
#endif

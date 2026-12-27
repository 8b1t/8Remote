import Accelerate
import Foundation
import CoreGraphics
import CryptoKit
import Security
import Darwin
import Network

/// Literal local candidates learned only over an authenticated reusable session.
enum LocalRouteAddress {
    static func normalized(_ literal: String) -> String? {
        guard literal.utf8.count <= 45 else { return nil }
        let octets = literal.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        if octets.count == 4, octets.map(String.init).joined(separator: ".") == literal {
            return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168) ? literal : nil
        }
        guard !literal.isEmpty, literal.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 58
        }) else { return nil }
        var address = in6_addr()
        guard literal.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1,
              withUnsafeBytes(of: address, { $0[0] & 0xfe == 0xfc }) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &output, socklen_t(output.count)) != nil else { return nil }
        return String(cString: output)
    }
}

struct LocalRouteCandidate: Codable, Hashable {
    let address: String
    let port: UInt16

    func validated() throws -> Self {
        guard port > 0, let normalized = LocalRouteAddress.normalized(address), normalized == address else {
            throw RemoteError.invalid("Invalid local route candidate.")
        }
        return self
    }
}

/// Request inside an authenticated ping; offers inside status only after opt-in.
/// Legacy peers echo the ping, which the new Viewer ignores without changing video.
enum LocalRouteControl: Equatable {
    case request
    case offer([LocalRouteCandidate])
    private static let magic = Data([0x38, 0x52, 0x4c, 0x52]) // 8RLR

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    static func validatedCandidates(_ routes: [LocalRouteCandidate]) throws -> [LocalRouteCandidate] {
        guard routes.count <= 4 else { throw RemoteError.invalid("Too many local route candidates.") }
        let valid = try routes.map { try $0.validated() }
        guard Set(valid.map { "\($0.address)|\($0.port)" }).count == valid.count else {
            throw RemoteError.invalid("Repeated local route candidate.")
        }
        return valid
    }

    func encode() throws -> Data {
        var data = Self.magic
        data.append(1)
        switch self {
        case .request: data.append(1)
        case .offer(let routes):
            let valid = try Self.validatedCandidates(routes)
            data.append(2)
            data.append(UInt8(valid.count))
            for route in valid {
                let address = Data(route.address.utf8)
                data.append(UInt8(address.count))
                data.append(address)
                data.appendBE(route.port)
            }
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard (6...199).contains(data.count) else { throw RemoteError.invalid("Invalid local route message size.") }
        let bytes = [UInt8](data)
        guard matches(data), bytes[4] == 1 else {
            throw RemoteError.invalid("Invalid local route message.")
        }
        if bytes[5] == 1, bytes.count == 6 { return .request }
        guard bytes[5] == 2, bytes.count >= 7, bytes[6] <= 4 else {
            throw RemoteError.invalid("Invalid local route message.")
        }
        var offset = 7
        var routes: [LocalRouteCandidate] = []
        for _ in 0..<Int(bytes[6]) {
            guard offset < bytes.count else { throw RemoteError.invalid("Truncated local route.") }
            let length = Int(bytes[offset]); offset += 1
            guard (1...45).contains(length), offset + length + 2 <= bytes.count,
                  let address = String(bytes: bytes[offset..<(offset + length)], encoding: .utf8) else {
                throw RemoteError.invalid("Invalid local route address.")
            }
            offset += length
            let port = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]); offset += 2
            routes.append(LocalRouteCandidate(address: address, port: port))
        }
        guard offset == bytes.count else { throw RemoteError.invalid("Trailing local route bytes.") }
        return .offer(try validatedCandidates(routes))
    }
}

enum LocalCursorKind: UInt8, Equatable, Sendable {
    case arrow = 0
    case iBeam = 1
    case pointingHand = 2
    case openHand = 3
    case closedHand = 4
    case crosshair = 5
    case resizeEW = 6
    case resizeNS = 7
}

/// Request inside an authenticated ping; accepted and cursor updates inside encrypted status.
/// Legacy peers echo the ping, which the new Viewer ignores and keeps remote cursor rendering.
enum LocalCursorControl: Equatable, Sendable {
    case request
    case accepted
    case state(x: Float, y: Float, kind: LocalCursorKind, visible: Bool)

    private static let magic = Data([0x38, 0x52, 0x43, 0x55]) // 8RCU

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() throws -> Data {
        var data = Self.magic
        data.append(1)
        switch self {
        case .request:
            data.append(1)
        case .accepted:
            data.append(2)
        case .state(let x, let y, let kind, let visible):
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
                throw RemoteError.invalid("Invalid local cursor coordinates.")
            }
            data.append(3)
            data.appendBE(x.bitPattern)
            data.appendBE(y.bitPattern)
            data.append(kind.rawValue)
            data.append(visible ? 1 : 0)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard (6...16).contains(data.count), matches(data) else {
            throw RemoteError.invalid("Invalid local cursor message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported local cursor version.") }
        switch bytes[5] {
        case 1:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid local cursor request.") }
            return .request
        case 2:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid local cursor acceptance.") }
            return .accepted
        case 3:
            guard bytes.count == 16 else { throw RemoteError.invalid("Invalid local cursor state.") }
            let rawX = UInt32(bytes[6]) << 24 | UInt32(bytes[7]) << 16 | UInt32(bytes[8]) << 8 | UInt32(bytes[9])
            let rawY = UInt32(bytes[10]) << 24 | UInt32(bytes[11]) << 16 | UInt32(bytes[12]) << 8 | UInt32(bytes[13])
            let x = Float(bitPattern: rawX)
            let y = Float(bitPattern: rawY)
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
                  let kind = LocalCursorKind(rawValue: bytes[14]), bytes[15] <= 1 else {
                throw RemoteError.invalid("Invalid local cursor state values.")
            }
            return .state(x: x, y: y, kind: kind, visible: bytes[15] == 1)
        default:
            throw RemoteError.invalid("Unknown local cursor command.")
        }
    }
}

enum VideoCodec: UInt8, Codable, Equatable, Sendable {
    case h264 = 0
    case hevc = 1

    var label: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }
}

/// Request inside an authenticated ping; accepted inside encrypted status.
/// Legacy hosts echo the ping, which the viewer ignores and keeps H.264.
enum VideoCodecControl: Equatable, Sendable {
    case requestHEVC
    case acceptedHEVC

    private static let magic = Data([0x38, 0x52, 0x56, 0x43]) // 8RVC

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() -> Data {
        var data = Self.magic
        data.append(1) // version 1
        switch self {
        case .requestHEVC: data.append(1)
        case .acceptedHEVC: data.append(2)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 6, matches(data) else {
            throw RemoteError.invalid("Invalid video codec message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported video codec version.") }
        switch bytes[5] {
        case 1: return .requestHEVC
        case 2: return .acceptedHEVC
        default: throw RemoteError.invalid("Unknown video codec command.")
        }
    }
}

/// Request inside an authenticated ping; accepted inside encrypted status.
/// Legacy hosts echo the ping, which the viewer ignores and keeps absolute pointer moves.
enum RelativeMouseControl: Equatable, Sendable {
    case request
    case accepted

    private static let magic = Data([0x38, 0x52, 0x52, 0x4d]) // 8RRM

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() -> Data {
        var data = Self.magic
        data.append(1) // version 1
        switch self {
        case .request: data.append(1)
        case .accepted: data.append(2)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 6, matches(data) else {
            throw RemoteError.invalid("Invalid relative mouse message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported relative mouse version.") }
        switch bytes[5] {
        case 1: return .request
        case 2: return .accepted
        default: throw RemoteError.invalid("Unknown relative mouse command.")
        }
    }
}

/// Request inside an authenticated ping; offer/active/keyframeRequest/disable inside encrypted status.
/// Used only on direct non-relay sessions; legacy peers echo the ping and stay on TCP video.
enum UDPMediaControl: Equatable, Sendable {
    case request
    case offer(port: UInt16, sessionID: Data)
    case active(port: UInt16)
    case keyframeRequest
    case disable

    private static let magic = Data([0x38, 0x52, 0x55, 0x44]) // 8RUD

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() throws -> Data {
        var data = Self.magic
        data.append(1) // version 1
        switch self {
        case .request:
            data.append(1)
        case .offer(let port, let sessionID):
            guard port > 0, sessionID.count == 16 else {
                throw RemoteError.invalid("Invalid UDP media offer.")
            }
            data.append(2)
            data.appendBE(port)
            data.append(sessionID)
        case .active(let port):
            guard port > 0 else {
                throw RemoteError.invalid("Invalid UDP media port.")
            }
            data.append(3)
            data.appendBE(port)
        case .keyframeRequest:
            data.append(4)
        case .disable:
            data.append(5)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard (6...24).contains(data.count), matches(data) else {
            throw RemoteError.invalid("Invalid UDP media control message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported UDP media version.") }
        switch bytes[5] {
        case 1:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid UDP media request.") }
            return .request
        case 2:
            guard bytes.count == 24 else { throw RemoteError.invalid("Invalid UDP media offer size.") }
            let port = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
            guard port > 0 else { throw RemoteError.invalid("Invalid UDP media offer port.") }
            return .offer(port: port, sessionID: Data(bytes[8..<24]))
        case 3:
            guard bytes.count == 8 else { throw RemoteError.invalid("Invalid UDP media active size.") }
            let port = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
            guard port > 0 else { throw RemoteError.invalid("Invalid UDP media active port.") }
            return .active(port: port)
        case 4:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid UDP keyframe request.") }
            return .keyframeRequest
        case 5:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid UDP disable message.") }
            return .disable
        default:
            throw RemoteError.invalid("Unknown UDP media command.")
        }
    }
}

/// Negotiates Transport v2 (`8RU2 v1`): GF(2^8) RS-FEC, fast UDP NACK/RTX, and pure-UDP IDR keyframes.
enum UDPMediaV2Control: Equatable, Sendable {
    static let capRSFEC: UInt16 = 1 << 0
    static let capNACKRTX: UInt16 = 1 << 1
    static let capUDPKeyframe: UInt16 = 1 << 2
    static let capRPI: UInt16 = 1 << 3
    static let capVSyncLock: UInt16 = 1 << 4
    /// Pictures of more than 160 data shards, divided into blocks.
    static let capLargePictures: UInt16 = 1 << 5
    static let capMacHostBase: UInt16 = capRSFEC | capNACKRTX | capUDPKeyframe | capVSyncLock | capLargePictures
    static let capAll: UInt16 = capMacHostBase | capRPI

    case request(caps: UInt16)
    case accepted(caps: UInt16)

    private static let magic = Data([0x38, 0x52, 0x55, 0x32]) // 8RU2

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() -> Data {
        var data = Self.magic
        data.append(1) // version 1
        switch self {
        case .request(let caps):
            data.append(1)
            data.appendBE(caps)
        case .accepted(let caps):
            data.append(2)
            data.appendBE(caps)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 8, matches(data) else {
            throw RemoteError.invalid("Invalid UDP v2 control message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported UDP v2 control version.") }
        let caps = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
        switch bytes[5] {
        case 1: return .request(caps: caps)
        case 2: return .accepted(caps: caps)
        default: throw RemoteError.invalid("Unknown UDP v2 control command.")
        }
    }
}

/// Systematic Cauchy Reed-Solomon FEC over GF(2^8) (poly 0x11d, generator 2),
/// matching `windows-host/rs_fec.go` bit-for-bit.
enum GF256RS {
    static let maxDataShards = 160
    static let maxTotalShards = 255

    private static let tables: (exp: [UInt8], log: [UInt8], mul: [UInt8], complement: [UInt8]) = {
        var exp = [UInt8](repeating: 0, count: 512)
        var log = [UInt8](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            exp[i + 255] = UInt8(x)
            log[x] = UInt8(i)
            x <<= 1
            if (x & 0x100) != 0 {
                x ^= 0x11d
            }
        }
        var mul = [UInt8](repeating: 0, count: 256 * 256)
        for a in 1..<256 {
            let logA = Int(log[a])
            let base = a << 8
            for b in 1..<256 {
                mul[base | b] = exp[logA + Int(log[b])]
            }
        }
        return (exp, log, mul, mul.map { ~$0 })
    }()

    @inline(__always)
    private static func inv(_ a: UInt8) -> UInt8 {
        precondition(a != 0)
        return tables.exp[255 - Int(tables.log[Int(a)])]
    }

    @inline(__always)
    private static func cauchyCoeff(dataCount: Int, parityRow: Int, dataCol: Int) -> UInt8 {
        inv(UInt8(dataCount + parityRow) ^ UInt8(dataCol))
    }

    private static let acceleratorLock = NSLock()
    private static nonisolated(unsafe) var payloadParityEncoder: ((Data, Int, Int) -> [Data]?)?

    static func setPayloadParityEncoder(_ encoder: ((Data, Int, Int) -> [Data]?)?) {
        acceleratorLock.lock()
        payloadParityEncoder = encoder
        acceleratorLock.unlock()
    }

    static func currentPayloadParityEncoder() -> ((Data, Int, Int) -> [Data]?)? {
        acceleratorLock.lock()
        defer { acceleratorLock.unlock() }
        return payloadParityEncoder
    }

    /// `dst ^= coeff * src`. A Debug build, as developers have it on their devices, needs 0.1 ms for a loop over the
    /// bytes of one shard, and one lost datagram of a large picture takes 160 of them. vImage and vDSP are fast in every
    /// build. vDSP has no XOR, only its complement, so the products are complements too.
    private static func mulXorPtr(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, count: Int, coeff: UInt8) {
        guard coeff != 0, count > 0 else { return }
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: (count + 3) / 4) { room in
            let product = UnsafeMutableRawPointer(room.baseAddress!)
            let row = count, width = vImagePixelCount(count)
            var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: 1, width: width, rowBytes: row)
            var to = vImage_Buffer(data: product, height: 1, width: width, rowBytes: row)
            _ = tables.complement.withUnsafeBufferPointer {
                vImageTableLookUp_Planar8(&from, &to, $0.baseAddress! + Int(coeff) << 8, vImage_Flags(kvImageDoNotTile))
            }
            let words = count / 4
            let sum = UnsafeMutableRawPointer(dst).assumingMemoryBound(to: Int32.self)
            vDSP_veqvi(sum, 1, room.baseAddress!, 1, sum, 1, vDSP_Length(words))
            let bytes = product.assumingMemoryBound(to: UInt8.self)
            for i in words * 4..<count { dst[i] = ~(dst[i] ^ bytes[i]) }
        }
    }

    private static func mulXorSlice(_ dst: inout [UInt8], _ src: [UInt8], coeff: UInt8) {
        if coeff == 0 || src.isEmpty { return }
        dst.withUnsafeMutableBufferPointer { dstBuf in
            src.withUnsafeBufferPointer { srcBuf in
                guard let dstBase = dstBuf.baseAddress, let srcBase = srcBuf.baseAddress else { return }
                mulXorPtr(dstBase, srcBase, count: src.count, coeff: coeff)
            }
        }
    }

    static func encodeParity(payload: Data, parityCount: Int, shardLen: Int) throws -> [Data] {
        let payloadLen = payload.count
        guard payloadLen > 0, shardLen > 0 else {
            throw UDPMediaCodec.Failure.invalid
        }
        let dataCount = (payloadLen + shardLen - 1) / shardLen
        guard dataCount >= 1, dataCount <= maxDataShards,
              parityCount >= 1, dataCount + parityCount <= maxTotalShards else {
            throw UDPMediaCodec.Failure.invalid
        }
        if let accelerator = currentPayloadParityEncoder(),
           let fast = accelerator(payload, parityCount, shardLen),
           fast.count == parityCount,
           fast.allSatisfy({ $0.count == shardLen }) {
            return fast
        }
        var out: [Data] = []
        out.reserveCapacity(parityCount)
        payload.withUnsafeBytes { raw in
            guard let srcBase = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for r in 0..<parityCount {
                var p = Data(count: shardLen)
                p.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    for c in 0..<dataCount {
                        let start = c * shardLen
                        mulXorPtr(dstBase, srcBase.advanced(by: start), count: min(shardLen, payloadLen - start),
                                  coeff: cauchyCoeff(dataCount: dataCount, parityRow: r, dataCol: c))
                    }
                }
                out.append(p)
            }
        }
        guard out.count == parityCount else { throw UDPMediaCodec.Failure.invalid }
        return out
    }

    static func encodeParity(dataShards: [Data], parityCount: Int, shardLen: Int) throws -> [Data] {
        let dataCount = dataShards.count
        guard dataCount >= 1, dataCount <= maxDataShards,
              parityCount >= 1, dataCount + parityCount <= maxTotalShards,
              shardLen > 0,
              dataShards.allSatisfy({ $0.count <= shardLen }) else {
            throw UDPMediaCodec.Failure.invalid
        }
        var out: [Data] = []
        out.reserveCapacity(parityCount)
        for r in 0..<parityCount {
            var p = Data(count: shardLen)
            p.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for c in 0..<dataCount {
                    let shard = dataShards[c]
                    let coeff = cauchyCoeff(dataCount: dataCount, parityRow: r, dataCol: c)
                    shard.withUnsafeBytes { srcRaw in
                        guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                        mulXorPtr(dstBase, srcBase, count: shard.count, coeff: coeff)
                    }
                }
            }
            out.append(p)
        }
        guard out.count == parityCount else { throw UDPMediaCodec.Failure.invalid }
        return out
    }

    private static func invertMatrix(_ mat: [[UInt8]]) throws -> [[UInt8]] {
        let n = mat.count
        var work = mat
        var invMat = (0..<n).map { i -> [UInt8] in
            var row = [UInt8](repeating: 0, count: n)
            row[i] = 1
            return row
        }
        for col in 0..<n {
            var pivot = -1
            for r in col..<n where work[r][col] != 0 {
                pivot = r
                break
            }
            guard pivot >= 0 else { throw UDPMediaCodec.Failure.invalid }
            if pivot != col {
                work.swapAt(col, pivot)
                invMat.swapAt(col, pivot)
            }
            let scale = inv(work[col][col])
            if scale != 1 {
                let base = Int(scale) << 8
                tables.mul.withUnsafeBufferPointer { tbl in
                    for j in 0..<n {
                        work[col][j] = tbl[base | Int(work[col][j])]
                        invMat[col][j] = tbl[base | Int(invMat[col][j])]
                    }
                }
            }
            for r in 0..<n where r != col {
                let factor = work[r][col]
                if factor == 0 { continue }
                let pivotWork = work[col]
                let pivotInv = invMat[col]
                mulXorSlice(&work[r], pivotWork, coeff: factor)
                mulXorSlice(&invMat[r], pivotInv, coeff: factor)
            }
        }
        return invMat
    }

    static func decode(shards: inout [Data?], dataCount: Int, parityCount: Int, shardLen: Int, totalBytes: Int) throws -> Data {
        let totalShards = dataCount + parityCount
        guard dataCount >= 1, dataCount <= maxDataShards, parityCount >= 0,
              totalShards <= maxTotalShards, shardLen > 0, totalBytes > 0,
              totalBytes <= dataCount * shardLen, shards.count == totalShards else {
            throw UDPMediaCodec.Failure.invalid
        }
        var missing: [Int] = []
        for c in 0..<dataCount {
            if let s = shards[c] {
                if s.count > shardLen { throw UDPMediaCodec.Failure.invalid }
            } else {
                missing.append(c)
            }
        }
        if !missing.isEmpty {
            let e = missing.count
            var usedParities: [Int] = []
            usedParities.reserveCapacity(e)
            for r in 0..<parityCount where usedParities.count < e {
                if let p = shards[dataCount + r] {
                    guard p.count == shardLen else { throw UDPMediaCodec.Failure.invalid }
                    usedParities.append(r)
                }
            }
            guard usedParities.count == e else { throw UDPMediaCodec.Failure.invalid }

            var rhs: [[UInt8]] = []
            rhs.reserveCapacity(e)
            var mat: [[UInt8]] = []
            mat.reserveCapacity(e)
            let dataBytes: [[UInt8]?] = (0..<dataCount).map { c in shards[c].map { [UInt8]($0) } }
            for r in usedParities {
                var buf = [UInt8](shards[dataCount + r]!)
                for c in 0..<dataCount {
                    if let present = dataBytes[c], !present.isEmpty {
                        mulXorSlice(&buf, present, coeff: cauchyCoeff(dataCount: dataCount, parityRow: r, dataCol: c))
                    }
                }
                rhs.append(buf)
                mat.append(missing.map { m in cauchyCoeff(dataCount: dataCount, parityRow: r, dataCol: m) })
            }
            let invMat = try invertMatrix(mat)
            for (i, m) in missing.enumerated() {
                var rec = [UInt8](repeating: 0, count: shardLen)
                for j in 0..<e {
                    mulXorSlice(&rec, rhs[j], coeff: invMat[i][j])
                }
                let expectedSize = min(shardLen, totalBytes - m * shardLen)
                guard expectedSize >= 0 else { throw UDPMediaCodec.Failure.invalid }
                shards[m] = Data(rec.prefix(expectedSize))
            }
        }
        var output = Data()
        output.reserveCapacity(totalBytes)
        for c in 0..<dataCount {
            guard let s = shards[c] else { throw UDPMediaCodec.Failure.invalid }
            output.append(s)
        }
        guard output.count >= totalBytes else { throw UDPMediaCodec.Failure.invalid }
        return output.prefix(totalBytes)
    }
}

/// Production AEAD fragment codec supporting both `8RDG v1` (XOR FEC) and `8RDG v2` (Cauchy RS-FEC, RTX, UDP IDR).
/// Key is HKDF-SHA256(secret, salt=sessionID, info="8Remote/UDPMedia/v1/<dir>").
enum UDPMediaCodec {
    static let maximumWireBytes = 1200
    static let maximumFrameBytes = 2 * 1024 * 1024
    static let maximumPartialFrames = 8
    static let expiryNanoseconds: UInt64 = 48_000_000
    /// After so long without a shard, a picture of more than one block is no longer on its way.
    static let v2QuietNanoseconds: UInt64 = 4_000_000
    static let replayWindow = 4096
    static let payloadBytes = 1140
    static let v2HeaderBytes = 34
    static let v2PayloadBytes = 1138
    /// Of one block, and of a whole picture for a peer without `capLargePictures`.
    static let v2MaxDataShards = GF256RS.maxDataShards
    static let v2MaxTotalShards = GF256RS.maxTotalShards
    static let maxNACKIndices = 32
    static let flagKeyframe: UInt8 = 1 << 0
    static let flagRTX: UInt8 = 1 << 1
    static let flagRSFEC: UInt8 = 1 << 2
    static let flagRPI: UInt8 = 1 << 3

    /// The largest picture that may go in datagrams to a peer with these capabilities.
    static func v2LargestPicture(caps: UInt16) -> Int {
        (caps & UDPMediaV2Control.capLargePictures) != 0 ? maximumFrameBytes : v2MaxDataShards * v2PayloadBytes
    }

    /// Reed-Solomon takes at most 160 data shards at once, so a larger picture is divided into blocks with spare shards
    /// of their own. Neighbouring shards belong to different blocks: what is lost in one piece is shared by all of them.
    /// Up to 160 data shards there is one block, and the datagrams are the same as before there were blocks.
    struct V2Blocks {
        let dataShards: Int
        /// Of each block.
        let parityShards: Int
        let count: Int
        var totalShards: Int { dataShards + count * parityShards }

        init?(dataShards: Int, parityShards: Int) {
            guard dataShards >= 1, dataShards <= (maximumFrameBytes + v2PayloadBytes - 1) / v2PayloadBytes,
                  parityShards >= 0, Self.largest(dataShards) + parityShards <= v2MaxTotalShards else { return nil }
            self.dataShards = dataShards
            self.parityShards = parityShards
            count = Self.count(dataShards)
        }

        private static func count(_ dataShards: Int) -> Int { (dataShards + v2MaxDataShards - 1) / v2MaxDataShards }
        /// How many data shards the largest block of such a picture has.
        static func largest(_ dataShards: Int) -> Int { (dataShards + count(dataShards) - 1) / count(dataShards) }
        func dataShards(in block: Int) -> Int { (dataShards - block + count - 1) / count }
        func block(of index: Int) -> Int { (index < dataShards ? index : index - dataShards) % count }
        /// Without the padding that the last shard of a picture needs.
        func bytes(in block: Int, of total: Int) -> Int {
            let full = dataShards(in: block) * v2PayloadBytes
            return block == (dataShards - 1) % count ? full - (dataShards * v2PayloadBytes - total) : full
        }
    }

    /// How long one block has to arrive. The Mac Host can still send again what the device asks for after its radio was
    /// away for 0.1 s. A Host without `capLargePictures`, as that for Windows, keeps what it sent for 75 ms only.
    static func v2Expiry(caps: UInt16) -> UInt64 {
        (caps & UDPMediaV2Control.capLargePictures) != 0 ? 150_000_000 : 64_000_000
    }

    /// Interleaved XOR FEC parity shard count matching Go `udpParityCount`.
    static func parityCount(for dataShardCount: Int) -> Int {
        switch dataShardCount {
        case ..<2: return 0
        case 2...3: return 1
        case 4...7: return 2
        default: return 4
        }
    }

    /// Adaptive Cauchy RS-FEC parity count matching `windows-host/rs_fec.go:udpV2ParityCount`.
    static func v2ParityCount(dataShards: Int, isKeyframe: Bool, elevatedLoss: Bool) -> Int {
        guard dataShards > 0, dataShards <= v2MaxDataShards else { return 0 }
        var p: Int
        if isKeyframe {
            if dataShards == 1 {
                p = 1
            } else if dataShards <= 3 {
                p = 2
            } else {
                p = min(48, max(4, (dataShards * 28 + 99) / 100))
            }
        } else if elevatedLoss {
            if dataShards == 1 {
                p = 1
            } else {
                p = min(36, max(2, (dataShards * 25 + 99) / 100))
            }
        } else {
            if dataShards == 1 {
                p = 0
            } else if dataShards <= 3 {
                p = 1
            } else {
                p = min(24, max(2, (dataShards * 15 + 99) / 100))
            }
        }
        if dataShards + p > v2MaxTotalShards {
            p = v2MaxTotalShards - dataShards
        }
        return p
    }

    /// Sub-millisecond micro-pacing plan matching `windows-host/udp_media_v2.go:udpV2MicroPacePlan`.
    /// Total spread stays <= 4 ms so RS parity shards follow smoothly without AP burst drops. A picture of more than
    /// one block takes longer, at the pace of the largest one with a single block.
    static func v2MicroPacePlan(totalDatagrams: Int) -> (batchSize: Int, gapNs: UInt64) {
        guard totalDatagrams > 8 else { return (max(0, totalDatagrams), 0) }
        if totalDatagrams <= 40 { return (7, 380_000) }
        var batch = 8
        let gapNs: UInt64 = 350_000
        let maxBatches = Int(4_000_000 / gapNs) + 1
        if (totalDatagrams + batch - 1) / batch > maxBatches {
            batch = (min(totalDatagrams, v2MaxTotalShards) + maxBatches - 1) / maxBatches
        }
        return (batch, gapNs)
    }
    static let probeFrameID: UInt64 = 1
    static let pingFrameID: UInt64 = 2
    static let audioFrameID: UInt64 = 3
    static let inputFrameID: UInt64 = 4
    static let gamepadFrameID: UInt64 = 5
    static let ackFrameID: UInt64 = 6
    static let nackFrameID: UInt64 = 7
    static let vsyncFrameID: UInt64 = 8
    static let rpiFrameID: UInt64 = 9
    private static let headerBytes = 32
    private static let magicPrefix = Data([0x38, 0x52, 0x44, 0x47]) // "8RDG"
    private static let magic = Data([0x38, 0x52, 0x44, 0x47, 1]) // 8RDG v1
    private static let v2Magic = Data([0x38, 0x52, 0x44, 0x47, 2]) // 8RDG v2

    static func encodeNACK(frameID: UInt64, missingIndices: [UInt16]) throws -> Data {
        guard frameID > 0, !missingIndices.isEmpty, missingIndices.count <= maxNACKIndices else {
            throw Failure.invalid
        }
        var out = Data()
        out.reserveCapacity(9 + 2 * missingIndices.count)
        append(frameID, to: &out)
        out.append(UInt8(missingIndices.count))
        for idx in missingIndices {
            append(idx, to: &out)
        }
        return out
    }

    static func decodeNACK(_ data: Data) -> (frameID: UInt64, missingIndices: [UInt16])? {
        guard data.count >= 11 else { return nil }
        let bytes = [UInt8](data)
        let count = Int(bytes[8])
        guard (1...maxNACKIndices).contains(count), bytes.count == 9 + 2 * count else { return nil }
        let frameID: UInt64 = read(data, at: 0)
        guard frameID > 0 else { return nil }
        var indices: [UInt16] = []
        indices.reserveCapacity(count)
        for i in 0..<count {
            let idx = UInt16(bytes[9 + 2 * i]) << 8 | UInt16(bytes[10 + 2 * i])
            indices.append(idx)
        }
        return (frameID, indices)
    }

    static func encodeRPI(lastCleanTsUs: UInt64, lostFrameID: UInt64) throws -> Data {
        guard lastCleanTsUs > 0, lostFrameID > 0, (lostFrameID >> 32) > 0 else {
            throw Failure.invalid
        }
        var out = Data()
        out.reserveCapacity(16)
        append(lastCleanTsUs, to: &out)
        append(lostFrameID, to: &out)
        return out
    }

    static func decodeRPI(_ data: Data) -> (lastCleanTsUs: UInt64, lostFrameID: UInt64)? {
        guard data.count == 16 else { return nil }
        let normalized = Data(data)
        let lastCleanTsUs: UInt64 = read(normalized, at: 0)
        let lostFrameID: UInt64 = read(normalized, at: 8)
        guard lastCleanTsUs > 0, lostFrameID > 0, (lostFrameID >> 32) > 0 else { return nil }
        return (lastCleanTsUs, lostFrameID)
    }

    static func encodeVSync(arrivalToVsyncUs: UInt32, periodUs: UInt32) throws -> Data {
        guard (3000...50000).contains(periodUs), arrivalToVsyncUs < periodUs else {
            throw Failure.invalid
        }
        var out = Data()
        out.reserveCapacity(8)
        append(arrivalToVsyncUs, to: &out)
        append(periodUs, to: &out)
        return out
    }

    static func decodeVSync(_ data: Data) -> (arrivalToVsyncUs: UInt32, periodUs: UInt32)? {
        guard data.count == 8 else { return nil }
        let normalized = Data(data)
        let arrivalToVsyncUs: UInt32 = read(normalized, at: 0)
        let periodUs: UInt32 = read(normalized, at: 4)
        guard (3000...50000).contains(periodUs), arrivalToVsyncUs < periodUs else { return nil }
        return (arrivalToVsyncUs, periodUs)
    }

    enum Direction: UInt8, Sendable { case hostToViewer = 1, viewerToHost = 2 }
    enum Failure: Error { case invalid, authentication, replay, exhausted, capacity }

    struct Fragment: Sendable {
        let frameID: UInt64
        let index: Int
        let count: Int
        let totalBytes: Int
        let payload: Data
        let version: UInt8
        let parityCount: Int
        let flags: UInt8

        init(frameID: UInt64, index: Int, count: Int, totalBytes: Int, payload: Data,
             version: UInt8 = 1, parityCount: Int = 0, flags: UInt8 = 0) {
            self.frameID = frameID
            self.index = index
            self.count = count
            self.totalBytes = totalBytes
            self.payload = payload
            self.version = version
            self.parityCount = parityCount
            self.flags = flags
        }
    }

    static func makeFrameID(gopID: UInt32, pIndex: UInt32) -> UInt64 {
        (UInt64(gopID) << 32) | UInt64(pIndex)
    }

    static func splitFrameID(_ frameID: UInt64) -> (gopID: UInt32, pIndex: UInt32) {
        (UInt32(frameID >> 32), UInt32(frameID & 0xffffffff))
    }

    private static func deriveKey(secret: Data, sessionID: Data, direction: Direction) throws -> SymmetricKey {
        guard secret.count == 32, sessionID.count == 16 else { throw Failure.invalid }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: sessionID,
            info: Data("8Remote/UDPMedia/v1/\(direction.rawValue)".utf8),
            outputByteCount: 32
        )
    }

    /// `parityCount` is that of each block.
    static func prepareV2Shards(payload: Data, parityCount: Int) throws -> (allShards: [Data], dataCount: UInt16) {
        let count = (payload.count + v2PayloadBytes - 1) / v2PayloadBytes
        guard payload.count <= maximumFrameBytes, let blocks = V2Blocks(dataShards: count, parityShards: parityCount) else {
            throw Failure.invalid
        }
        var shards: [Data] = []
        shards.reserveCapacity(blocks.totalShards)
        for i in 0..<count {
            let start = i * v2PayloadBytes
            shards.append(payload.subdata(in: start..<min(start + v2PayloadBytes, payload.count)))
        }
        if parityCount > 0 {
            let parities = try (0..<blocks.count).map { block -> [Data] in
                var part = payload
                if blocks.count > 1 {
                    part = Data(capacity: blocks.dataShards(in: block) * v2PayloadBytes)
                    for i in stride(from: block, to: count, by: blocks.count) { part.append(shards[i]) }
                }
                return try GF256RS.encodeParity(payload: part, parityCount: parityCount, shardLen: v2PayloadBytes)
            }
            for row in 0..<parityCount { for block in parities { shards.append(block[row]) } }
        }
        return (shards, UInt16(count))
    }

    struct Sealer {
        private let key: SymmetricKey
        private let direction: Direction
        private var sequence: UInt64
        private var exhausted = false

        init(secret: Data, sessionID: Data, direction: Direction, initialSequence: UInt64 = 0) throws {
            key = try UDPMediaCodec.deriveKey(secret: secret, sessionID: sessionID, direction: direction)
            self.direction = direction
            sequence = initialSequence
        }

        mutating func seal(frameID: UInt64, payload: Data, addParity: Bool = false) throws -> [Data] {
            guard frameID > 0, !payload.isEmpty, payload.count <= maximumFrameBytes else { throw Failure.invalid }
            let count = (payload.count + payloadBytes - 1) / payloadBytes
            let parityCount = addParity ? UDPMediaCodec.parityCount(for: count) : 0
            let wireCount = count + parityCount
            guard !exhausted, UInt64(wireCount - 1) <= UInt64.max - sequence else { throw Failure.exhausted }
            var result: [Data] = []
            result.reserveCapacity(wireCount)
            var parities = (0..<parityCount).map { _ in Data(count: payloadBytes) }
            for index in 0..<wireCount {
                let start = index * payloadBytes
                let part: Data
                if index >= count {
                    part = parities[index - count]
                } else {
                    part = payload.subdata(in: start..<min(start + payloadBytes, payload.count))
                    if parityCount > 0 { UDPMediaCodec.xor(part, into: &parities[index % parityCount]) }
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

        mutating func sealV2(frameID: UInt64, payload: Data, parityCount: Int, flags: UInt8 = 0) throws -> [Data] {
            try sealV2WithShards(frameID: frameID, payload: payload, parityCount: parityCount, flags: flags).wires
        }

        mutating func sealV2WithShards(
            frameID: UInt64,
            payload: Data,
            parityCount: Int,
            flags: UInt8 = 0
        ) throws -> (wires: [Data], plainShards: [Data], dataCount: UInt16) {
            guard frameID > 0 else { throw Failure.invalid }
            let prepared = try UDPMediaCodec.prepareV2Shards(payload: payload, parityCount: parityCount)
            let effectiveFlags = parityCount > 0 ? (flags | UDPMediaCodec.flagRSFEC) : flags
            let wireCount = prepared.allShards.count
            guard !exhausted, UInt64(wireCount - 1) <= UInt64.max - sequence else { throw Failure.exhausted }
            var result: [Data] = []
            result.reserveCapacity(wireCount)
            for index in 0..<wireCount {
                let wire = try sealV2SingleLocked(
                    frameID: frameID,
                    index: UInt16(index),
                    dataCount: prepared.dataCount,
                    parityCount: UInt8(parityCount),
                    flags: effectiveFlags,
                    totalBytes: UInt32(payload.count),
                    shard: prepared.allShards[index]
                )
                result.append(wire)
            }
            return (result, prepared.allShards, prepared.dataCount)
        }

        private func validateV2Shard(
            frameID: UInt64,
            index: UInt16,
            dataCount: UInt16,
            parityCount: UInt8,
            totalBytes: UInt32,
            shard: Data
        ) -> Bool {
            let count = Int(dataCount)
            let total = Int(totalBytes)
            let idx = Int(index)
            guard let blocks = V2Blocks(dataShards: count, parityShards: Int(parityCount)) else { return false }
            return frameID > 0 && idx < blocks.totalShards
                && total > 0 && total <= maximumFrameBytes
                && count == (total + v2PayloadBytes - 1) / v2PayloadBytes
                && !shard.isEmpty && shard.count <= v2PayloadBytes
                && shard.count == (idx >= count ? v2PayloadBytes : min(v2PayloadBytes, total - idx * v2PayloadBytes))
        }

        mutating func sealV2PreparedShard(
            frameID: UInt64,
            index: UInt16,
            dataCount: UInt16,
            parityCount: UInt8,
            flags: UInt8,
            totalBytes: UInt32,
            shard: Data
        ) throws -> Data {
            guard validateV2Shard(
                frameID: frameID, index: index, dataCount: dataCount,
                parityCount: parityCount, totalBytes: totalBytes, shard: shard
            ) else {
                throw Failure.invalid
            }
            guard !exhausted else { throw Failure.exhausted }
            return try sealV2SingleLocked(
                frameID: frameID,
                index: index,
                dataCount: dataCount,
                parityCount: parityCount,
                flags: flags,
                totalBytes: totalBytes,
                shard: shard
            )
        }

        mutating func sealV2SingleShard(
            frameID: UInt64,
            index: UInt16,
            dataCount: UInt16,
            parityCount: UInt8,
            flags: UInt8,
            totalBytes: UInt32,
            shard: Data
        ) throws -> Data {
            guard validateV2Shard(
                frameID: frameID, index: index, dataCount: dataCount,
                parityCount: parityCount, totalBytes: totalBytes, shard: shard
            ) else {
                throw Failure.invalid
            }
            guard !exhausted else { throw Failure.exhausted }
            return try sealV2SingleLocked(
                frameID: frameID,
                index: index,
                dataCount: dataCount,
                parityCount: parityCount,
                flags: flags | UDPMediaCodec.flagRTX,
                totalBytes: totalBytes,
                shard: shard
            )
        }

        private mutating func sealV2SingleLocked(
            frameID: UInt64,
            index: UInt16,
            dataCount: UInt16,
            parityCount: UInt8,
            flags: UInt8,
            totalBytes: UInt32,
            shard: Data
        ) throws -> Data {
            guard !exhausted else { throw Failure.exhausted }
            let seq = sequence
            if sequence == .max { exhausted = true } else { sequence += 1 }
            let shardLen = UInt16(shard.count)
            let header: [UInt8] = [
                0x38, 0x52, 0x44, 0x47, 2, direction.rawValue,
                UInt8((seq >> 56) & 0xff), UInt8((seq >> 48) & 0xff),
                UInt8((seq >> 40) & 0xff), UInt8((seq >> 32) & 0xff),
                UInt8((seq >> 24) & 0xff), UInt8((seq >> 16) & 0xff),
                UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
                UInt8((frameID >> 56) & 0xff), UInt8((frameID >> 48) & 0xff),
                UInt8((frameID >> 40) & 0xff), UInt8((frameID >> 32) & 0xff),
                UInt8((frameID >> 24) & 0xff), UInt8((frameID >> 16) & 0xff),
                UInt8((frameID >> 8) & 0xff), UInt8(frameID & 0xff),
                UInt8((index >> 8) & 0xff), UInt8(index & 0xff),
                UInt8((dataCount >> 8) & 0xff), UInt8(dataCount & 0xff),
                parityCount, flags,
                UInt8((totalBytes >> 24) & 0xff), UInt8((totalBytes >> 16) & 0xff),
                UInt8((totalBytes >> 8) & 0xff), UInt8(totalBytes & 0xff),
                UInt8((shardLen >> 8) & 0xff), UInt8(shardLen & 0xff),
            ]
            let nonceBytes: [UInt8] = [
                0, 0, 0, 0,
                UInt8((seq >> 56) & 0xff), UInt8((seq >> 48) & 0xff),
                UInt8((seq >> 40) & 0xff), UInt8((seq >> 32) & 0xff),
                UInt8((seq >> 24) & 0xff), UInt8((seq >> 16) & 0xff),
                UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
            ]
            let box = try ChaChaPoly.seal(shard, using: key, nonce: ChaChaPoly.Nonce(data: nonceBytes), authenticating: header)
            var wire = Data()
            wire.reserveCapacity(v2HeaderBytes + shard.count + 16)
            wire.append(contentsOf: header)
            wire.append(box.ciphertext)
            wire.append(box.tag)
            return wire
        }
    }

    struct Opener {
        private let key: SymmetricKey
        private let direction: Direction
        private let permitsParity: Bool
        private var highest: UInt64?
        private var seen = [UInt64?](repeating: nil, count: replayWindow)

        init(secret: Data, sessionID: Data, direction: Direction, permitsParity: Bool = false) throws {
            key = try UDPMediaCodec.deriveKey(secret: secret, sessionID: sessionID, direction: direction)
            self.direction = direction
            self.permitsParity = permitsParity
        }

        mutating func open(_ wire: Data) throws -> Fragment {
            guard wire.count >= 6, wire.prefix(4) == magicPrefix,
                  wire[wire.startIndex + 5] == direction.rawValue else {
                throw Failure.invalid
            }
            let version = wire[wire.startIndex + 4]
            if version == 2 {
                return try openV2(wire)
            }
            guard version == 1, wire.count > headerBytes + 16, wire.count <= maximumWireBytes else {
                throw Failure.invalid
            }
            let normalized = Data(wire)
            let sequence: UInt64 = read(normalized, at: 6)
            let frame: UInt64 = read(normalized, at: 14)
            let index = Int(read(normalized, at: 22) as UInt16)
            let count = Int(read(normalized, at: 24) as UInt16)
            let total = Int(read(normalized, at: 26) as UInt32)
            let size = Int(read(normalized, at: 30) as UInt16)
            let maxParity = permitsParity ? UDPMediaCodec.parityCount(for: count) : 0
            guard frame > 0, total > 0, total <= maximumFrameBytes,
                  count == (total + payloadBytes - 1) / payloadBytes,
                  index < count || (maxParity > 0 && index >= count && index < count + maxParity),
                  size == (index >= count ? payloadBytes : min(payloadBytes, total - index * payloadBytes)),
                  normalized.count == headerBytes + size + 16 else { throw Failure.invalid }
            if let highest, sequence <= highest && highest - sequence >= UInt64(replayWindow) { throw Failure.replay }
            let slot = Int(sequence % UInt64(replayWindow))
            guard seen[slot] != sequence else { throw Failure.replay }
            var nonce = Data(repeating: 0, count: 4)
            append(sequence, to: &nonce)
            let payload: Data
            do {
                let box = try ChaChaPoly.SealedBox(
                    nonce: ChaChaPoly.Nonce(data: nonce),
                    ciphertext: normalized.subdata(in: headerBytes..<(normalized.count - 16)),
                    tag: normalized.suffix(16)
                )
                payload = try ChaChaPoly.open(box, using: key, authenticating: normalized.prefix(headerBytes))
            } catch { throw Failure.authentication }
            highest = max(highest ?? sequence, sequence)
            seen[slot] = sequence
            return Fragment(frameID: frame, index: index, count: count, totalBytes: total, payload: payload,
                            version: 1, parityCount: maxParity, flags: 0)
        }

        private mutating func openV2(_ wire: Data) throws -> Fragment {
            guard wire.count > v2HeaderBytes + 16, wire.count <= maximumWireBytes else {
                throw Failure.invalid
            }
            let normalized = Data(wire)
            let sequence: UInt64 = read(normalized, at: 6)
            let frame: UInt64 = read(normalized, at: 14)
            let index = Int(read(normalized, at: 22) as UInt16)
            let count = Int(read(normalized, at: 24) as UInt16)
            let parityCount = Int(normalized[26])
            let flags = normalized[27]
            let total = Int(read(normalized, at: 28) as UInt32)
            let size = Int(read(normalized, at: 32) as UInt16)
            guard let blocks = V2Blocks(dataShards: count, parityShards: parityCount),
                  permitsParity || parityCount == 0,
                  frame > 0, total > 0, total <= maximumFrameBytes,
                  count == (total + v2PayloadBytes - 1) / v2PayloadBytes,
                  index < blocks.totalShards,
                  size == (index >= count ? v2PayloadBytes : min(v2PayloadBytes, total - index * v2PayloadBytes)),
                  normalized.count == v2HeaderBytes + size + 16 else { throw Failure.invalid }
            if let highest, sequence <= highest && highest - sequence >= UInt64(replayWindow) { throw Failure.replay }
            let slot = Int(sequence % UInt64(replayWindow))
            guard seen[slot] != sequence else { throw Failure.replay }
            var nonce = Data(repeating: 0, count: 4)
            append(sequence, to: &nonce)
            let payload: Data
            do {
                let box = try ChaChaPoly.SealedBox(
                    nonce: ChaChaPoly.Nonce(data: nonce),
                    ciphertext: normalized.subdata(in: v2HeaderBytes..<(normalized.count - 16)),
                    tag: normalized.suffix(16)
                )
                payload = try ChaChaPoly.open(box, using: key, authenticating: normalized.prefix(v2HeaderBytes))
            } catch { throw Failure.authentication }
            highest = max(highest ?? sequence, sequence)
            seen[slot] = sequence
            return Fragment(frameID: frame, index: index, count: count, totalBytes: total, payload: payload,
                            version: 2, parityCount: parityCount, flags: flags)
        }
    }

    struct Reassembler {
        private struct Partial {
            let started: UInt64
            var lastArrival: UInt64
            let count: Int
            let total: Int
            let isV2: Bool
            let parityCount: Int
            let flags: UInt8
            /// Only for version 2, and how many shards each block still needs.
            let blocks: V2Blocks?
            var needed: [Int]
            var fragments: [Int: Data] = [:]
            var parities: [Int: Data] = [:]
            /// Every data shard before this one has come.
            var firstMissing = 0
            var highestSeenIndex = -1
            var usedFEC = false
            var usedRTX = false
            var nackCount = 0
            var lastNackNs: UInt64 = 0
        }
        var v2ExpiryNanoseconds = UDPMediaCodec.v2Expiry(caps: 0)
        private var partials: [UInt64: Partial] = [:]
        /// Pictures of which nothing came: how often they were asked for, and when last.
        private var unseen: [UInt64: (count: Int, lastNs: UInt64)] = [:]
        private var highestFrame: UInt64?
        private var retired = [UInt64?](repeating: nil, count: replayWindow)
        private var lastNow: UInt64?
        private(set) var expiredFrameCount = 0
        private(set) var parityRecoveredCount = 0
        private(set) var lastParityRecoveryFrameID: UInt64?
        private(set) var lastRTXRecoveryFrameID: UInt64?
        var partialFrameCount: Int { partials.count }
        var unseenCount: Int { unseen.count }
        func hasPartial(frameID: UInt64) -> Bool { partials[frameID] != nil }
        func partialDataCount(frameID: UInt64) -> Int? { partials[frameID]?.count }
        func blockCount(frameID: UInt64) -> Int { partials[frameID]?.blocks?.count ?? 1 }

        /// A picture of more than one block takes longer than the usual wait for its end. As long as shards of it keep
        /// coming, the ones after them are not lost.
        func isStillArriving(frameID: UInt64, at now: UInt64) -> Bool {
            guard let p = partials[frameID], let blocks = p.blocks, blocks.count > 1 else { return false }
            return now < p.lastArrival + v2QuietNanoseconds
        }

        func isParityUnrecoverable(frameID: UInt64) -> Bool {
            guard let p = partials[frameID] else { return false }
            if p.isV2 { return false } // RS-FEC is MDS and NACK/RTX can still rescue missing shards.
            let strideCount = UDPMediaCodec.parityCount(for: p.count)
            guard strideCount > 0 else { return false }
            for (g, _) in p.parities {
                var missing = 0
                for idx in Swift.stride(from: g, to: p.count, by: strideCount) where p.fragments[idx] == nil {
                    missing += 1
                    if missing >= 2 { return true }
                }
            }
            return false
        }

        func missingDataIndicesForNACK(frameID: UInt64, includeTail: Bool, minReorderGap: Int = 1) -> [UInt16] {
            guard let p = partials[frameID], let blocks = p.blocks else { return [] }
            let gap = max(1, minReorderGap)
            let upper = includeTail ? p.count : max(0, min(p.count, p.highestSeenIndex) - (gap - 1))
            guard upper > p.firstMissing else { return [] }
            var missing: [UInt16] = []
            missing.reserveCapacity(min(maxNACKIndices, upper))
            for idx in p.firstMissing..<upper where p.fragments[idx] == nil && p.needed[blocks.block(of: idx)] > 0 {
                missing.append(UInt16(idx))
                if missing.count >= maxNACKIndices { break }
            }
            return missing
        }

        /// How long to wait before a picture may be asked for again; nil if that was done often enough. Twice for every
        /// block it goes as fast as the caller wants, and then twice more after 24 and 48 ms: the answer may be late,
        /// and a keyframe takes longer than any of them.
        func waitBeforeNACK(frameID: UInt64, at nowNs: UInt64, minIntervalNs: UInt64) -> UInt64? {
            let partial = partials[frameID]
            guard partial?.isV2 ?? true else { return nil }
            let asked = partial.map { ($0.nackCount, $0.lastNackNs) } ?? unseen[frameID] ?? (0, 0)
            guard asked.0 > 0 else { return 0 }
            let slow = asked.0 - 2 * blockCount(frameID: frameID)
            guard slow < 2 else { return nil }
            let next = asked.1 + (slow < 0 ? minIntervalNs : 24_000_000 << UInt64(slow))
            return next > nowNs ? next - nowNs : 0
        }

        mutating func recordNACKSent(frameID: UInt64, at nowNs: UInt64) {
            guard var p = partials.removeValue(forKey: frameID) else {
                unseen[frameID] = ((unseen[frameID]?.count ?? 0) + 1, nowNs)
                return
            }
            p.nackCount += 1
            p.lastNackNs = nowNs
            partials[frameID] = p
        }

        mutating func expire(at now: UInt64) throws {
            guard lastNow.map({ now >= $0 }) ?? true else { throw Failure.invalid }
            lastNow = now
            for (id, partial) in partials {
                // What a larger picture has beyond one block may come as slowly as 100 Mbps.
                let limit = partial.isV2 ? v2ExpiryNanoseconds + UInt64(max(0, partial.count - v2MaxDataShards)) * 95_000 : expiryNanoseconds
                if now - partial.started >= limit {
                    partials.removeValue(forKey: id)
                    if highestFrame.map({ $0 >= id && $0 - id < UInt64(replayWindow) }) ?? true {
                        retired[Int(id % UInt64(replayWindow))] = id
                    }
                    if expiredFrameCount < Int.max { expiredFrameCount += 1 }
                }
            }
        }

        mutating func reset() {
            partials.removeAll()
            unseen.removeAll()
        }

        mutating func prune(retiredGopID: UInt32) {
            partials = partials.filter { UDPMediaCodec.splitFrameID($0.key).gopID > retiredGopID }
            unseen = unseen.filter { UDPMediaCodec.splitFrameID($0.key).gopID > retiredGopID }
        }

        mutating func assemble(_ fragment: Fragment, at now: UInt64) throws -> Data? {
            lastParityRecoveryFrameID = nil
            lastRTXRecoveryFrameID = nil
            try expire(at: now)
            let id = fragment.frameID
            let isV2 = fragment.version == 2
            let shardLen = isV2 ? v2PayloadBytes : payloadBytes
            let maxParity = isV2 ? fragment.parityCount : UDPMediaCodec.parityCount(for: fragment.count)
            let blocks = isV2 ? V2Blocks(dataShards: fragment.count, parityShards: maxParity) : nil
            guard id > 0, fragment.totalBytes > 0, fragment.totalBytes <= maximumFrameBytes,
                  fragment.count == (fragment.totalBytes + shardLen - 1) / shardLen,
                  !isV2 || blocks != nil,
                  fragment.index >= 0, fragment.index < blocks?.totalShards ?? fragment.count + maxParity,
                  fragment.payload.count == (fragment.index >= fragment.count ? shardLen : min(shardLen, fragment.totalBytes - fragment.index * shardLen))
            else { throw Failure.invalid }
            if let highestFrame, id <= highestFrame && highestFrame - id >= UInt64(replayWindow) { throw Failure.replay }
            let retiredSlot = Int(id % UInt64(replayWindow))
            guard retired[retiredSlot] != id else { throw Failure.replay }
            highestFrame = max(highestFrame ?? id, id)
            if partials[id] == nil {
                if partials.count >= maximumPartialFrames {
                    if let oldest = partials.min(by: { $0.value.started < $1.value.started })?.key {
                        partials.removeValue(forKey: oldest)
                        if highestFrame.map({ $0 >= oldest && $0 - oldest < UInt64(replayWindow) }) ?? true {
                            retired[Int(oldest % UInt64(replayWindow))] = oldest
                        }
                        if expiredFrameCount < Int.max { expiredFrameCount += 1 }
                    } else {
                        throw Failure.capacity
                    }
                }
                unseen[id] = nil
                partials[id] = Partial(started: now, lastArrival: now, count: fragment.count, total: fragment.totalBytes,
                                       isV2: isV2, parityCount: maxParity, flags: fragment.flags, blocks: blocks,
                                       needed: blocks.map { b in (0..<b.count).map(b.dataShards(in:)) } ?? [])
            }
            guard let existing = partials[id],
                  existing.count == fragment.count, existing.total == fragment.totalBytes,
                  existing.isV2 == isV2, existing.parityCount == maxParity
            else { throw Failure.invalid }
            let isDup = fragment.index >= fragment.count
                ? existing.parities[fragment.index - fragment.count] != nil
                : existing.fragments[fragment.index] != nil
            if isDup {
                if isV2 { return nil } // Ignore harmless duplicate RTX / late shard arrivals.
                throw Failure.invalid
            }
            var partial = partials.removeValue(forKey: id)!
            if fragment.index > partial.highestSeenIndex {
                partial.highestSeenIndex = fragment.index
            }
            if let blocks {
                if (fragment.flags & flagRTX) != 0 { partial.usedRTX = true }
                partial.lastArrival = now
                if fragment.index >= fragment.count {
                    partial.parities[fragment.index - fragment.count] = fragment.payload
                } else {
                    partial.fragments[fragment.index] = fragment.payload
                    while partial.fragments[partial.firstMissing] != nil { partial.firstMissing += 1 }
                }
                partial.needed[blocks.block(of: fragment.index)] -= 1
                guard partial.needed.allSatisfy({ $0 <= 0 }) else {
                    partials[id] = partial
                    return nil
                }
                if partial.fragments.count < partial.count {
                    try repair(&partial, blocks)
                    lastParityRecoveryFrameID = id
                    if parityRecoveredCount < Int.max { parityRecoveredCount += 1 }
                }
                var output = Data()
                output.reserveCapacity(partial.total)
                for index in 0..<partial.count { output.append(partial.fragments[index]!) }
                if partial.usedRTX { lastRTXRecoveryFrameID = id }
                retired[retiredSlot] = id
                return output
            }
            let groupIndex: Int?
            if fragment.index >= fragment.count {
                let g = fragment.index - fragment.count
                partial.parities[g] = fragment.payload
                groupIndex = g
            } else {
                partial.fragments[fragment.index] = fragment.payload
                groupIndex = maxParity > 0 ? (fragment.index % maxParity) : nil
            }
            if maxParity > 0, let g = groupIndex, let parityData = partial.parities[g] {
                var missing: [Int] = []
                for idx in Swift.stride(from: g, to: partial.count, by: maxParity) where partial.fragments[idx] == nil {
                    missing.append(idx)
                    if missing.count > 1 { break }
                }
                if missing.count == 1 {
                    let targetIdx = missing[0]
                    var recovered = parityData
                    for idx in Swift.stride(from: g, to: partial.count, by: maxParity) where idx != targetIdx {
                        if let shard = partial.fragments[idx] {
                            UDPMediaCodec.xor(shard, into: &recovered)
                        }
                    }
                    let size = min(payloadBytes, partial.total - targetIdx * payloadBytes)
                    partial.fragments[targetIdx] = Data(recovered.prefix(size))
                    partial.usedFEC = true
                }
            }
            if partial.fragments.count == partial.count {
                var output = Data()
                output.reserveCapacity(partial.total)
                for index in 0..<partial.count { output.append(partial.fragments[index]!) }
                if partial.usedFEC {
                    lastParityRecoveryFrameID = id
                    if parityRecoveredCount < Int.max { parityRecoveredCount += 1 }
                }
                partials.removeValue(forKey: id)
                retired[retiredSlot] = id
                return output
            }
            partials[id] = partial
            return nil
        }

        /// Fills in the missing data shards of every block from its spare ones.
        private func repair(_ partial: inout Partial, _ blocks: V2Blocks) throws {
            for block in 0..<blocks.count {
                let indices = Array(stride(from: block, to: partial.count, by: blocks.count))
                guard indices.contains(where: { partial.fragments[$0] == nil }) else { continue }
                var shards = indices.map { partial.fragments[$0] }
                    + (0..<blocks.parityShards).map { partial.parities[$0 * blocks.count + block] }
                _ = try GF256RS.decode(shards: &shards, dataCount: indices.count, parityCount: blocks.parityShards,
                                       shardLen: v2PayloadBytes, totalBytes: blocks.bytes(in: block, of: partial.total))
                for (shard, index) in zip(shards, indices) { partial.fragments[index] = shard }
            }
        }
    }

    private static func xor(_ source: Data, into target: inout Data) {
        precondition(source.count <= target.count && target.count <= payloadBytes)
        target.withUnsafeMutableBytes { dstBytes in
            source.withUnsafeBytes { srcBytes in
                let dst = dstBytes.bindMemory(to: UInt8.self)
                let src = srcBytes.bindMemory(to: UInt8.self)
                for offset in 0..<src.count { dst[offset] ^= src[offset] }
            }
        }
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func read<T: FixedWidthInteger>(_ data: Data, at offset: Int) -> T {
        data.dropFirst(offset).prefix(MemoryLayout<T>.size).reduce(T.zero) { ($0 << 8) | T($1) }
    }
}

/// Negotiates low-latency UDP motion/scroll/gamepad input and 4:1 IMA-ADPCM audio (8RUI v1).
enum UDPInputControl: Equatable, Sendable {
    case request
    case accepted

    private static let magic = Data([0x38, 0x52, 0x55, 0x49]) // 8RUI

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() -> Data {
        var data = Self.magic
        data.append(1)
        switch self {
        case .request: data.append(1)
        case .accepted: data.append(2)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 6, matches(data) else {
            throw RemoteError.invalid("Invalid UDP input control message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported UDP input control version.") }
        switch bytes[5] {
        case 1: return .request
        case 2: return .accepted
        default: throw RemoteError.invalid("Unknown UDP input control command.")
        }
    }
}

/// Self-contained 4:1 stereo IMA-ADPCM block codec matching windows-host/audio_adpcm.go.
enum StereoIMAADPCM {
    static let headerBytes = 12
    static let maxFrames = 1024
    static let maxBlockBytes = headerBytes + maxFrames - 1

    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]

    private static func decodeSample(_ code: Int, pred: inout Int, idx: inout Int) -> Int16 {
        let step = stepTable[idx]
        var vpdiff = step >> 3
        if (code & 4) != 0 { vpdiff += step }
        if (code & 2) != 0 { vpdiff += step >> 1 }
        if (code & 1) != 0 { vpdiff += step >> 2 }
        if (code & 8) != 0 { pred -= vpdiff } else { pred += vpdiff }
        if pred > 32767 { pred = 32767 } else if pred < -32768 { pred = -32768 }
        idx += indexTable[code & 0x0f]
        if idx < 0 { idx = 0 } else if idx > 88 { idx = 88 }
        return Int16(pred)
    }

    static func decode(_ block: Data) throws -> (seq: UInt32, pcm: Data) {
        guard block.count >= headerBytes, block.count <= maxBlockBytes else {
            throw RemoteError.invalid("IMA-ADPCM block length out of bounds.")
        }
        let bytes = [UInt8](block)
        var idxL = Int(bytes[6])
        var idxR = Int(bytes[10])
        guard idxL <= 88, idxR <= 88, bytes[7] == 0, bytes[11] == 0 else {
            throw RemoteError.invalid("Invalid IMA-ADPCM header.")
        }
        let seq = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        let rawL = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let rawR = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        var predL = Int(Int16(bitPattern: rawL))
        var predR = Int(Int16(bitPattern: rawR))

        let frames = 1 + (bytes.count - headerBytes)
        var out = [UInt8](repeating: 0, count: frames * 4)
        let pL0 = UInt16(bitPattern: Int16(predL))
        let pR0 = UInt16(bitPattern: Int16(predR))
        out[0] = UInt8(pL0 & 0xff)
        out[1] = UInt8(pL0 >> 8)
        out[2] = UInt8(pR0 & 0xff)
        out[3] = UInt8(pR0 >> 8)

        for i in 1..<frames {
            let b = Int(bytes[headerBytes + i - 1])
            let sL = UInt16(bitPattern: decodeSample(b & 0x0f, pred: &predL, idx: &idxL))
            let sR = UInt16(bitPattern: decodeSample((b >> 4) & 0x0f, pred: &predR, idx: &idxR))
            let off = i * 4
            out[off] = UInt8(sL & 0xff)
            out[off + 1] = UInt8(sL >> 8)
            out[off + 2] = UInt8(sR & 0xff)
            out[off + 3] = UInt8(sR >> 8)
        }
        return (seq, Data(out))
    }
}

/// Low-latency PCM16/IMA-ADPCM loopback audio carried inside encrypted status payloads (8RAU v1).
enum AudioControl: Equatable, Sendable {
    case request
    case accepted(sampleRate: UInt32, channels: UInt8, bitsPerSample: UInt8)
    case pcm(seq: UInt32, data: Data)
    case mute(Bool)
    case adpcm(Data)

    static let maximumPCMBytes = 8192
    private static let magic = Data([0x38, 0x52, 0x41, 0x55]) // 8RAU

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() throws -> Data {
        var data = Self.magic
        data.append(1) // version 1
        switch self {
        case .request:
            data.append(1)
        case .accepted(let sampleRate, let channels, let bitsPerSample):
            guard sampleRate == 48_000, channels == 2, bitsPerSample == 16 else {
                throw RemoteError.invalid("Unsupported audio format.")
            }
            data.append(2)
            data.appendBE(sampleRate)
            data.append(channels)
            data.append(bitsPerSample)
        case .pcm(let seq, let pcm):
            guard !pcm.isEmpty, pcm.count <= Self.maximumPCMBytes, pcm.count % 4 == 0 else {
                throw RemoteError.invalid("Invalid PCM audio payload.")
            }
            data.append(3)
            data.appendBE(seq)
            data.append(pcm)
        case .mute(let muted):
            data.append(4)
            data.append(muted ? 1 : 0)
        case .adpcm(let block):
            guard block.count >= StereoIMAADPCM.headerBytes, block.count <= StereoIMAADPCM.maxBlockBytes else {
                throw RemoteError.invalid("Invalid ADPCM audio payload.")
            }
            data.append(5)
            data.append(block)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard (6...(10 + maximumPCMBytes)).contains(data.count), matches(data) else {
            throw RemoteError.invalid("Invalid audio control message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported audio control version.") }
        switch bytes[5] {
        case 1:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid audio request.") }
            return .request
        case 2:
            guard bytes.count == 12 else { throw RemoteError.invalid("Invalid audio accepted size.") }
            let rate = UInt32(bytes[6]) << 24 | UInt32(bytes[7]) << 16 | UInt32(bytes[8]) << 8 | UInt32(bytes[9])
            let channels = bytes[10]
            let bits = bytes[11]
            guard rate == 48_000, channels == 2, bits == 16 else {
                throw RemoteError.invalid("Unsupported audio format.")
            }
            return .accepted(sampleRate: rate, channels: channels, bitsPerSample: bits)
        case 3:
            guard bytes.count > 10 else { throw RemoteError.invalid("Empty PCM audio packet.") }
            let pcmLen = bytes.count - 10
            guard pcmLen <= maximumPCMBytes, pcmLen % 4 == 0 else {
                throw RemoteError.invalid("Invalid PCM audio length.")
            }
            let seq = UInt32(bytes[6]) << 24 | UInt32(bytes[7]) << 16 | UInt32(bytes[8]) << 8 | UInt32(bytes[9])
            return .pcm(seq: seq, data: Data(bytes[10...]))
        case 4:
            guard bytes.count == 7, bytes[6] <= 1 else { throw RemoteError.invalid("Invalid audio mute flag.") }
            return .mute(bytes[6] == 1)
        case 5:
            let blockLen = bytes.count - 6
            guard blockLen >= StereoIMAADPCM.headerBytes, blockLen <= StereoIMAADPCM.maxBlockBytes else {
                throw RemoteError.invalid("Invalid ADPCM audio length.")
            }
            return .adpcm(Data(bytes[6...]))
        default:
            throw RemoteError.invalid("Unknown audio control command.")
        }
    }
}

/// Virtual Xbox 360 gamepad forwarding carried inside encrypted ping/status payloads (8RGP v1).
enum GamepadControl: Equatable, Sendable {
    case request
    case accepted(backendReady: Bool)
    case state(slot: UInt8, buttons: UInt16, leftTrigger: UInt8, rightTrigger: UInt8,
               lx: Int16, ly: Int16, rx: Int16, ry: Int16)
    case releaseAll

    private static let magic = Data([0x38, 0x52, 0x47, 0x50]) // 8RGP

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() throws -> Data {
        var data = Self.magic
        data.append(1) // version 1
        switch self {
        case .request:
            data.append(1)
        case .accepted(let ready):
            data.append(2)
            data.append(ready ? 1 : 0)
        case .state(let slot, let buttons, let lt, let rt, let lx, let ly, let rx, let ry):
            guard slot < 4 else { throw RemoteError.invalid("Invalid gamepad slot.") }
            data.append(3)
            data.append(slot)
            data.appendBE(buttons)
            data.append(lt)
            data.append(rt)
            data.appendBE(lx)
            data.appendBE(ly)
            data.appendBE(rx)
            data.appendBE(ry)
        case .releaseAll:
            data.append(4)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard (6...19).contains(data.count), matches(data) else {
            throw RemoteError.invalid("Invalid gamepad control message.")
        }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { throw RemoteError.invalid("Unsupported gamepad control version.") }
        switch bytes[5] {
        case 1:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid gamepad request.") }
            return .request
        case 2:
            guard bytes.count == 7, bytes[6] <= 1 else { throw RemoteError.invalid("Invalid gamepad accepted.") }
            return .accepted(backendReady: bytes[6] == 1)
        case 3:
            guard bytes.count == 19, bytes[6] < 4 else { throw RemoteError.invalid("Invalid gamepad state.") }
            let buttons = UInt16(bytes[7]) << 8 | UInt16(bytes[8])
            let lx = Int16(bitPattern: UInt16(bytes[11]) << 8 | UInt16(bytes[12]))
            let ly = Int16(bitPattern: UInt16(bytes[13]) << 8 | UInt16(bytes[14]))
            let rx = Int16(bitPattern: UInt16(bytes[15]) << 8 | UInt16(bytes[16]))
            let ry = Int16(bitPattern: UInt16(bytes[17]) << 8 | UInt16(bytes[18]))
            return .state(slot: bytes[6], buttons: buttons, leftTrigger: bytes[9], rightTrigger: bytes[10],
                          lx: lx, ly: ly, rx: rx, ry: ry)
        case 4:
            guard bytes.count == 6 else { throw RemoteError.invalid("Invalid gamepad releaseAll.") }
            return .releaseAll
        default:
            throw RemoteError.invalid("Unknown gamepad control command.")
        }
    }
}

#if DEBUG

// BEGIN DirectLANTestAddress
/// An explicit private literal for a diagnostic transport override, never a saved credential.
enum DirectLANTestAddress {
    static func normalized(_ literal: String) -> String? {
        let octets = literal.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        if octets.count == 4, octets.map(String.init).joined(separator: ".") == literal {
            return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168) ? literal : nil
        }
        // No DNS, zone IDs, URL brackets, embedded IPv4, or global/link-local IPv6.
        guard !literal.isEmpty, literal.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 58
        }) else { return nil }
        var address = in6_addr()
        guard literal.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1,
              withUnsafeBytes(of: address, { $0[0] & 0xfe == 0xfc }) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &output, socklen_t(output.count)) != nil else { return nil }
        return String(cString: output)
    }
}
// END DirectLANTestAddress

// BEGIN ScrollResponseMarker
// Test-only pixels; this is not a wire-protocol extension or a presentation clock.
enum ScrollResponseMarker {
    // Diagnostic provenance only; never an authorization or trust decision.
    static func eventSourceTag(runID: UInt16) -> Int64 {
        0x38520000 | Int64(runID)
    }

    static let columns = 16
    static let rows = 5
    // Coordinates in the captured main display, top-left origin.
    static let normalizedRect = CGRect(x: 0.10, y: 0.16, width: 0.40, height: 0.16)

    static func cells(runID: UInt16, verticalPixels: UInt16) -> [Bool] {
        let payload: [UInt8] = [0x8e, 0x60, UInt8(runID >> 8), UInt8(runID & 255),
                                UInt8(verticalPixels >> 8), UInt8(verticalPixels & 255)]
        let checksum = crc(payload)
        let bytes = payload + [UInt8(checksum >> 8), UInt8(checksum & 255)]
        var result: [Bool] = []
        result.reserveCapacity(columns * rows)
        for byte in bytes {
            for bit in 0..<8 { result.append(byte & (UInt8(1) << (7 - bit)) != 0) }
        }
        for column in 0..<columns { result.append(column % 2 == 1) }
        return result
    }

    static func decode(luma: [UInt8], runID: UInt16) -> UInt16? {
        guard runID != 0, luma.count == columns * rows else { return nil }
        let black = (0..<8).map { Double(luma[64 + 2 * $0]) }.reduce(0, +) / 8
        let white = (0..<8).map { Double(luma[65 + 2 * $0]) }.reduce(0, +) / 8
        let contrast = white - black
        guard contrast >= 100 else { return nil }
        let low = black + contrast * 0.25
        let high = white - contrast * 0.25
        for index in 64..<80 {
            let sample = Double(luma[index])
            guard index % 2 == 0 ? sample <= low : sample >= high else { return nil }
        }
        var bytes = [UInt8](repeating: 0, count: 8)
        for index in 0..<64 {
            let sample = Double(luma[index])
            guard sample <= low || sample >= high else { return nil }
            if sample >= high { bytes[index / 8] |= 1 << (7 - index % 8) }
        }
        guard bytes[0] == 0x8e, bytes[1] == 0x60,
              UInt16(bytes[2]) << 8 | UInt16(bytes[3]) == runID,
              crc(Array(bytes.prefix(6))) == UInt16(bytes[6]) << 8 | UInt16(bytes[7]) else { return nil }
        return UInt16(bytes[4]) << 8 | UInt16(bytes[5])
    }

    private static func crc(_ bytes: [UInt8]) -> UInt16 {
        var result: UInt16 = 0xffff
        for byte in bytes {
            result ^= UInt16(byte) << 8
            for _ in 0..<8 { result = result & 0x8000 != 0 ? (result << 1) ^ 0x1021 : result << 1 }
        }
        return result
    }
}
// END ScrollResponseMarker
#endif

enum RemoteError: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}

struct ConnectionInvite: Equatable {
    var host: String
    var port: UInt16
    var key: Data
    var relay: Bool = false
    var room: String? = nil
    var ticket: String? = nil
    var persistentID: UUID? = nil

    var url: String {
        var components = URLComponents()
        components.scheme = "eightremote"
        components.host = "connect"
        components.queryItems = [URLQueryItem(name: "v", value: "1"), URLQueryItem(name: "host", value: host), URLQueryItem(name: "port", value: String(port)), URLQueryItem(name: "key", value: key.base64URL)]
        if relay {
            components.queryItems?.append(contentsOf: [URLQueryItem(name: "relay", value: "1"), URLQueryItem(name: "room", value: room), URLQueryItem(name: "ticket", value: ticket)])
        }
        if let persistentID { components.queryItems?.append(URLQueryItem(name: "persist", value: persistentID.uuidString)) }
        return components.string ?? ""
    }

    /// Human-readable destination without credentials (safe to show in confirmation prompts).
    var displayEndpoint: String {
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return relay ? "\(address):\(port) (via relay)" : "\(address):\(port)"
    }

    static func make(host: String, port: UInt16) throws -> Self {
        guard !host.isEmpty, port > 0 else { throw RemoteError.invalid("Enter an address and port.") }
        return Self(host: host, port: port, key: try randomBytes(count: 32))
    }

    static func parse(_ value: String) throws -> Self {
        guard value.utf8.count <= 4096, let parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme == "eightremote", parts.host == "connect", parts.user == nil, parts.password == nil, parts.fragment == nil, parts.path.isEmpty else { throw RemoteError.invalid("Invalid 8Remote invitation.") }
        let items = parts.queryItems ?? []
        let allowed: Set<String> = ["v", "host", "port", "key", "relay", "room", "ticket", "persist"]
        var values: [String: String] = [:]
        for item in items {
            guard allowed.contains(item.name), values[item.name] == nil, let value = item.value else { throw RemoteError.invalid("Invalid or repeated invitation field.") }
            values[item.name] = value
        }
        guard values["v"] == "1", let host = values["host"], !host.isEmpty, host.utf8.count <= 253,
              !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let portText = values["port"], let port = UInt16(portText), port > 0,
              let keyText = values["key"], let key = Data(base64URL: keyText), key.count == 32 else { throw RemoteError.invalid("Invitation address, version or key is invalid.") }
        guard values["relay"] == nil || values["relay"] == "1" else { throw RemoteError.invalid("Unsupported relay mode.") }
        let relay = values["relay"] == "1"
        var persistentID: UUID?
        if let persistent = values["persist"] {
            guard !relay, let id = UUID(uuidString: persistent), persistent.uppercased() == id.uuidString else {
                throw RemoteError.invalid("Invalid reusable host invitation.")
            }
            persistentID = id
        }
        if relay {
            guard let room = values["room"], let ticket = values["ticket"], room.count == 22, ticket.count == 43,
                  Data(base64URL: room)?.count == 16, Data(base64URL: ticket)?.count == 32 else { throw RemoteError.invalid("Relay invitation is incomplete.") }
        } else if values["room"] != nil || values["ticket"] != nil { throw RemoteError.invalid("Unexpected relay fields.") }
        return Self(host: host, port: port, key: key, relay: relay, room: values["room"], ticket: values["ticket"], persistentID: persistentID)
    }
}

struct PersistentHostIdentity: Codable, Equatable {
    let id: UUID
    let key: Data
}

struct SavedHost: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    // A credential, never a diagnostic string or a label for display.
    var invite: String
    var localRoutes: [LocalRouteCandidate]? = nil
    var localRoutesUpdatedAt: Date? = nil

    func usableLocalRoutes(now: Date = Date()) -> [LocalRouteCandidate] {
        guard let valid = try? validated(), let stamp = valid.localRoutesUpdatedAt,
              now.timeIntervalSince(stamp) >= 0, now.timeIntervalSince(stamp) <= 86_400 else { return [] }
        return valid.localRoutes ?? []
    }

    func validated() throws -> SavedHost {
        let parsed = try ConnectionInvite.parse(invite)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard parsed.persistentID == id, !parsed.relay,
              !trimmed.isEmpty, trimmed.count <= 64,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw RemoteError.invalid("The saved host name or reusable invitation is invalid.")
        }
        guard (localRoutes == nil) == (localRoutesUpdatedAt == nil) else {
            throw RemoteError.invalid("Incomplete saved local routes.")
        }
        let routes = try localRoutes.map { try LocalRouteControl.validatedCandidates($0) }
        guard localRoutesUpdatedAt.map({ $0.timeIntervalSince1970.isFinite && $0.timeIntervalSince1970 > 0 }) ?? true else {
            throw RemoteError.invalid("Invalid saved local routes.")
        }
        return Self(id: id, name: trimmed, invite: parsed.url, localRoutes: routes,
                    localRoutesUpdatedAt: localRoutesUpdatedAt)
    }
}

/// Synchronous Keychain operations; callers run them off the main/UI thread.
/// There is no preferences, file, cloud-sync or plaintext fallback for credentials.
enum SecurePersistence {
    private static let lock = NSLock()
    private static let service = "com.eightremote.saved-access.v1"
    private static let hostAccount = "host-identity"
    private static let viewerAccount = "viewer-hosts"
    private static let maximumArchiveBytes = 192 * 1024

    static func hostIdentity(existingOnly: Bool = false) throws -> PersistentHostIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let data = try read(hostAccount, withoutAuthenticationUI: existingOnly) { return try decodeIdentity(data) }
        guard !existingOnly else { throw RemoteError.invalid("Saved sharing resume requires an existing pairing.") }
        let identity = PersistentHostIdentity(id: UUID(), key: try randomBytes(count: 32))
        let status = add(try JSONEncoder().encode(identity), account: hostAccount)
        // A second app process may have created the identity since our read.
        if status == errSecDuplicateItem, let data = try read(hostAccount) { return try decodeIdentity(data) }
        try check(status)
        return identity
    }

    static func resetHostIdentity() throws -> PersistentHostIdentity {
        lock.lock()
        defer { lock.unlock() }
        let identity = PersistentHostIdentity(id: UUID(), key: try randomBytes(count: 32))
        try write(try JSONEncoder().encode(identity), account: hostAccount)
        return identity
    }

    static func savedHosts() throws -> [SavedHost] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try read(viewerAccount) else { return [] }
        return try decodeSavedHosts(data)
    }

    static func saveHosts(_ hosts: [SavedHost]) throws {
        let data = try encodeSavedHosts(hosts)
        lock.lock()
        defer { lock.unlock() }
        if hosts.isEmpty {
            let status = SecItemDelete(query(viewerAccount) as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        } else {
            try write(data, account: viewerAccount)
        }
    }

    /// Updates hints without resurrecting a forgotten host or overwriting a newer credential/name.
    static func updateLocalRoutes(id: UUID, expectedInvite: String, routes: [LocalRouteCandidate], updatedAt: Date) throws {
        let expected = try ConnectionInvite.parse(expectedInvite).url
        lock.lock()
        defer { lock.unlock() }
        guard let data = try read(viewerAccount) else { return }
        var hosts = try decodeSavedHosts(data)
        guard let index = hosts.firstIndex(where: { $0.id == id && $0.invite == expected }) else { return }
        hosts[index].localRoutes = routes
        hosts[index].localRoutesUpdatedAt = updatedAt
        let encoded = try encodeSavedHosts(hosts)
        try write(encoded, account: viewerAccount)
    }

    static func encodeSavedHosts(_ hosts: [SavedHost]) throws -> Data {
        guard hosts.count <= 32, Set(hosts.map(\.id)).count == hosts.count else {
            throw RemoteError.invalid("Save up to 32 distinct hosts.")
        }
        let data = try JSONEncoder().encode(hosts.map { try $0.validated() })
        guard data.count <= maximumArchiveBytes else { throw RemoteError.invalid("Saved hosts are too large.") }
        return data
    }

    static func decodeSavedHosts(_ data: Data) throws -> [SavedHost] {
        guard data.count <= maximumArchiveBytes else { throw RemoteError.invalid("Saved hosts are too large.") }
        do {
            let hosts = try JSONDecoder().decode([SavedHost].self, from: data)
            _ = try encodeSavedHosts(hosts)
            return try hosts.map { try $0.validated() }
        } catch {
            throw RemoteError.invalid("Saved hosts could not be read. Keychain contents were left unchanged.")
        }
    }

    private static func decodeIdentity(_ data: Data) throws -> PersistentHostIdentity {
        guard data.count <= 4096,
              let identity = try? JSONDecoder().decode(PersistentHostIdentity.self, from: data),
              identity.key.count == 32 else {
            throw RemoteError.invalid("The saved host key is invalid. Reset Pairing before sharing again.")
        }
        return identity
    }

    private static func query(_ account: String) -> [String: Any] {
        // macOS uses the login Keychain and its application-access ACL. This
        // also supports unsigned development builds without inventing entitlements.
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func read(_ account: String, withoutAuthenticationUI: Bool = false) throws -> Data? {
        var attributes = query(account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        if withoutAuthenticationUI { attributes[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = item as? Data else { throw RemoteError.invalid("Keychain returned an invalid credential.") }
        return data
    }

    private static func add(_ data: Data, account: String) -> OSStatus {
        var attributes = query(account)
        attributes[kSecValueData as String] = data
        #if !os(macOS)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecAttrSynchronizable as String] = false
        #endif
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    private static func write(_ data: Data, account: String) throws {
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound { try check(add(data, account: account)) }
        else { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw RemoteError.invalid("Keychain access failed (\(status)). Unlock the device and allow access if prompted.")
        }
    }
}

func randomBytes(count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw RemoteError.invalid("Secure random generation failed.") }
    return Data(bytes)
}

extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    init?(base64URL: String) {
        guard base64URL.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        var value = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        self.init(base64Encoded: value)
        guard self.base64URL == base64URL else { return nil }
    }
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}

struct InputMessage: Codable, Equatable {
    var v: Int = 1
    var seq: UInt64
    var kind: String
    var x: Double?
    var y: Double?
    var button: Int?
    var keyCode: UInt16?
    var text: String?
    var dx: Double?
    var dy: Double?
    var modifiers: UInt64?
    init(kind: String, seq: UInt64, x: Double? = nil, y: Double? = nil, button: Int? = nil, keyCode: UInt16? = nil, text: String? = nil, dx: Double? = nil, dy: Double? = nil, modifiers: UInt64? = nil) {
        self.kind = kind; self.seq = seq; self.x = x; self.y = y; self.button = button; self.keyCode = keyCode; self.text = text; self.dx = dx; self.dy = dy; self.modifiers = modifiers
    }
    func validate() throws {
        guard v == 1, seq > 0 else { throw RemoteError.invalid("Invalid input version or sequence.") }
        if let flags = modifiers, flags & ~UInt64(0x00FF0000) != 0 { throw RemoteError.invalid("Unsupported modifiers.") }
        if let x, !x.isFinite || !(0...1).contains(x) { throw RemoteError.invalid("Invalid pointer coordinate.") }
        if let y, !y.isFinite || !(0...1).contains(y) { throw RemoteError.invalid("Invalid pointer coordinate.") }
        if let button, !(0...2).contains(button) { throw RemoteError.invalid("Invalid button.") }
        if let keyCode, keyCode > 127 { throw RemoteError.invalid("Invalid key.") }
        if let text, text.utf8.count > 256 { throw RemoteError.invalid("Text is too long.") }
        for value in [dx, dy].compactMap({ $0 }) { if !value.isFinite || abs(value) > 1000 { throw RemoteError.invalid("Invalid scroll.") } }
        switch kind {
        case "move": guard x != nil && y != nil else { throw RemoteError.invalid("Missing coordinates.") }
        case "relativeMove": guard dx != nil && dy != nil else { throw RemoteError.invalid("Missing relative move deltas.") }
        case "down", "up":
            guard button != nil && ((x != nil && y != nil) || (x == nil && y == nil)) else {
                throw RemoteError.invalid("Missing pointer fields.")
            }
        case "scroll": guard dx != nil && dy != nil else { throw RemoteError.invalid("Missing scroll fields.") }
        case "keyDown", "keyUp": guard keyCode != nil else { throw RemoteError.invalid("Missing key.") }
        case "text": guard text != nil && !(text?.isEmpty ?? true) else { throw RemoteError.invalid("Missing text.") }
        case "releaseAll": break
        default: throw RemoteError.invalid("Unknown input kind.")
        }
    }
}

/// A normalized remote-image center shared by rendering and pointer conversion.
struct VideoViewport: Equatable {
    var zoom: Double = 1
    var center: CGPoint = CGPoint(x: 0.5, y: 0.5)
    static let maximumZoom = 4.0

    private func scaledSize(viewSize: CGSize, remoteSize: CGSize) -> CGSize? {
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              remoteSize.width.isFinite, remoteSize.height.isFinite,
              viewSize.width > 0, viewSize.height > 0,
              remoteSize.width > 0, remoteSize.height > 0 else { return nil }
        let fit = min(viewSize.width / remoteSize.width, viewSize.height / remoteSize.height)
        let boundedZoom = zoom.isFinite ? min(max(zoom, 1), Self.maximumZoom) : 1
        let size = CGSize(width: remoteSize.width * fit * boundedZoom,
                          height: remoteSize.height * fit * boundedZoom)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    func constrained(viewSize: CGSize, remoteSize: CGSize) -> VideoViewport {
        guard let size = scaledSize(viewSize: viewSize, remoteSize: remoteSize) else { return Self() }
        func axis(_ value: CGFloat, view: CGFloat, image: CGFloat) -> CGFloat {
            guard image > view else { return 0.5 }
            let margin = view / (2 * image)
            return min(max(value.isFinite ? value : 0.5, margin), 1 - margin)
        }
        return Self(zoom: zoom.isFinite ? min(max(zoom, 1), Self.maximumZoom) : 1,
                    center: CGPoint(x: axis(center.x, view: viewSize.width, image: size.width),
                                    y: axis(center.y, view: viewSize.height, image: size.height)))
    }

    func imageRect(viewSize: CGSize, remoteSize: CGSize) -> CGRect? {
        guard let size = scaledSize(viewSize: viewSize, remoteSize: remoteSize) else { return nil }
        let viewport = constrained(viewSize: viewSize, remoteSize: remoteSize)
        return CGRect(x: viewSize.width / 2 - viewport.center.x * size.width,
                      y: viewSize.height / 2 - viewport.center.y * size.height,
                      width: size.width, height: size.height)
    }

    func normalized(_ point: CGPoint, viewSize: CGSize, remoteSize: CGSize) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite,
              let rect = imageRect(viewSize: viewSize, remoteSize: remoteSize),
              point.x >= 0, point.y >= 0, point.x <= viewSize.width, point.y <= viewSize.height,
              point.x >= rect.minX, point.y >= rect.minY,
              point.x <= rect.maxX, point.y <= rect.maxY else { return nil }
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1),
                       y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    func zoomed(to newZoom: Double, around point: CGPoint, viewSize: CGSize, remoteSize: CGSize) -> VideoViewport {
        let current = constrained(viewSize: viewSize, remoteSize: remoteSize)
        guard newZoom.isFinite,
              let oldRect = current.imageRect(viewSize: viewSize, remoteSize: remoteSize) else { return current }
        let anchor = current.normalized(point, viewSize: viewSize, remoteSize: remoteSize) == nil
            ? CGPoint(x: viewSize.width / 2, y: viewSize.height / 2) : point
        var next = Self(zoom: min(max(newZoom, 1), Self.maximumZoom))
        guard let size = next.scaledSize(viewSize: viewSize, remoteSize: remoteSize) else { return current }
        next.center = CGPoint(x: (anchor.x - oldRect.minX) / oldRect.width + (viewSize.width / 2 - anchor.x) / size.width,
                              y: (anchor.y - oldRect.minY) / oldRect.height + (viewSize.height / 2 - anchor.y) / size.height)
        return next.constrained(viewSize: viewSize, remoteSize: remoteSize)
    }

    func panned(by translation: CGPoint, viewSize: CGSize, remoteSize: CGSize) -> VideoViewport {
        var next = constrained(viewSize: viewSize, remoteSize: remoteSize)
        guard translation.x.isFinite, translation.y.isFinite,
              let size = next.scaledSize(viewSize: viewSize, remoteSize: remoteSize) else { return next }
        next.center.x -= translation.x / size.width
        next.center.y -= translation.y / size.height
        return next.constrained(viewSize: viewSize, remoteSize: remoteSize)
    }
}

enum PointerGeometry {
    static func normalized(x: Double, y: Double, viewWidth: Double, viewHeight: Double, remoteWidth: Double, remoteHeight: Double) -> CGPoint? {
        guard [x,y,viewWidth,viewHeight,remoteWidth,remoteHeight].allSatisfy(\.isFinite), viewWidth > 0, viewHeight > 0, remoteWidth > 0, remoteHeight > 0 else { return nil }
        let scale = min(viewWidth / remoteWidth, viewHeight / remoteHeight)
        let width = remoteWidth * scale, height = remoteHeight * scale
        let nx = (x - (viewWidth - width)/2) / width, ny = (y - (viewHeight - height)/2) / height
        guard (0...1).contains(nx), (0...1).contains(ny) else { return nil }
        return CGPoint(x: nx, y: ny)
    }
}

struct VideoPacket {
    var timestampUs: UInt64
    var width: UInt16
    var height: UInt16
    var isKeyframe: Bool
    var parameterSets: [Data]
    var avcc: Data
    var codec: VideoCodec = .h264
    static let maximumBytes = 8 * 1024 * 1024 - 64
    func encode() throws -> Data {
        guard width > 0, height > 0, width <= 8192, height <= 8192, parameterSets.count <= 4, !avcc.isEmpty, avcc.count <= Self.maximumBytes else { throw RemoteError.invalid("Invalid video packet.") }
        var data = Data()
        data.appendBE(timestampUs); data.appendBE(width); data.appendBE(height)
        let flags: UInt8 = (isKeyframe ? 1 : 0) | (codec == .hevc ? 2 : 0)
        data.append(flags); data.append(UInt8(parameterSets.count))
        for set in parameterSets {
            guard !set.isEmpty, set.count <= 65535 else { throw RemoteError.invalid("Invalid video parameter set.") }
            data.appendBE(UInt16(set.count)); data.append(set)
        }
        data.appendBE(UInt32(avcc.count)); data.append(avcc)
        guard data.count <= Self.maximumBytes else { throw RemoteError.invalid("Video packet too large.") }
        return data
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= Self.maximumBytes else { throw RemoteError.invalid("Video packet too large.") }
        var reader = ByteReader(data: data)
        let timestamp: UInt64 = try reader.integer(), width: UInt16 = try reader.integer(), height: UInt16 = try reader.integer()
        let flags: UInt8 = try reader.integer(), count: UInt8 = try reader.integer()
        guard flags <= 3, count <= 4, width > 0, height > 0, width <= 8192, height <= 8192 else { throw RemoteError.invalid("Invalid video header.") }
        var sets: [Data] = []
        for _ in 0..<count {
            let length: UInt16 = try reader.integer()
            guard length > 0 else { throw RemoteError.invalid("Empty parameter set.") }
            sets.append(try reader.bytes(Int(length)))
        }
        let length: UInt32 = try reader.integer()
        guard length > 0 else { throw RemoteError.invalid("Empty video frame.") }
        let avcc = try reader.bytes(Int(length))
        guard reader.remaining == 0 else { throw RemoteError.invalid("Trailing video bytes.") }
        var nalReader = ByteReader(data: avcc)
        while nalReader.remaining > 0 {
            let length: UInt32 = try nalReader.integer()
            guard length > 0 else { throw RemoteError.invalid("Empty NAL unit.") }
            _ = try nalReader.bytes(Int(length))
        }
        return Self(timestampUs: timestamp, width: width, height: height, isKeyframe: (flags & 1) != 0,
                    parameterSets: sets, avcc: avcc, codec: (flags & 2) != 0 ? .hevc : .h264)
    }
}


#if DEBUG
// BEGIN TransportReplayProtocol
/// Explicit opt-in control for a synthetic, authenticated transport-only diagnostic.
/// Receipt acknowledgements are never decode or presentation acknowledgements.
enum TransportReplayControl: Equatable {
    case request
    case begin(runID: UInt64, frameLimit: UInt32, framesPerSecond: UInt16, fixtureSHA256: Data)
    case ready
    case ack(UInt64)
    case finish(UInt32)

    private static let header = Data([0x38, 0x52, 0x54, 0x52, 1]) // 8RTR, version 1

    func encode() -> Data {
        var data = Self.header
        switch self {
        case .request: data.append(1)
        case .begin(let runID, let frameLimit, let fps, let digest):
            data.append(2); data.appendBE(runID); data.appendBE(frameLimit); data.appendBE(fps); data.append(digest)
        case .ready: data.append(3)
        case .ack(let timestamp): data.append(4); data.appendBE(timestamp)
        case .finish(let count): data.append(5); data.appendBE(count)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 52 else { throw RemoteError.invalid("Oversized transport test control.") }
        var reader = ByteReader(data: data)
        guard try reader.bytes(header.count) == header else {
            throw RemoteError.invalid("Invalid transport test control.")
        }
        let tag: UInt8 = try reader.integer()
        let result: Self
        switch tag {
        case 1: result = .request
        case 2:
            let runID: UInt64 = try reader.integer()
            let limit: UInt32 = try reader.integer(), fps: UInt16 = try reader.integer()
            let digest = try reader.bytes(32)
            guard runID > 0, (600...2700).contains(limit), fps == 60 else {
                throw RemoteError.invalid("Invalid transport test limits.")
            }
            result = .begin(runID: runID, frameLimit: limit, framesPerSecond: fps, fixtureSHA256: digest)
        case 3: result = .ready
        case 4:
            let timestamp: UInt64 = try reader.integer()
            guard timestamp > 0 else { throw RemoteError.invalid("Invalid transport receipt timestamp.") }
            result = .ack(timestamp)
        case 5:
            let count: UInt32 = try reader.integer()
            guard (1...2700).contains(count) else { throw RemoteError.invalid("Invalid transport test completion.") }
            result = .finish(count)
        default: throw RemoteError.invalid("Unknown transport test control.")
        }
        guard reader.remaining == 0 else { throw RemoteError.invalid("Trailing transport test control bytes.") }
        return result
    }
}

/// Bounded H.264 fixture generated from synthetic pixels, never a captured desktop.
struct TransportReplayFixture {
    static let maximumBytes = 64 * 1024 * 1024
    static let maximumFrameBytes = 2 * 1024 * 1024
    static let maximumFrames = 600
    static let mediaRecoveryMaximumFrames = 1800
    private static let header = Data([0x38, 0x52, 0x46, 0x58, 1]) // 8RFX, version 1
    let packets: [VideoPacket]
    let digest: Data
    private let forMediaRecovery: Bool

    init(packets: [VideoPacket], forMediaRecovery: Bool = false) throws {
        let archive = try Self.archive(packets, forMediaRecovery: forMediaRecovery)
        self.packets = packets
        self.forMediaRecovery = forMediaRecovery
        digest = Data(SHA256.hash(data: archive))
    }

    func encode() throws -> Data { try Self.archive(packets, forMediaRecovery: forMediaRecovery) }

    private static func archive(_ packets: [VideoPacket], forMediaRecovery: Bool) throws -> Data {
        let frameLimit = forMediaRecovery ? mediaRecoveryMaximumFrames : maximumFrames
        guard (1...frameLimit).contains(packets.count), let first = packets.first,
              first.isKeyframe, first.parameterSets.count >= 2 else {
            throw RemoteError.invalid("Transport fixture needs a bounded sequence starting with a keyframe.")
        }
        var data = header
        data.appendBE(UInt16(packets.count))
        var previous: UInt64?
        for packet in packets {
            guard packet.width == first.width, packet.height == first.height,
                  previous.map({ packet.timestampUs > $0 }) ?? true else {
                throw RemoteError.invalid("Transport fixture dimensions or timestamp order changed.")
            }
            let encoded = try packet.encode()
            guard encoded.count <= maximumFrameBytes, data.count + 4 + encoded.count <= maximumBytes else {
                throw RemoteError.invalid("Transport fixture exceeds its memory bound.")
            }
            _ = try VideoPacket.decode(encoded)
            data.appendBE(UInt32(encoded.count)); data.append(encoded)
            previous = packet.timestampUs
        }
        return data
    }

    static func decode(_ data: Data, forMediaRecovery: Bool = false) throws -> Self {
        guard data.count <= maximumBytes else { throw RemoteError.invalid("Transport fixture is too large.") }
        var reader = ByteReader(data: data)
        guard try reader.bytes(header.count) == header else { throw RemoteError.invalid("Invalid transport fixture header.") }
        let count: UInt16 = try reader.integer()
        let frameLimit = forMediaRecovery ? mediaRecoveryMaximumFrames : maximumFrames
        guard (1...frameLimit).contains(Int(count)) else { throw RemoteError.invalid("Invalid transport fixture count.") }
        var packets: [VideoPacket] = []
        packets.reserveCapacity(Int(count))
        for _ in 0..<count {
            let length: UInt32 = try reader.integer()
            guard length > 0, length <= maximumFrameBytes else { throw RemoteError.invalid("Invalid transport fixture frame length.") }
            packets.append(try VideoPacket.decode(reader.bytes(Int(length))))
        }
        guard reader.remaining == 0 else { throw RemoteError.invalid("Trailing transport fixture bytes.") }
        return try Self(packets: packets, forMediaRecovery: forMediaRecovery)
    }
}
// END TransportReplayProtocol
#endif

struct ByteReader {
    let data: Data
    private var offset = 0
    init(data: Data) { self.data = data }
    var remaining: Int { data.count - offset }
    mutating func integer<T: FixedWidthInteger>() throws -> T {
        let raw = try bytes(MemoryLayout<T>.size)
        return raw.reduce(T.zero) { ($0 << 8) | T($1) }
    }
    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw RemoteError.invalid("Truncated packet.") }
        let start = data.index(data.startIndex, offsetBy: offset)
        let end = data.index(start, offsetBy: count)
        offset += count
        return Data(data[start..<end])
    }
}

extension InputMessage {
    func coalescedScroll(with next: InputMessage) -> InputMessage? {
        guard kind == "scroll", next.kind == "scroll",
              x == next.x, y == next.y, modifiers == next.modifiers,
              let dx, let dy, let nextX = next.dx, let nextY = next.dy else { return nil }
        let mergedX = dx + nextX
        let mergedY = dy + nextY
        guard (-1000...1000).contains(mergedX), (-1000...1000).contains(mergedY) else { return nil }

        var merged = self
        merged.dx = mergedX
        merged.dy = mergedY
        return merged
    }

    func coalescedRelativeMove(with next: InputMessage) -> InputMessage? {
        guard kind == "relativeMove", next.kind == "relativeMove",
              modifiers == next.modifiers,
              let dx, let dy, let nextX = next.dx, let nextY = next.dy else { return nil }
        let mergedX = dx + nextX
        let mergedY = dy + nextY
        guard (-1000...1000).contains(mergedX), (-1000...1000).contains(mergedY) else { return nil }

        var merged = self
        merged.dx = mergedX
        merged.dy = mergedY
        return merged
    }
}

/// Negotiated feedback carried inside authenticated status messages. Timestamps
/// are echoed identifiers; only the host's monotonic clock measures ACK time.
enum VideoFeedback: Equatable {
    case request
    case accepted
    case decoded(timestampUs: UInt64)

    private static let header = Data([0x38, 0x52, 0x56, 0x46, 1]) // 8RVF, version 1

    func encode() -> Data {
        var data = Self.header
        switch self {
        case .request: data.append(1)
        case .accepted: data.append(2)
        case .decoded(let timestamp): data.append(3); data.appendBE(timestamp)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 6 || data.count == 14, data.prefix(5) == header else {
            throw RemoteError.invalid("Invalid video feedback.")
        }
        var reader = ByteReader(data: data)
        _ = try reader.bytes(5)
        let kind: UInt8 = try reader.integer()
        switch kind {
        case 1 where reader.remaining == 0: return .request
        case 2 where reader.remaining == 0: return .accepted
        case 3 where reader.remaining == 8: return .decoded(timestampUs: try reader.integer())
        default: throw RemoteError.invalid("Invalid video feedback.")
        }
    }
}

/// Two sent frames may await successful remote decoding. A bounded Debug-only
/// comparison permits three. The producer separately counts encode/prepared slots.
struct VideoCreditWindow {
    private struct Entry { let timestamp: UInt64; let sentAt: UInt64; let bytes: Int }
    /// While this much is on the way over UDP, no new picture is made. On a slow Wi-Fi it would only wait behind the
    /// others and arrive late.
    static let udpBytesOnTheWay = 700_000
    /// The most pictures that may be on the way over UDP, here and on the Windows Host. The Viewer keeps as many that
    /// come before one they need: if it kept fewer, it would throw one away and then miss it.
    static let mostUDPPictures = 8
    private var outstanding: [Entry] = []
    private var lastTimestamp: UInt64?
    private var lastSentAt: UInt64?
    private(set) var maximumCount: Int

    init(maximumCount requestedCount: Int = 2) {
#if DEBUG
        maximumCount = requestedCount == 3 ? 3 : 2
#else
        maximumCount = 2
#endif
    }

    // Opt-in budget shared by encoder submissions, staged outputs and decoded ACKs.
    init(nativePipelineCapacity: Int) {
        precondition((2...6).contains(nativePipelineCapacity))
        maximumCount = nativePipelineCapacity
    }

    var count: Int { outstanding.count }
    var isFull: Bool { count >= maximumCount }

    /// `staged`: bytes of the pictures that are encoded and not sent yet.
    func hasRoom(staged: Int) -> Bool {
        outstanding.reduce(staged) { $0 + $1.bytes } < Self.udpBytesOnTheWay
    }

    func contains(timestampUs: UInt64) -> Bool {
        outstanding.contains { $0.timestamp == timestampUs }
    }

    mutating func sent(timestampUs: UInt64, at now: UInt64, bytes: Int = 0) throws {
        guard !isFull, lastTimestamp.map({ timestampUs > $0 }) ?? true,
              lastSentAt.map({ now >= $0 }) ?? true else {
            throw RemoteError.invalid("Video feedback window exceeded.")
        }
        outstanding.append(Entry(timestamp: timestampUs, sentAt: now, bytes: bytes))
        lastTimestamp = timestampUs
        lastSentAt = now
    }

    mutating func acknowledge(timestampUs: UInt64, at now: UInt64) throws -> Double {
        guard let first = outstanding.first, first.timestamp == timestampUs, now >= first.sentAt else {
            throw RemoteError.invalid("Unexpected video acknowledgment.")
        }
        outstanding.removeFirst()
        return Double(now - first.sentAt) / 1_000_000
    }

    func oldestAgeMilliseconds(at now: UInt64) -> Double? {
        guard let first = outstanding.first, now >= first.sentAt else { return nil }
        return Double(now - first.sentAt) / 1_000_000
    }

    var oldestTimestamp: UInt64? { outstanding.first?.timestamp }
    var highestSentTimestamp: UInt64? { lastTimestamp }

    mutating func setUDPCapacity(_ capacity: Int) {
        maximumCount = min(Self.mostUDPPictures, max(2, capacity))
    }

    mutating func clearOutstanding() {
        outstanding.removeAll(keepingCapacity: true)
    }

    mutating func acknowledgeUpTo(timestampUs: UInt64, at now: UInt64) throws -> (popped: Int, elapsedMs: Double) {
        guard let idx = outstanding.firstIndex(where: { $0.timestamp == timestampUs }) else {
            throw RemoteError.invalid("Unexpected video acknowledgment.")
        }
        let matched = outstanding[idx]
        guard now >= matched.sentAt else {
            throw RemoteError.invalid("Unexpected video acknowledgment.")
        }
        let popped = idx + 1
        outstanding.removeFirst(popped)
        return (popped, Double(now - matched.sentAt) / 1_000_000)
    }
}

/// 1 Hz non-secret host capture/encode/send telemetry carried inside authenticated status messages (8RTM v1).
struct HostTelemetrySample: Codable, Equatable, Sendable {
    let v: Int
    let seq: UInt32
    let fps: Double
    let capAvgMs: Double
    let capMaxMs: Double
    let encAvgMs: Double
    let encMaxMs: Double
    let sendMaxMs: Double
    let creditWaitMaxMs: Double
    let hostGapMaxMs: Double
    let ackRttMs: Double
    let out: Int
    let brMbps: Double
    let udp: Bool
    let gpuPrio: Bool
    let noNew: UInt32
    let idrSent: UInt32
    let idrSkip: UInt32
    let udpPkts: UInt32
    let udpMaxDg: UInt32
    let maxKB: UInt32
    let allowIn: Bool?
    let keysRx: UInt32?
    let inErr: UInt32?
    let dispHz: Double?
    let vblankLock: Bool?
    let udpV2: Bool?
    let rtxSent: UInt32?
    let encDirect: Bool?
    let nvencErr: String?
    let rpiSent: UInt32?
    let vsyncAdjUs: Int32?
    let vsyncLock: Bool?

    init(
        v: Int,
        seq: UInt32,
        fps: Double,
        capAvgMs: Double,
        capMaxMs: Double,
        encAvgMs: Double,
        encMaxMs: Double,
        sendMaxMs: Double,
        creditWaitMaxMs: Double,
        hostGapMaxMs: Double,
        ackRttMs: Double,
        out: Int,
        brMbps: Double,
        udp: Bool,
        gpuPrio: Bool,
        noNew: UInt32,
        idrSent: UInt32,
        idrSkip: UInt32,
        udpPkts: UInt32,
        udpMaxDg: UInt32,
        maxKB: UInt32,
        allowIn: Bool? = nil,
        keysRx: UInt32? = nil,
        inErr: UInt32? = nil,
        dispHz: Double? = nil,
        vblankLock: Bool? = nil,
        udpV2: Bool? = nil,
        rtxSent: UInt32? = nil,
        encDirect: Bool? = nil,
        rpiSent: UInt32? = nil,
        vsyncAdjUs: Int32? = nil,
        vsyncLock: Bool? = nil,
        nvencErr: String? = nil
    ) {
        self.v = v
        self.seq = seq
        self.fps = fps
        self.capAvgMs = capAvgMs
        self.capMaxMs = capMaxMs
        self.encAvgMs = encAvgMs
        self.encMaxMs = encMaxMs
        self.sendMaxMs = sendMaxMs
        self.creditWaitMaxMs = creditWaitMaxMs
        self.hostGapMaxMs = hostGapMaxMs
        self.ackRttMs = ackRttMs
        self.out = out
        self.brMbps = brMbps
        self.udp = udp
        self.gpuPrio = gpuPrio
        self.noNew = noNew
        self.idrSent = idrSent
        self.idrSkip = idrSkip
        self.udpPkts = udpPkts
        self.udpMaxDg = udpMaxDg
        self.maxKB = maxKB
        self.allowIn = allowIn
        self.keysRx = keysRx
        self.inErr = inErr
        self.dispHz = dispHz
        self.vblankLock = vblankLock
        self.udpV2 = udpV2
        self.rtxSent = rtxSent
        self.encDirect = encDirect
        self.nvencErr = nvencErr
        self.rpiSent = rpiSent
        self.vsyncAdjUs = vsyncAdjUs
        self.vsyncLock = vsyncLock
    }

    private static func isValidNvencErrCode(_ value: String) -> Bool {
        let bytes = value.utf8
        guard bytes.count <= 32 else { return false }
        return bytes.allSatisfy { b in
            (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x61 && b <= 0x7A) // a-z
                || (b >= 0x30 && b <= 0x39) // 0-9
                || b == 0x2E || b == 0x5F || b == 0x3A || b == 0x2D // . _ : -
        }
    }

    fileprivate var isFiniteAndNonNegative: Bool {
        let values = [fps, capAvgMs, capMaxMs, encAvgMs, encMaxMs, sendMaxMs, creditWaitMaxMs, hostGapMaxMs, ackRttMs, brMbps]
        return values.allSatisfy { $0.isFinite && $0 >= 0 }
            && (dispHz.map { $0.isFinite && $0 >= 0 } ?? true)
            && (vsyncAdjUs.map { (-1000...1000).contains($0) } ?? true)
            && (nvencErr.map(Self.isValidNvencErrCode) ?? true)
    }
}

enum DisplayProfileControl: Equatable, Sendable {
    case profile(width: UInt16, height: UInt16, refreshHz: UInt16, flags: UInt16)
    case accepted

    private static let magic = Data([0x38, 0x52, 0x44, 0x50, 1]) // 8RDP v1

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() throws -> Data {
        var out = Self.magic
        switch self {
        case .profile(let width, let height, let refreshHz, let flags):
            guard (320...8192).contains(width), (240...8192).contains(height), (24...240).contains(refreshHz) else {
                throw RemoteError.invalid("Invalid viewer display profile.")
            }
            out.append(1)
            out.append(contentsOf: [UInt8(width >> 8), UInt8(width & 0xff)])
            out.append(contentsOf: [UInt8(height >> 8), UInt8(height & 0xff)])
            out.append(contentsOf: [UInt8(refreshHz >> 8), UInt8(refreshHz & 0xff)])
            out.append(contentsOf: [UInt8(flags >> 8), UInt8(flags & 0xff)])
            return out
        case .accepted:
            out.append(2)
            return out
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count >= 6, matches(data) else {
            throw RemoteError.invalid("Invalid display profile message.")
        }
        let cmd = data[data.index(data.startIndex, offsetBy: 5)]
        switch cmd {
        case 1:
            guard data.count == 14 else { throw RemoteError.invalid("Invalid display profile payload size.") }
            let bytes = [UInt8](data)
            let w = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
            let h = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
            let hz = (UInt16(bytes[10]) << 8) | UInt16(bytes[11])
            let flags = (UInt16(bytes[12]) << 8) | UInt16(bytes[13])
            guard (320...8192).contains(w), (240...8192).contains(h), (24...240).contains(hz) else {
                throw RemoteError.invalid("Out-of-range display profile values.")
            }
            return .profile(width: w, height: h, refreshHz: hz, flags: flags)
        case 2:
            guard data.count == 6 else { throw RemoteError.invalid("Invalid display profile ack size.") }
            return .accepted
        default:
            throw RemoteError.invalid("Unknown display profile command.")
        }
    }
}

enum HostTelemetryControl: Equatable, Sendable {
    case request
    case sample(HostTelemetrySample)

    static let maximumBytes = 1024
    private static let magic = Data([0x38, 0x52, 0x54, 0x4d, 1]) // 8RTM v1

    static func matches(_ data: Data) -> Bool { data.starts(with: magic) }

    func encode() throws -> Data {
        var out = Self.magic
        switch self {
        case .request:
            out.append(1)
            return out
        case .sample(let sample):
            guard sample.v == 1, sample.out >= 0, sample.isFiniteAndNonNegative else {
                throw RemoteError.invalid("Invalid host telemetry sample.")
            }
            out.append(2)
            let body = try JSONEncoder().encode(sample)
            guard 6 + body.count <= Self.maximumBytes else {
                throw RemoteError.invalid("Host telemetry sample too large.")
            }
            out.append(body)
            return out
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count >= 6, data.count <= maximumBytes, matches(data) else {
            throw RemoteError.invalid("Invalid host telemetry message.")
        }
        let cmd = data[data.index(data.startIndex, offsetBy: 5)]
        switch cmd {
        case 1:
            guard data.count == 6 else { throw RemoteError.invalid("Invalid host telemetry request.") }
            return .request
        case 2:
            guard data.count >= 7 else { throw RemoteError.invalid("Invalid host telemetry sample.") }
            let sample = try JSONDecoder().decode(HostTelemetrySample.self, from: Data(data.dropFirst(6)))
            guard sample.v == 1, sample.out >= 0, sample.isFiniteAndNonNegative else {
                throw RemoteError.invalid("Invalid host telemetry payload.")
            }
            return .sample(sample)
        default:
            throw RemoteError.invalid("Unknown host telemetry command.")
        }
    }
}

/// Bounded ring of recent plaintext `8RDG v2` shards matching `windows-host/udp_rtx_cache.go`.
final class UDPRTXCache: @unchecked Sendable {
    static let maxFrames = 16
    /// As long as a picture may stay unanswered.
    static let maxAgeNs: UInt64 = 400_000_000
    static let maxBytes = 4 * 1024 * 1024
    static let maxPerShard: UInt8 = 4
    static let maxIndicesPerNACK = UDPMediaCodec.maxNACKIndices

    struct ShardSpec: Equatable, Sendable {
        let index: UInt16
        let data: Data
    }

    private final class Entry {
        let frameID: UInt64
        let gopID: UInt32
        let dataCount: UInt16
        let parityCount: UInt8
        let flags: UInt8
        let totalBytes: UInt32
        let createdAtNs: UInt64
        let shards: [Data]
        var rtxCounts: [UInt8]
        let byteSize: Int

        init(frameID: UInt64, gopID: UInt32, dataCount: UInt16, parityCount: UInt8,
             flags: UInt8, totalBytes: UInt32, createdAtNs: UInt64, shards: [Data], byteSize: Int) {
            self.frameID = frameID
            self.gopID = gopID
            self.dataCount = dataCount
            self.parityCount = parityCount
            self.flags = flags
            self.totalBytes = totalBytes
            self.createdAtNs = createdAtNs
            self.shards = shards
            self.rtxCounts = [UInt8](repeating: 0, count: shards.count)
            self.byteSize = byteSize
        }
    }

    private let lock = NSLock()
    private var frames: [Entry] = []
    private var byID: [UInt64: Entry] = [:]
    private var totalStoredBytes = 0

    init() {
        frames.reserveCapacity(Self.maxFrames)
        byID.reserveCapacity(Self.maxFrames)
    }

    private func removeAtLocked(_ index: Int) {
        let entry = frames.remove(at: index)
        byID.removeValue(forKey: entry.frameID)
        totalStoredBytes = max(0, totalStoredBytes - entry.byteSize)
    }

    private func evictExpiredLocked(nowNs: UInt64) {
        var i = 0
        while i < frames.count {
            let created = frames[i].createdAtNs
            if nowNs >= created && nowNs - created > Self.maxAgeNs {
                removeAtLocked(i)
                continue
            }
            i += 1
        }
    }

    func put(
        frameID: UInt64,
        gopID: UInt32,
        dataCount: UInt16,
        parityCount: UInt8,
        flags: UInt8,
        totalBytes: UInt32,
        shards: [Data],
        nowNs: UInt64
    ) {
        guard frameID > 0, !shards.isEmpty else { return }
        var byteSize = 0
        let copied = shards.map { shard -> Data in
            byteSize += shard.count
            return Data(shard)
        }
        guard byteSize <= Self.maxBytes else { return }

        lock.lock()
        defer { lock.unlock() }
        evictExpiredLocked(nowNs: nowNs)
        if byID[frameID] != nil, let idx = frames.firstIndex(where: { $0.frameID == frameID }) {
            removeAtLocked(idx)
        }
        while frames.count >= Self.maxFrames || (!frames.isEmpty && totalStoredBytes + byteSize > Self.maxBytes) {
            removeAtLocked(0)
        }
        let entry = Entry(
            frameID: frameID, gopID: gopID, dataCount: dataCount, parityCount: parityCount,
            flags: flags, totalBytes: totalBytes, createdAtNs: nowNs, shards: copied, byteSize: byteSize
        )
        frames.append(entry)
        byID[frameID] = entry
        totalStoredBytes += byteSize
    }

    func pruneOldGOP(currentGopID: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        var i = 0
        while i < frames.count {
            if frames[i].gopID < currentGopID {
                removeAtLocked(i)
                continue
            }
            i += 1
        }
    }

    func takeForNACK(
        frameID: UInt64,
        currentGopID: UInt32,
        indices: [UInt16],
        nowNs: UInt64,
        maxBudgetBytes: Int
    ) -> (shards: [ShardSpec], flags: UInt8, dataCount: UInt16, parityCount: UInt8, totalBytes: UInt32)? {
        guard frameID > 0, !indices.isEmpty, maxBudgetBytes > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        evictExpiredLocked(nowNs: nowNs)
        guard let entry = byID[frameID], entry.gopID >= currentGopID else { return nil }
        if nowNs >= entry.createdAtNs && nowNs - entry.createdAtNs > Self.maxAgeNs {
            return nil
        }

        let limit = min(indices.count, Self.maxIndicesPerNACK)
        var seen = [Bool](repeating: false, count: entry.shards.count)
        var used = 0
        var out: [ShardSpec] = []
        out.reserveCapacity(limit)
        for i in 0..<limit {
            let idx = Int(indices[i])
            guard idx < seen.count, !seen[idx] else { continue }
            seen[idx] = true
            guard entry.rtxCounts[idx] < Self.maxPerShard else { continue }
            let part = entry.shards[idx]
            if used + part.count > maxBudgetBytes { break }
            entry.rtxCounts[idx] += 1
            used += part.count
            out.append(ShardSpec(index: UInt16(idx), data: Data(part)))
        }
        guard !out.isEmpty else { return nil }
        return (out, entry.flags, entry.dataCount, entry.parityCount, entry.totalBytes)
    }

    func countAndBytes() -> (Int, Int) {
        lock.lock()
        defer { lock.unlock() }
        return (frames.count, totalStoredBytes)
    }
}

/// Sender-side VSync phase-locked loop matching `windows-host/vsync_pll.go`.
final class VSyncPLL: @unchecked Sendable {
    static let minPeriodUs: UInt32 = 3000
    static let maxPeriodUs: UInt32 = 50000
    static let minLeadUs: UInt32 = 2500
    static let maxLeadUs: UInt32 = 4500
    static let staleAfterNs: UInt64 = 1_500_000_000

    private let lock = NSLock()
    private let targetFPS: Int
    private let enabled: Bool
    private let maxStepUs: Double
    private var hasSample = false
    private var lastSampleNs: UInt64 = 0
    private var periodUs: UInt32 = 0
    private var targetLead: UInt32 = 0
    private var emaErrUs = 0.0
    private var freqDriftUs = 0.0
    private var currentAdjUs: Int32 = 0
    private var locked = false

    static func targetLeadUs(periodUs: UInt32) -> UInt32 {
        let lead = (periodUs * 25) / 100
        return min(maxLeadUs, max(minLeadUs, lead))
    }

    static func wrappedPhaseErrorUs(arrivalToVsyncUs: UInt32, targetLeadUs: UInt32, periodUs: UInt32) -> Int64 {
        var err = Int64(arrivalToVsyncUs) - Int64(targetLeadUs)
        let half = Int64(periodUs) / 2
        if err > half {
            err -= Int64(periodUs)
        } else if err < -half {
            err += Int64(periodUs)
        }
        return err
    }

    static func isPeriodCompatible(targetFPS: Int, periodUs: UInt32) -> Bool {
        guard targetFPS > 0, periodUs >= minPeriodUs, periodUs <= maxPeriodUs else { return false }
        let streamPeriodUs = 1_000_000.0 / Double(targetFPS)
        let panel = Double(periodUs)
        let ratio = streamPeriodUs >= panel ? (streamPeriodUs / panel) : (panel / streamPeriodUs)
        let nearest = ratio.rounded()
        guard nearest >= 1, nearest <= 4 else { return false }
        return abs(ratio - nearest) / nearest <= 0.10
    }

    init(targetFPS: Int, enabled: Bool = true) {
        let fps = targetFPS > 0 ? targetFPS : 60
        self.targetFPS = fps
        self.enabled = enabled
        self.maxStepUs = fps > 60 ? 200.0 : 350.0
    }

    @discardableResult
    func observe(arrivalToVsyncUs: UInt32, periodUs: UInt32, nowNs: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, periodUs >= Self.minPeriodUs, periodUs <= Self.maxPeriodUs,
              arrivalToVsyncUs < periodUs,
              Self.isPeriodCompatible(targetFPS: targetFPS, periodUs: periodUs) else {
            return false
        }
        let lead = Self.targetLeadUs(periodUs: periodUs)
        let err = Double(Self.wrappedPhaseErrorUs(arrivalToVsyncUs: arrivalToVsyncUs, targetLeadUs: lead, periodUs: periodUs))
        if !hasSample || nowNs < lastSampleNs || nowNs - lastSampleNs > Self.staleAfterNs {
            emaErrUs = err
            freqDriftUs = 0
        } else {
            emaErrUs = 0.25 * err + 0.75 * emaErrUs
            freqDriftUs = min(120.0, max(-120.0, freqDriftUs + 0.008 * err))
        }
        let prop = abs(emaErrUs) >= 400.0 ? (0.12 * emaErrUs) : 0.0
        let adj = min(maxStepUs, max(-maxStepUs, prop + freqDriftUs))
        self.periodUs = periodUs
        targetLead = lead
        currentAdjUs = Int32(adj.rounded())
        locked = abs(emaErrUs) <= 1500.0
        lastSampleNs = nowNs
        hasSample = true
        return true
    }

    func adjustment(nowNs: UInt64) -> (adjNs: Int64, adjUs: Int32, locked: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, hasSample, nowNs >= lastSampleNs, nowNs - lastSampleNs <= Self.staleAfterNs else {
            return (0, 0, false)
        }
        return (Int64(currentAdjUs) * 1_000, currentAdjUs, locked)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        hasSample = false
        lastSampleNs = 0
        periodUs = 0
        targetLead = 0
        emaErrUs = 0
        freqDriftUs = 0
        currentAdjUs = 0
        locked = false
    }
}

/// Deterministic capture admission gate for high-refresh macOS displays (e.g., 120 Hz ProMotion -> 60 fps).
/// Re-centers the phase anchor after any slot slip to avoid boundary oscillation.
struct MacCapturePhaseGate {
    let targetFPS: Int
    let displayRefreshHz: Double
    let vblankLocked: Bool
    var active = false
    private(set) var phaseOffsetNs: Int64 = 0
    private var nextTargetNs: UInt64 = 0
    private var lastAdmittedNs: UInt64 = 0

    init(targetFPS: Int, displayRefreshHz: Double) {
        self.targetFPS = max(1, targetFPS)
        self.displayRefreshHz = displayRefreshHz.isFinite && displayRefreshHz > 0 ? displayRefreshHz : 0
        self.vblankLocked = self.displayRefreshHz <= 0 || self.displayRefreshHz < Double(self.targetFPS) * 1.8
    }

    mutating func setPhaseOffset(ns: Int64) {
        guard !vblankLocked else {
            phaseOffsetNs = 0
            return
        }
        phaseOffsetNs = min(500_000, max(-500_000, ns))
    }

    mutating func reset() {
        nextTargetNs = 0
        lastAdmittedNs = 0
        phaseOffsetNs = 0
    }

    mutating func shouldAdmit(capturedAtNs now: UInt64) -> Bool {
        if vblankLocked || !active { return true }
        let basePeriodNs = 1_000_000_000 / UInt64(targetFPS)
        let slotNs = UInt64(max(1_000_000.0, (1_000_000_000.0 / displayRefreshHz).rounded()))
        let halfSlotMargin = slotNs / 2
        let step = UInt64(max(Int64(slotNs), Int64(basePeriodNs) + phaseOffsetNs))

        if nextTargetNs == 0 || (now >= lastAdmittedNs && now - lastAdmittedNs > basePeriodNs + halfSlotMargin) {
            lastAdmittedNs = now
            nextTargetNs = now &+ step
            return true
        }
        if now < lastAdmittedNs || now - lastAdmittedNs < (slotNs * 3) / 4 {
            return false
        }
        guard now &+ halfSlotMargin >= nextTargetNs else {
            return false
        }
        let delta = now - lastAdmittedNs
        let lowerBound = basePeriodNs > halfSlotMargin ? basePeriodNs - halfSlotMargin : 0
        if delta < lowerBound || delta > basePeriodNs + halfSlotMargin {
            nextTargetNs = now &+ step
        } else {
            let advanced = nextTargetNs &+ step
            if now > advanced &+ halfSlotMargin {
                nextTargetNs = now &+ step
            } else {
                nextTargetNs = advanced
            }
        }
        lastAdmittedNs = now
        return true
    }
}

enum UDPPeerAddress: Equatable, Sendable {
    case ipv4([UInt8])
    case ipv6([UInt8], scopeID: UInt32)

    static func from(_ endpoint: NWEndpoint) -> Self? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address):
            let bytes = Array(address.rawValue)
            return bytes.count == 4 ? .ipv4(bytes) : nil
        case .ipv6(let address):
            let bytes = Array(address.rawValue)
            guard bytes.count == 16 else { return nil }
            if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                return .ipv4(Array(bytes[12..<16]))
            }
            return .ipv6(bytes, scopeID: UInt32(address.interface?.index ?? 0))
        default:
            return nil
        }
    }

    func matches(_ storage: sockaddr_storage) -> Bool {
        switch self {
        case .ipv4(let expected):
            guard storage.ss_family == sa_family_t(AF_INET) else { return false }
            return withUnsafePointer(to: storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    withUnsafeBytes(of: sin.pointee.sin_addr) { raw in
                        raw.count == 4 && raw[0] == expected[0] && raw[1] == expected[1]
                            && raw[2] == expected[2] && raw[3] == expected[3]
                    }
                }
            }
        case .ipv6(let expected, _):
            guard storage.ss_family == sa_family_t(AF_INET6) else { return false }
            return withUnsafePointer(to: storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    withUnsafeBytes(of: sin6.pointee.sin6_addr) { raw in
                        raw.count == 16 && raw.elementsEqual(expected)
                    }
                }
            }
        }
    }
}

/// BSD UDP Transport v2 host sender (`8RDG v2` RS-FEC + NACK/RTX + Pure-UDP IDR + VSync/ACK/Input receive).
/// Lock order: never hold `stateLock` and `sealerLock` together; `fdLock` guards single syscalls and close only.
final class UDPMediaHostSender: @unchecked Sendable {
    enum SendResult: Equatable, Sendable {
        case sent(datagrams: Int, bytes: Int)
        case tooLarge
        case failed
    }

    static let elevatedLossWindowNs: UInt64 = 5_000_000_000

    let localPort: UInt16
    private let expectedPeer: UDPPeerAddress
    private let sessionID: Data
    private let onConfirmed: (UInt16) -> Void
    private let readQueue = DispatchQueue(label: "8Remote.udp-host-read", qos: .userInteractive)
    private let rtxCache = UDPRTXCache()

    private final class SocketFD: @unchecked Sendable {
        let lock = NSLock()
        var raw: Int32
        var connected = false
        init(_ raw: Int32) { self.raw = raw }
    }

    private let stateLock = NSLock()
    private let sealerLock = NSLock()
    private let socketFD: SocketFD

    private var readSource: DispatchSourceRead?
    private var sealer: UDPMediaCodec.Sealer
    private var opener: UDPMediaCodec.Opener // readQueue only

    private var peerStorage: sockaddr_storage?
    private var peerStorageLen: socklen_t = 0
    private var confirmed = false
    private var closed = false
    private var addParity = true
    private var paceBatches = true
    private var v2Caps: UInt16 = 0
    private var currentGopID: UInt32 = 0
    private var lastLossAtNs: UInt64 = 0
    private var rtxWindowStartNs: UInt64 = 0
    private var rtxWindowBytes = 0
    private var rtxBitrateBps = 16_000_000

    private var framesSent: UInt64 = 0
    private var datagramsSent: UInt64 = 0
    private var bytesSent: UInt64 = 0
    private var rejectedProbes: UInt64 = 0
    private var rtxSent: UInt32 = 0
    private var nackRecv: UInt32 = 0

    private var onDecodedAck: ((UInt64) -> Void)?
    private var onVSync: ((UInt32, UInt32) -> Void)?
    private var onInput: ((Data, InputMessage) -> Void)?
    private var lastMoveSeq: UInt64 = 0 // readQueue only

    init(
        secret: Data,
        sessionID: Data,
        expectedPeer: UDPPeerAddress,
        preferredPort: UInt16 = 0,
        onConfirmed: @escaping (UInt16) -> Void
    ) throws {
        guard sessionID.count == 16 else { throw UDPMediaCodec.Failure.invalid }
        self.expectedPeer = expectedPeer
        self.sessionID = Data(sessionID)
        self.onConfirmed = onConfirmed
        self.sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .hostToViewer)
        self.opener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .viewerToHost, permitsParity: false)

        let family: Int32
        switch expectedPeer {
        case .ipv4: family = AF_INET
        case .ipv6: family = AF_INET6
        }
        let sock = Darwin.socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { throw RemoteError.invalid("udp socket unavailable") }

        let flags = Darwin.fcntl(sock, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(sock)
            throw RemoteError.invalid("udp socket config failed")
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if family == AF_INET6 {
            _ = Darwin.setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var sendBuf: Int32 = 1_048_576
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sendBuf, socklen_t(MemoryLayout<Int32>.size))
        var recvBuf: Int32 = 131_072
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &recvBuf, socklen_t(MemoryLayout<Int32>.size))

        let boundPort: UInt16
        if preferredPort > 0, let p = Self.bindSocket(sock, family: family, port: preferredPort) {
            boundPort = p
        } else if let p = Self.bindSocket(sock, family: family, port: 0) {
            boundPort = p
        } else {
            Darwin.close(sock)
            throw RemoteError.invalid("udp bind failed")
        }
        let socketFD = SocketFD(sock)
        self.socketFD = socketFD
        self.localPort = boundPort

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: readQueue)
        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        source.setCancelHandler {
            socketFD.lock.lock()
            let rawFd = socketFD.raw
            socketFD.raw = -1
            socketFD.lock.unlock()
            if rawFd >= 0 { Darwin.close(rawFd) }
        }
        self.readSource = source
        source.resume()
    }

    deinit {
        close()
    }

    private static func bindSocket(_ sock: Int32, family: Int32, port: UInt16) -> UInt16? {
        let rc: Int32
        if family == AF_INET {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else { return nil }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            var out = sockaddr_in()
            let g = withUnsafeMutablePointer(to: &out) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(sock, $0, &len)
                }
            }
            guard g == 0 else { return nil }
            let resolved = UInt16(bigEndian: out.sin_port)
            return resolved > 0 ? resolved : nil
        } else {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard rc == 0 else { return nil }
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            var out = sockaddr_in6()
            let g = withUnsafeMutablePointer(to: &out) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(sock, $0, &len)
                }
            }
            guard g == 0 else { return nil }
            let resolved = UInt16(bigEndian: out.sin6_port)
            return resolved > 0 ? resolved : nil
        }
    }

    private static func peerPort(from storage: sockaddr_storage) -> UInt16 {
        if storage.ss_family == sa_family_t(AF_INET) {
            return withUnsafePointer(to: storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
        }
        if storage.ss_family == sa_family_t(AF_INET6) {
            return withUnsafePointer(to: storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
            }
        }
        return 0
    }

    private static func sleepNanoseconds(_ ns: UInt64) {
        guard ns > 0 else { return }
        var req = timespec(tv_sec: Int(ns / 1_000_000_000), tv_nsec: Int(ns % 1_000_000_000))
        var rem = timespec()
        while Darwin.nanosleep(&req, &rem) != 0 && errno == EINTR {
            req = rem
        }
    }

    /// Sends `count` datagrams in groups that start `gap` apart. What sending a group takes is part of the gap, since over Wi-Fi it can
    /// take longer than the gap itself. A sender that is late goes on without pauses until it has caught up.
    static func inGroups(
        _ count: Int, of size: Int, everyNs gap: UInt64,
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }, sleep: (UInt64) -> Void = sleepNanoseconds,
        send: (Range<Int>) -> Bool
    ) -> Bool {
        let start = now()
        for (number, first) in stride(from: 0, to: count, by: size).enumerated() {
            let due = start + UInt64(number) * gap, at = now()
            if due > at { sleep(due - at) }
            guard send(first..<min(count, first + size)) else { return false }
        }
        return true
    }

    var isConfirmed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return confirmed && !closed
    }

    func setOptions(addParity: Bool, paceBatches: Bool) {
        stateLock.lock()
        self.addParity = addParity
        self.paceBatches = paceBatches
        stateLock.unlock()
    }

    func enableV2(caps: UInt16) {
        stateLock.lock()
        v2Caps = caps & UDPMediaV2Control.capMacHostBase
        stateLock.unlock()
    }

    func setTargetBitrate(_ bps: Int) {
        guard bps > 0 else { return }
        stateLock.lock()
        rtxBitrateBps = bps
        stateLock.unlock()
    }

    func markLossEvent(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        stateLock.lock()
        lastLossAtNs = nowNs
        stateLock.unlock()
    }

    func setHandlers(
        onDecodedAck: ((UInt64) -> Void)?,
        onVSync: ((UInt32, UInt32) -> Void)?,
        onInput: ((Data, InputMessage) -> Void)?
    ) {
        stateLock.lock()
        self.onDecodedAck = onDecodedAck
        self.onVSync = onVSync
        self.onInput = onInput
        stateLock.unlock()
    }

    func setOnInput(_ onInput: ((Data, InputMessage) -> Void)?) {
        stateLock.lock()
        self.onInput = onInput
        stateLock.unlock()
    }

    func sendFrameV2(gopID: UInt32, frameIndex: UInt32, rawPacket: Data, isKeyframe: Bool) -> SendResult {
        guard gopID > 0, (isKeyframe ? frameIndex == 0 : frameIndex != 0),
              !rawPacket.isEmpty, rawPacket.count <= UDPMediaCodec.maximumFrameBytes else {
            return .failed
        }
        let k = (rawPacket.count + UDPMediaCodec.v2PayloadBytes - 1) / UDPMediaCodec.v2PayloadBytes
        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.lock()
        guard !closed, confirmed, let target = peerStorage else {
            stateLock.unlock()
            return .failed
        }
        let targetLen = peerStorageLen
        let addParity = self.addParity
        let paceBatches = self.paceBatches
        let caps = self.v2Caps
        let elevated = lastLossAtNs != 0 && nowNs >= lastLossAtNs && nowNs - lastLossAtNs < Self.elevatedLossWindowNs
        guard rawPacket.count <= UDPMediaCodec.v2LargestPicture(caps: caps) else {
            stateLock.unlock()
            return .tooLarge
        }
        currentGopID = gopID
        stateLock.unlock()

        if isKeyframe {
            rtxCache.pruneOldGOP(currentGopID: gopID)
        }

        var parity = 0
        if addParity && (caps & UDPMediaV2Control.capRSFEC) != 0 {
            parity = UDPMediaCodec.v2ParityCount(dataShards: UDPMediaCodec.V2Blocks.largest(k), isKeyframe: isKeyframe, elevatedLoss: elevated)
        }
        var flags: UInt8 = isKeyframe ? UDPMediaCodec.flagKeyframe : 0
        if parity > 0 { flags |= UDPMediaCodec.flagRSFEC }

        let frameID = UDPMediaCodec.makeFrameID(gopID: gopID, pIndex: frameIndex)
        let prepared: (allShards: [Data], dataCount: UInt16)
        do {
            prepared = try UDPMediaCodec.prepareV2Shards(payload: rawPacket, parityCount: parity)
        } catch {
            return .failed
        }

        if (caps & UDPMediaV2Control.capNACKRTX) != 0 {
            rtxCache.put(
                frameID: frameID, gopID: gopID, dataCount: prepared.dataCount,
                parityCount: UInt8(parity), flags: flags, totalBytes: UInt32(rawPacket.count),
                shards: prepared.allShards, nowNs: nowNs
            )
        }

        let total = prepared.allShards.count
        let (batchSize, gapNs) = UDPMediaCodec.v2MicroPacePlan(totalDatagrams: total)
        let chunkSize = (paceBatches && gapNs > 0 && batchSize > 0) ? batchSize : min(total, 16)
        let totalBytes32 = UInt32(rawPacket.count)
        let parityU8 = UInt8(parity)
        var totalSentBytes = 0
        let sent = Self.inGroups(total, of: chunkSize, everyNs: paceBatches ? gapNs : 0) { group in
            var wires: [Data] = []
            wires.reserveCapacity(group.count)
            do {
                sealerLock.lock()
                defer { sealerLock.unlock() }
                for idx in group {
                    wires.append(try sealer.sealV2PreparedShard(
                        frameID: frameID,
                        index: UInt16(idx),
                        dataCount: prepared.dataCount,
                        parityCount: parityU8,
                        flags: flags,
                        totalBytes: totalBytes32,
                        shard: prepared.allShards[idx]
                    ))
                }
            } catch {
                return false
            }
            guard sendDatagrams(wires, to: target, length: targetLen) else { return false }
            totalSentBytes += wires.reduce(0) { $0 + $1.count }
            return true
        }
        guard sent else { return .failed }

        stateLock.lock()
        framesSent &+= 1
        datagramsSent &+= UInt64(total)
        bytesSent &+= UInt64(totalSentBytes)
        stateLock.unlock()
        return .sent(datagrams: total, bytes: totalSentBytes)
    }

    func sendPFrameV1(gopID: UInt32, pIndex: UInt32, rawPacket: Data) -> SendResult {
        guard gopID > 0, pIndex > 0, !rawPacket.isEmpty, rawPacket.count <= UDPMediaCodec.maximumFrameBytes else {
            return .failed
        }
        stateLock.lock()
        guard !closed, confirmed, let target = peerStorage else {
            stateLock.unlock()
            return .failed
        }
        let targetLen = peerStorageLen
        let addParity = self.addParity
        let paceBatches = self.paceBatches
        stateLock.unlock()

        let wires: [Data]
        do {
            sealerLock.lock()
            defer { sealerLock.unlock() }
            wires = try sealer.seal(frameID: UDPMediaCodec.makeFrameID(gopID: gopID, pIndex: pIndex), payload: rawPacket, addParity: addParity)
        } catch {
            return .failed
        }

        let total = wires.count
        let minBatch = 10
        let targetMaxBatch = 14
        let baseSleeps = 3
        let hardCapSleeps = 5
        var maxSleeps = 0
        var batchSize = total
        if total > minBatch {
            maxSleeps = baseSleeps
            if total > targetMaxBatch * (baseSleeps + 1) {
                maxSleeps = min(hardCapSleeps, max(baseSleeps, (total + targetMaxBatch - 1) / targetMaxBatch - 1))
            }
            batchSize = max(minBatch, (total + maxSleeps) / (maxSleeps + 1))
        }

        var totalSentBytes = 0
        var sleeps = 0
        for (i, wire) in wires.enumerated() {
            if paceBatches && maxSleeps > 0 && i > 0 && i % batchSize == 0 && sleeps < maxSleeps {
                sleeps += 1
                Self.sleepNanoseconds(1_000_000)
            }
            guard sendDatagrams([wire], to: target, length: targetLen) else { return .failed }
            totalSentBytes += wire.count
        }
        stateLock.lock()
        framesSent &+= 1
        datagramsSent &+= UInt64(wires.count)
        bytesSent &+= UInt64(totalSentBytes)
        stateLock.unlock()
        return .sent(datagrams: wires.count, bytes: totalSentBytes)
    }

    /// From here on the socket is this device's, which keeps its port for as long as this sender lives. For an unconnected socket
    /// macOS finds the way again for every datagram: over Wi-Fi one took about 50 us, a picture of 142 up to 26 ms. Now about 10 us.
    private func connectSocket(to device: sockaddr_storage, length: socklen_t) {
        socketFD.lock.lock()
        defer { socketFD.lock.unlock() }
        guard socketFD.raw >= 0 else { return }
        socketFD.connected = withUnsafePointer(to: device) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socketFD.raw, $0, length) }
        } == 0
    }

    private func sendDatagrams(_ wires: [Data], to storage: sockaddr_storage, length: socklen_t) -> Bool {
        Self.send(wires) { wire in
            socketFD.lock.lock()
            defer { socketFD.lock.unlock() }
            guard socketFD.raw >= 0 else { return EBADF }
            let sent = wire.withUnsafeBytes { raw in
                if socketFD.connected { return Darwin.send(socketFD.raw, raw.baseAddress, raw.count, 0) }
                return withUnsafePointer(to: storage) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.sendto(socketFD.raw, raw.baseAddress, raw.count, 0, sa, length)
                    }
                }
            }
            return sent == wire.count ? 0 : sent < 0 ? errno : EMSGSIZE
        }
    }

    /// `transmit` answers 0 or the error. False only when the socket does not work: a full queue in front of the radio
    /// passes, and giving UDP up for it would mean 15 s or more of everything over TCP. It is waited for once, and what
    /// then finds no room is lost like a datagram on the way: the device repairs it or asks for it again. ECONNREFUSED is the
    /// device's answer to an earlier datagram: its port was closed, as when its app has gone. That is not our socket's fault either.
    static func send(_ wires: [Data], _ transmit: (Data) -> Int32) -> Bool {
        var waited = false
        for wire in wires {
            var error = transmit(wire)
            if [ENOBUFS, EAGAIN].contains(error), !waited {
                waited = true
                sleepNanoseconds(200_000)
                error = transmit(wire)
            }
            guard [0, ENOBUFS, EAGAIN, ECONNREFUSED].contains(error) else { return false }
        }
        return true
    }

    func drainV2Stats() -> (rtxSent: UInt32, nackRecv: UInt32) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let out = (rtxSent, nackRecv)
        rtxSent = 0
        nackRecv = 0
        return out
    }

    func stats() -> (frames: UInt64, datagrams: UInt64, bytes: UInt64, rejected: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (framesSent, datagramsSent, bytesSent, rejectedProbes)
    }

    private func remainingRTXBudgetBytesLocked(nowNs: UInt64) -> Int {
        let budget = max(512 * 1024, rtxBitrateBps / 32)
        if rtxWindowStartNs == 0 || nowNs < rtxWindowStartNs || nowNs - rtxWindowStartNs >= 1_000_000_000 {
            rtxWindowStartNs = nowNs
            rtxWindowBytes = 0
        }
        return max(0, budget - rtxWindowBytes)
    }

    private func handleReadable() {
        var buf = [UInt8](repeating: 0, count: UDPMediaCodec.maximumWireBytes + 64)
        for _ in 0..<64 {
            var src = sockaddr_storage()
            var srcLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            socketFD.lock.lock()
            let sock = socketFD.raw
            if sock < 0 {
                socketFD.lock.unlock()
                return
            }
            let count: Int = buf.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &src) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(sock, raw.baseAddress, raw.count, 0, sa, &srcLen)
                    }
                }
            }
            let err = count < 0 ? errno : 0
            socketFD.lock.unlock()
            if count < 0 {
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR { return }
                return
            }
            guard count > 0, count <= UDPMediaCodec.maximumWireBytes, expectedPeer.matches(src) else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                continue
            }
            let wire = Data(buf[0..<count])
            guard let frag = try? opener.open(wire) else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                continue
            }
            handleFragment(frag, from: src, length: srcLen)
        }
    }

    private func handleFragment(_ frag: UDPMediaCodec.Fragment, from src: sockaddr_storage, length srcLen: socklen_t) {
        if frag.frameID == UDPMediaCodec.probeFrameID && frag.count == 1 && frag.payload == sessionID {
            let firstConfirm: Bool
            let port = Self.peerPort(from: src)
            stateLock.lock()
            guard !closed else {
                stateLock.unlock()
                return
            }
            firstConfirm = !confirmed
            confirmed = true
            peerStorage = src
            peerStorageLen = srcLen
            stateLock.unlock()
            if firstConfirm {
                connectSocket(to: src, length: srcLen)
                onConfirmed(port)
            }
            return
        }

        if frag.frameID == UDPMediaCodec.pingFrameID && frag.count == 1 && frag.payload.count == 8 {
            stateLock.lock()
            let ok = confirmed && !closed
            stateLock.unlock()
            guard ok else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                return
            }
            let echo: Data?
            sealerLock.lock()
            echo = try? sealer.seal(frameID: UDPMediaCodec.pingFrameID, payload: frag.payload, addParity: false).first
            sealerLock.unlock()
            if let echo {
                _ = sendDatagrams([echo], to: src, length: srcLen)
            }
            return
        }

        if frag.frameID == UDPMediaCodec.ackFrameID && frag.count == 1 && frag.payload.count == 8 {
            stateLock.lock()
            let ok = confirmed && !closed
            let cb = onDecodedAck
            stateLock.unlock()
            guard ok else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                return
            }
            let ts = frag.payload.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if ts > 0 { cb?(ts) }
            return
        }

        if frag.frameID == UDPMediaCodec.nackFrameID && frag.count == 1 {
            handleNACK(frag.payload, to: src, length: srcLen)
            return
        }

        if frag.frameID == UDPMediaCodec.vsyncFrameID && frag.count == 1 {
            stateLock.lock()
            let ok = confirmed && !closed && (v2Caps & UDPMediaV2Control.capVSyncLock) != 0
            let cb = onVSync
            stateLock.unlock()
            guard ok, let sample = UDPMediaCodec.decodeVSync(frag.payload) else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                return
            }
            cb?(sample.arrivalToVsyncUs, sample.periodUs)
            return
        }

        if frag.frameID == UDPMediaCodec.inputFrameID && frag.count == 1 && frag.payload.count <= 4096 {
            stateLock.lock()
            let ok = confirmed && !closed
            let cb = onInput
            stateLock.unlock()
            guard ok else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                return
            }
            guard let cb,
                  let msg = try? JSONDecoder().decode(InputMessage.self, from: frag.payload),
                  (try? msg.validate()) != nil else {
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                return
            }
            switch msg.kind {
            case "relativeMove", "scroll":
                break
            case "move":
                guard msg.seq > lastMoveSeq else { return }
                lastMoveSeq = msg.seq
            default:
                stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
                return
            }
            cb(frag.payload, msg)
            return
        }

        stateLock.lock(); rejectedProbes &+= 1; stateLock.unlock()
    }

    private func handleNACK(_ payload: Data, to target: sockaddr_storage, length targetLen: socklen_t) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.lock()
        let ok = confirmed && !closed && (v2Caps & UDPMediaV2Control.capNACKRTX) != 0
        let gop = currentGopID
        let remBudget: Int
        if ok {
            lastLossAtNs = nowNs
            nackRecv &+= 1
            remBudget = remainingRTXBudgetBytesLocked(nowNs: nowNs)
        } else {
            rejectedProbes &+= 1
            remBudget = 0
        }
        stateLock.unlock()
        guard ok, remBudget > 0, let decoded = UDPMediaCodec.decodeNACK(payload) else { return }
        guard let take = rtxCache.takeForNACK(
            frameID: decoded.frameID, currentGopID: gop, indices: decoded.missingIndices,
            nowNs: nowNs, maxBudgetBytes: remBudget
        ) else { return }

        var sentBytes = 0
        var sentCount: UInt32 = 0
        for spec in take.shards {
            let wire: Data?
            sealerLock.lock()
            wire = try? sealer.sealV2SingleShard(
                frameID: decoded.frameID, index: spec.index, dataCount: take.dataCount,
                parityCount: take.parityCount, flags: take.flags, totalBytes: take.totalBytes,
                shard: spec.data
            )
            sealerLock.unlock()
            guard let wire, sendDatagrams([wire], to: target, length: targetLen) else { break }
            sentBytes += wire.count
            sentCount &+= 1
        }
        if sentCount > 0 {
            stateLock.lock()
            rtxWindowBytes += sentBytes
            rtxSent &+= sentCount
            datagramsSent &+= UInt64(sentCount)
            bytesSent &+= UInt64(sentBytes)
            stateLock.unlock()
        }
    }

    func close() {
        let source: DispatchSourceRead?
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        closed = true
        confirmed = false
        onDecodedAck = nil
        onVSync = nil
        onInput = nil
        source = readSource
        readSource = nil
        stateLock.unlock()
        source?.cancel()
    }
}

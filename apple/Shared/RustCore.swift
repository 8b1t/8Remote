import Foundation

@_silgen_name("er_guard_new") private func er_guard_new() -> UnsafeMutableRawPointer?
@_silgen_name("er_guard_free") private func er_guard_free(_ handle: UnsafeMutableRawPointer?)
@_silgen_name("er_guard_begin") private func er_guard_begin(_ handle: UnsafeMutableRawPointer?) -> UInt64
@_silgen_name("er_guard_end") private func er_guard_end(_ handle: UnsafeMutableRawPointer?)
@_silgen_name("er_guard_validate_json") private func er_guard_validate_json(_ handle: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Int32
@_silgen_name("er_guard_validate_unordered_json") private func er_guard_validate_unordered_json(_ handle: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Int32
@_silgen_name("er_rs_encode_parity") private func er_rs_encode_parity(
    _ payload: UnsafePointer<UInt8>?,
    _ payloadLen: Int,
    _ shardLen: Int,
    _ parityCount: Int,
    _ parityOut: UnsafeMutablePointer<UInt8>?,
    _ parityOutLen: Int
) -> Int32

enum RustCoreRSFEC {
    static func install() {
        GF256RS.setPayloadParityEncoder(encodeParity)
    }

    static func encodeParity(payload: Data, parityCount: Int, shardLen: Int) -> [Data]? {
        guard !payload.isEmpty, shardLen > 0, parityCount > 0 else { return nil }
        let (outLen, overflow) = parityCount.multipliedReportingOverflow(by: shardLen)
        guard !overflow, outLen > 0 else { return nil }
        var flat = Data(count: outLen)
        let status: Int32 = payload.withUnsafeBytes { src in
            guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return flat.withUnsafeMutableBytes { dst in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return er_rs_encode_parity(srcBase, src.count, shardLen, parityCount, dstBase, dst.count)
            }
        }
        guard status == 0 else { return nil }
        var out: [Data] = []
        out.reserveCapacity(parityCount)
        for r in 0..<parityCount {
            let start = r * shardLen
            out.append(flat.subdata(in: start..<(start + shardLen)))
        }
        return out
    }
}

final class HostInputGuard {
    private let lock = NSLock()
    private let handle = er_guard_new()
    init() { RustCoreRSFEC.install() }
    deinit { er_guard_free(handle) }
    func begin() -> UInt64 { lock.lock(); defer { lock.unlock() }; return er_guard_begin(handle) }
    func end() { lock.lock(); defer { lock.unlock() }; er_guard_end(handle) }
    func validate(_ input: InputMessage) -> Bool {
        guard let data = try? JSONEncoder().encode(input) else { return false }
        return validateJSON(data)
    }
    func validateJSON(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return data.withUnsafeBytes { er_guard_validate_json(handle, $0.bindMemory(to: UInt8.self).baseAddress, data.count) == 0 }
    }
    /// For moves and scrolls that came over UDP: the device counts them apart from TCP input, and some get lost.
    func validateUnorderedJSON(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return data.withUnsafeBytes { er_guard_validate_unordered_json(handle, $0.bindMemory(to: UInt8.self).baseAddress, data.count) == 0 }
    }
}

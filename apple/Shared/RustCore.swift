import Foundation

@_silgen_name("er_guard_new") private func er_guard_new() -> UnsafeMutableRawPointer?
@_silgen_name("er_guard_free") private func er_guard_free(_ handle: UnsafeMutableRawPointer?)
@_silgen_name("er_guard_begin") private func er_guard_begin(_ handle: UnsafeMutableRawPointer?) -> UInt64
@_silgen_name("er_guard_end") private func er_guard_end(_ handle: UnsafeMutableRawPointer?)
@_silgen_name("er_guard_validate_json") private func er_guard_validate_json(_ handle: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Int32

final class HostInputGuard {
    private let lock = NSLock()
    private let handle = er_guard_new()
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
}

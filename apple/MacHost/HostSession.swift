import AppKit
import ApplicationServices
import Darwin
import Foundation
import Network
import OSLog
import ScreenCaptureKit

enum HostLifecycleLog {
    enum Stage: Int {
        case launched = 1, shouldTerminate, beginQuitDrain, windowDisappeared
        case stopSharing, stop, retireListener, listenerCancelled
        case noticeStarted, noticeSent, noticeFinished, closeDelivered
        case deferred, drainFinished, willTerminate, terminateNow
        case bindFailed, closeReceived, listenerReady, testConnectionDropped
        case inputQueueFull, inputReadPaused, remoteInputChanged
        case systemStop
        case terminationSignal, inviteLeftovers
    }

    #if DEBUG
    private static let enabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_HOST_LIFECYCLE"] == "1"
    private static let logger = Logger(subsystem: "com.eightremote.host.lifecycle", category: "quit")
    private static let lock = NSLock()
    private static var remaining = 256
    #endif

    static func record(_ stage: Stage, _ a: @autoclosure () -> Int = 0,
                       _ b: @autoclosure () -> Int = 0, _ c: @autoclosure () -> Int = 0) {
        #if DEBUG
        guard enabled else { return }
        let admitted = lock.withLock {
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        guard admitted else { return }
        let (first, second, third) = (a(), b(), c())
        logger.notice("stage=\(stage.rawValue, privacy: .public) a=\(first, privacy: .public) b=\(second, privacy: .public) c=\(third, privacy: .public)")
        #endif
    }

    static func channelCloseCode(_ reason: String) -> Int {
        switch reason {
        case "Peer disconnected.": return 1
        case "Connection closed.": return 2
        case "Disconnected.": return 3
        case "Receiving failed.": return 4
        case "Sending failed.": return 5
        default: return 99
        }
    }
}

final class HostVideoFeedbackRoute<Target: AnyObject>: @unchecked Sendable {
    enum Destination {
        case main, capture(Target), retired
    }

    private let lock = NSLock()
    private weak var capture: Target?
    private var retired = false

    func install(_ target: Target) {
        lock.lock()
        defer { lock.unlock() }
        guard !retired else { return }
        capture = target
    }

    func detach() {
        lock.lock()
        defer { lock.unlock() }
        retired = true
        capture = nil
    }

    func destination() -> Destination {
        lock.lock()
        defer { lock.unlock() }
        if retired { return .retired }
        if let capture { return .capture(capture) }
        return .main
    }
}

#if DEBUG
// BEGIN HostScrollCommandTraceBuffer
struct HostScrollCommandTraceBuffer: Encodable {
    struct Record: Encodable {
        let seq: UInt64
        let receivedNs: UInt64
        let mainEntryNs: UInt64
        let validatedNs: UInt64
        let dyPixels: Int
        var guardPassedNs: UInt64?
        var postStartNs: UInt64?
        var postEndNs: UInt64?
        var postedPixels: Int?
        var finishedNs: UInt64 = 0
        var disposition = 0
        var cumulativePostedPixels = 0
    }
    static let maximumRecords = 12_000
    private(set) var records: [Record] = []
    private(set) var omitted = 0
    private var cumulativePostedPixels = 0
    enum CodingKeys: String, CodingKey { case records, omitted }

    static func displacement(kind: String, dx: Double?, dy: Double?) -> Int? {
        guard kind == "scroll", (dx ?? 0) == 0, let dy, dy.isFinite,
              dy > 0, dy <= 1000, dy.rounded() == dy else { return nil }
        let pixels = Int(dy)
        return pixels % 3 == 0 ? pixels : nil
    }

    mutating func append(_ value: Record) {
        guard records.count < Self.maximumRecords else { omitted += 1; return }
        var value = value
        if value.disposition == 1, let posted = value.postedPixels, posted > 0 {
            cumulativePostedPixels += posted
        }
        value.cumulativePostedPixels = cumulativePostedPixels
        records.append(value)
    }
}
// END HostScrollCommandTraceBuffer

private final class HostScrollCommandTrace {
    struct MainWork: Encodable {
        // 1: Screen Recording preflight, 2: Accessibility trust, 3: main metrics publication.
        let kind: Int
        let startNs: UInt64
        let endNs: UInt64
    }
    struct Report: Encodable {
        let version = 1
        let runID: UInt64
        let startUptimeNs: UInt64
        let endUptimeNs: UInt64
        let records: [HostScrollCommandTraceBuffer.Record]
        let omitted: Int
        let mainWork: [MainWork]?
        let mainWorkOmitted: Int?
    }
    private static let writer = DispatchQueue(label: "8Remote.scroll-command-trace", qos: .utility)
    private static let ownershipLock = NSLock()
    private static var newest: UUID?
    private let generation = UUID()
    let runID: UInt64
    private let start = DispatchTime.now().uptimeNanoseconds
    var buffer = HostScrollCommandTraceBuffer() // main actor only
    private var mainWork: [MainWork] = [] // main actor only
    private var mainWorkOmitted = 0

    func recordMainWork(kind: Int, startNs: UInt64) {
        let endNs = DispatchTime.now().uptimeNanoseconds
        guard mainWork.count < 1024 else { mainWorkOmitted += 1; return }
        mainWork.append(MainWork(kind: kind, startNs: startNs, endNs: endNs))
    }

    init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1",
              environment["EIGHTREMOTE_HOST_DIAGNOSTICS"] == "1",
              let pidText = environment["EIGHTREMOTE_SCROLL_BENCHMARK_PID"],
              let pid = Int32(pidText), pid > 0,
              let runText = environment["EIGHTREMOTE_SCROLL_COMMAND_RUN"],
              let run = UInt64(runText), (1...65535).contains(run), String(run) == runText else { return nil }
        runID = run
        Self.ownershipLock.lock()
        Self.newest = generation
        Self.ownershipLock.unlock()
    }

    func finish() {
        let report = Report(runID: runID, startUptimeNs: start, endUptimeNs: DispatchTime.now().uptimeNanoseconds,
                            records: buffer.records, omitted: buffer.omitted,
                            mainWork: mainWork.isEmpty ? nil : mainWork,
                            mainWorkOmitted: mainWorkOmitted == 0 ? nil : mainWorkOmitted)
        let generation = generation
        Self.writer.async {
            Self.ownershipLock.lock()
            let current = Self.newest == generation
            Self.ownershipLock.unlock()
            guard current else { return }
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("host-scroll-command-trace.json"), options: .atomic)
            } catch { /* Optional metadata diagnostics do not affect input. */ }
        }
    }
}
#endif

// BEGIN HostInputDelivery
final class HostInputDelivery: @unchecked Sendable {
    struct Ticket {
        fileprivate let routeID: UUID
        fileprivate let controlEpoch: UInt64
    }

    enum Admission {
        case accepted(Ticket), overflow, retired
    }

    private let lock = NSLock()
    private let routeID = UUID()
    private var pending = 0
    private var controlEpoch: UInt64 = 0
    private let limit = 16
    private let resumeWatermark = 8
    private var resumeRead: ((Bool) -> Void)?
    private var readPaused = false
    private var retired = false
    private var overflowed = false

    func admit() -> Admission {
        lock.withLock {
            guard !retired else { return .retired }
            guard pending < limit else {
                retired = true
                overflowed = true
                return .overflow
            }
            pending += 1
            return .accepted(Ticket(routeID: routeID, controlEpoch: controlEpoch))
        }
    }

    /// Called on the channel queue after admission. No receive is paused below the cap.
    func pauseIfFull(_ resume: @escaping (Bool) -> Void) -> Bool {
        var rejected: ((Bool) -> Void)?
        var rejectNew = false
        let paused = lock.withLock {
            guard !retired else { rejectNew = true; return true }
            guard pending >= limit else { return false }
            guard !readPaused, resumeRead == nil else {
                retired = true
                rejected = resumeRead
                resumeRead = nil
                rejectNew = true
                return true
            }
            readPaused = true
            resumeRead = resume
            return true
        }
        rejected?(false)
        if rejectNew { resume(false) }
        return paused
    }

    func complete() {
        var resume: ((Bool) -> Void)?
        var success = true
        lock.withLock {
            guard pending > 0 else {
                retired = true
                success = false
                resume = resumeRead
                resumeRead = nil
                return
            }
            pending -= 1
            if pending <= resumeWatermark || retired {
                resume = resumeRead
                resumeRead = nil
                success = !retired
            }
        }
        resume?(success)
    }

    /// The channel calls this on its serial queue just before starting another read.
    func resumeReading() -> Bool {
        lock.withLock {
            guard !retired, readPaused else { return false }
            readPaused = false
            return true
        }
    }

    func controlChanged() {
        var resume: ((Bool) -> Void)?
        lock.withLock {
            guard controlEpoch < UInt64.max else {
                retired = true
                resume = resumeRead
                resumeRead = nil
                return
            }
            controlEpoch += 1
            // Buffered pre-toggle input must not acquire a fresh epoch after a pause.
            if readPaused {
                retired = true
                resume = resumeRead
                resumeRead = nil
            }
        }
        resume?(false)
    }

    func isActive() -> Bool {
        lock.withLock { !retired }
    }

    func permitsPosting(_ ticket: Ticket) -> Bool {
        lock.withLock { !retired && ticket.routeID == routeID && ticket.controlEpoch == controlEpoch }
    }

    func retire() {
        let resume = lock.withLock {
            retired = true
            let resume = resumeRead
            resumeRead = nil
            return resume
        }
        resume?(false)
    }

    func didOverflow() -> Bool {
        lock.withLock { overflowed }
    }
}
// END HostInputDelivery

// BEGIN HostLocalRouteBinding
enum HostLocalRouteBinding {
    static let maximumCandidates = 4

    struct Endpoint: Hashable {
        let address: String
        let interfaceName: String
    }

    enum Selection: Equatable {
        case disabled, invalid, endpoint(Endpoint)
    }

    static func select(_ override: String?, reusable: Bool, relay: Bool,
                       interfaces: [(name: String, address: String, flags: UInt32)]) -> Selection {
        guard let override else { return .disabled }
        guard reusable, !relay, let address = LocalRouteAddress.normalized(override) else { return .invalid }
        return candidates(interfaces: interfaces).first(where: { $0.address == address })
            .map(Selection.endpoint) ?? .invalid
    }

    static func candidates(interfaces: [(name: String, address: String, flags: UInt32)]) -> [Endpoint] {
        var interfaceNames: [String: Set<String>] = [:]
        for interface in interfaces {
            guard isPhysicalInterface(interface.name, flags: interface.flags),
                  let address = LocalRouteAddress.normalized(interface.address) else { continue }
            interfaceNames[address, default: []].insert(interface.name)
        }
        return interfaceNames.compactMap { address, names -> Endpoint? in
            guard names.count == 1, let name = names.first else { return nil }
            return Endpoint(address: address, interfaceName: name)
        }.sorted {
            let leftIPv6 = $0.address.contains(":")
            let rightIPv6 = $1.address.contains(":")
            return leftIPv6 == rightIPv6 ? $0.address < $1.address : leftIPv6
        }
    }

    static func boundedCandidates(enabled: Bool,
                                  interfaces: [(name: String, address: String, flags: UInt32)]) -> [Endpoint] {
        guard enabled else { return [] }
        return Array(candidates(interfaces: interfaces).prefix(maximumCandidates))
    }

    static func shouldFallbackToEphemeral(error: NWError, alreadyEphemeral: Bool) -> Bool {
        !alreadyEphemeral && error == .posix(.EADDRINUSE)
    }

    static func preferredPort(address: String, servicePort: UInt16) -> NWEndpoint.Port {
        // Swift's Hasher changes across launches. A stable address-derived port
        // keeps a previously authenticated LAN hint valid across a Host restart.
        let hash = address.utf8.reduce(UInt32(2_166_136_261) ^ UInt32(servicePort)) {
            ($0 ^ UInt32($1)) &* 16_777_619
        }
        let first: UInt32 = 49_152
        let count: UInt32 = 16_384
        let offset = hash % count
        let selected = first + offset
        let port = selected == UInt32(servicePort) ? first + (offset + 1) % count : selected
        return NWEndpoint.Port(rawValue: UInt16(port))!
    }

    static func configure(parameters: NWParameters, endpoint: Endpoint, interface: NWInterface,
                          port: NWEndpoint.Port = .any) {
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(endpoint.address), port: port)
        parameters.requiredInterface = interface
        // A prior viewer connection can still be in TCP TIME_WAIT after Stop
        // Sharing. Permit rebinding the exact private listener in that case.
        parameters.allowLocalEndpointReuse = port != .any
    }

    static func localAddresses() -> [(name: String, address: String, flags: UInt32)] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }
        var entries: [(String, String, UInt32)] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            let interface = entry.pointee
            current = interface.ifa_next
            guard let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            entries.append((String(cString: interface.ifa_name), String(cString: buffer), interface.ifa_flags))
        }
        return entries
    }

    private static func isPhysicalInterface(_ name: String, flags: UInt32) -> Bool {
        let suffix = name.utf8.dropFirst(2)
        return name.hasPrefix("en") && !suffix.isEmpty && suffix.allSatisfy { (48...57).contains($0) }
            && flags & UInt32(IFF_UP) != 0 && flags & UInt32(IFF_RUNNING) != 0
            && flags & UInt32(IFF_LOOPBACK) == 0
    }

}
// END HostLocalRouteBinding

// BEGIN HostLANInterfaceLookup
/// Resolves a public NWInterface identity without sending traffic or blocking the main actor.
final class HostLANInterfaceLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "8Remote.lan-interface-lookup")
    private let monitors = [NWPathMonitor(requiredInterfaceType: .wifi),
                            NWPathMonitor(requiredInterfaceType: .wiredEthernet)]
    private let interfaceName: String
    private let interfaceIndex: Int
    private var completion: CheckedContinuation<NWInterface?, Never>?

    private init(name: String, index: Int, completion: CheckedContinuation<NWInterface?, Never>) {
        interfaceName = name
        interfaceIndex = index
        self.completion = completion
    }

    static func resolve(name: String) async -> NWInterface? {
        let index = Int(if_nametoindex(name))
        guard index != 0 else { return nil }
        return await withCheckedContinuation { continuation in
            let lookup = HostLANInterfaceLookup(name: name, index: index, completion: continuation)
            lookup.start()
        }
    }

    private func start() {
        queue.async {
            for monitor in self.monitors {
                monitor.pathUpdateHandler = { [weak self] path in
                    guard let self, let interface = path.availableInterfaces.first(where: {
                        $0.name == self.interfaceName && $0.index == self.interfaceIndex
                            && ($0.type == .wifi || $0.type == .wiredEthernet)
                    }) else { return }
                    self.finish(interface)
                }
                monitor.start(queue: self.queue)
            }
            self.queue.asyncAfter(deadline: .now() + .seconds(1)) { self.finish(nil) }
        }
    }

    private func finish(_ interface: NWInterface?) {
        guard let completion else { return }
        self.completion = nil
        for monitor in monitors {
            monitor.pathUpdateHandler = nil
            monitor.cancel()
        }
        completion.resume(returning: interface)
    }
}

// END HostLANInterfaceLookup

// BEGIN HostPeerAddressPolicy
/// A Viewer may connect directly only from a private source: loopback, RFC 1918,
/// 100.64.0.0/10 (the range Tailscale assigns), link-local, or IPv6 unique-local,
/// also when written as an IPv4-mapped IPv6 address. One-shot sharing listens on
/// every interface, so this refuses any other source before the handshake reads a
/// byte. Relay connections are outbound and never pass here.
enum HostPeerAddressPolicy {
    static func allows(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return allowsIPv4(Array(address.rawValue))
        case .ipv6(let address): return allowsIPv6(Array(address.rawValue))
        default: return false
        }
    }

    static func allowsIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        switch bytes[0] {
        case 10, 127: return true
        case 100: return (64...127).contains(bytes[1])
        case 169: return bytes[1] == 254
        case 172: return (16...31).contains(bytes[1])
        case 192: return bytes[1] == 168
        default: return false
        }
    }

    static func allowsIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0] & 0xfe == 0xfc { return true }                      // fc00::/7 unique local
        if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { return true }    // fe80::/10 link-local
        guard bytes[0..<10].allSatisfy({ $0 == 0 }) else { return false }
        if bytes[10] == 0xff, bytes[11] == 0xff {                       // ::ffff:a.b.c.d
            return allowsIPv4(Array(bytes[12..<16]))
        }
        return bytes[10..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 // ::1
    }
    /// A numeric address of this Mac. One-shot sharing advertises one and starts only if
    /// it is private: on a network whose addresses are not private, Viewers would come
    /// from such addresses and be refused. A Viewer routed from a private network to
    /// such a Mac is turned away too; reusable sharing or a relay serves it.
    static func allows(literal: String) -> Bool {
        if let address = IPv4Address(literal) { return allowsIPv4(Array(address.rawValue)) }
        if let address = IPv6Address(literal) { return allowsIPv6(Array(address.rawValue)) }
        return false
    }
}
// END HostPeerAddressPolicy

// BEGIN HostInvitePasteboard
/// The invite is a full remote-control credential (CONTRACT.md). Copy Invite marks
/// it with the nspasteboard.org concealed and transient types, so clipboard managers
/// that honour them neither show nor keep it, and the Host clears it after two
/// minutes, the same lifetime the iPad Host gives its copy, unless something else
/// was copied since. It is not limited to the current host, so that Universal Clipboard
/// can offer it to the owner's devices for the Viewer's Paste invite; whether Universal
/// Clipboard does so for an item with these markers is unverified.
///
/// A Host that ends without its quit path (a crash, a force quit, SIGKILL) cannot clear its
/// copy, so each copy leaves a record: the writing process (pid and start), the pasteboard's
/// change count once the copy is on it, and the login session and boot whose pasteboard that
/// count belongs to. It holds no part of the invite. Every launch clears a copy whose Host has
/// ended if the count is unchanged in the same login session, so nothing was copied since.
/// Debug and Release Hosts share the bundle id, and so this folder; a record names its process,
/// so no Host acts on a copy that a running Host, of either build, still owns.
enum HostInvitePasteboard {
    static let lifetimeSeconds = 120
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// Records looked at in one launch.
    static let recordLimit = 32

    /// The pasteboard's change count once the invite is on it, or nil if writing failed.
    static func write(_ invite: String, to pasteboard: NSPasteboard) -> Int? {
        let item = NSPasteboardItem()
        guard item.setString(invite, forType: .string),
              item.setData(Data(), forType: concealed),
              item.setData(Data(), forType: transient) else { return nil }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { return nil }
        return pasteboard.changeCount
    }

    /// Clears only the copy written at `changeCount`; anything copied since stays.
    @discardableResult
    static func clear(_ pasteboard: NSPasteboard, ifStill changeCount: Int) -> Bool {
        guard pasteboard.changeCount == changeCount else { return false }
        pasteboard.clearContents()
        return true
    }

    struct CopyRecord: Equatable {
        var pid: Int32
        /// The writing process's start in microseconds since 1970: a later process can have the same pid.
        var started: Int64
        var changeCount: Int
        /// The login's audit session.
        var session: Int32
        var boot: String

        init(pid: Int32, started: Int64, changeCount: Int, session: Int32, boot: String) {
            self.pid = pid
            self.started = started
            self.changeCount = changeCount
            self.session = session
            self.boot = boot
        }

        var fileName: String { "\(pid)-\(started)" }
        var text: String { "v1 pid=\(pid) started=\(started) count=\(changeCount) session=\(session) boot=\(boot)\n" }

        /// Only the exact text `text` gives, under the name `fileName` gives.
        init?(fileName: String, text: String) {
            guard text.utf8.count <= 256, text.hasSuffix("\n") else { return nil }
            let fields = text.dropLast().split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 6, fields[0] == "v1" else { return nil }
            func value(_ index: Int, _ key: String) -> String? {
                let field = fields[index]
                guard field.hasPrefix(key + "=") else { return nil }
                return String(field.dropFirst(key.count + 1))
            }
            guard let pid = value(1, "pid").flatMap({ Int32($0) }), pid > 0,
                  let started = value(2, "started").flatMap({ Int64($0) }), started > 0,
                  let count = value(3, "count").flatMap({ Int($0) }), count >= 0,
                  let session = value(4, "session").flatMap({ Int32($0) }),
                  let boot = value(5, "boot"), UUID(uuidString: boot)?.uuidString == boot else { return nil }
            self.init(pid: pid, started: started, changeCount: count, session: session, boot: boot)
            guard self.text == text, self.fileName == fileName else { return nil }
        }
    }

    enum Leftover: Equatable {
        case cleared, copiedSince, otherSession, writerRunning, malformed
    }

    static var recordDirectory: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: false) else { return nil }
        return support.appendingPathComponent("8Remote", isDirectory: true)
            .appendingPathComponent("Copied Invites", isDirectory: true)
    }

    /// When the process with this pid started, or nil if there is none, or only its exit status is left.
    static func processStart(_ pid: pid_t) -> Int64? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid, info.kp_proc.p_stat != CChar(SZOMB) else { return nil }
        let start = info.kp_proc.p_starttime
        return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
    }

    static func bootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, (2...64).contains(size) else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        return UUID(uuidString: String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))?.uuidString
    }

    static func loginSession() -> Int32? {
        var info = auditinfo_addr()
        guard getaudit_addr(&info, Int32(MemoryLayout<auditinfo_addr>.size)) == 0 else { return nil }
        return info.ai_asid
    }

    static func ownRecord(changeCount: Int) -> CopyRecord? {
        guard let started = processStart(getpid()), let session = loginSession(), let boot = bootSession() else {
            return nil
        }
        return CopyRecord(pid: getpid(), started: started, changeCount: changeCount, session: session, boot: boot)
    }

    static func save(_ record: CopyRecord, in directory: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(record.text.utf8).write(to: directory.appendingPathComponent(record.fileName), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// False when the record could not be made or saved: the caller then does not keep the copy.
    static func saveOwnRecord(changeCount: Int, in directory: URL? = recordDirectory) -> Bool {
        guard let directory, let record = ownRecord(changeCount: changeCount) else { return false }
        return save(record, in: directory)
    }

    static func removeOwnRecord(in directory: URL? = recordDirectory) {
        guard let directory, let started = processStart(getpid()) else { return }
        unlink(directory.appendingPathComponent("\(getpid())-\(started)").path)
    }

    /// Clears a copy left by a Host that has ended, if nothing was copied since in this login session,
    /// and removes the records it looked at, except those of Hosts that still run. An entry with a
    /// record's name that is not a record in the exact form is removed (a link without being followed;
    /// a folder stays). Entries with other names are left alone.
    @discardableResult
    static func clearLeftovers(_ pasteboard: NSPasteboard, in directory: URL? = recordDirectory) -> [Leftover] {
        guard let directory, let boot = bootSession(), let session = loginSession(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var outcomes: [Leftover] = []
        for name in names.sorted() where isRecordName(name) {
            guard outcomes.count < recordLimit else { break }
            let path = directory.appendingPathComponent(name).path
            guard let record = readRecord(named: name, at: path) else {
                unlink(path)
                outcomes.append(.malformed)
                continue
            }
            if processStart(record.pid) == record.started {
                outcomes.append(.writerRunning)
                continue
            }
            if record.boot != boot || record.session != session {
                outcomes.append(.otherSession)
            } else if clear(pasteboard, ifStill: record.changeCount) {
                outcomes.append(.cleared)
            } else {
                outcomes.append(.copiedSince)
            }
            unlink(path)
        }
        return outcomes
    }

    private static func isRecordName(_ name: String) -> Bool {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            (1...19).contains(part.count) && part.first != "0" && part.allSatisfy { ("0"..."9").contains($0) }
        }
    }

    /// A regular file of at most 256 bytes, read without following a link.
    private static func readRecord(named name: String, at path: String) -> CopyRecord? {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= 256 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 257)
        let count = read(file, &bytes, bytes.count)
        guard (0...256).contains(count), let text = String(bytes: bytes[..<count], encoding: .utf8) else { return nil }
        return CopyRecord(fileName: name, text: text)
    }
}
// END HostInvitePasteboard

// BEGIN HostSystemStopEvents
/// System events after which nobody at the Mac can see or supervise the shared screen. Each one stops
/// sharing, which also releases held remote input and closes the Viewer's connection. Nothing starts
/// sharing again by itself afterwards.
enum HostSystemStopEvent: Int, CaseIterable {
    case screenLocked = 1, displaysSlept, systemWillSleep, sessionResignedActive

    enum Center { case workspace, distributed }

    /// Where macOS announces an event.
    struct Source {
        let event: HostSystemStopEvent
        let center: Center
        let name: Notification.Name
    }

    /// A locked screen has no documented announcement. The Host listens for the distributed notification
    /// the login window posts; its name is in no SDK header. The other three are NSWorkspace notifications.
    var source: Source {
        switch self {
        case .screenLocked:
            return Source(event: self, center: .distributed, name: Notification.Name("com.apple.screenIsLocked"))
        case .displaysSlept:
            return Source(event: self, center: .workspace, name: NSWorkspace.screensDidSleepNotification)
        case .systemWillSleep:
            return Source(event: self, center: .workspace, name: NSWorkspace.willSleepNotification)
        case .sessionResignedActive:
            return Source(event: self, center: .workspace, name: NSWorkspace.sessionDidResignActiveNotification)
        }
    }

    /// The line the Host window shows once the event has stopped sharing.
    var stopReason: String {
        switch self {
        case .screenLocked: return "Sharing stopped: the screen was locked"
        case .displaysSlept: return "Sharing stopped: the display went to sleep"
        case .systemWillSleep: return "Sharing stopped: the Mac went to sleep"
        case .sessionResignedActive: return "Sharing stopped: another user's session came to the front"
        }
    }

    /// The line to show after the event. One that finds sharing already off keeps the line shown: a closing
    /// lid announces sleep and then the lock, and the second must not wipe the reason the first left.
    func stateLine(sharing: Bool, shown: String) -> String {
        sharing ? stopReason : shown
    }

    /// What a start of sharing is told while the event's condition holds.
    var startRefusal: String {
        switch self {
        case .screenLocked: return "the screen is locked"
        case .displaysSlept: return "the display is asleep"
        case .systemWillSleep: return "the Mac is going to sleep"
        case .sessionResignedActive: return "this user's session is not in front"
        }
    }

    /// The event whose condition holds at this moment, if any: sharing is not started into it and does not
    /// go on in it. `session` is CGSessionCopyCurrentDictionary(). Its lock key is in no SDK header and is
    /// absent on an unlocked screen. A session that cannot be read, or that is not on the console, counts as
    /// another user's; a lock key of an unexpected kind counts as locked.
    static func holding(session: [String: Any]?, displayAsleep: Bool) -> HostSystemStopEvent? {
        guard let session, session[kCGSessionOnConsoleKey as String] as? Bool == true else {
            return .sessionResignedActive
        }
        if let locked = session["CGSSessionScreenIsLocked"], locked as? Bool != false { return .screenLocked }
        return displayAsleep ? .displaysSlept : nil
    }

    /// The same question asked of this Mac's login session and main display.
    static func holdingNow() -> HostSystemStopEvent? {
        holding(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }
}

/// Listens for every source it is given for as long as it lives, and reports each event on the main thread.
final class HostSystemStopWatch: NSObject {
    static let systemSources = HostSystemStopEvent.allCases.map(\.source)

    private let workspace: NotificationCenter
    private let distributed: DistributedNotificationCenter
    private let events: [Notification.Name: HostSystemStopEvent]
    private let handler: (HostSystemStopEvent) -> Void

    init(sources: [HostSystemStopEvent.Source] = HostSystemStopWatch.systemSources,
         workspace: NotificationCenter, distributed: DistributedNotificationCenter = .default(),
         handler: @escaping (HostSystemStopEvent) -> Void) {
        self.workspace = workspace
        self.distributed = distributed
        events = Dictionary(sources.map { ($0.name, $0.event) }, uniquingKeysWith: { first, _ in first })
        self.handler = handler
        super.init()
        for source in sources {
            switch source.center {
            case .workspace:
                workspace.addObserver(self, selector: #selector(announced(_:)), name: source.name, object: nil)
            case .distributed:
                // AppKit suspends this centre while the app is not active, which is when a shared Mac is
                // locked. A notification whose poster does not ask for immediate delivery is then held back;
                // asking here keeps the lock independent of how it is posted.
                distributed.addObserver(self, selector: #selector(announced(_:)), name: source.name, object: nil,
                                        suspensionBehavior: .deliverImmediately)
            }
        }
    }

    deinit {
        workspace.removeObserver(self)
        distributed.removeObserver(self)
    }

    @objc private func announced(_ note: Notification) {
        guard let event = events[note.name] else { return }
        if Thread.isMainThread {
            handler(event)
        } else {
            DispatchQueue.main.async { [handler] in handler(event) }
        }
    }
}
// END HostSystemStopEvents

// BEGIN HostKeepAwake
/// Keeps this Mac's display and system from idling to sleep while sharing is active and the
/// owner has opted in. Manual sleep, screen lock, lid close and switching users still happen
/// as usual and stop sharing, which releases the assertion.
final class HostKeepAwake {
    static let reason = "8Remote keep Mac awake while sharing"
    static let options: ProcessInfo.ActivityOptions = [.userInitiated, .idleDisplaySleepDisabled]

    private let begin: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private var token: NSObjectProtocol?

    init(begin: @escaping (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol = {
             ProcessInfo.processInfo.beginActivity(options: $0, reason: $1)
         },
         end: @escaping (NSObjectProtocol) -> Void = {
             ProcessInfo.processInfo.endActivity($0)
         }) {
        self.begin = begin
        self.end = end
    }

    var isActive: Bool { token != nil }

    func setActive(_ active: Bool) {
        if active {
            guard token == nil else { return }
            token = begin(Self.options, Self.reason)
        } else if let current = token {
            token = nil
            end(current)
        }
    }

    deinit {
        if let current = token {
            token = nil
            end(current)
        }
    }
}
// END HostKeepAwake

// BEGIN HostInputPermission
/// The permission remote input needs, and where macOS keeps it. macOS 27.0 renamed the Accessibility list
/// "Device Control and Data Access". macOS 27.3 moved apps that control the Mac to "System & App Protection
/// Override", which holds both Accessibility trust and the permission to post input events, and there the
/// request shows no prompt: the user adds the app with +. Only macOS 15 has been tested; the 27.x names and
/// steps come from Apple's notes and developer reports, not from a run on those versions. Developers report that
/// the PostEvent preflight can keep the answer from launch, so a grant made there may show only after a relaunch.
enum HostInputPermission {
    /// Whether macOS lets this app post the viewer's keyboard and mouse events. Either service allows posting,
    /// and the system still decides each event, so this check decides only what the Host offers.
    static func granted() -> Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    static func listName(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        if usesOverrideList(version) { return "System & App Protection Override" }
        return version.majorVersion >= 27 ? "Device Control and Data Access" : "Accessibility"
    }

    /// The Privacy & Security section to open; nil opens Privacy & Security itself.
    static func settingsPane(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String? {
        usesOverrideList(version) ? nil : "Privacy_Accessibility"
    }

    static func guidance(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        guard usesOverrideList(version) else { return "Required for remote input." }
        return "Required for remote input. Click Request, then in Privacy & Security open System & App Protection "
            + "Override, click +, choose 8Remote and allow it to control this Mac. If 8Remote still shows as not "
            + "allowed, quit and reopen it."
    }

    private static func usesOverrideList(_ version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }
}
// END HostInputPermission

/// A single bounded worker for an initial fixed-port conflict. Its caller owns
/// listener identity, exact bind parameters, and the readiness/stop lifecycle.
@MainActor
final class InitialFixedPortRetry {
    enum Policy {
        case reusable
        case short

        var timeout: Duration { self == .reusable ? .seconds(75) : .seconds(3) }
        var retryInterval: Duration { self == .reusable ? .seconds(1) : .milliseconds(150) }
    }

    private let policy: Policy
    private var worker: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?
    private var retryNotBefore: ContinuousClock.Instant?

    init(policy: Policy = .reusable) {
        self.policy = policy
    }

    var expired: Bool {
        deadline.map { ContinuousClock.now >= $0 } ?? false
    }

    var remainingSeconds: Int? {
        guard let deadline else { return nil }
        let remaining = max(.zero, ContinuousClock.now.duration(to: deadline)).components
        return Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
    }

    @discardableResult
    func request(for error: NWError, isRetired: @escaping @MainActor () -> Bool,
                 retry: @escaping @MainActor () -> Void, exhausted: @escaping @MainActor () -> Void) -> Bool {
        guard case .posix(.EADDRINUSE) = error, !expired else { return false }
        let now = ContinuousClock.now
        if retryNotBefore == nil { retryNotBefore = now + policy.retryInterval }
        guard worker == nil else { return true }
        let deadline = now + policy.timeout
        self.deadline = deadline
        worker = Task { [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            while !Task.isCancelled, clock.now < deadline {
                // Poll asynchronous listener retirement lightly. If a failure arms
                // a retry during that sleep, its own deadline still gates the bind.
                let poll = clock.now + .milliseconds(25)
                let wake = max(poll, self.retryNotBefore ?? poll)
                do {
                    try await clock.sleep(until: min(deadline, wake))
                } catch {
                    return
                }
                guard !Task.isCancelled, clock.now < deadline else { break }
                if let notBefore = self.retryNotBefore, clock.now >= notBefore, isRetired() {
                    self.retryNotBefore = nil
                    retry()
                }
            }
            guard !Task.isCancelled else { return }
            self.cancel()
            exhausted()
        }
        return true
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        deadline = nil
        retryNotBefore = nil
    }
}

/// Keeps the previous authenticated transport alive only long enough for a
/// peer to process an explicit Stop Sharing. Revocation happens before notice.
private final class GracefulPeerStop: @unchecked Sendable {
    private let lock = NSLock()
    private var channel: SecureChannel?

    init(_ channel: SecureChannel) {
        self.channel = channel
    }

    func notifyPeer() {
        lock.lock()
        let channel = self.channel
        lock.unlock()
        HostLifecycleLog.record(.noticeStarted, channel == nil ? 0 : 1)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(1)) { [self] in
            finish(close: true)
        }
        channel?.send(.disconnect) { [weak self] sent in
            HostLifecycleLog.record(.noticeSent, sent ? 1 : 0)
            if !sent { self?.finish(close: true) }
        }
    }

    func finish(close: Bool) {
        lock.lock()
        let channel = self.channel
        self.channel = nil
        lock.unlock()
        if let channel {
            HostLifecycleLog.record(.noticeFinished, close ? 1 : 0)
            if close { channel.close() }
        }
    }
}

@MainActor
final class HostSession: ObservableObject {
    private struct DisplaySignature: Equatable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
        let rotation: Double
        let mirrorSource: CGDirectDisplayID
        let inMirrorSet: Bool

        init?() {
            let id = CGMainDisplayID()
            guard id != kCGNullDirectDisplay, CGDisplayIsActive(id) != 0 else { return nil }
            self.id = id
            bounds = CGDisplayBounds(id)
            pixelWidth = CGDisplayPixelsWide(id)
            pixelHeight = CGDisplayPixelsHigh(id)
            rotation = CGDisplayRotation(id)
            mirrorSource = CGDisplayMirrorsDisplay(id)
            inMirrorSet = CGDisplayIsInMirrorSet(id) != 0
            guard !bounds.isEmpty, pixelWidth > 0, pixelHeight > 0 else { return nil }
        }
    }

    struct InputMetrics {
        let eventsPerSecond: Double
        let scrollsPerSecond: Double
        let nonzeroScrolls: Int
        let roundedZeroScrolls: Int
        let mainWait: Timing
        let handling: Timing
    }

    struct Timing {
        private(set) var count = 0
        private var total = 0.0
        private(set) var maxMilliseconds = 0.0
        var meanMilliseconds: Double { count == 0 ? 0 : total / Double(count) }

        mutating func add(from start: UInt64, to end: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            let milliseconds = Double(end - start) / 1_000_000
            count += 1
            total += milliseconds
            maxMilliseconds = max(maxMilliseconds, milliseconds)
        }
    }

    private struct InputSample {
        var started = DispatchTime.now().uptimeNanoseconds
        var mainWait = Timing()
        var handling = Timing()
        var scrolls = 0
        #if DEBUG
        var validatedMessages = 0
        var acceptedMessages = 0
        var acceptedScrolls = 0
        var benchmarkRejectedMessages = 0
        var benchmarkGuard = Timing()
        var lastBenchmarkGuardReason: Int?
        var ignoredCursorWindows: Int = 0
        var lastBenchmarkTopOwnerIsWindowServer: Int?
        var lastBenchmarkTopBoundsHeight: Double?
        var lastBenchmarkTopBoundsWidth: Double?
        var lastBenchmarkTopOwnerClass: Int?
        var lastBenchmarkTopAlphaPermille: Int?
        var lastBenchmarkTopLayer: Int?
        #endif
    }

    #if DEBUG
    private struct RouteReport: Encodable {
        let version = 1
        let isDirectLANTest: Int
        let listenerReady: Int
    }

    private enum ScrollBenchmarkGuardReason: Int {
        case allowed = 0, invalidConfiguration, windowListUnavailable, invalidBounds
        case ownerMismatch, unexpectedLayer, nonpositiveAlpha, noContainingWindow, invalidWindowMetadata
    }

    private struct InputDiagnosticSample: Encodable {
        struct TimingSummary: Encodable {
            let count: Int
            let meanMilliseconds: Double
            let maxMilliseconds: Double

            init(_ timing: Timing) {
                count = timing.count
                meanMilliseconds = timing.meanMilliseconds
                maxMilliseconds = timing.maxMilliseconds
            }
        }

        let elapsedSeconds: Double
        let sampleSeconds: Double
        let receivedInputMessages: Int
        let validatedInputMessages: Int
        let validScrollMessages: Int
        let acceptedInputMessages: Int
        let acceptedScrollMessages: Int
        let benchmarkRejectedMessages: Int
        let postedNonzeroScrollEvents: Int
        let roundedZeroScrollMessages: Int
        let benchmarkGuard: TimingSummary
        let lastBenchmarkGuardReason: Int?
        let ignoredCursorWindows: Int
        let lastBenchmarkTopOwnerIsWindowServer: Int?
        let lastBenchmarkTopBoundsHeight: Double?
        let lastBenchmarkTopBoundsWidth: Double?
        let lastBenchmarkTopOwnerClass: Int?
        let lastBenchmarkTopAlphaPermille: Int?
        let lastBenchmarkTopLayer: Int?
        let mainWait: TimingSummary
        let handling: TimingSummary
    }
    #endif

    @Published private(set) var state = "Sharing off"
    @Published private(set) var invite: ConnectionInvite?
    @Published private(set) var sharing = false {
        didSet { updateKeepAwake() }
    }
    @Published private(set) var resettingPairing = false
    @Published private(set) var isQuitting = false {
        didSet { updateKeepAwake() }
    }
    @Published private(set) var canCapture = CGPreflightScreenCaptureAccess()
    @Published private(set) var canControl = HostInputPermission.granted()
    @Published private(set) var controlEnabled = false
    /// Remote input was turned off because macOS could not create a keyboard or mouse event.
    @Published private(set) var inputEventFailed = false
    // Only value Text views observe samples; form rows observe the rarely changing layout.
    final class PresentationMetrics: ObservableObject {
        enum Row: Hashable {
            case sentFrames, executedInputs, inputRate, inputTiming
            case resolution, bitrate, captureRate, sendRate, replacedFrames
            case captureToEncode, captureToSend, windowServer, encodeQueue
            case meanEncode, meanSend, outstanding, ackValidation, meanACK
        }
        final class Layout: ObservableObject {
            @Published private(set) var sharing: [Row] = [.sentFrames, .executedInputs]
            @Published private(set) var video: [Row] = []

            fileprivate func update(sharing: [Row], video: [Row]) {
                if self.sharing != sharing { self.sharing = sharing }
                if self.video != video { self.video = video }
            }
        }
        let layout = Layout()
        @Published var sentFrames: UInt64 = 0
        @Published var videoMetrics: HostCapture.Metrics? { didSet { updateLayout() } }
        @Published var captureResolution: String? { didSet { updateLayout() } }
        @Published var executedInputs = 0
        @Published var inputMetrics: InputMetrics? { didSet { updateLayout() } }

        private func updateLayout() {
            var sharing: [Row] = [.sentFrames, .executedInputs]
            if inputMetrics != nil { sharing += [.inputRate, .inputTiming] }
            var video: [Row] = []
            if captureResolution != nil { video.append(.resolution) }
            if let metrics = videoMetrics {
                video += [.bitrate, .captureRate, .sendRate, .replacedFrames]
                if metrics.captureToEncode.meanMilliseconds != nil { video.append(.captureToEncode) }
                if metrics.captureToSend.meanMilliseconds != nil { video.append(.captureToSend) }
                if metrics.windowServerToCallback.meanMilliseconds != nil { video.append(.windowServer) }
                if metrics.encodeCallbackToQueue.meanMilliseconds != nil { video.append(.encodeQueue) }
                if metrics.meanEncodeMilliseconds != nil { video.append(.meanEncode) }
                if metrics.meanLocalSendMilliseconds != nil { video.append(.meanSend) }
                if metrics.outstandingVideoFrames != nil { video.append(.outstanding) }
                if metrics.decodedACKValidation.meanMilliseconds != nil { video.append(.ackValidation) }
                if metrics.meanDecodedACKMilliseconds != nil { video.append(.meanACK) }
            }
            layout.update(sharing: sharing, video: video)
        }
    }
    let presentationMetrics = PresentationMetrics()
    @Published private(set) var displayedLocalAddress = HostSession.networkAddress()
    @Published private(set) var displayedTailscaleAddress = HostSession.uniqueLocalVPNAddress()
    private var actualExecutedInputs = 0
    private var inputSample = InputSample()
    // Native is the default: every scaled size measured visibly softer on the Viewer panel,
    // and with the quantizer floor Native no longer pays for it in the tail on scrolling text.
    @Published private(set) var streamQuality = HostStreamQuality(
        rawValue: UserDefaults.standard.string(forKey: "streamQuality") ?? ""
    ) ?? .native
    @Published private(set) var streamFrameRate = HostFrameRate.fromPreferences(
        UserDefaults.standard.integer(forKey: "streamFrameRate"),
        custom: UserDefaults.standard.integer(forKey: "streamCustomFrameRate")
    )
    @Published private(set) var adaptive60 = UserDefaults.standard.bool(forKey: "adaptive60")
    @Published private(set) var allowLocalConnections = UserDefaults.standard.bool(forKey: "allowLocalConnections")
    @Published private(set) var lowerLatency = UserDefaults.standard.bool(forKey: "lowerLatency")
    @Published private(set) var fastNativeEncoder = UserDefaults.standard.bool(forKey: "fastNativeEncoder")
    @Published private(set) var preferHEVC = (UserDefaults.standard.object(forKey: "preferHEVC") as? Bool) ?? true
    @Published private(set) var keepAwake = UserDefaults.standard.bool(forKey: "keepAwake")
    private let keepAwakeAssertion = HostKeepAwake()
    var isKeepingAwake: Bool { keepAwakeAssertion.isActive }
    @Published var useRelay = false
    @Published var relayAddress = ""
    @Published var relayPort = "48731"
    @Published var reusableConnection = UserDefaults.standard.bool(forKey: "reusableConnection") {
        didSet { UserDefaults.standard.set(reusableConnection, forKey: "reusableConnection") }
    }
    @Published var tailscaleAddress = UserDefaults.standard.string(forKey: "tailscaleAddress") ?? "" {
        didSet { UserDefaults.standard.set(tailscaleAddress, forKey: "tailscaleAddress") }
    }
    @Published var tailscalePort = UserDefaults.standard.string(forKey: "tailscalePort") ?? "48732" {
        didSet { UserDefaults.standard.set(tailscalePort, forKey: "tailscalePort") }
    }

    var localAddress: String { Self.networkAddress() }
    var detectedTailscaleAddress: String? { Self.uniqueLocalVPNAddress() }


    private let listenerQueue = DispatchQueue(label: "8Remote.listener")
    private let inputGuard = HostInputGuard()
    private var sessionID = UUID()
    private var listener: NWListener?
    private var retiringListener: NWListener?
    private struct LocalListener {
        let listener: NWListener
        let interface: NWInterface
        var readyPort: UInt16?
    }
    private var localListeners: [HostLocalRouteBinding.Endpoint: LocalListener] = [:]
    private var retiringLocalListeners: [ObjectIdentifier: NWListener] = [:]
    private var localRouteMonitor: NWPathMonitor?
    private var localRouteRefresh: Task<Void, Never>?
    private var localRouteRefreshPending = false
    private var localRouteContext: (invite: ConnectionInvite, display: SCDisplay, id: UUID)?
    private var ephemeralLocalEndpoints: Set<HostLocalRouteBinding.Endpoint> = []
    private var localFailedEndpoints: Set<HostLocalRouteBinding.Endpoint> = []
    private struct LocalConnectionRoute {
        let endpoint: HostLocalRouteBinding.Endpoint
        let interface: NWInterface
    }
    private var activeLocalRoute: LocalConnectionRoute?
    private var peerRequestedHEVC = false
    private var peerRequestedUDPMedia = false
    private var peerRequestedUDPV2Caps: UInt16 = 0
    private var peerRequestedUDPInput = false
    private var peerRequestedHostTelemetry = false
    private var activePeerAddress: UDPPeerAddress?
    private var activeSessionInvite: ConnectionInvite?
    private var subscribedToLocalRoutes = false
    private var lastLocalRouteOffer: [LocalRouteCandidate]?
    private let fixedPortRetry = InitialFixedPortRetry()
    private var listenerInvite: ConnectionInvite?
    private var channel: SecureChannel?
    private var gracefulPeerStop: (candidateID: UUID, notice: GracefulPeerStop)?
    private var candidateID: UUID?
    private var capture: HostCapture?
    #if DEBUG
    private var liveMedia: DebugQuicMediaEndpoint?
    private let liveMediaRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_LIVE_MEDIA"] == "1"
    private let performanceReport: HostPerformanceReport<HostCapture.Metrics>? =
        HostPerformanceReportFile.enabled ? HostPerformanceReport(file: .video) : nil
    private let inputPerformanceReport: HostPerformanceReport<InputDiagnosticSample>? =
        HostPerformanceReportFile.enabled ? HostPerformanceReport(file: .input) : nil
    private var inputReportStarted: UInt64?
    private let routeReport: HostPerformanceReport<RouteReport>? =
        HostPerformanceReportFile.enabled ? HostPerformanceReport(file: .route) : nil
    private let quicLiveRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_QUIC_LIVE"] == "1"
    private let transportReplayFileSetting = ProcessInfo.processInfo.environment["EIGHTREMOTE_TRANSPORT_REPLAY_FILE"]
    private var transportReplayConfiguration: HostTransportReplay.Configuration?
    private var transportReplay: HostTransportReplay?
    private var quicReplayGroup: NWConnectionGroup?
    private var retiringQuicReplayGroups: [ObjectIdentifier: NWConnectionGroup] = [:]
    private var quicReplayStreamAccepted = false
    private var quicReplayGroupDeadline: Task<Void, Never>?
    private let lanTestBindSetting = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_LAN_BIND"]
    private var lanTestEndpoint: HostLocalRouteBinding.Endpoint?
    private var lanTestInterface: NWInterface?
    private static let testDropDelay: Int? = {
        guard let setting = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_DROP_AFTER_SECONDS"],
              let seconds = Int(setting), (5...30).contains(seconds), String(seconds) == setting else { return nil }
        return seconds
    }()
    private static var testDropUsed = false
    private var testDropTask: Task<Void, Never>?
    private var scrollCommandTrace: HostScrollCommandTrace?
    private let scrollBenchmarkPIDSetting = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK_PID"]
    private let floatingScrollFixtureRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_FLOATING_FIXTURE"] == "1"
    private var scrollBenchmarkWasOverTarget = false
    private var guardedScrollTrialTask: Task<Void, Never>?
    private var guardedScrollTrialTarget: NSRunningApplication?
    private var guardedScrollTrialDeadline: TimeInterval?
    private var guardedScrollTrialConsumed = false
    private var savedSharingResumeConsumed = false

    // Explicit launch requests use the ordinary sharing and input permission checks.
    // Neither request affects future launches.
    func resumeSavedSharingIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard env["EIGHTREMOTE_RESUME_SAVED_SHARING"] == "1", !savedSharingResumeConsumed else { return }
        savedSharingResumeConsumed = true
        guard !sharing, !resettingPairing, !isQuitting, !useRelay, reusableConnection,
              env["EIGHTREMOTE_GUARDED_SCROLL_AUTOSTART"] == nil,
              lanTestBindSetting == nil, transportReplayFileSetting == nil,
              !syntheticVideoRequested, !QuicReplayTransport.requested,
              !quicLiveRequested, !liveMediaRequested,
              !env.keys.contains(where: {
                  $0.hasPrefix("EIGHTREMOTE_TEST_") || $0.hasPrefix("EIGHTREMOTE_SCROLL_")
                      || $0.hasPrefix("EIGHTREMOTE_TYPING_")
              }),
              CGPreflightScreenCaptureAccess() else {
            state = "Saved sharing resume refused: verify ordinary reusable sharing and existing Screen Recording permission"
            return
        }
        start(requireExistingSavedIdentity: true)
        if env["EIGHTREMOTE_ENABLE_REMOTE_INPUT"] == "1" {
            setControlEnabled(true)
        }
    }

    // The guarded scroll experiment admits only the complete authenticated live-media
    // configuration. Partial opt-ins never fall back to TCP or QUIC stream video.
    private var guardedScrollTransportIsValid: Bool {
        let env = ProcessInfo.processInfo.environment
        if let setting = env["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] {
            return setting == "1" && QuicReplayTransport.requested && quicLiveRequested
                && liveMediaRequested && env["EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS"] == "1"
        }
        return !QuicReplayTransport.requested && !quicLiveRequested && !liveMediaRequested
    }

    // Explicit, short-lived diagnostics only. This does not request OS consent or
    // change saved sharing/input preferences. Every admitted input retains the
    // existing front-to-back fixture window guard below.
    func startGuardedScrollTrialIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard env["EIGHTREMOTE_GUARDED_SCROLL_AUTOSTART"] == "1", !guardedScrollTrialConsumed else { return }
        guardedScrollTrialConsumed = true
        guard !sharing, !useRelay, reusableConnection,
              env["EIGHTREMOTE_HOST_DIAGNOSTICS"] == "1",
              env["EIGHTREMOTE_HOST_FRAME_TRACE"] == "1",
              env["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1",
              let runText = env["EIGHTREMOTE_SCROLL_COMMAND_RUN"],
              let run = UInt16(runText), run > 0, String(run) == runText,
              transportReplayFileSetting == nil, !syntheticVideoRequested,
              guardedScrollTransportIsValid,
              !env.keys.contains(where: { $0.hasPrefix("EIGHTREMOTE_TYPING_") }),
              let rawPID = scrollBenchmarkPIDSetting, let pid = Int32(rawPID), pid > 1,
              String(pid) == rawPID,
              let path = env["EIGHTREMOTE_SCROLL_BENCHMARK_EXECUTABLE"],
              path.hasPrefix("/"), path.hasSuffix("/.build/scroll-command-trials/motion-benchmark"),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == path,
              FileManager.default.isExecutableFile(atPath: path),
              let target = NSRunningApplication(processIdentifier: pid), !target.isTerminated,
              target.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path == path,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              windows.contains(where: {
                  ($0[kCGWindowOwnerPID as String] as? Int32) == pid &&
                  ($0[kCGWindowName as String] as? String) == "Synthetic remote-scroll benchmark" &&
                  ($0[kCGWindowLayer as String] as? Int) == NSWindow.Level.mainMenu.rawValue + 1
              }),
              let bind = lanTestBindSetting, LocalRouteAddress.normalized(bind) == bind,
              case .endpoint(let endpoint) = HostLocalRouteBinding.select(bind, reusable: true, relay: false,
                  interfaces: HostLocalRouteBinding.localAddresses()), endpoint.interfaceName == "en0",
              CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            state = "Guarded scroll trial refused: verify fixture, private route and existing permissions"
            return
        }
        guardedScrollTrialTarget = target
        guardedScrollTrialDeadline = ProcessInfo.processInfo.systemUptime + 65
        start(requireExistingSavedIdentity: true)
        guard sharing else {
            guardedScrollTrialTarget = nil
            guardedScrollTrialDeadline = nil
            return
        }
        setControlEnabled(true)
        guardedScrollTrialTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.sharing, self.controlEnabled, self.guardedScrollTrialIsValid else {
                    self.setControlEnabled(false)
                    self.stopSharing()
                    self.guardedScrollTrialTarget = nil
                    self.guardedScrollTrialDeadline = nil
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private var guardedScrollTrialIsValid: Bool {
        guard let target = guardedScrollTrialTarget, !target.isTerminated,
              let deadline = guardedScrollTrialDeadline, ProcessInfo.processInfo.systemUptime < deadline,
              !useRelay, reusableConnection, transportReplayFileSetting == nil,
              !syntheticVideoRequested, guardedScrollTransportIsValid,
              CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(),
              let bind = lanTestBindSetting,
              case .endpoint(let endpoint) = HostLocalRouteBinding.select(bind, reusable: true, relay: false,
                  interfaces: HostLocalRouteBinding.localAddresses()), endpoint.interfaceName == "en0",
              let path = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK_EXECUTABLE"],
              let current = NSRunningApplication(processIdentifier: target.processIdentifier), !current.isTerminated,
              current.launchDate == target.launchDate,
              current.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path == path else { return false }
        return true
    }
    #endif
    private var capturedDisplay: DisplaySignature?
    private var inputDelivery: HostInputDelivery?
    private var feedbackRoute: HostVideoFeedbackRoute<HostCapture>?
    private var input: HostInput?
    private var startup: Task<Void, Never>?
    private var streamStartup: Task<Void, Never>?
    private var firstFrameDeadline: Task<Void, Never>?
    private var copiedInviteChangeCount: Int?
    private var inviteClipboardClear: Task<Void, Never>?
    let syntheticVideoRequested: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["EIGHTREMOTE_SYNTHETIC_240"] == "1"
        #else
        return false
        #endif
    }()
    private var authenticated = false
    private var hasSentFrame = false
    private var videoFeedbackRequested = false

    func refreshPermissions() {
        #if DEBUG
        let trace = scrollCommandTrace
        let captureCheckStart = trace.map { _ in DispatchTime.now().uptimeNanoseconds }
        #endif
        let captureAllowed = CGPreflightScreenCaptureAccess()
        #if DEBUG
        if let captureCheckStart { trace?.recordMainWork(kind: 1, startNs: captureCheckStart) }
        #endif
        if canCapture != captureAllowed { canCapture = captureAllowed }
        #if DEBUG
        let controlCheckStart = trace.map { _ in DispatchTime.now().uptimeNanoseconds }
        #endif
        let controlAllowed = HostInputPermission.granted()
        #if DEBUG
        if let controlCheckStart { trace?.recordMainWork(kind: 2, startNs: controlCheckStart) }
        #endif
        if canControl != controlAllowed { canControl = controlAllowed }
        if !canCapture && sharing { stop(reason: "Screen Recording permission was lost") }
        if !canControl && controlEnabled { setControlEnabled(false) }
        // The second line behind the system's announcements, which may arrive late or not at all: a locked
        // screen, a sleeping display or another user's session is noticed here on the next check.
        if sharing, let event = holding() {
            stop(for: event, noticedByCheck: true)
        }
        // UI snapshots follow the existing polling cadence. Live route validation still
        // enumerates current interfaces independently through the original accessors.
        let address = localAddress
        if displayedLocalAddress != address { displayedLocalAddress = address }
        let tailscale = detectedTailscaleAddress
        if displayedTailscaleAddress != tailscale { displayedTailscaleAddress = tailscale }
    }

    func requestCapturePermission() {
        CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    func requestControlPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        refreshPermissions()
    }

    func openSettings(_ pane: String?) {
        let section = pane.map { "?" + $0 } ?? ""
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security" + section) else { return }
        NSWorkspace.shared.open(url)
    }

    func setControlEnabled(_ enabled: Bool) {
        #if DEBUG
        if enabled, ProcessInfo.processInfo.environment["EIGHTREMOTE_GUARDED_SCROLL_AUTOSTART"] == "1",
           !guardedScrollTrialIsValid {
            controlEnabled = false
            input?.releaseAll()
            return
        }
        if transportReplayFileSetting != nil || syntheticVideoRequested {
            controlEnabled = false
            return
        }
        #endif
        let allowed = enabled && sharing && canControl && HostInputPermission.granted()
        if controlEnabled != allowed {
            inputDelivery?.controlChanged()
            HostLifecycleLog.record(.remoteInputChanged, allowed ? 1 : 0)
        }
        controlEnabled = allowed
        capture?.setRemoteControlActive(allowed)
        if allowed, inputEventFailed { inputEventFailed = false }
        if !controlEnabled { input?.releaseAll() }
    }

    func setStreamQuality(_ quality: HostStreamQuality) {
        guard !sharing else { return }
        streamQuality = quality
        UserDefaults.standard.set(quality.rawValue, forKey: "streamQuality")
    }

    func setStreamFrameRate(_ frameRate: HostFrameRate) {
        guard !sharing else { return }
        streamFrameRate = frameRate
        UserDefaults.standard.set(frameRate.rawValue, forKey: "streamFrameRate")
    }

    var supportsAdaptive60: Bool {
        true
    }

    var supportsFastNativeEncoder: Bool {
        streamQuality.supportsFastNativeEncoder(at: streamFrameRate)
    }

    func setFastNativeEncoder(_ enabled: Bool) {
        guard !sharing, supportsFastNativeEncoder else { return }
        fastNativeEncoder = enabled
        UserDefaults.standard.set(enabled, forKey: "fastNativeEncoder")
    }

    func setPreferHEVC(_ enabled: Bool) {
        guard !sharing else { return }
        preferHEVC = enabled
        UserDefaults.standard.set(enabled, forKey: "preferHEVC")
    }

    func setLowerLatency(_ enabled: Bool) {
        guard lowerLatency != enabled else { return }
        lowerLatency = enabled
        UserDefaults.standard.set(enabled, forKey: "lowerLatency")
        capture?.setLowerLatency(enabled)
    }

    func setKeepAwake(_ enabled: Bool) {
        guard keepAwake != enabled else { return }
        keepAwake = enabled
        UserDefaults.standard.set(enabled, forKey: "keepAwake")
        updateKeepAwake()
    }

    private func updateKeepAwake() {
        keepAwakeAssertion.setActive(keepAwake && sharing && !isQuitting)
    }

    func setAdaptive60(_ enabled: Bool) {
        guard !sharing, supportsAdaptive60 else { return }
        adaptive60 = enabled
        UserDefaults.standard.set(enabled, forKey: "adaptive60")
    }

    func setAllowLocalConnections(_ enabled: Bool) {
        guard !sharing, reusableConnection, !useRelay else { return }
        allowLocalConnections = enabled
        UserDefaults.standard.set(enabled, forKey: "allowLocalConnections")
    }

    func start(requireExistingSavedIdentity: Bool = false) {
        guard !sharing, !resettingPairing, !isQuitting else { return }
        refreshPermissions()
        guard canCapture else {
            state = "Grant Screen Recording access to share"
            return
        }
        // Sharing is not started into a locked screen, a sleeping display or a session that is not in front.
        if let event = holding() {
            HostLifecycleLog.record(.systemStop, event.rawValue, lifecycleStateBits, 1)
            state = "Sharing not started: " + event.startRefusal
            return
        }

        let relayHost = relayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(relayPort)
        if useRelay && (relayHost.isEmpty || port == nil || port == 0) {
            state = "Enter a relay address and a port from 1 to 65535"
            return
        }

        let requestedRelay = useRelay
        let reusableEndpoint: (address: String, port: UInt16)?
        if reusableConnection && !requestedRelay {
            let configured = tailscaleAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let address = configured.isEmpty ? detectedTailscaleAddress : configured,
                  Self.localVPNAddresses().contains(address) else {
                state = "Turn on Tailscale and enter this Mac’s Tailscale IPv4 address"
                return
            }
            guard let port = UInt16(tailscalePort), port != 0 else {
                state = "Enter a Tailscale port from 1 to 65535"
                return
            }
            reusableEndpoint = (address, port)
        } else {
            reusableEndpoint = nil
        }
        #if DEBUG
        let replayFile = transportReplayFileSetting
        do {
            _ = try QuicReplayTransport.mode(environment: ProcessInfo.processInfo.environment,
                                             replayRequested: replayFile != nil)
        } catch {
            state = "Invalid QUIC live-video or replay test configuration"
            return
        }
        guard replayFile == nil || reusableEndpoint != nil else {
            state = "Synthetic transport test requires reusable sharing"
            return
        }
        if let lanTestBindSetting {
            switch HostLocalRouteBinding.select(lanTestBindSetting, reusable: reusableEndpoint != nil,
                                             relay: requestedRelay, interfaces: HostLocalRouteBinding.localAddresses()) {
            case .endpoint(let endpoint):
                lanTestEndpoint = endpoint
            case .disabled, .invalid:
                state = "LAN test needs reusable sharing and an active private Ethernet or Wi-Fi address"
                return
            }
        }
        guard !syntheticVideoRequested || (lanTestEndpoint != nil && replayFile == nil
                                            && !QuicReplayTransport.requested && !quicLiveRequested) else {
            state = "Synthetic 240 fps test needs a saved private LAN connection"
            return
        }
        guard (!liveMediaRequested || quicLiveRequested),
              (!quicLiveRequested || QuicReplayTransport.requested),
              !(quicLiveRequested && replayFile != nil),
              !QuicReplayTransport.requested
                || (lanTestEndpoint != nil && reusableEndpoint != nil && !requestedRelay
                    && (quicLiveRequested || replayFile != nil)) else {
            state = "QUIC test needs exactly one explicit live-video or replay mode on a reusable LAN endpoint"
            return
        }
        publishRouteReport(listenerReady: false)
        #endif
        let address = localAddress
        if !requestedRelay && reusableEndpoint == nil && address == "Unavailable" {
            state = "Connect the Mac to a local network"
            return
        }
        // One-shot sharing starts only with a private address to advertise (HostPeerAddressPolicy.allows(literal:)).
        if !requestedRelay && reusableEndpoint == nil && !HostPeerAddressPolicy.allows(literal: address) {
            state = "This Mac's network address is not private. Use reusable sharing over Tailscale, or a relay."
            return
        }
        if inputEventFailed { inputEventFailed = false }
        sharing = true
        state = "Preparing display"
        #if DEBUG
        if replayFile != nil { state = syntheticTransportLabel + ": Preparing · No screen or input" }
        if quicLiveRequested { state = "QUIC video test: Preparing display" }
        if syntheticVideoRequested { state = "Synthetic 240 fps test: Preparing" }
        #endif
        presentationMetrics.sentFrames = 0
        presentationMetrics.executedInputs = 0
        actualExecutedInputs = 0
        inputSample = InputSample()
        let id = sessionID
        startup = Task { [weak self] in
            #if DEBUG
            if let replayFile {
                let seconds = ProcessInfo.processInfo.environment["EIGHTREMOTE_TRANSPORT_REPLAY_SECONDS"]
                do {
                    let configuration = try await Task.detached(priority: .utility) {
                        try HostTransportReplay.Configuration.load(path: replayFile, seconds: seconds)
                    }.value
                    guard let self, self.sessionID == id, !Task.isCancelled else { return }
                    self.transportReplayConfiguration = configuration
                } catch {
                    guard let self, self.sessionID == id, !Task.isCancelled else { return }
                    self.stop(reason: "Could not load the synthetic transport fixture")
                    return
                }
            }
            #endif
            let reusableInvite: ConnectionInvite?
            if let endpoint = reusableEndpoint {
                do {
                    let identity = try await Task.detached {
                        try SecurePersistence.hostIdentity(existingOnly: requireExistingSavedIdentity)
                    }.value
                    reusableInvite = ConnectionInvite(host: endpoint.address, port: endpoint.port,
                                                      key: identity.key, persistentID: identity.id)
                } catch {
                    guard let self, self.sessionID == id, !Task.isCancelled else { return }
                    self.stop(reason: error.localizedDescription)
                    return
                }
                guard self?.sessionID == id, !Task.isCancelled else { return }
            } else {
                reusableInvite = nil
            }
            do {
                guard self?.sessionID == id, !Task.isCancelled else { return }
                guard let signature = DisplaySignature() else {
                    self?.stop(reason: "No main display is available")
                    return
                }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let self, self.sessionID == id, !Task.isCancelled else { return }
                guard signature == DisplaySignature() else {
                    self.stop(reason: "Display configuration changed")
                    return
                }
                guard let display = content.displays.first(where: { $0.displayID == signature.id }),
                      display.width > 0, display.height > 0 else {
                    self.stop(reason: "No main display is available")
                    return
                }
                self.capturedDisplay = signature
                if requestedRelay, let port {
                    try self.connectRelay(host: relayHost, port: port, display: display, sessionID: id)
                } else {
                    let retired = try await self.waitForListenerRetirement()
                    guard self.sessionID == id, !Task.isCancelled else { return }
                    guard retired else {
                        self.stop(reason: "The previous listener is still stopping. Try Start Sharing again.")
                        return
                    }
                    self.refreshPermissions()
                    guard self.sessionID == id, self.checkCapturedDisplay() else { return }
                    #if DEBUG
                    if let endpoint = self.lanTestEndpoint {
                        let interface = await HostLANInterfaceLookup.resolve(name: endpoint.interfaceName)
                        guard self.sessionID == id, !Task.isCancelled else { return }
                        guard let interface else {
                            self.stop(reason: "LAN test could not resolve the selected Ethernet or Wi-Fi interface")
                            return
                        }
                        self.refreshPermissions()
                        guard self.sessionID == id, self.checkCapturedDisplay() else { return }
                        self.lanTestInterface = interface
                    }
                    #endif
                    self.startListener(address: address, reusableInvite: reusableInvite, display: display, sessionID: id)
                }
            } catch let error as NWError {
                guard let self, self.sessionID == id else { return }
                self.stop(reason: Self.listenerFailureReason(error, reusable: reusableInvite != nil))
            } catch {
                guard let self, self.sessionID == id else { return }
                self.stop(reason: "Could not prepare display sharing")
            }
        }
    }

    func displayConfigurationChanged() {
        guard sharing, capturedDisplay != nil else { return }
        _ = checkCapturedDisplay()
    }

    private var systemStopWatch: HostSystemStopWatch?
    /// How the session reads the screen where it refuses a start and where a sharing session checks itself:
    /// this Mac's login session and main display, unless whoever creates the session supplies another reading.
    private let holding: () -> HostSystemStopEvent?

    init(holding: @escaping () -> HostSystemStopEvent? = HostSystemStopEvent.holdingNow) {
        self.holding = holding
        systemStopWatch = HostSystemStopWatch(workspace: NSWorkspace.shared.notificationCenter) { [weak self] event in
            MainActor.assumeIsolated { self?.stop(for: event) }
        }
    }

    /// A locked screen, a sleeping display, a sleeping Mac or another user's session: stop at once, without
    /// the farewell Stop Sharing sends, and leave sharing off.
    func stop(for event: HostSystemStopEvent, noticedByCheck: Bool = false) {
        HostLifecycleLog.record(.systemStop, event.rawValue, lifecycleStateBits, noticedByCheck ? 2 : 0)
        stop(reason: event.stateLine(sharing: sharing, shown: state))
    }

    private func checkCapturedDisplay() -> Bool {
        guard let capturedDisplay, capturedDisplay == DisplaySignature() else {
            stop(reason: "Display configuration changed")
            return false
        }
        return true
    }

    var lifecycleStateBits: Int {
        (authenticated ? 1 : 0) | (channel != nil ? 2 : 0) | (listener != nil ? 4 : 0) |
        (retiringListener != nil ? 8 : 0) | (gracefulPeerStop != nil ? 16 : 0) | (isQuitting ? 32 : 0)
    }

    var isWaitingForQuitDrain: Bool {
        #if DEBUG
        if quicReplayGroup != nil || !retiringQuicReplayGroups.isEmpty { return true }
        #endif
        return retiringListener != nil || !retiringLocalListeners.isEmpty || gracefulPeerStop != nil
    }

    func beginQuitDrain() {
        HostLifecycleLog.record(.beginQuitDrain, lifecycleStateBits)
        clearCopiedInvite()
        guard !isQuitting else { return }
        isQuitting = true
        // Stop Sharing may already be waiting for the last viewer to disconnect.
        if gracefulPeerStop == nil { stopSharing() }
    }

    func stopForClosedWindow() {
        HostLifecycleLog.record(.windowDisappeared, lifecycleStateBits)
        if !isQuitting { stop() }
    }

    func finishQuitDrain() {
        // At the deadline the close is best-effort. Network.framework still
        // owns the actual socket cancellation after this call.
        gracefulPeerStop?.notice.finish(close: true)
        gracefulPeerStop = nil
    }

    func stopSharing() {
        HostLifecycleLog.record(.stopSharing, lifecycleStateBits)
        guard authenticated, let channel, let candidateID else {
            stop()
            return
        }
        self.channel = nil
        stop()

        let notice = GracefulPeerStop(channel)
        gracefulPeerStop = (candidateID, notice)
        notice.notifyPeer()
    }

    func stop(reason: String = "Sharing off") {
        #if DEBUG
        guardedScrollTrialTask?.cancel()
        guardedScrollTrialTask = nil
        guardedScrollTrialTarget = nil
        guardedScrollTrialDeadline = nil
        #endif
        HostLifecycleLog.record(.stop, lifecycleStateBits)
        gracefulPeerStop?.notice.finish(close: true)
        gracefulPeerStop = nil
        #if DEBUG
        publishRouteReport(listenerReady: false)
        transportReplayConfiguration = nil
        lanTestInterface = nil
        lanTestEndpoint = nil
        #endif
        sessionID = UUID()
        sharing = false
        invite = nil
        listenerInvite = nil
        capturedDisplay = nil
        setControlEnabled(false)
        startup?.cancel()
        startup = nil
        fixedPortRetry.cancel()
        retireListener()
        stopLocalRouteListeners()
        tearDownCandidate()
        state = reason
    }

    func resetPairing() {
        guard !resettingPairing, !isQuitting else { return }
        stop()
        resettingPairing = true
        state = "Resetting reusable pairing"
        Task { [weak self] in
            let result = await Task.detached { Result { try SecurePersistence.resetHostIdentity() } }.value
            guard let self else { return }
            self.resettingPairing = false
            switch result {
            case .success:
                self.state = "Pairing reset. Start Sharing to create a new invite."
            case .failure(let error):
                self.state = error.localizedDescription
            }
        }
    }

    private func tearDownCandidate() {
        #if DEBUG
        liveMedia?.stop()
        liveMedia = nil
        transportReplay?.cancel()
        transportReplay = nil
        retireQuicReplayGroup()
        testDropTask?.cancel()
        testDropTask = nil
        #endif
        inputDelivery?.retire()
        inputDelivery = nil
        feedbackRoute?.detach()
        feedbackRoute = nil
        presentationMetrics.executedInputs = actualExecutedInputs
        presentationMetrics.inputMetrics = nil
        inputSample = InputSample()
        #if DEBUG
        if let candidateID {
            performanceReport?.endSession(candidateID)
            inputPerformanceReport?.endSession(candidateID)
        }
        scrollCommandTrace?.finish()
        scrollCommandTrace = nil
        inputReportStarted = nil
        scrollBenchmarkWasOverTarget = false
        #endif
        candidateID = nil
        activeLocalRoute = nil
        subscribedToLocalRoutes = false
        lastLocalRouteOffer = nil
        videoFeedbackRequested = false
        authenticated = false
        hasSentFrame = false
        input?.releaseAll()
        input = nil
        inputGuard.end()
        streamStartup?.cancel()
        streamStartup = nil
        firstFrameDeadline?.cancel()
        firstFrameDeadline = nil
        capture?.stop()
        capture = nil
        presentationMetrics.videoMetrics = nil
        presentationMetrics.captureResolution = nil
        channel?.close()
        channel = nil
    }

    private func candidateClosed(reason: String) {
        let reusable = listenerInvite?.persistentID != nil
        guard reusable || (!authenticated && listener != nil) else {
            stop(reason: reason)
            return
        }
        tearDownCandidate()
        invite = listenerInvite
        if !HostInputPermission.granted() {
            canControl = false
            setControlEnabled(false)
        }
        state = waitingForViewerState(reusable: reusable)
    }

    func copyInvite() {
        guard let invite else { return }
        clearCopiedInvite()
        guard let written = HostInvitePasteboard.write(invite.url, to: .general) else { return }
        // Without its record a crash or a kill would leave this copy for good, so it is not kept.
        guard HostInvitePasteboard.saveOwnRecord(changeCount: written) else {
            HostInvitePasteboard.clear(.general, ifStill: written)
            return
        }
        copiedInviteChangeCount = written
        inviteClipboardClear = Task { @MainActor [weak self] in
            // The continuous clock keeps counting while the Mac sleeps, so the copy goes at wake.
            try? await Task.sleep(until: .now + .seconds(HostInvitePasteboard.lifetimeSeconds), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.clearCopiedInvite()
        }
    }

    /// Clears the copied invite now, unless something else was copied since.
    private func clearCopiedInvite() {
        inviteClipboardClear?.cancel()
        inviteClipboardClear = nil
        if let copiedInviteChangeCount {
            HostInvitePasteboard.clear(.general, ifStill: copiedInviteChangeCount)
            HostInvitePasteboard.removeOwnRecord()
        }
        copiedInviteChangeCount = nil
    }

    private func retireListener() {
        guard let listener else { return }
        HostLifecycleLog.record(.retireListener, lifecycleStateBits)
        self.listener = nil
        retiringListener = listener
        listener.cancel()
    }

    private var listenerRetirementPending: Bool {
        #if DEBUG
        if !retiringQuicReplayGroups.isEmpty { return true }
        #endif
        return retiringListener != nil || !retiringLocalListeners.isEmpty
    }

    private func waitForListenerRetirement() async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        // cancel() schedules work inside Network.framework. An asynchronous start
        // must wait for the original listener's actual cancelled notification.
        while listenerRetirementPending {
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    private static func listenerFailureReason(_ error: NWError, reusable: Bool) -> String {
        if case .posix(.EADDRINUSE) = error {
            return "The sharing port is already in use. Wait for the other listener to stop or choose a different port."
        }
        return reusable ? "Could not listen on the Tailscale address and port" : "Could not listen for a viewer"
    }

    private func waitingForViewerState(reusable: Bool) -> String {
        #if DEBUG
        if quicLiveRequested { return "QUIC video test: Waiting for a saved viewer" }
        if transportReplayConfiguration != nil {
            return syntheticTransportLabel + ": Waiting for a saved viewer · No screen or input"
        }
        if syntheticVideoRequested { return "Synthetic 240 fps test: Waiting for a saved viewer" }
        if lanTestEndpoint != nil { return "LAN test: Waiting for a saved viewer" }
        #endif
        return reusable ? "Waiting for a saved viewer on Tailscale" : "Waiting for a viewer"
    }

    #if DEBUG
    private func isLANTestEndpointActive(_ endpoint: HostLocalRouteBinding.Endpoint, reusable: Bool) -> Bool {
        guard reusable, let lanTestInterface else { return false }
        return Self.isActive(endpoint, on: lanTestInterface)
    }

    private var syntheticTransportLabel: String {
        QuicReplayTransport.requested ? "Synthetic QUIC stream test" : "Synthetic transport test"
    }

    private func publishRouteReport(listenerReady: Bool) {
        routeReport?.replace(RouteReport(isDirectLANTest: lanTestEndpoint == nil ? 0 : 1,
                                         listenerReady: listenerReady ? 1 : 0))
    }
    #endif

    private func startListener(address: String, reusableInvite: ConnectionInvite?, display: SCDisplay,
                               sessionID id: UUID) {
        #if DEBUG
        if let endpoint = lanTestEndpoint, !isLANTestEndpointActive(endpoint, reusable: reusableInvite != nil) {
            stop(reason: "LAN test address or interface is no longer active")
            return
        }
        #endif
        do {
            try listen(address: address, reusableInvite: reusableInvite, display: display, sessionID: id)
        } catch let error as NWError {
            handleInitialBindError(error, address: address, reusableInvite: reusableInvite, display: display, sessionID: id)
        } catch {
            stop(reason: "Could not prepare display sharing")
        }
    }

    private func handleInitialBindError(_ error: NWError, address: String, reusableInvite: ConnectionInvite?,
                                        display: SCDisplay, sessionID id: UUID) {
        if case .posix(let code) = error {
            HostLifecycleLog.record(.bindFailed, Int(code.rawValue), lifecycleStateBits)
        } else {
            HostLifecycleLog.record(.bindFailed, 0, lifecycleStateBits)
        }
        let failure = Self.listenerFailureReason(error, reusable: reusableInvite != nil)
        guard let reusableInvite, listenerInvite == nil, channel == nil,
              fixedPortRetry.request(for: error, isRetired: { [weak self] in
                  guard let self, self.sessionID == id else { return false }
                  return self.retiringListener == nil
              }, retry: { [weak self] in
                  guard let self, self.sessionID == id, self.listener == nil,
                        self.listenerInvite == nil, self.channel == nil else { return }
                  self.refreshPermissions()
                  guard self.sessionID == id, self.checkCapturedDisplay() else { return }
                  self.startListener(address: address, reusableInvite: reusableInvite, display: display, sessionID: id)
              }, exhausted: { [weak self] in
                  guard let self, self.sessionID == id, self.listenerInvite == nil, self.channel == nil else { return }
                  self.stop(reason: failure)
              }) else {
            stop(reason: failure)
            return
        }
        retireListener()
        var waitingState = "Waiting for the sharing port"
        #if DEBUG
        if quicLiveRequested {
            waitingState = "QUIC video test: " + waitingState
        } else if transportReplayConfiguration != nil {
            waitingState = syntheticTransportLabel + ": " + waitingState
        } else if syntheticVideoRequested {
            waitingState = "Synthetic 240 fps test: " + waitingState
        } else if lanTestEndpoint != nil {
            waitingState = "LAN test: " + waitingState
        }
        #endif
        if let remaining = fixedPortRetry.remainingSeconds {
            state = waitingState + " (\(remaining) s remaining)"
        } else {
            state = waitingState
        }
    }

    private var canOfferLocalRoutes: Bool {
        #if DEBUG
        if lanTestEndpoint != nil || transportReplayConfiguration != nil { return false }
        #endif
        return allowLocalConnections && listenerInvite?.persistentID != nil && sharing
    }

    private func startLocalRouteListeners(invite: ConnectionInvite, display: SCDisplay, sessionID id: UUID) {
        guard canOfferLocalRoutes, localRouteMonitor == nil else { return }
        localRouteContext = (invite, display, id)
        let monitor = NWPathMonitor()
        localRouteMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
            DispatchQueue.main.async {
                guard let self, let monitor, self.sessionID == id, self.localRouteMonitor === monitor else { return }
                self.localFailedEndpoints.removeAll()
                self.refreshLocalRouteListeners(invite: invite, display: display, sessionID: id)
            }
        }
        monitor.start(queue: listenerQueue)
        refreshLocalRouteListeners(invite: invite, display: display, sessionID: id)
    }

    private func refreshLocalRouteListeners(invite: ConnectionInvite, display: SCDisplay, sessionID id: UUID) {
        guard sessionID == id, canOfferLocalRoutes else { return }
        guard localRouteRefresh == nil else {
            localRouteRefreshPending = true
            return
        }
        let addresses = HostLocalRouteBinding.localAddresses()
        let candidates = HostLocalRouteBinding.boundedCandidates(enabled: true, interfaces: addresses)
        let currentEndpoints = Set(HostLocalRouteBinding.candidates(interfaces: addresses))
        let desired = Set(candidates)
        if let activeLocalRoute, !currentEndpoints.contains(activeLocalRoute.endpoint)
            || !Self.matchesInterface(activeLocalRoute.endpoint, activeLocalRoute.interface) {
            candidateClosed(reason: "The local network address changed")
        }
        for (endpoint, local) in localListeners where !desired.contains(endpoint)
            || !Self.matchesInterface(endpoint, local.interface) {
            retireLocalRouteListener(endpoint)
        }
        sendLocalRouteOfferIfChanged()

        localRouteRefresh = Task { [weak self] in
            guard let self else { return }
            var resolved: [String: NWInterface] = [:]
            for endpoint in candidates {
                guard self.sessionID == id, !Task.isCancelled else { return }
                guard self.localListeners[endpoint] == nil, !self.localFailedEndpoints.contains(endpoint) else { continue }
                if self.localListeners.count + self.retiringLocalListeners.count >= HostLocalRouteBinding.maximumCandidates {
                    // The cancelled callback frees this slot and triggers the waiting refresh.
                    self.localRouteRefreshPending = !self.retiringLocalListeners.isEmpty
                    break
                }
                let interface: NWInterface?
                if let known = resolved[endpoint.interfaceName] {
                    interface = known
                } else {
                    interface = await HostLANInterfaceLookup.resolve(name: endpoint.interfaceName)
                }
                guard self.sessionID == id, !Task.isCancelled else { return }
                guard let interface, Self.isActive(endpoint, on: interface) else {
                    self.localFailedEndpoints.insert(endpoint)
                    continue
                }
                resolved[endpoint.interfaceName] = interface
                self.bindLocalRouteListener(endpoint, interface: interface, invite: invite,
                                            display: display, sessionID: id)
            }
            self.localRouteRefresh = nil
            if self.localRouteRefreshPending && self.retiringLocalListeners.isEmpty {
                self.resumePendingLocalRouteRefresh()
            }
        }
    }

    private static func matchesInterface(_ endpoint: HostLocalRouteBinding.Endpoint, _ interface: NWInterface) -> Bool {
        interface.name == endpoint.interfaceName && interface.index == Int(if_nametoindex(endpoint.interfaceName))
    }

    private static func isActive(_ endpoint: HostLocalRouteBinding.Endpoint, on interface: NWInterface) -> Bool {
        matchesInterface(endpoint, interface) && HostLocalRouteBinding.candidates(interfaces: HostLocalRouteBinding.localAddresses()).contains(endpoint)
    }

    private func resumePendingLocalRouteRefresh() {
        guard localRouteRefreshPending, localRouteRefresh == nil,
              let context = localRouteContext, context.id == sessionID, canOfferLocalRoutes else { return }
        localRouteRefreshPending = false
        refreshLocalRouteListeners(invite: context.invite, display: context.display, sessionID: context.id)
    }

    private func bindLocalRouteListener(_ endpoint: HostLocalRouteBinding.Endpoint, interface: NWInterface,
                                        invite: ConnectionInvite, display: SCDisplay, sessionID id: UUID) {
        let parameters = SecureChannel.tcpParameters()
        let ephemeral = ephemeralLocalEndpoints.contains(endpoint)
        let preferredPort = HostLocalRouteBinding.preferredPort(address: endpoint.address, servicePort: invite.port)
        let port = ephemeral ? .any : preferredPort
        HostLocalRouteBinding.configure(parameters: parameters, endpoint: endpoint, interface: interface, port: port)
        let listener: NWListener
        do { listener = try NWListener(using: parameters, on: .any) }
        catch {
            if let error = error as? NWError,
               HostLocalRouteBinding.shouldFallbackToEphemeral(error: error, alreadyEphemeral: ephemeral) {
                ephemeralLocalEndpoints.insert(endpoint)
                localRouteRefreshPending = true
            } else { localFailedEndpoints.insert(endpoint) }
            return
        }
        localListeners[endpoint] = LocalListener(listener: listener, interface: interface)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            DispatchQueue.main.async {
                guard let self, let listener else { return }
                if case .cancelled = state,
                   self.retiringLocalListeners.removeValue(forKey: ObjectIdentifier(listener)) != nil {
                    // Old-session cancellation may free slots needed by a new
                    // Stop/Start cycle. Resume only the currently authorized context.
                    self.resumePendingLocalRouteRefresh()
                    return
                }
                guard self.sessionID == id, self.localListeners[endpoint]?.listener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue, port != 0, Self.isActive(endpoint, on: interface) else {
                        self.localFailedEndpoints.insert(endpoint)
                        self.retireLocalRouteListener(endpoint)
                        self.sendLocalRouteOfferIfChanged()
                        return
                    }
                    self.localListeners[endpoint]?.readyPort = port
                    self.sendLocalRouteOfferIfChanged()
                case .waiting(let error), .failed(let error):
                    if HostLocalRouteBinding.shouldFallbackToEphemeral(error: error, alreadyEphemeral: ephemeral) {
                        self.ephemeralLocalEndpoints.insert(endpoint)
                        self.localRouteRefreshPending = true
                    } else { self.localFailedEndpoints.insert(endpoint) }
                    self.retireLocalRouteListener(endpoint)
                    self.sendLocalRouteOfferIfChanged()
                case .cancelled:
                    self.localListeners.removeValue(forKey: endpoint)
                    self.sendLocalRouteOfferIfChanged()
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            // Share the primary listener's serial admission path so local
            // connections cannot accumulate as pending main-queue jobs.
            DispatchQueue.main.sync {
                guard let self, let listener, self.sessionID == id, self.channel == nil,
                      self.canOfferLocalRoutes, let current = self.localListeners[endpoint],
                      current.listener === listener, current.readyPort != nil, Self.isActive(endpoint, on: interface) else {
                    connection.cancel()
                    return
                }
                guard HostPeerAddressPolicy.allows(connection.endpoint) else {
                    self.refuseOutsidePeer(connection, reusable: true)
                    return
                }
                self.state = "Authenticating local viewer"
                let route = LocalConnectionRoute(endpoint: endpoint, interface: interface)
                self.openChannel(connection, invite: invite, display: display, sessionID: id, localRoute: route)
            }
        }
        listener.start(queue: listenerQueue)
    }

    private func retireLocalRouteListener(_ endpoint: HostLocalRouteBinding.Endpoint) {
        guard let local = localListeners.removeValue(forKey: endpoint) else { return }
        retiringLocalListeners[ObjectIdentifier(local.listener)] = local.listener
        local.listener.cancel()
    }

    private func stopLocalRouteListeners() {
        localRouteContext = nil
        ephemeralLocalEndpoints.removeAll()
        localRouteRefresh?.cancel()
        localRouteRefresh = nil
        localRouteRefreshPending = false
        localFailedEndpoints.removeAll()
        localRouteMonitor?.cancel()
        localRouteMonitor = nil
        for endpoint in Array(localListeners.keys) { retireLocalRouteListener(endpoint) }
    }

    private func receiveLocalRouteControl(_ data: Data) {
        guard authenticated, listenerInvite?.persistentID != nil, !subscribedToLocalRoutes,
              let control = try? LocalRouteControl.decode(data), case .request = control else { return }
        subscribedToLocalRoutes = true
        sendLocalRouteOfferIfChanged()
    }

    private func sendLocalRouteOfferIfChanged() {
        guard subscribedToLocalRoutes, authenticated, let channel, listenerInvite != nil else { return }
        let endpoints = canOfferLocalRoutes
            ? HostLocalRouteBinding.boundedCandidates(enabled: true, interfaces: HostLocalRouteBinding.localAddresses())
            : []
        let offer = endpoints.compactMap { endpoint -> LocalRouteCandidate? in
            guard let local = localListeners[endpoint], let port = local.readyPort,
                  Self.matchesInterface(endpoint, local.interface) else { return nil }
            return LocalRouteCandidate(address: endpoint.address, port: port)
        }
        guard offer != lastLocalRouteOffer, let data = try? LocalRouteControl.offer(offer).encode() else { return }
        lastLocalRouteOffer = offer
        channel.send(.status(data))
    }

    private func listen(address: String, reusableInvite: ConnectionInvite?, display: SCDisplay,
                        sessionID id: UUID) throws {
        #if DEBUG
        let parameters: NWParameters
        if QuicReplayTransport.requested {
            let replay = transportReplayConfiguration != nil
            guard lanTestEndpoint != nil, reusableInvite != nil,
                  replay != quicLiveRequested else {
                throw RemoteError.invalid("Invalid QUIC live-video or replay test configuration.")
            }
            parameters = try QuicReplayTransport.serverParameters()
        } else {
            parameters = SecureChannel.tcpParameters()
        }
        #else
        let parameters = SecureChannel.tcpParameters()
        #endif
        if let reusableInvite, let port = NWEndpoint.Port(rawValue: reusableInvite.port) {
            #if DEBUG
            let bindAddress = lanTestEndpoint?.address ?? reusableInvite.host
            if lanTestEndpoint != nil {
                guard let lanTestInterface else { throw NWError.posix(.EADDRNOTAVAIL) }
                parameters.requiredInterface = lanTestInterface
            }
            #else
            let bindAddress = reusableInvite.host
            #endif
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(bindAddress), port: port)
        }
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            DispatchQueue.main.async {
                guard let self, let listener else { return }
                if case .cancelled = state, self.retiringListener === listener {
                    HostLifecycleLog.record(.listenerCancelled, self.lifecycleStateBits)
                    self.retiringListener = nil
                    return
                }
                guard self.listener === listener, self.sessionID == id else { return }
                switch state {
                case .ready:
                    #if DEBUG
                    if let endpoint = self.lanTestEndpoint,
                       !self.isLANTestEndpointActive(endpoint, reusable: reusableInvite != nil) {
                        self.stop(reason: "LAN test address or interface is no longer active")
                        return
                    }
                    #endif
                    guard !self.fixedPortRetry.expired else {
                        self.stop(reason: Self.listenerFailureReason(.posix(.EADDRINUSE), reusable: reusableInvite != nil))
                        return
                    }
                    self.fixedPortRetry.cancel()
                    guard let port = listener.port?.rawValue else {
                        self.stop(reason: "Could not read the local port")
                        return
                    }
                    do {
                        guard self.listenerInvite == nil else { return }
                        if let reusableInvite, reusableInvite.port != port {
                            self.stop(reason: "Could not bind the Tailscale port")
                            return
                        }
                        let invitation = try reusableInvite ?? ConnectionInvite.make(host: address, port: port)
                        self.listenerInvite = invitation
                        self.invite = invitation
                        self.state = self.waitingForViewerState(reusable: reusableInvite != nil)
                        #if DEBUG
                        self.publishRouteReport(listenerReady: true)
                        #endif
                        HostLifecycleLog.record(.listenerReady, self.lifecycleStateBits)
                        if let reusableInvite {
                            self.startLocalRouteListeners(invite: reusableInvite, display: display, sessionID: id)
                        }
                    } catch {
                        self.stop(reason: "Could not create a pairing invite")
                    }
                case .waiting(.posix(.EADDRINUSE)):
                    self.handleInitialBindError(.posix(.EADDRINUSE), address: address, reusableInvite: reusableInvite,
                                                display: display, sessionID: id)
                case .failed(let error):
                    self.handleInitialBindError(error, address: address, reusableInvite: reusableInvite,
                                                display: display, sessionID: id)
                default:
                    break
                }
            }
        }
        #if DEBUG
        if QuicReplayTransport.requested {
            listener.newConnectionGroupHandler = { [weak self, weak listener] group in
                DispatchQueue.main.sync {
                    guard let self, let listener, self.listener === listener, self.sessionID == id,
                          self.channel == nil, self.quicReplayGroup == nil,
                          self.retiringQuicReplayGroups.isEmpty, let invite = self.listenerInvite,
                          let endpoint = self.lanTestEndpoint,
                          self.isLANTestEndpointActive(endpoint, reusable: invite.persistentID != nil) else {
                        group.cancel()
                        return
                    }
                    self.acceptQuicReplayGroup(group, invite: invite, display: display, sessionID: id)
                }
            }
        } else {
            installTCPConnectionHandler(listener, display: display, sessionID: id)
        }
        #else
        installTCPConnectionHandler(listener, display: display, sessionID: id)
        #endif
        listener.start(queue: listenerQueue)
    }

    /// Sharing keeps waiting; the note tells the owner that a connection came from an
    /// address that is not private. The address is not shown or logged.
    private func refuseOutsidePeer(_ connection: NWConnection, reusable: Bool) {
        connection.cancel()
        state = waitingForViewerState(reusable: reusable) + " · Refused a connection from a non-private address"
    }

    private func installTCPConnectionHandler(_ listener: NWListener, display: SCDisplay, sessionID id: UUID) {
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            DispatchQueue.main.sync {
                guard let self, let listener, self.listener === listener, self.sessionID == id,
                      self.channel == nil, let invite = self.listenerInvite else {
                    connection.cancel()
                    return
                }
                guard HostPeerAddressPolicy.allows(connection.endpoint) else {
                    self.refuseOutsidePeer(connection, reusable: invite.persistentID != nil)
                    return
                }
                #if DEBUG
                if let endpoint = self.lanTestEndpoint,
                   !self.isLANTestEndpointActive(endpoint, reusable: invite.persistentID != nil) {
                    connection.cancel()
                    self.stop(reason: "LAN test address or interface is no longer active")
                    return
                }
                #endif
                self.state = "Authenticating viewer"
                self.openChannel(connection, invite: invite, display: display, sessionID: id)
            }
        }
    }

    #if DEBUG
    private func acceptQuicReplayGroup(_ group: NWConnectionGroup, invite: ConnectionInvite,
                                       display: SCDisplay, sessionID id: UUID) {
        quicReplayGroup = group
        quicReplayStreamAccepted = false
        group.stateUpdateHandler = { [weak self, weak group] state in
            DispatchQueue.main.async {
                guard let self, let group else { return }
                if case .cancelled = state,
                   self.retiringQuicReplayGroups.removeValue(forKey: ObjectIdentifier(group)) != nil { return }
                guard self.sessionID == id, self.quicReplayGroup === group else { return }
                switch state {
                case .failed, .cancelled:
                    self.candidateClosed(reason: "Synthetic QUIC connection ended")
                default:
                    break
                }
            }
        }
        group.newConnectionHandler = { [weak self, weak group] connection in
            DispatchQueue.main.sync {
                guard let self, let group, self.sessionID == id, self.quicReplayGroup === group,
                      !self.quicReplayStreamAccepted, self.channel == nil,
                      let endpoint = self.lanTestEndpoint,
                      self.isLANTestEndpointActive(endpoint, reusable: invite.persistentID != nil) else {
                    connection.cancel()
                    return
                }
                // Group stream limits permit one client bidirectional stream and
                // no unidirectional streams. QUIC metadata appears only after start.
                self.quicReplayStreamAccepted = true
                if self.quicLiveRequested { self.state = "QUIC video test: Authenticating viewer" }
                self.quicReplayGroupDeadline?.cancel()
                self.quicReplayGroupDeadline = nil
                self.openChannel(connection, invite: invite, display: display, sessionID: id)
            }
        }
        group.start(queue: listenerQueue)
        quicReplayGroupDeadline = Task { [weak self, weak group] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, let group, self.sessionID == id, self.quicReplayGroup === group,
                  !self.quicReplayStreamAccepted else { return }
            self.candidateClosed(reason: "Synthetic QUIC stream timed out")
        }
    }

    private func retireQuicReplayGroup() {
        quicReplayGroupDeadline?.cancel()
        quicReplayGroupDeadline = nil
        quicReplayStreamAccepted = false
        guard let group = quicReplayGroup else { return }
        quicReplayGroup = nil
        retiringQuicReplayGroups[ObjectIdentifier(group)] = group
        group.cancel()
    }
    #endif

    private func connectRelay(host: String, port: UInt16, display: SCDisplay, sessionID id: UUID) throws {
        var invite = try ConnectionInvite.make(host: host, port: port)
        let roomToken = try randomBytes(count: 16).base64URL
        let ticketToken = try randomBytes(count: 32).base64URL
        invite.relay = true
        invite.room = roomToken
        invite.ticket = ticketToken
        _ = try ConnectionInvite.parse(invite.url)
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw RemoteError.invalid("Invalid relay port.")
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: SecureChannel.tcpParameters())
        state = "Connecting to relay"
        openChannel(connection, invite: invite, display: display, sessionID: id,
                    prelude: "8REMOTE1 host \(roomToken) \(ticketToken)\n")
    }

    private func openChannel(_ connection: NWConnection, invite: ConnectionInvite, display: SCDisplay,
                             sessionID id: UUID, prelude: String? = nil, localRoute: LocalConnectionRoute? = nil) {
        let channel = SecureChannel(connection: connection, role: .host, secret: invite.key, relayPrelude: prelude)
        self.channel = channel
        let candidate = UUID()
        #if DEBUG
        channel.exportsLiveMedia = liveMediaRequested && quicLiveRequested && lanTestEndpoint != nil
        if let configuration = transportReplayConfiguration {
            openTransportReplay(channel, configuration: configuration, sessionID: id, candidateID: candidate)
            return
        }
        #endif
        let feedbackRoute = HostVideoFeedbackRoute<HostCapture>()
        self.feedbackRoute = feedbackRoute
        let inputDelivery = HostInputDelivery()
        self.inputDelivery = inputDelivery
        candidateID = candidate
        activeLocalRoute = localRoute
        peerRequestedHEVC = false
        peerRequestedUDPMedia = false
        peerRequestedUDPV2Caps = 0
        peerRequestedUDPInput = false
        peerRequestedHostTelemetry = false
        activePeerAddress = invite.relay ? nil : UDPPeerAddress.from(connection.endpoint)
        activeSessionInvite = invite
        if invite.relay {
            channel.onRelayReady = { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.sessionID == id, self.candidateID == candidate,
                          !self.authenticated else { return }
                    self.invite = invite
                    self.state = "Waiting for a relay viewer"
                }
            }
        }
        channel.onReady = { [weak self, weak channel] in
            DispatchQueue.main.async {
                guard let self, let channel, self.sessionID == id, self.candidateID == candidate else { return }
                self.beginStreaming(display: display, channel: channel, sessionID: id, candidateID: candidate,
                                    localRoute: localRoute)
            }
        }
        // SecureChannel serializes these callbacks. Admit only one capability
        // request without waiting for the main actor or delaying the pong.
        var admittedLocalRouteRequest = false
        var admittedLocalCursorRequest = false
        var admittedCodecRequest = false
        var admittedRelativeMouseRequest = false
        var admittedUDPV2Request = false
        var lastUDPMediaRequestNs: UInt64 = 0
        var admittedUDPInputRequest = false
        var admittedTelemetryRequest = false
        let isRelay = invite.relay
        channel.onPing = { [weak self, weak channel] data in
            if !admittedLocalRouteRequest, LocalRouteControl.matches(data),
               let request = try? LocalRouteControl.decode(data), case .request = request {
                admittedLocalRouteRequest = true
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.receiveLocalRouteControl(data)
                }
                return
            }
            if !admittedLocalCursorRequest, LocalCursorControl.matches(data),
               let request = try? LocalCursorControl.decode(data), case .request = request {
                admittedLocalCursorRequest = true
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.capture?.enableLocalCursor()
                }
                return
            }
            if !admittedCodecRequest, VideoCodecControl.matches(data),
               let request = try? VideoCodecControl.decode(data), case .requestHEVC = request {
                admittedCodecRequest = true
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.peerRequestedHEVC = true
                    #if DEBUG
                    let allowHEVC = !self.syntheticVideoRequested && !self.liveMediaRequested
                    #else
                    let allowHEVC = !self.syntheticVideoRequested
                    #endif
                    if allowHEVC, self.preferHEVC, HostVideoEncoder.supportsHardwareHEVC {
                        self.capture?.setCodec(.hevc)
                    }
                }
                return
            }
            if !admittedRelativeMouseRequest, RelativeMouseControl.matches(data),
               let request = try? RelativeMouseControl.decode(data), case .request = request {
                admittedRelativeMouseRequest = true
                channel?.send(.status(RelativeMouseControl.accepted.encode()))
                return
            }
            if !isRelay, !admittedUDPV2Request, UDPMediaV2Control.matches(data),
               let request = try? UDPMediaV2Control.decode(data), case .request(let caps) = request {
                admittedUDPV2Request = true
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.peerRequestedUDPV2Caps = caps
                    guard !self.syntheticVideoRequested else { return }
                    #if DEBUG
                    guard !self.liveMediaRequested, self.transportReplayConfiguration == nil else { return }
                    #endif
                    self.capture?.configureUDPV2(requestedCaps: caps)
                }
                return
            }
            if !isRelay, UDPMediaControl.matches(data),
               let request = try? UDPMediaControl.decode(data), case .request = request {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                guard lastUDPMediaRequestNs == 0 || (nowNs >= lastUDPMediaRequestNs && nowNs - lastUDPMediaRequestNs >= 1_000_000_000) else {
                    return
                }
                lastUDPMediaRequestNs = nowNs
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.peerRequestedUDPMedia = true
                    guard !self.syntheticVideoRequested, let peer = self.activePeerAddress,
                          let currentInvite = self.activeSessionInvite, !currentInvite.relay else { return }
                    #if DEBUG
                    guard !self.liveMediaRequested, self.transportReplayConfiguration == nil else { return }
                    #endif
                    self.capture?.enableUDPMedia(
                        secret: currentInvite.key,
                        expectedPeer: peer,
                        preferredPort: Self.preferredUDPPort(for: currentInvite)
                    )
                }
                return
            }
            if !isRelay, !admittedUDPInputRequest, UDPInputControl.matches(data),
               let request = try? UDPInputControl.decode(data), case .request = request {
                admittedUDPInputRequest = true
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.peerRequestedUDPInput = true
                    guard !self.syntheticVideoRequested else { return }
                    #if DEBUG
                    guard !self.liveMediaRequested, self.transportReplayConfiguration == nil else { return }
                    #endif
                    self.capture?.enableUDPInput()
                }
                return
            }
            if !admittedTelemetryRequest, HostTelemetryControl.matches(data),
               let request = try? HostTelemetryControl.decode(data), case .request = request {
                admittedTelemetryRequest = true
                DispatchQueue.main.async {
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.peerRequestedHostTelemetry = true
                    self.capture?.enableHostTelemetry()
                }
                return
            }
        }
        channel.onHostInputReadResume = { inputDelivery.resumeReading() }
        let syntheticVideo = syntheticVideoRequested
        channel.onHostInput = { [weak self, weak channel] data, resume in
            guard !syntheticVideo else { return false }
            let receivedAt = DispatchTime.now().uptimeNanoseconds
            switch inputDelivery.admit() {
            case .accepted(let ticket):
                DispatchQueue.main.async {
                    defer { inputDelivery.complete() }
                    guard inputDelivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.receiveInput(data, receivedAt: receivedAt, delivery: inputDelivery, ticket: ticket)
                }
                let paused = inputDelivery.pauseIfFull(resume)
                if paused { HostLifecycleLog.record(.inputReadPaused) }
                return paused
            case .overflow:
                HostLifecycleLog.record(.inputQueueFull)
                channel?.close()
                resume(false)
                return true
            case .retired:
                resume(false)
                return true
            }
        }
        channel.onMessage = { [weak self] message in
            if case .status(let data) = message,
               case .decoded(let timestampUs) = try? VideoFeedback.decode(data) {
                switch feedbackRoute.destination() {
                case .capture(let capture):
                    capture.acknowledgeDecodedFrame(timestampUs: timestampUs)
                    return
                case .retired:
                    return
                case .main:
                    break
                }
            }
            if case .status(let data) = message, UDPMediaControl.matches(data),
               let control = try? UDPMediaControl.decode(data) {
                if case .keyframeRequest = control {
                    switch feedbackRoute.destination() {
                    case .capture(let capture):
                        capture.requestUDPKeyframe()
                        return
                    case .retired:
                        return
                    case .main:
                        break
                    }
                } else if case .disable = control {
                    switch feedbackRoute.destination() {
                    case .capture(let capture):
                        capture.disableUDPMediaFromPeer()
                        return
                    case .retired:
                        return
                    case .main:
                        break
                    }
                }
            }
            DispatchQueue.main.sync {
                guard inputDelivery.isActive(), let self, self.sessionID == id,
                      self.candidateID == candidate else { return }
                self.receive(message)
            }
        }
        channel.onClose = { [weak self] reason in
            inputDelivery.retire()
            HostLifecycleLog.record(.closeReceived, HostLifecycleLog.channelCloseCode(reason))
            DispatchQueue.main.async {
                guard let self else { return }
                HostLifecycleLog.record(.closeDelivered, HostLifecycleLog.channelCloseCode(reason),
                                        self.gracefulPeerStop?.candidateID == candidate ? 1 : 0,
                                        self.lifecycleStateBits)
                if self.gracefulPeerStop?.candidateID == candidate {
                    self.gracefulPeerStop?.notice.finish(close: false)
                    self.gracefulPeerStop = nil
                }
                guard self.sessionID == id, self.candidateID == candidate else { return }
                self.candidateClosed(reason: inputDelivery.didOverflow() ? "Viewer input queue overloaded" : reason)
            }
        }
        channel.start()
    }

    #if DEBUG
    private func openTransportReplay(_ channel: SecureChannel, configuration: HostTransportReplay.Configuration,
                                     sessionID id: UUID, candidateID candidate: UUID) {
        candidateID = candidate
        let replay = HostTransportReplay(configuration: configuration, directLAN: lanTestEndpoint != nil,
                                         channel: channel, transportKind: QuicReplayTransport.requested ? 1 : 0) { [weak self] complete in
            DispatchQueue.main.async {
                guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                self.state = self.syntheticTransportLabel + (complete ? " complete" : " incomplete")
            }
        }
        transportReplay = replay
        state = syntheticTransportLabel + ": Authenticating viewer · No screen or input"
        channel.onReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                self.authenticated = true
                self.invite = nil
                self.state = self.syntheticTransportLabel + " running · No screen or input"
            }
            replay.authorized()
        }
        channel.onMessage = { message in replay.receive(message) }
        channel.onClose = { [weak self] reason in
            replay.cancel()
            DispatchQueue.main.async {
                guard let self else { return }
                if self.gracefulPeerStop?.candidateID == candidate {
                    self.gracefulPeerStop?.notice.finish(close: false)
                    self.gracefulPeerStop = nil
                }
                guard self.sessionID == id, self.candidateID == candidate else { return }
                self.candidateClosed(reason: reason)
            }
        }
        channel.start()
    }
    #endif

    #if DEBUG
    private func scheduleTestDrop(sessionID id: UUID, candidateID candidate: UUID) {
        guard let seconds = Self.testDropDelay, !Self.testDropUsed, testDropTask == nil,
              listenerInvite?.persistentID != nil, lanTestEndpoint == nil, transportReplayConfiguration == nil else { return }
        testDropTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.sessionID == id, self.candidateID == candidate,
                  self.authenticated, self.hasSentFrame, self.channel != nil, !Self.testDropUsed else { return }
            Self.testDropUsed = true
            self.testDropTask = nil
            HostLifecycleLog.record(.testConnectionDropped, seconds, self.lifecycleStateBits)
            self.candidateClosed(reason: "Test connection interrupted")
        }
    }
    #endif

    private func beginStreaming(display: SCDisplay, channel: SecureChannel, sessionID id: UUID,
                                candidateID candidate: UUID, localRoute: LocalConnectionRoute?) {
        guard !authenticated, checkCapturedDisplay(), let capturedDisplay else { return }
        if !syntheticVideoRequested {
            guard inputGuard.begin() != 0 else {
                stop(reason: "Could not initialize input validation")
                return
            }
            input = HostInput(bounds: capturedDisplay.bounds)
        }
        authenticated = true
        invite = nil
        let reusable = listenerInvite?.persistentID != nil
        if !reusable {
            retireListener()
            listenerInvite = nil
        }
        presentationMetrics.sentFrames = 0
        presentationMetrics.executedInputs = 0
        actualExecutedInputs = 0
        inputSample = InputSample()
        state = localRoute != nil ? "Starting capture over local network" : "Starting capture"
        #if DEBUG
        if syntheticVideoRequested { state = "Synthetic 240 fps test: Starting source" }
        if quicLiveRequested { state = "QUIC video test: Starting capture" }
        if let run = input?.typingBenchmarkRunID {
            channel.send(.status(Data("8RTYPE1:\(run)".utf8)))
        }
        let media: DebugQuicMediaEndpoint?
        do {
            if liveMediaRequested {
                guard let address = lanTestEndpoint?.address, let pairing = listenerInvite, reusable else {
                    throw RemoteError.invalid("Live QUIC media requires a local saved pairing.")
                }
                let environment = try channel.liveMediaEnvironment(address: address, basePort: pairing.port)
                let hedgeKeyframe: ((Data, @escaping (Bool) -> Void) -> Void)?
                let trialEnvironment = ProcessInfo.processInfo.environment
                if trialEnvironment["EIGHTREMOTE_QUIC_IDR_HEDGE"] == "1",
                   trialEnvironment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1",
                   trialEnvironment["EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS"] == "1",
                   QuicReplayTransport.requested, quicLiveRequested {
                    hedgeKeyframe = { [weak self, weak channel] bytes, completion in
                        DispatchQueue.main.async {
                            guard let self, self.sessionID == id, self.candidateID == candidate,
                                  let channel else { completion(false); return }
                            channel.send(.video(bytes), completion: completion)
                        }
                    }
                } else {
                    hedgeKeyframe = nil
                }
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                media = try DebugQuicMediaEndpoint(environment: environment, fixture: nil,
                    reportURL: directory.appendingPathComponent("live-media-host.json"), liveSource: true, liveMode: true,
                    hedgeKeyframe: hedgeKeyframe,
                    onReady: { [weak self] in
                        DispatchQueue.main.async {
                            guard let self, self.sessionID == id, self.candidateID == candidate,
                                  let capture = self.capture else { return }
                            self.startDisplayCapture(capture, sessionID: id, candidateID: candidate)
                        }
                    }, requestKeyframe: { [weak self] in
                        DispatchQueue.main.async {
                            guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                            self.capture?.requestRecoveryKeyframe()
                        }
                    }, onEnd: { [weak self] _ in
                        DispatchQueue.main.async {
                            guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                            self.candidateClosed(reason: "Live QUIC media connection ended")
                        }
                    })
            } else {
                media = nil
            }
        } catch {
            candidateClosed(reason: "Could not configure authenticated live QUIC media")
            return
        }
        liveMedia = media
        #endif
        #if DEBUG
        let tcpCaptureTransport = !QuicReplayTransport.requested
        let useHEVC = preferHEVC && peerRequestedHEVC && HostVideoEncoder.supportsHardwareHEVC
            && !syntheticVideoRequested && !liveMediaRequested
        #else
        let tcpCaptureTransport = true
        let useHEVC = preferHEVC && peerRequestedHEVC && HostVideoEncoder.supportsHardwareHEVC
            && !syntheticVideoRequested
        #endif
        let displayRefreshHz = Self.displayRefreshRate(for: display.displayID)
        let capture = HostCapture(display: display, quality: streamQuality, frameRate: streamFrameRate,
                                  lowerLatency: lowerLatency, adaptive: adaptive60,
                                  fastNativeEncoder: fastNativeEncoder,
                                  initialCodec: useHEVC ? .hevc : .h264,
                                  tcpTransport: tcpCaptureTransport,
                                  syntheticVideo: syntheticVideoRequested,
                                  displayRefreshHz: displayRefreshHz) { [weak channel] data, completion in
            #if DEBUG
            if let media {
                guard let packet = try? VideoPacket.decode(data) else { completion(nil); return }
                media.submitLive(packet, completion: completion)
                return
            }
            #endif
            guard let channel else {
                completion(nil)
                return
            }
            channel.send(.video(data)) { success in
                completion(success ? data.count : nil)
            }
        } acceptVideoFeedback: { [weak channel] completion in
            guard let channel else {
                completion(false)
                return
            }
            channel.send(.status(VideoFeedback.accepted.encode()), completion: completion)
        } onTransportFailure: { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                self.candidateClosed(reason: reason)
            }
        } onFirstFrame: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                self.hasSentFrame = true
                self.presentationMetrics.sentFrames = max(self.presentationMetrics.sentFrames, 1)
                if let capture = self.capture {
                    self.presentationMetrics.captureResolution = "\(capture.width) × \(capture.height)"
                }
                self.firstFrameDeadline?.cancel()
                self.firstFrameDeadline = nil
                if localRoute != nil {
                    self.state = "Streaming main display over local network"
                } else if reusable {
                    self.state = "Streaming main display over Tailscale"
                } else {
                    self.state = "Streaming main display"
                }
                #if DEBUG
                if self.syntheticVideoRequested {
                    self.state = "Synthetic 240 fps test: Streaming generated video"
                } else if self.quicLiveRequested {
                    self.state = "QUIC video test: Streaming main display"
                } else if self.lanTestEndpoint != nil {
                    self.state = "LAN test: Streaming main display"
                }
                self.scheduleTestDrop(sessionID: id, candidateID: candidate)
                #endif
            }
        } onFailure: { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                self.stop(reason: reason)
            }
        } onMetrics: { [weak self] metrics in
            DispatchQueue.main.async {
                guard let self, self.sessionID == id, self.candidateID == candidate else { return }
                #if DEBUG
                let trace = self.scrollCommandTrace
                let metricsStart = trace.map { _ in DispatchTime.now().uptimeNanoseconds }
                defer {
                    if let metricsStart { trace?.recordMainWork(kind: 3, startNs: metricsStart) }
                }
                #endif
                self.presentationMetrics.videoMetrics = metrics
                #if DEBUG
                self.performanceReport?.append(metrics, generation: candidate)
                #endif
                self.presentationMetrics.sentFrames = metrics.totalSentFrames
                self.publishInputMetrics()
            }
        }
        guard let capture else {
            stop(reason: "Could not determine the display capture dimensions")
            return
        }
        capture.onCursorUpdate = { [weak channel] update in
            if let data = try? update.encode() {
                channel?.send(.status(data))
            }
        }
        capture.onCodecChanged = { [weak channel] codec in
            if codec == .hevc {
                channel?.send(.status(VideoCodecControl.acceptedHEVC.encode()))
            }
        }
        capture.onControlStatus = { [weak channel] data in
            channel?.send(.status(data))
        }
        capture.setRemoteControlActive(controlEnabled)
        #if DEBUG
        let allowUDPTransport = !syntheticVideoRequested && !liveMediaRequested && transportReplayConfiguration == nil
        #else
        let allowUDPTransport = !syntheticVideoRequested
        #endif
        if allowUDPTransport, let delivery = inputDelivery {
            let udpInputLock = NSLock()
            var udpInputPending = 0
            capture.onUDPInput = { [weak self] data, _ in
                let receivedAt = DispatchTime.now().uptimeNanoseconds
                udpInputLock.lock()
                guard udpInputPending < 8 else {
                    udpInputLock.unlock()
                    return
                }
                udpInputPending += 1
                udpInputLock.unlock()
                DispatchQueue.main.async {
                    defer {
                        udpInputLock.lock()
                        udpInputPending = max(0, udpInputPending - 1)
                        udpInputLock.unlock()
                    }
                    guard delivery.isActive(), let self, self.sessionID == id,
                          self.candidateID == candidate else { return }
                    self.receiveUDPInput(data, receivedAt: receivedAt)
                }
            }
            if peerRequestedUDPV2Caps != 0 {
                capture.configureUDPV2(requestedCaps: peerRequestedUDPV2Caps)
            }
            if peerRequestedUDPInput {
                capture.enableUDPInput()
            }
            if peerRequestedUDPMedia, let peer = activePeerAddress,
               let currentInvite = activeSessionInvite, !currentInvite.relay {
                capture.enableUDPMedia(
                    secret: currentInvite.key,
                    expectedPeer: peer,
                    preferredPort: Self.preferredUDPPort(for: currentInvite)
                )
            }
        }
        if peerRequestedHostTelemetry {
            capture.enableHostTelemetry()
        }
        self.capture = capture
        #if DEBUG
        performanceReport?.beginSession(candidate)
        scrollCommandTrace = HostScrollCommandTrace()
        inputReportStarted = inputSample.started
        inputPerformanceReport?.beginSession(candidate)
        if let media {
            let decodedCredits = ProcessInfo.processInfo.environment["EIGHTREMOTE_QUIC_DECODED_CREDITS"] == "1"
            capture.enableLiveMediaAdmission(decodedCredits: decodedCredits)
            if decodedCredits {
                media.installLiveDecodedFeedback { [weak capture] timestamp in
                    capture?.acknowledgeLiveDependent(through: timestamp)
                }
            }
        }
        #endif
        if videoFeedbackRequested { connectVideoFeedback(to: capture) }
        firstFrameDeadline = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            guard let self, self.sessionID == id, self.candidateID == candidate, !self.hasSentFrame else { return }
            self.stop(reason: "Timed out waiting for the first display frame")
        }
        #if DEBUG
        if let media {
            do {
                try media.start()
                channel.send(.status(Data("8RMEDIA1".utf8))) { success in if !success { channel.close() } }
            } catch {
                candidateClosed(reason: "Could not start live QUIC media on the Wi-Fi endpoint")
            }
            return
        }
        #endif
        startDisplayCapture(capture, sessionID: id, candidateID: candidate)
    }

    private func startDisplayCapture(_ capture: HostCapture, sessionID id: UUID, candidateID candidate: UUID) {
        streamStartup = Task { [weak self] in
            do {
                try await capture.start()
                if let self, self.sessionID == id, self.candidateID == candidate, !self.hasSentFrame {
                    self.state = self.syntheticVideoRequested
                        ? "Synthetic 240 fps test: Waiting for the first frame" : "Waiting for the first display frame"
                }
            } catch let error as HostVideoEncoder.EncoderError {
                if let self, self.sessionID == id, self.candidateID == candidate { self.stop(reason: error.localizedDescription) }
            } catch {
                if let self, self.sessionID == id, self.candidateID == candidate {
                    self.stop(reason: self.syntheticVideoRequested
                              ? "Could not start the synthetic 240 fps source" : "Could not start display capture")
                }
            }
        }
    }

    private func publishInputMetrics() {
        let now = DispatchTime.now().uptimeNanoseconds
        let duration = Double(now - inputSample.started) / 1_000_000_000
        guard duration > 0 else { return }
        let scrollPostCounts = input?.takeScrollMetrics()
        presentationMetrics.executedInputs = actualExecutedInputs
        presentationMetrics.inputMetrics = InputMetrics(eventsPerSecond: Double(inputSample.mainWait.count) / duration,
                                    scrollsPerSecond: Double(inputSample.scrolls) / duration,
                                    nonzeroScrolls: scrollPostCounts?.nonzero ?? 0,
                                    roundedZeroScrolls: scrollPostCounts?.roundedZero ?? 0,
                                    mainWait: inputSample.mainWait,
                                    handling: inputSample.handling)
        #if DEBUG
        if let inputPerformanceReport, let candidateID, let inputReportStarted {
            let sample = InputDiagnosticSample(
                elapsedSeconds: Double(now - inputReportStarted) / 1_000_000_000,
                sampleSeconds: duration,
                receivedInputMessages: inputSample.mainWait.count,
                validatedInputMessages: inputSample.validatedMessages,
                validScrollMessages: inputSample.scrolls,
                acceptedInputMessages: inputSample.acceptedMessages,
                acceptedScrollMessages: inputSample.acceptedScrolls,
                benchmarkRejectedMessages: inputSample.benchmarkRejectedMessages,
                postedNonzeroScrollEvents: scrollPostCounts?.nonzero ?? 0,
                roundedZeroScrollMessages: scrollPostCounts?.roundedZero ?? 0,
                benchmarkGuard: .init(inputSample.benchmarkGuard),
                lastBenchmarkGuardReason: inputSample.lastBenchmarkGuardReason,
                ignoredCursorWindows: inputSample.ignoredCursorWindows,
                lastBenchmarkTopOwnerIsWindowServer: inputSample.lastBenchmarkTopOwnerIsWindowServer,
                lastBenchmarkTopBoundsHeight: inputSample.lastBenchmarkTopBoundsHeight,
                lastBenchmarkTopBoundsWidth: inputSample.lastBenchmarkTopBoundsWidth,
                lastBenchmarkTopOwnerClass: inputSample.lastBenchmarkTopOwnerClass,
                lastBenchmarkTopAlphaPermille: inputSample.lastBenchmarkTopAlphaPermille,
                lastBenchmarkTopLayer: inputSample.lastBenchmarkTopLayer,
                mainWait: .init(inputSample.mainWait),
                handling: .init(inputSample.handling)
            )
            inputPerformanceReport.append(sample, generation: candidateID)
        }
        #endif
        inputSample = InputSample(started: now)
    }

    #if DEBUG
    private func allowsScrollBenchmarkInput(_ message: InputMessage) -> Bool {
        guard let setting = scrollBenchmarkPIDSetting else { return true }
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_GUARDED_SCROLL_AUTOSTART"] == "1",
           !guardedScrollTrialIsValid { return false }
        let started = DispatchTime.now().uptimeNanoseconds
        defer { inputSample.benchmarkGuard.add(from: started) }
        switch message.kind {
        case "up", "keyUp", "releaseAll": return true
        case "scroll": break
        default: return false
        }

        inputSample.lastBenchmarkTopBoundsWidth = nil
        inputSample.lastBenchmarkTopBoundsHeight = nil
        inputSample.lastBenchmarkTopOwnerIsWindowServer = nil
        inputSample.lastBenchmarkTopLayer = nil
        inputSample.lastBenchmarkTopAlphaPermille = nil
        inputSample.lastBenchmarkTopOwnerClass = nil
        let reason = scrollBenchmarkWindowDecision(message, setting: setting)
        inputSample.lastBenchmarkGuardReason = reason.rawValue
        let isOverTarget = reason == .allowed
        if scrollBenchmarkWasOverTarget && !isOverTarget {
            input?.releaseAll()
        }
        scrollBenchmarkWasOverTarget = isOverTarget
        return isOverTarget
    }

    private func scrollBenchmarkWindowDecision(_ message: InputMessage, setting: String) -> ScrollBenchmarkGuardReason {
        guard let pid = pid_t(setting), pid > 0,
              let bounds = capturedDisplay?.bounds, let x = message.x, let y = message.y else { return .invalidConfiguration }
        // Match HostInput's exact display-point transform. The snapshot is a best-effort
        // check because windows can move between enumeration and CGEvent.post.
        let point = CGPoint(x: bounds.minX + x * max(0, bounds.width - 1),
                            y: bounds.minY + y * max(0, bounds.height - 1))
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return .windowListUnavailable }
        for window in windows {
            guard let rawBounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: rawBounds as CFDictionary) else { return .invalidBounds }
            guard rect.contains(point) else { continue }
            // Keep overlays in the front-to-back search, even transparent ones.
            let owner = window[kCGWindowOwnerPID as String] as? pid_t
            let layer = window[kCGWindowLayer as String] as? Int
            let alpha = window[kCGWindowAlpha as String] as? Double
            let ownerName = window[kCGWindowOwnerName as String] as? String
            let isWindowServer = ownerName == "Window Server" || ownerName == "WindowServer"
            // The system cursor decoration sits at the dedicated Core Graphics cursor level.
            // Other overlays stay in the front-to-back check.
            if layer == Int(CGWindowLevelForKey(.cursorWindow)), isWindowServer,
               rect.width.isFinite, rect.height.isFinite,
               rect.width > 0, rect.width <= 256, rect.height > 0, rect.height <= 256 {
                inputSample.ignoredCursorWindows += 1
                continue
            }
            inputSample.lastBenchmarkTopBoundsWidth = rect.width.isFinite ? Double(rect.width) : nil
            inputSample.lastBenchmarkTopBoundsHeight = rect.height.isFinite ? Double(rect.height) : nil
            inputSample.lastBenchmarkTopOwnerIsWindowServer = isWindowServer ? 1 : 0
            inputSample.lastBenchmarkTopLayer = layer
            if let alpha, alpha.isFinite {
                inputSample.lastBenchmarkTopAlphaPermille = Int((min(max(alpha, 0), 1) * 1_000).rounded())
            }
            if owner == pid {
                inputSample.lastBenchmarkTopOwnerClass = 1
            } else if owner == getpid() {
                inputSample.lastBenchmarkTopOwnerClass = 2
            } else {
                inputSample.lastBenchmarkTopOwnerClass = 3
            }
            guard let owner, let layer, let alpha else { return .invalidWindowMetadata }
            guard owner == pid else { return .ownerMismatch }
            // The opaque benchmark fixture uses the level immediately above the main menu.
            guard layer == NSWindow.Level.mainMenu.rawValue + 1 else { return .unexpectedLayer }
            guard alpha > 0 else { return .nonpositiveAlpha }
            return .allowed
        }
        return .noContainingWindow
    }
    #endif

    private func connectVideoFeedback(to capture: HostCapture) {
        // Enqueue negotiation before publishing the direct route to the channel.
        capture.requestVideoFeedback()
        feedbackRoute?.install(capture)
    }

    private func receiveInput(_ data: Data, receivedAt: UInt64,
                              delivery: HostInputDelivery, ticket: HostInputDelivery.Ticket) {
        let started = DispatchTime.now().uptimeNanoseconds
        let candidate = candidateID
        inputSample.mainWait.add(from: receivedAt, to: started)
        defer {
            if candidateID == candidate {
                inputSample.handling.add(from: started)
            }
        }
        guard authenticated, data.count <= 4096,
              inputGuard.validateJSON(data),
              let decoded = try? JSONDecoder().decode(InputMessage.self, from: data),
              (try? decoded.validate()) != nil else {
            if delivery.isActive() { stop(reason: "Viewer sent invalid input") }
            return
        }
        #if DEBUG
        inputSample.validatedMessages += 1
        let trace = scrollCommandTrace
        var traceRecord: HostScrollCommandTraceBuffer.Record?
        if trace != nil,
           let pixels = HostScrollCommandTraceBuffer.displacement(kind: decoded.kind, dx: decoded.dx, dy: decoded.dy) {
            traceRecord = .init(seq: decoded.seq, receivedNs: receivedAt, mainEntryNs: started,
                                validatedNs: DispatchTime.now().uptimeNanoseconds, dyPixels: pixels)
        }
        defer {
            input?.debugScrollPosted = nil
            input?.debugScrollRunID = nil
            input?.debugScrollTargetPID = nil
            if var record = traceRecord {
                record.finishedNs = DispatchTime.now().uptimeNanoseconds
                trace?.buffer.append(record)
            }
        }
        #endif
        let repeatedBackspace = input?.observeValidatedInput(decoded) ?? false
        if decoded.kind == "scroll" { inputSample.scrolls += 1 }
        guard delivery.permitsPosting(ticket), controlEnabled, hasSentFrame else { return }
        guard HostInputPermission.granted() else {
            canControl = false
            setControlEnabled(false)
            return
        }
        guard checkCapturedDisplay() else { return }
        #if DEBUG
        guard allowsScrollBenchmarkInput(decoded) else {
            traceRecord?.disposition = 2
            inputSample.benchmarkRejectedMessages += 1
            return
        }
        if decoded.kind == "scroll", floatingScrollFixtureRequested {
            guard traceRecord != nil, decoded.x == 0.30, decoded.y == 0.36,
                  let target = guardedScrollTrialTarget else {
                traceRecord?.disposition = 2
                inputSample.benchmarkRejectedMessages += 1
                return
            }
            input?.debugScrollTargetPID = target.processIdentifier
        }
        #endif
        #if DEBUG
        traceRecord?.guardPassedNs = DispatchTime.now().uptimeNanoseconds
        #endif
        // Once claimed, this input can finish if remote close races with posting.
        // Candidate teardown releases held input on the main actor afterward.
        guard delivery.permitsPosting(ticket) else { return }
        #if DEBUG
        if input != nil {
            inputSample.acceptedMessages += 1
            if decoded.kind == "scroll" { inputSample.acceptedScrolls += 1 }
        }
        #endif
        #if DEBUG
        if traceRecord != nil, let trace, let runID = UInt16(exactly: trace.runID), runID > 0 {
            input?.debugScrollRunID = runID
            input?.debugScrollPosted = { horizontal, vertical, postStart, postEnd in
                guard horizontal == 0, vertical > 0 else { return }
                traceRecord?.postStartNs = postStart
                traceRecord?.postEndNs = postEnd
                traceRecord?.postedPixels = Int(vertical)
                traceRecord?.disposition = 1
            }
        }
        #endif
        #if DEBUG
        if decoded.kind == "scroll", capture?.defersPeriodicKeyframes == true {
            let tracedPost = input?.debugScrollPosted
            input?.debugScrollPosted = { [weak capture = capture] horizontal, vertical, start, end in
                tracedPost?(horizontal, vertical, start, end)
                capture?.noteRemoteScrollPosted(at: end)
            }
        }
        #endif
        if decoded.kind == "move" || decoded.kind == "down" || decoded.kind == "up" {
            capture?.noteRemotePointerEvent()
        }
        if input?.execute(decoded, repeatedBackspace: repeatedBackspace) == false {
            // Fail closed: turning control off releases what is held; the window says why.
            setControlEnabled(false)
            inputEventFailed = true
            return
        }
        if actualExecutedInputs < Int.max { actualExecutedInputs += 1 }
    }

    private func receiveUDPInput(_ data: Data, receivedAt: UInt64) {
        _ = receivedAt
        guard authenticated, controlEnabled, hasSentFrame,
              data.count <= 4096,
              inputGuard.validateUnorderedJSON(data),
              let decoded = try? JSONDecoder().decode(InputMessage.self, from: data),
              (try? decoded.validate()) != nil else { return }
        switch decoded.kind {
        case "move", "relativeMove", "scroll":
            break
        default:
            return
        }
        guard HostInputPermission.granted() else {
            canControl = false
            setControlEnabled(false)
            return
        }
        guard checkCapturedDisplay() else { return }
        #if DEBUG
        guard allowsScrollBenchmarkInput(decoded) else { return }
        if decoded.kind == "scroll", floatingScrollFixtureRequested { return }
        #endif
        if decoded.kind == "move" {
            capture?.noteRemotePointerEvent()
        }
        if input?.execute(decoded, repeatedBackspace: false) == false {
            setControlEnabled(false)
            inputEventFailed = true
            return
        }
        if actualExecutedInputs < Int.max { actualExecutedInputs += 1 }
    }

    private func receive(_ message: ChannelMessage) {
        switch message {
        case .input:
            return
        case .status(let data):
            #if DEBUG
            if liveMediaRequested {
                candidateClosed(reason: "Unexpected video feedback on the live media input connection")
                return
            }
            #endif
            if authenticated, UDPMediaControl.matches(data),
               let control = try? UDPMediaControl.decode(data) {
                switch control {
                case .keyframeRequest:
                    capture?.requestUDPKeyframe()
                    return
                case .disable:
                    capture?.disableUDPMediaFromPeer()
                    return
                default:
                    break
                }
            }
            guard authenticated, let feedback = try? VideoFeedback.decode(data) else {
                candidateClosed(reason: "Viewer sent invalid video feedback")
                return
            }
            switch feedback {
            case .request:
                guard !videoFeedbackRequested else {
                    candidateClosed(reason: "Viewer repeated the video feedback request")
                    return
                }
                videoFeedbackRequested = true
                if let capture { connectVideoFeedback(to: capture) }
            case .decoded(let timestampUs):
                guard videoFeedbackRequested, let capture else {
                    candidateClosed(reason: "Viewer acknowledged video before feedback was accepted")
                    return
                }
                capture.acknowledgeDecodedFrame(timestampUs: timestampUs)
            case .accepted:
                candidateClosed(reason: "Viewer sent unexpected video feedback")
            }
        case .disconnect:
            candidateClosed(reason: "Sharing off")
        default:
            break
        }
    }

    private static func preferredUDPPort(for invite: ConnectionInvite) -> UInt16 {
        invite.port > 0 && invite.port < UInt16.max ? invite.port + 1 : 0
    }

    private static func displayRefreshRate(for displayID: CGDirectDisplayID) -> Double {
        if let hz = CGDisplayCopyDisplayMode(displayID)?.refreshRate, hz.isFinite, hz > 1 {
            return hz
        }
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }) {
            return Double(screen.maximumFramesPerSecond)
        }
        return 60.0
    }

    private static func isPrivateVPNAddress(_ address: String) -> Bool {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
            && octets.map(String.init).joined(separator: ".") == address
    }

    private static func uniqueLocalVPNAddress() -> String? {
        let candidates = localVPNAddresses()
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func localVPNAddresses() -> Set<String> {
        Set(localIPv4Addresses().compactMap { interface in
            guard interface.name.hasPrefix("utun"), interface.flags & UInt32(IFF_RUNNING) != 0,
                  isPrivateVPNAddress(interface.address) else { return nil }
            return interface.address
        })
    }

    private static func networkAddress() -> String {
        let entries = localIPv4Addresses()
        return entries.first { $0.name == "en0" }?.address
            ?? entries.last { $0.name.hasPrefix("en") }?.address
            ?? entries.first?.address ?? "Unavailable"
    }

    private static func localIPv4Addresses() -> [(name: String, address: String, flags: UInt32)] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }
        var entries: [(String, String, UInt32)] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            let interface = entry.pointee
            current = interface.ifa_next
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            entries.append((String(cString: interface.ifa_name), String(cString: buffer), interface.ifa_flags))
        }
        return entries
    }
}


#if DEBUG
private enum HostPerformanceReportFile: String {
    case video = "host-performance.json"
    case input = "host-input-performance.json"
    case route = "host-route.json"

    static let enabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_HOST_DIAGNOSTICS"] == "1"
}

private final class HostPerformanceReport<Sample: Encodable>: @unchecked Sendable {
    private let file: HostPerformanceReportFile

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "8Remote.host.performance-report", qos: .utility)
    private let logger = Logger(subsystem: "com.eightremote.host", category: "performance-report")
    private var generation: UUID?
    private var samples: [Sample] = []
    private var writing = false
    private var dirty = false

    init(file: HostPerformanceReportFile) {
        self.file = file
    }

    func beginSession(_ generation: UUID) {
        lock.withLock {
            self.generation = generation
            samples.removeAll(keepingCapacity: true)
            scheduleWriteLocked()
        }
    }

    func endSession(_ generation: UUID) {
        lock.withLock {
            if self.generation == generation { self.generation = nil }
        }
    }

    func append(_ sample: Sample, generation: UUID) {
        lock.withLock {
            guard self.generation == generation else { return }
            if samples.count == 60 { samples.removeFirst() }
            samples.append(sample)
            scheduleWriteLocked()
        }
    }

    func replace(_ sample: Sample) {
        lock.withLock {
            samples = [sample]
            scheduleWriteLocked()
        }
    }

    private func scheduleWriteLocked() {
        dirty = true
        guard !writing else { return }
        writing = true
        queue.async { self.writeLatestSnapshots() }
    }

    private func writeLatestSnapshots() {
        while true {
            let snapshot = lock.withLock {
                () -> [Sample]? in
                guard dirty else {
                    writing = false
                    return nil
                }
                dirty = false
                return samples
            }
            guard let snapshot else { return }
            do {
                let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                let directory = caches.appendingPathComponent("8Remote", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent(file.rawValue)
                let data: Data
                if self.file == .route, let sample = snapshot.last {
                    data = try JSONEncoder().encode(sample)
                } else {
                    data = try JSONEncoder().encode(snapshot)
                }
                try data.write(to: file, options: .atomic)
            } catch {
                logger.error("Could not write the host performance report.")
            }
        }
    }
}
#endif

#!/usr/bin/env bash
# Wi-Fi can fall silent for a second when a device uses its radio for something else, as AirDrop and Universal
# Control do. The picture must be back soon after the link is, still over UDP: leaving UDP means waiting at least
# 15 s for the next try. Only when UDP itself stops working while TCP goes on may the session move to TCP.
# When the access point kept everything for the radio that was away, nothing is lost and no keyframe is needed.
# A radio with nothing to do also dozes, and a lone picture then waits for it.
# What is shown as lateness must be true: every late picture counts, also when all are equally late, and a screen
# that does not change is not a late picture, however long it stays.
# Runs the real viewer session against the real Mac capture, encoder and sender on this Mac, with a radio between
# them that can be switched off. The picture is generated; nothing on the screen is captured.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/link-silence"
mkdir -p "$build_dir/module-cache"
cargo build --locked --offline --release -p eightremote-core
cat > "$build_dir/main.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import Network
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
let scenario = CommandLine.arguments[1]
let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
func fail(_ what: String) -> Never { print("FAIL \(scenario): \(what)"); exit(1) }

/// The app's own version writes to the Keychain.
enum ViewerRoutePersistence {
    static func update(pairing: SavedHost, routes: [LocalRouteCandidate], updatedAt: Date) async {}
}

/// Everything between the Mac and the device passes here. What is sent while the radio is away is either lost, and
/// then only TCP repeats it, or the access point keeps it and delivers it all when the radio is back.
final class Radio: @unchecked Sendable {
    private let lock = NSLock()
    private var datagrams = true, stream = true, keeps = false, breaks = false, delay = 0.0
    /// `breaks`: the first picture after every keyframe is lost, however often it is sent. `delay`: every picture
    /// takes so many seconds longer.
    func set(datagrams: Bool? = nil, stream: Bool? = nil, keeps: Bool? = nil, breaks: Bool? = nil, delay: Double? = nil) {
        lock.withLock {
            self.datagrams = datagrams ?? self.datagrams
            self.stream = stream ?? self.stream
            self.keeps = keeps ?? self.keeps
            self.breaks = breaks ?? self.breaks
            self.delay = delay ?? self.delay
        }
    }

    /// As measured on an iPad on 26 December 2026: 0.2 s after its last packet the radio dozes, and what comes for
    /// it then waits for the next beacon, 0.1 s apart. Every packet of that measurement was answered, so here what
    /// the device only sends does not keep it awake.
    var dozes: Bool { get { lock.withLock { mayDoze } } set { lock.withLock { mayDoze = newValue } } }
    var foundDozing: Int { lock.withLock { naps } }
    private var mayDoze = false, usedAt = 0.0, naps = 0
    private func pass(toDevice: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let asleep = lock.withLock {
            guard mayDoze, toDevice, now - usedAt > 0.2 else { return false }
            naps += 1
            return true
        }
        if asleep { usleep(UInt32((0.1024 - now.truncatingRemainder(dividingBy: 0.1024)) * 1e6)) }
        while lock.withLock({ keeps }) { usleep(500) }
        if toDevice { lock.withLock { usedAt = ProcessInfo.processInfo.systemUptime } }
    }

    /// macOS repeats what was lost after 0.23 s, and then waits twice as long every time.
    private func repeatUntilHeard() {
        var wait = 0.23
        while lock.withLock({ !stream }) { Thread.sleep(forTimeInterval: wait); wait *= 2 }
    }

    private func open(_ type: Int32, to port: UInt16? = nil) -> Int32 {
        let fd = socket(AF_INET, type, 0)
        var address = sockaddr_in(), on: Int32 = 1
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = (port ?? 0).bigEndian; address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                port == nil ? bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            : connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 { fail("no local socket") }
        if type == SOCK_STREAM { setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, 4) }
        return fd
    }
    private func port(of fd: Int32) -> UInt16 {
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    /// The port the device connects to instead of the Mac's own.
    func connection(to host: UInt16) -> UInt16 {
        let door = open(SOCK_STREAM)
        listen(door, 1)
        Thread.detachNewThread {
            var device = accept(door, nil, nil), on: Int32 = 1
            setsockopt(device, Int32(IPPROTO_TCP), TCP_NODELAY, &on, 4)
            let mac = self.open(SOCK_STREAM, to: host)
            for (from, to) in [(device, mac), (mac, device)] {
                Thread.detachNewThread {
                    var bytes = [UInt8](repeating: 0, count: 65_536)
                    while case let count = recv(from, &bytes, bytes.count, 0), count > 0 {
                        self.pass(toDevice: from == mac)
                        self.repeatUntilHeard()
                        var sent = 0
                        while sent < count {
                            let more = bytes.withUnsafeBytes { send(to, $0.baseAddress! + sent, count - sent, 0) }
                            guard more > 0 else { return }
                            sent += more
                        }
                    }
                }
            }
            device = -1
        }
        return port(of: door)
    }

    func datagrams(to host: UInt16) -> UInt16 {
        let door = open(SOCK_DGRAM), mac = open(SOCK_DGRAM, to: host)
        var device = sockaddr(), length = socklen_t(MemoryLayout<sockaddr>.size)
        Thread.detachNewThread {
            var bytes = [UInt8](repeating: 0, count: 2_048)
            while true {
                let count = recvfrom(door, &bytes, bytes.count, 0, &device, &length)
                if count > 0, self.lock.withLock({ self.datagrams }) { self.pass(toDevice: false); send(mac, &bytes, count, 0) }
            }
        }
        Thread.detachNewThread {
            let air = DispatchQueue(label: "air", qos: .userInteractive)
            var bytes = [UInt8](repeating: 0, count: 2_048), arrives = DispatchTime.now()
            while true {
                let count = recv(mac, &bytes, bytes.count, 0)
                let (open, breaks, delay) = self.lock.withLock { (self.datagrams, self.breaks, self.delay) }
                // Bytes 14 to 21 hold the number of the keyframe and that of the picture after it.
                let first = count > 22 && bytes[14..<18].contains { $0 > 0 } && Array(bytes[18..<22]) == [0, 0, 0, 1]
                guard count > 0, open, !(breaks && first) else { continue }
                self.pass(toDevice: true)
                arrives = max(arrives + 0.000_001, .now() + delay)
                let packet = Data(bytes[0..<count])
                air.asyncAfter(deadline: arrives, flags: .enforceQoS) {
                    _ = packet.withUnsafeBytes { sendto(door, $0.baseAddress, count, 0, &device, length) }
                }
            }
        }
        return port(of: door)
    }
}

/// The parts of HostSession that join the connection to the capture.
final class Mac: @unchecked Sendable {
    let lock = NSLock()
    private var channel: SecureChannel?
    private(set) var capture: HostCapture?
    private var timesLeft = 0, keyframeBytes = 0, keyframeCount = 0
    var leftUDP: Int { lock.withLock { timesLeft } }
    /// Suspending it stops the picture, as a screen on which nothing moves does.
    var screen: DispatchSourceTimer? {
        capture.flatMap { Mirror(reflecting: $0).children.first { $0.label == "syntheticTimer" }?.value as? DispatchSourceTimer }
    }
    var largestKeyframe: Int { lock.withLock { keyframeBytes } }
    var keyframes: Int { lock.withLock { keyframeCount } }

    func accept(_ connection: NWConnection, radio: Radio, caps allowed: UInt16) {
        let channel = SecureChannel(connection: connection, role: .host, secret: secret)
        let display = class_createInstance(SCDisplay.self, 0) as! SCDisplay
        (display as NSObject).setValue(CGMainDisplayID(), forKey: "displayID")
        guard let capture = HostCapture(
            display: display, quality: .balanced, frameRate: .fps60, syntheticVideo: true,
            sendVideo: { data, done in
                if let packet = try? VideoPacket.decode(data), packet.isKeyframe {
                    self.lock.withLock { self.keyframeCount += 1; self.keyframeBytes = max(self.keyframeBytes, data.count) }
                }
                channel.send(.video(data)) { done($0 ? data.count : nil) }
            },
            acceptVideoFeedback: { done in channel.send(.status(VideoFeedback.accepted.encode()), completion: done) },
            onTransportFailure: { fail("the Host closed the connection: \($0)") },
            onFirstFrame: {}, onFailure: { fail("the picture source failed: \($0)") }, onMetrics: { _ in }
        ) else { fail("no picture source") }
        self.channel = channel
        self.capture = capture
        capture.onControlStatus = { data in
            guard UDPMediaControl.matches(data), let message = try? UDPMediaControl.decode(data) else {
                channel.send(.status(data)); return
            }
            if case .offer(let port, let session) = message {
                let passed = UDPMediaControl.offer(port: radio.datagrams(to: port), sessionID: session)
                channel.send(.status(try! passed.encode()))
            } else {
                if case .disable = message { self.lock.withLock { self.timesLeft += 1 } }
                channel.send(.status(data))
            }
        }
        channel.onReady = {
            let started = DispatchSemaphore(value: 0)
            Task.detached { try await capture.start(); started.signal() }
            started.wait()
        }
        channel.onPing = { data in
            if case .request(let caps)? = try? UDPMediaV2Control.decode(data) {
                capture.configureUDPV2(requestedCaps: caps & allowed)
            } else if case .request? = try? UDPMediaControl.decode(data) {
                capture.enableUDPMedia(secret: secret, expectedPeer: .ipv4([127, 0, 0, 1]), preferredPort: 0)
            }
        }
        channel.onMessage = { message in
            guard case .status(let data) = message else { return }
            if let control = try? UDPMediaControl.decode(data) {
                if case .keyframeRequest = control { capture.requestUDPKeyframe() }
                if case .disable = control {
                    self.lock.withLock { self.timesLeft += 1 }
                    capture.disableUDPMediaFromPeer()
                }
            } else if let feedback = try? VideoFeedback.decode(data) {
                if case .request = feedback { capture.requestVideoFeedback() }
                if case .decoded(let timestamp) = feedback { capture.acknowledgeDecodedFrame(timestampUs: timestamp) }
            }
        }
        channel.onClose = { fail("the connection was closed: \($0)") }
        channel.start()
    }
}

let radio = Radio(), mac = Mac()
// Large keyframes go over TCP, as those of a real screen do. The generated ones are small, so here it is asked for.
let caps = UDPMediaV2Control.capAll & ~UDPMediaV2Control.capUDPKeyframe
let parameters = SecureChannel.tcpParameters()
parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
let listener = try NWListener(using: parameters)
listener.newConnectionHandler = { mac.accept($0, radio: radio, caps: caps) }

@MainActor func watch() async throws {
    let session = ViewerSession()
    func pictures() -> UInt64 { session.renderer?.snapshot().frames ?? 0 }
    func now() -> Double { ProcessInfo.processInfo.systemUptime }
    func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    func wait(_ seconds: Double, for what: String, until ready: () -> Bool) async {
        let end = now() + seconds
        while !ready() {
            if let error = session.error { fail(error) }
            if now() > end { fail("no \(what) within \(Int(seconds)) s") }
            await pause(0.002)
        }
    }
    session.connect(ConnectionInvite(host: "127.0.0.1", port: radio.connection(to: listener.port!.rawValue), key: secret).url)
    await wait(10, for: "picture over UDP") { session.udpVideoActive && pictures() > 120 }

    switch scenario {
    case "silence":
        for seconds in [0.4, 1.2, 2.5] {
            // The radio never leaves between two pictures. A few are lost, a last one still arrives, and the device
            // asks for a keyframe that nobody hears.
            radio.set(datagrams: false)
            await pause(0.02)
            radio.set(datagrams: true, stream: false)
            await pause(0.015)
            radio.set(datagrams: false)
            await pause(seconds)
            let had = pictures(), back = now()
            _ = session.renderer?.snapshot(resetWindowMaximums: true)
            radio.set(datagrams: true, stream: true)
            await wait(8, for: "picture after \(seconds) s of silence") { pictures() > had }
            let stood = now() - back
            await pause(1.5)
            let rate = Double(pictures() - had) / (now() - back - stood)
            if mac.leftUDP > 0 || !session.udpVideoActive { fail("UDP was given up because of \(seconds) s of silence") }
            if stood > 0.6 { fail("the picture stood for another \(Int(stood * 1000)) ms after \(seconds) s of silence") }
            if rate < 30 { fail("only \(Int(rate)) pictures/s after \(seconds) s of silence") }
            let late = Double(session.renderer!.snapshot().maximumLateNanoseconds) / 1e9
            if late < seconds || late > seconds + stood + 0.2 { fail("\(late) s shown as the lateness of a picture that stood for \(seconds + stood) s") }
            print("\(scenario): after \(seconds) s the picture is back in \(Int(stood * 1000)) ms, \(Int(rate)) pictures/s, still over UDP")
        }
    case "kept":
        // As long as the longest one seen while Universal Control was being used with an iPad.
        for _ in 0..<4 {
            let before = mac.keyframes
            radio.set(keeps: true)
            await pause(0.55)
            let had = pictures(), back = now()
            radio.set(keeps: false)
            await wait(3, for: "picture after the radio was away") { pictures() > had }
            let stood = now() - back
            await pause(1)
            if mac.keyframes > before { fail("\(mac.keyframes - before) keyframes made although nothing was lost") }
            if stood > 0.1 { fail("the picture stood for another \(Int(stood * 1000)) ms although nothing was lost") }
            print("\(scenario): after 0.55 s away the picture is back in \(Int(stood * 1000)) ms, no keyframe")
        }
    case "late":
        for (delay, late) in [(0.06, true), (0.0, false)] {
            radio.set(delay: delay)
            await pause(0.3)
            _ = session.renderer?.snapshot(resetWindowMaximums: true)
            let before = session.renderer!.snapshot()
            await pause(1.5)
            let after = session.renderer!.snapshot()
            let shown = after.frames - before.frames, counted = after.latePicturesOver40Ms - before.latePicturesOver40Ms
            let most = after.maximumLateNanoseconds / 1_000_000
            if shown < 50 { fail("only \(shown) pictures in 1.5 s") }
            if late ? counted < shown * 9 / 10 : counted > shown / 20 {
                fail("\(counted) of \(shown) pictures counted as late, up to \(most) ms, when each came \(Int(delay * 1000)) ms later than before")
            }
            if late, most < 50 { fail("\(most) ms shown as the lateness of pictures that came 60 ms later") }
            print("\(scenario): \(counted) of \(shown) pictures counted as late, up to \(most) ms, when each came \(Int(delay * 1000)) ms later")
        }
    case "still":
        guard let screen = mac.screen else { fail("no picture source to stop") }
        screen.suspend()
        await pause(0.3)
        _ = session.renderer?.snapshot(resetWindowMaximums: true)
        let before = session.renderer!.snapshot()
        radio.dozes = true
        var waits: [Double] = []
        for change in 0..<10 {
            await pause(.random(in: 0.6...0.8))
            if change == 5 {                                    // the same picture once more is not a late one
                let had = pictures()
                mac.capture!.requestUDPKeyframe()
                await wait(3, for: "keyframe from a still screen") { pictures() > had }
                await pause(0.6)
            }
            let had = pictures(), changed = now()
            screen.resume()
            await pause(0.003)
            screen.suspend()
            await wait(3, for: "picture after a change on a still screen") { pictures() > had }
            waits.append((now() - changed) * 1000)
        }
        let after = session.renderer!.snapshot()
        let slow = waits.filter { $0 > 40 }.count
        print("\(scenario): 10 lone changes, each shown after \(waits.map { String(Int($0)) }.joined(separator: ", ")) ms")
        if after.maximumDecodeGapNanoseconds < 500_000_000 { fail("the screen did not stand still") }
        if radio.foundDozing > 1 { fail("the radio was found dozing \(radio.foundDozing) times") }
        let late = after.latePicturesOver40Ms - before.latePicturesOver40Ms
        if late > UInt64(slow) { fail("a still screen counted as \(late) late pictures, up to \(after.maximumLateNanoseconds / 1_000_000) ms") }
        screen.resume()
    case "udp-breaks":                                          // TCP works, and only the device sees what is wrong with UDP
        let from = now()
        radio.set(datagrams: false, breaks: true)
        await pause(0.03)                                       // one loss, and from then on every keyframe is in vain
        radio.set(datagrams: true)
        await wait(5, for: "return to TCP by the device") { mac.leftUDP > 0 }
        let left = now() - from, had = pictures()
        await pause(1)
        if pictures() - had < 30 { fail("only \(pictures() - had) pictures over TCP in 1 s") }
        print("\(scenario): the device went back to TCP after \(Int(left * 1000)) ms and \(session.udpKeyframeReqCount) requests, then \(pictures() - had) pictures in 1 s")
    case "udp-dies":
        radio.set(datagrams: false)
        let from = now()
        while true {
            let had = pictures()
            await pause(1)
            if pictures() - had >= 30 { break }
            if now() - from > 14 { fail("no steady picture over TCP 14 s after UDP died; \(pictures() - had) pictures in the last second") }
        }
        print("\(scenario): a steady picture over TCP \(Int((now() - from) * 1000) - 1000) ms after UDP died")
    default: fail("unknown scenario")
    }
    print("\(scenario): keyframes up to \(mac.largestKeyframe / 1000) KB")
    exit(0)
}
listener.stateUpdateHandler = { state in
    if case .ready = state { Task { @MainActor in try await watch() } }
    if case .failed(let error) = state { fail("no listener: \(error)") }
}
listener.start(queue: DispatchQueue(label: "listener"))
RunLoop.main.run()
SWIFT
xcrun swiftc -D DEBUG -Onone -wmo -num-threads "$(sysctl -n hw.ncpu)" -swift-version 5 -suppress-warnings -target arm64-apple-macosx15.0 \
    -module-cache-path "$build_dir/module-cache" -import-objc-header crates/core/include/eightremote_core.h \
    apple/Shared/*.swift apple/Viewer/{DebugQuicMediaClient,MobileHost,RemoteSurface,VideoDecoder,VideoRenderer,ViewerSession}.swift \
    apple/MacHost/{HostCapture,HostInput,HostSession,HostVideoEncoder}.swift "$build_dir/main.swift" \
    target/release/libeightremote_core.a -o "$build_dir/probe"
pids=()
for scenario in ${1:-silence kept late still udp-breaks udp-dies}; do "$build_dir/probe" "$scenario" & pids+=($!); done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
exit "$failed"

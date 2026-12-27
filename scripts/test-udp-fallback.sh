#!/usr/bin/env bash
# When UDP stops being used, the Mac Host must go on over TCP and must not offer UDP again until the device
# asks. An offer the device did not ask for finds it still on TCP: it throws the UDP pictures away and the
# picture freezes for good.
# When the whole link only falls silent for a moment, as Wi-Fi does while AirDrop or Universal Control uses the
# radio, the Host must stay on UDP and the picture must be back soon after the link is.
# Runs the Host's real capture, encoder and UDP sender with their own synthetic picture (nothing on the screen
# is captured) against a device simulated on this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/udp-fallback"
mkdir -p "$build_dir/module-cache"
cargo build --locked --offline --release -p eightremote-core
cat > "$build_dir/main.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
let scenario = CommandLine.arguments[1]
let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
func fail(_ what: String) -> Never { print("FAIL \(scenario): \(what)"); exit(1) }
func wait(_ seconds: Double, for what: String, until ready: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !device.queue.sync(execute: ready) {
        if Date() > end { fail("no \(what) within \(Int(seconds)) s") }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

/// The parts of ViewerSession that answer the Host: acknowledgements, offers, and the picture it is ready for.
final class Device: @unchecked Sendable {
    let queue = DispatchQueue(label: "device")
    var capture: HostCapture!
    var fd: Int32 = -1
    var acknowledges = false, onTCP = false, active = false
    var offers = 0, disables = 0, keyframes = 0, overTCP = 0, overUDP = 0
    /// The radio is away: nothing arrives and nothing can be sent. TCP keeps what came and delivers it afterwards.
    var silent = false { didSet { if !silent { let held = held; self.held = []; held.forEach(received) } } }
    private var held: [Data] = []
    private var next: UInt32 = 1, oldGOP: UInt32 = 0, broken = false
    private(set) var shownAt = DispatchTime.now()

    func ask() {
        onTCP = false
        capture.enableUDPMedia(secret: secret, expectedPeer: .ipv4([127, 0, 0, 1]), preferredPort: 0)
    }

    /// A picture can be shown only after the one before it; when one is missing only a keyframe helps.
    func show(gop: UInt32, index: UInt32, keyframe: Bool) {
        if keyframe {
            next = 1; broken = false; oldGOP = index == 0 && gop > 0 ? gop - 1 : max(oldGOP, currentGOP)
        } else {
            guard gop > oldGOP, !broken, index >= next else { return }
            guard index == next else { broken = true; capture.requestUDPKeyframe(); return }
            next += 1; currentGOP = gop
        }
        shownAt = .now()
    }
    private var currentGOP: UInt32 = 0

    func received(_ data: Data) {
        if silent { held.append(data); return }
        guard let packet = try? VideoPacket.decode(data) else { fail("undecodable picture") }
        overTCP += 1
        if packet.isKeyframe { keyframes += 1; show(gop: 0, index: 0, keyframe: true) } else if onTCP { shownAt = .now() }
        if acknowledges {
            queue.asyncAfter(deadline: .now() + .milliseconds(5)) { self.capture.acknowledgeDecodedFrame(timestampUs: packet.timestampUs) }
        }
    }

    func control(_ data: Data) {
        guard UDPMediaControl.matches(data), let message = try? UDPMediaControl.decode(data) else { return }
        switch message {
        case .offer(let port, let session): offers += 1; listen(port: port, session: session)
        case .active: active = true
        case .disable: disables += 1; leave()
        default: break
        }
    }

    func leave() { onTCP = true; active = false; closeSocket() }
    func closeSocket() { if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd); fd = -1 } }

    func listen(port: UInt16, session: Data) {
        closeSocket()
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        self.fd = fd
        var room: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, 4)
        var host = sockaddr_in()
        host.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); host.sin_family = sa_family_t(AF_INET)
        host.sin_port = port.bigEndian; host.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &host) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var sealer = try! UDPMediaCodec.Sealer(secret: secret, sessionID: session, direction: .viewerToHost)
        var opener = try! UDPMediaCodec.Opener(secret: secret, sessionID: session, direction: .hostToViewer, permitsParity: true)
        func reply(_ frameID: UInt64, _ payload: Data) {
            for wire in (try? sealer.seal(frameID: frameID, payload: payload, addParity: false)) ?? [] {
                _ = wire.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            }
        }
        reply(UDPMediaCodec.probeFrameID, session)
        let replies = NSLock()
        var last: UInt64 = 0
        func acknowledge(_ timestamp: UInt64? = nil) {
            replies.withLock {
                last = timestamp ?? last
                var stamp = last.bigEndian
                if last > 0, !queue.sync(execute: { silent || self.fd != fd }) { reply(UDPMediaCodec.ackFrameID, Data(bytes: &stamp, count: 8)) }
            }
        }
        Thread.detachNewThread {
            while self.queue.sync(execute: { self.fd == fd }) { acknowledge(); usleep(80_000) }
        }
        Thread.detachNewThread {
            var reassembler = UDPMediaCodec.Reassembler()
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                let count = recv(fd, &buffer, buffer.count, 0)
                guard count > 0 else { return }
                guard let fragment = try? opener.open(Data(buffer[0..<count])),
                      !self.queue.sync(execute: { self.onTCP || self.silent }),
                      let whole = try? reassembler.assemble(fragment, at: DispatchTime.now().uptimeNanoseconds),
                      let packet = try? VideoPacket.decode(whole) else { continue }
                let (gop, index) = UDPMediaCodec.splitFrameID(fragment.frameID)
                self.queue.sync { self.overUDP += 1; self.show(gop: gop, index: index, keyframe: packet.isKeyframe) }
                acknowledge(packet.timestampUs)
            }
        }
    }
}

/// Ends the silence and measures how long the picture then still stands.
func comesBack(after what: String) async {
    let back = device.queue.sync { () -> DispatchTime in device.silent = false; return .now() }
    await wait(8, for: "picture after \(what)") { device.shownAt > back }
    let ms = device.queue.sync { Double(device.shownAt.uptimeNanoseconds - back.uptimeNanoseconds) / 1e6 }
    if device.queue.sync(execute: { device.disables }) > 0 { fail("the Host left UDP because of \(what)") }
    if ms > 600 { fail("the picture stood for another \(Int(ms)) ms after \(what)") }
    print("\(scenario): the picture is back \(Int(ms)) ms after \(what), still over UDP")
}

let display = class_createInstance(SCDisplay.self, 0) as! SCDisplay
(display as NSObject).setValue(CGMainDisplayID(), forKey: "displayID")
let device = Device()
guard let capture = HostCapture(
    display: display, quality: .balanced, frameRate: .fps60, syntheticVideo: true,
    sendVideo: { data, done in device.queue.async { done(data.count); device.received(data) } },
    acceptVideoFeedback: { done in device.queue.async { device.acknowledges = true; done(true) } },
    onTransportFailure: { fail("the Host closed the connection: \($0)") },
    onFirstFrame: {}, onFailure: { fail("the picture source failed: \($0)") }, onMetrics: { _ in }
) else { fail("no picture source") }
device.capture = capture
capture.onControlStatus = { data in device.queue.async { device.control(data) } }
Task { @MainActor in
    try await capture.start()
    capture.requestVideoFeedback()
    capture.configureUDPV2(requestedCaps: UDPMediaV2Control.capAll)
    device.queue.sync { device.ask() }
    await wait(8, for: "pictures over UDP") { device.active && device.overUDP > 30 }

    switch scenario {
    case "device-leaves":                                       // the switch on the device, or its own decision
        device.queue.sync { device.leave() }
        capture.disableUDPMediaFromPeer()
    case "path-dies":                                           // UDP goes silent and only the Host notices
        device.queue.sync { device.closeSocket() }
        await wait(16, for: "return to TCP by the Host") { device.disables > 0 }
    case "short-silence":                                       // the whole link is gone for a moment, then back
        for seconds in [0.45, 0.45, 2.2] {
            device.queue.sync { device.silent = true }
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            await comesBack(after: "\(seconds) s of silence")
            try await Task.sleep(nanoseconds: 700_000_000)
        }
        capture.stop()
        exit(0)
    case "last-picture-lost":                                   // the screen stops moving while the link is gone
        guard let timer = Mirror(reflecting: capture).children.first(where: { $0.label == "syntheticTimer" })
            .flatMap({ $0.value as? DispatchSourceTimer }) else { fail("no picture source to stop") }
        device.queue.sync { device.silent = true }
        try await Task.sleep(nanoseconds: 50_000_000)
        timer.suspend()
        try await Task.sleep(nanoseconds: 50_000_000)
        await comesBack(after: "a loss on a screen that no longer moves")
        capture.stop()
        timer.resume()
        try? await Task.sleep(nanoseconds: 200_000_000)
        exit(0)
    default: fail("unknown scenario")
    }
    let before = device.queue.sync { (offers: device.offers, tcp: device.overTCP, keyframes: device.keyframes) }
    try await Task.sleep(nanoseconds: 3_000_000_000)
    device.queue.sync {
        let pictures = device.overTCP - before.tcp, keyframes = device.keyframes - before.keyframes
        if device.offers != before.offers { fail("UDP was offered \(device.offers - before.offers) times in 3 s without being asked for") }
        if pictures < 90 { fail("only \(pictures) pictures over TCP in 3 s") }
        if keyframes > 5 { fail("\(keyframes) keyframes in 3 s") }
        print("\(scenario): \(pictures) pictures over TCP in 3 s, \(keyframes) of them keyframes, no unasked offer")
        device.ask()
    }
    let udpBefore = device.queue.sync { device.overUDP }
    await wait(8, for: "pictures over UDP after the device asked again") { device.active && device.overUDP > udpBefore + 30 }
    let offers = device.queue.sync { device.offers - before.offers }
    if offers != 1 { fail("\(offers) offers for one question") }
    print("\(scenario): UDP is back after one question and one offer")
    capture.stop()
    try? await Task.sleep(nanoseconds: 200_000_000)
    exit(0)
}
dispatchMain()
SWIFT
xcrun swiftc -D DEBUG -Onone -wmo -num-threads "$(sysctl -n hw.ncpu)" -swift-version 5 -suppress-warnings -target arm64-apple-macosx15.0 \
    -module-cache-path "$build_dir/module-cache" -import-objc-header crates/core/include/eightremote_core.h \
    apple/Shared/*.swift apple/MacHost/HostCapture.swift apple/MacHost/HostInput.swift \
    apple/MacHost/HostSession.swift apple/MacHost/HostVideoEncoder.swift "$build_dir/main.swift" \
    target/release/libeightremote_core.a -o "$build_dir/probe"
pids=()
for scenario in device-leaves path-dies short-silence last-picture-lost; do
    "$build_dir/probe" "$scenario" & pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
exit "$failed"

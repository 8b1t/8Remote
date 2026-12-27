#!/usr/bin/env bash
# Wi-Fi can fall silent for a second when a device uses its radio for something else, as AirDrop and Universal
# Control do. The picture must be back soon after the link is, still over UDP: leaving UDP means waiting at least
# 15 s for the next try. Only when UDP itself stops working while TCP goes on may the session move to TCP.
# When the access point kept everything for the radio that was away, nothing is lost and no keyframe is needed.
# A radio with nothing to do also dozes, and a lone picture then waits for it.
# A picture too large for one block of datagrams must also go over UDP: over TCP it holds up every picture behind it.
# On a link that does not carry such pictures one may fail, and the next ones must go over TCP.
# On a slow link they must not pile up: every picture that waits in front of another makes it later.
# A keyframe of a detailed screen takes long over TCP. What follows it must not come first, or the next one is needed too,
# and so on without end. And one is needed only when nothing else helps: a picture that is lost, in part or whole, is
# sent again, also when all those after it came at once or when the answer takes as long as a radio stays away.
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
import CoreMedia
import Foundation
import Network
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
let scenario = CommandLine.arguments[1]
/// Every keyframe goes over TCP, as to a device that cannot take a large one in datagrams.
let keyframesOverTCP = CommandLine.arguments.contains("tcp") || ["large-start", "large-old", "udp-breaks"].contains(scenario)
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
    private var datagrams = true, stream = true, keeps = false, breaks = false, deaf = false, delay = 0.0
    private var largest = 0, lostShare = 0.0, lostCount = 0, bitsPerSecond = 0.0
    /// The largest picture that went in datagrams.
    var largestPicture: Int { lock.withLock { largest } }
    /// Of every picture above 182 KB this share of the datagrams is lost in one piece, once. With a share of 1 it is
    /// everything after the first third, and what is sent again is lost too.
    var losesOfLarge: Double { get { lock.withLock { lostShare } } set { lock.withLock { lostShare = newValue } } }
    /// Nothing of the next picture above 182 KB gets through, however often it is sent.
    func losesNextLarge() { lock.withLock { losingLarge = [] } }
    private var losingLarge: [UInt8]?
    var lost: Int { lock.withLock { lostCount } }
    /// Keyframes that went in datagrams.
    var keyframes: Int { lock.withLock { keyframeCount } }
    private var keyframeCount = 0, lastKeyframe: [UInt8] = []
    /// Datagrams with a part of a picture that got to the device.
    var arrived: Int { lock.withLock { arrivedCount } }
    private var arrivedCount = 0
    /// How fast datagrams get to the device; 0 is as fast as this Mac.
    var speed: Double { get { lock.withLock { bitsPerSecond } } set { lock.withLock { bitsPerSecond = newValue } } }
    /// The same for what goes over TCP. The Mac is done with it long before it is there.
    var streamSpeed: Double { get { lock.withLock { streamBitsPerSecond } } set { lock.withLock { streamBitsPerSecond = newValue } } }
    private var streamBitsPerSecond = 0.0
    /// The next picture loses this share of its datagrams, from the last one back. What is sent again gets there.
    func loseNext(_ share: Double) { lock.withLock { nextShare = share; losing = nil } }
    private var nextShare = 0.0, losing: [UInt8]?
    /// `breaks`: the first picture after every keyframe is lost, however often it is sent. `deaf`: the Mac does not hear
    /// what the device sends in datagrams. `delay`: every picture takes so many seconds longer.
    func set(datagrams: Bool? = nil, stream: Bool? = nil, keeps: Bool? = nil, breaks: Bool? = nil, deaf: Bool? = nil, delay: Double? = nil) {
        lock.withLock {
            self.datagrams = datagrams ?? self.datagrams
            self.stream = stream ?? self.stream
            self.keeps = keeps ?? self.keeps
            self.breaks = breaks ?? self.breaks
            self.deaf = deaf ?? self.deaf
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
                    let slow = DispatchQueue(label: "slow", qos: .userInteractive)
                    while case let count = recv(from, &bytes, bytes.count, 0), count > 0 {
                        self.pass(toDevice: from == mac)
                        self.repeatUntilHeard()
                        let part = Data(bytes[0..<count]), speed = from == mac ? self.streamSpeed : 0
                        let deliver = {
                            if speed > 0 { usleep(UInt32(Double(count * 8) / speed * 1e6)) }
                            var sent = 0
                            while sent < count {
                                let more = part.withUnsafeBytes { send(to, $0.baseAddress! + sent, count - sent, 0) }
                                guard more > 0 else { return }
                                sent += more
                            }
                        }
                        if speed > 0 { slow.async(execute: deliver) } else { slow.sync(execute: deliver) }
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
                if count > 0, self.lock.withLock({ self.datagrams && !self.deaf }) { self.pass(toDevice: false); send(mac, &bytes, count, 0) }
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
                if count > 34, bytes[4] == 2 {                  // 8RDG v2: bytes 28 to 31 hold the size of the picture
                    func number(_ from: Int, _ length: Int) -> Int { bytes[from..<from + length].reduce(0) { $0 << 8 | Int($1) } }
                    let index = number(22, 2), pieces = number(24, 2), size = number(28, 4), again = bytes[27] & 2 > 0
                    let lost = self.lock.withLock { () -> Bool in
                        if Array(bytes[18..<22]) == [0, 0, 0, 0], self.lastKeyframe != Array(bytes[14..<18]) {
                            self.lastKeyframe = Array(bytes[14..<18])
                            self.keyframeCount += 1
                        }
                        if self.nextShare > 0, !again, self.losing == nil || self.losing! == Array(bytes[14..<22]) {
                            self.losing = Array(bytes[14..<22])
                            if index >= Int(Double(pieces) * (1 - self.nextShare)) { self.lostCount += 1; return true }
                        }
                        self.largest = max(self.largest, size)
                        if size > 182_080, let large = self.losingLarge, large.isEmpty || large == Array(bytes[14..<22]) {
                            self.losingLarge = Array(bytes[14..<22])
                            self.lostCount += 1
                            return true
                        }
                        let gone = Double(pieces) * self.lostShare
                        guard size > 182_080, !again || self.lostShare == 1, index >= pieces / 3, Double(index - pieces / 3) < gone else { return false }
                        self.lostCount += 1
                        return true
                    }
                    if lost { continue }
                    self.lock.withLock { self.arrivedCount += 1 }
                }
                self.pass(toDevice: true)
                let speed = self.speed
                arrives = max(arrives + (speed > 0 ? Double(count) * 8 / speed : 0.000_001), .now() + delay)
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
    private var timesLeft = 0, keyframeBytes = 0, keyframeCount = 0, overTCP = 0, overTCPBytes = 0
    var leftUDP: Int { lock.withLock { timesLeft } }
    /// Suspending it stops the picture, as a screen on which nothing moves does.
    var screen: DispatchSourceTimer? {
        capture.flatMap { Mirror(reflecting: $0).children.first { $0.label == "syntheticTimer" }?.value as? DispatchSourceTimer }
    }
    var largestKeyframe: Int { lock.withLock { keyframeBytes } }
    var keyframes: Int { radio.keyframes + keyframesOverTCP }
    var keyframesOverTCP: Int { lock.withLock { keyframeCount } }
    /// All other pictures.
    var picturesOverTCP: Int { lock.withLock { overTCP } }
    var largestOverTCP: Int { lock.withLock { overTCPBytes } }

    /// Gives the Host a picture the way ScreenCaptureKit does.
    func show(_ image: CVPixelBuffer) {
        let parts = Mirror(reflecting: capture!).children
        let queue = parts.first { $0.label == "queue" }!.value as! DispatchQueue
        let origin = parts.first { $0.label == "syntheticOrigin" }!.value as! UInt64
        queue.async {
            var format: CMVideoFormatDescription?, sample: CMSampleBuffer?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: Int64(DispatchTime.now().uptimeNanoseconds - origin), timescale: 1_000_000_000),
                decodeTimeStamp: .invalid)
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format!,
                                                     sampleTiming: &timing, sampleBufferOut: &sample)
            let info = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true) as! [NSMutableDictionary]
            info[0][SCStreamFrameInfo.status.rawValue] = SCFrameStatus.complete.rawValue
            self.capture!.stream(noStream, didOutputSampleBuffer: sample!, of: .screen)
        }
    }

    /// Pictures full of detail, each different from the one before. With `moving` only so many lines at the top are,
    /// and the lower half has no detail: a keyframe as large as those of an iPad's desktop, and small pictures after it.
    func detailedPictures(_ count: Int, moving: Int? = nil) -> [CVPixelBuffer] {
        let parts = Mirror(reflecting: capture!).children
        let width = parts.first { $0.label == "width" }!.value as! Int, height = parts.first { $0.label == "height" }!.value as! Int
        var random: UInt64 = 42
        return (0..<count).map { _ in
            var ownRandom = random
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &made)
            let image = made!
            for (key, value) in [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                                 (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                                 (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] {
                CVBufferSetAttachment(image, key, value, .shouldPropagate)
            }
            CVPixelBufferLockBaseAddress(image, [])
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(image, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let lines = CVPixelBufferGetHeightOfPlane(image, plane)
                for y in 0..<lines {
                    if plane == 0, y == moving { ownRandom = random; random = 42 }
                    let line = (base + y * stride).bindMemory(to: UInt64.self, capacity: stride / 8)
                    if plane == 1 || moving != nil && y >= lines / 2 { memset(line, 128, stride); continue }
                    if y % 2 > 0 { memcpy(line, base + (y - 1) * stride, stride); continue }
                    for x in 0..<stride / 8 {                   // squares of 2 by 2 points, each of its own grey
                        random = random &* 6364136223846793005 &+ 1442695040888963407
                        let greys = 0x0040_0040_0040_0040 + (random >> 8 & 0x007f_007f_007f_007f)
                        line[x] = greys << 8 | greys
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            if moving != nil { random = ownRandom }
            return image
        }
    }

    func accept(_ connection: NWConnection, radio: Radio, caps allowed: UInt16) {
        let channel = SecureChannel(connection: connection, role: .host, secret: secret)
        let display = class_createInstance(SCDisplay.self, 0) as! SCDisplay
        (display as NSObject).setValue(CGMainDisplayID(), forKey: "displayID")
        guard let capture = HostCapture(
            display: display, quality: scenario.hasPrefix("large") || scenario == "start" ? .native : .balanced, frameRate: ["start", "large-start", "repair"].contains(scenario) ? .fps120 : .fps60, syntheticVideo: true,
            sendVideo: { data, done in
                let keyframe = (try? VideoPacket.decode(data))?.isKeyframe == true
                self.lock.withLock {
                    if keyframe { self.keyframeCount += 1; self.keyframeBytes = max(self.keyframeBytes, data.count) } else { self.overTCP += 1; self.overTCPBytes = max(self.overTCPBytes, data.count) }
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
let noStream = class_createInstance(SCStream.self, 0) as! SCStream
let caps = UDPMediaV2Control.capAll & ~(keyframesOverTCP ? UDPMediaV2Control.capUDPKeyframe : 0)
    & ~(scenario == "large-old" ? UDPMediaV2Control.capLargePictures : 0)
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
            // The radio never leaves between two pictures. One is lost, others still arrive, and nobody hears that the
            // device asks for it.
            let lost = radio.lost
            radio.set(stream: false, deaf: true)
            radio.loseNext(1)
            await wait(1, for: "picture to lose") { radio.lost > lost }
            let before = radio.arrived
            await wait(1, for: "picture after the lost one") { radio.arrived > before + 1 }
            radio.set(datagrams: false, deaf: false)
            radio.loseNext(0)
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
        print("\(scenario): 10 lone changes, each shown after \(waits.map { String(Int($0)) }.joined(separator: ", ")) ms")
        if after.maximumDecodeGapNanoseconds < 500_000_000 { fail("the screen did not stand still") }
        if radio.foundDozing > 1 { fail("the radio was found dozing \(radio.foundDozing) times") }
        let late = after.maximumLateNanoseconds / 1_000_000      // counted as late, a still screen would be so for 600 ms
        if late > 200 { fail("a still screen counted as a picture \(late) ms late") }
        screen.resume()
    case "large", "large-lossy", "large-fails", "large-old":
        guard let screen = mac.screen else { fail("no picture source to stop") }
        screen.suspend()
        let images = mac.detailedPictures(8)
        // With the spare datagrams of a picture a loss of 10 % is repaired on the spot. For 20 % some are sent again.
        for share in scenario == "large-lossy" ? [0.1, 0.2] : [scenario == "large-fails" ? 1 : 0] {
            radio.losesOfLarge = share
            await pause(0.5)
            let before = (tcp: mac.picturesOverTCP, keyframes: mac.keyframes, lost: radio.lost)
            var waits: [Double] = []
            for image in images {
                let had = pictures(), changed = now()
                mac.show(image)
                await wait(3, for: "picture after a change of the whole screen") { pictures() > had }
                waits.append((now() - changed) * 1000)
                await pause(0.1)
            }
            let tcp = mac.picturesOverTCP - before.tcp, largest = max(radio.largestPicture, mac.largestOverTCP)
            print("\(scenario): \(images.count) changes of the whole screen, up to \(largest / 1000) KB each, shown after \(waits.map { String(Int($0)) }.joined(separator: ", ")) ms; \(tcp) went over TCP, \(radio.lost - before.lost) datagrams were lost")
            if largest <= 250_000 { fail("the pictures were too small for this test") }
            let keyframes = mac.keyframes - before.keyframes
            if keyframes != (scenario == "large-fails" ? 2 : 0) { fail("\(keyframes) keyframes were needed") }
            if scenario == "large-old" {
                if tcp < images.count || radio.largestPicture > 182_080 { fail("a picture went in datagrams that this device cannot put together") }
            } else if scenario == "large-fails" {
                if tcp != images.count - 1 { fail("\(tcp) pictures went over TCP after the first one and its keyframe failed") }
            } else {
                if tcp > 0 { fail("\(tcp) pictures went over TCP") }
                if share > 0, radio.lost == before.lost { fail("nothing was lost") }
            }
        }
    case "large-slow":
        guard let screen = mac.screen else { fail("no picture source to stop") }
        screen.suspend()
        let images = mac.detailedPictures(8), before = (tcp: mac.picturesOverTCP, keyframes: mac.keyframes)
        await pause(0.5)
        radio.speed = 100_000_000
        _ = session.renderer?.snapshot(resetWindowMaximums: true)
        let had = pictures(), from = now()
        for change in 0..<60 {                                  // for a second the whole screen changes 60 times a second
            mac.show(images[change % images.count])
            await pause(max(0, from + Double(change + 1) / 60 - now()))
        }
        let shown = pictures() - had
        await pause(1)
        let late = session.renderer!.snapshot().maximumLateNanoseconds / 1_000_000
        print("\(scenario): of 60 changes of the whole screen in 1 s, up to \(radio.largestPicture / 1000) KB each, \(shown) were shown over a link of 100 Mbps, up to \(late) ms late; \(mac.picturesOverTCP - before.tcp) went over TCP, \(mac.keyframes - before.keyframes) keyframes")
        if radio.largestPicture <= 250_000 { fail("the pictures were too small for this test") }
        if late > 200 { fail("pictures piled up in front of each other") }
        if shown < 8 { fail("only \(shown) pictures in a second") }
    case "large-start":
        guard let screen = mac.screen else { fail("no picture source to stop") }
        screen.suspend()
        let images = mac.detailedPictures(8, moving: 16)
        mac.show(images[0])
        await pause(0.6)
        radio.streamSpeed = 12_000_000
        let before = mac.keyframes, from = now()
        var had: [UInt64] = []
        mac.capture!.requestUDPKeyframe()
        for change in 0..<240 {
            if change % 60 == 0 { had.append(pictures()) }
            mac.show(images[change % images.count])
            await pause(max(0, from + Double(change + 1) / 120 - now()))
        }
        had.append(pictures())
        let shown = zip(had.dropFirst(), had).map { Int($0 - $1) }, keyframes = mac.keyframes - before
        print("\(scenario): after a keyframe of \(mac.largestKeyframe / 1000) KB over a link of 12 Mbps, pictures in each half second: \(shown.map(String.init).joined(separator: ", ")); \(keyframes) keyframe(s)")
        if mac.largestKeyframe < 200_000 { fail("the keyframe was too small for this test") }
        if keyframes != 1 { fail("one keyframe was asked for and \(keyframes) were sent") }
        if shown[2...].contains(where: { $0 < 15 }) { fail("no steady picture a second after the keyframe was asked for") }
    case "start":
        guard let screen = mac.screen else { fail("no picture source to stop") }
        screen.suspend()
        let images = mac.detailedPictures(8, moving: 16)
        mac.show(images[0])
        await pause(0.6)
        radio.streamSpeed = 2_500_000
        // The third time all of the first keyframe is lost, as while the radio is away, and the next one gets through.
        // The last time nothing large does.
        for (what, share, limit, least) in [("nothing lost", 0, 120, 90), ("40 % lost", 0.4, 200, 90), ("the first one lost", 0, 700, 45),
                                            ("each one lost", 1, 3_000, 0)] as [(String, Double, UInt64, UInt64)] {
            let first = what == "the first one lost"
            radio.losesOfLarge = share
            await pause(0.3)
            _ = session.renderer?.snapshot(resetWindowMaximums: true)
            let before = (tcp: mac.keyframesOverTCP, all: mac.keyframes, lost: radio.lost, shown: pictures()), from = now()
            if first { radio.losesNextLarge() }
            mac.capture!.requestUDPKeyframe()
            for change in 0..<180 {
                mac.show(images[change % images.count])
                await pause(max(0, from + Double(change + 1) / 120 - now()))
            }
            let shown = pictures() - before.shown
            await wait(3, for: "picture after the keyframe") { pictures() > before.shown }
            await pause(0.1)
            let late = session.renderer!.snapshot().maximumLateNanoseconds / 1_000_000, tcp = mac.keyframesOverTCP - before.tcp
            let all = mac.keyframes - before.all, largest = max(radio.largestPicture, mac.largestKeyframe)
            print("\(scenario): \(what), \(radio.lost - before.lost) datagrams of a keyframe of \(largest / 1000) KB: a picture up to \(late) ms late, \(shown) of 180 shown in 1.5 s, \(tcp) of \(all) keyframes over TCP")
            if largest < 200_000 { fail("the keyframe was too small for this test") }
            if late > limit || shown < least { fail("the picture stood for \(late) ms") }
            if (tcp, all) != (share == 1 ? (1, 3) : first ? (0, 2) : (0, 1)) { fail("\(all) keyframes were sent, \(tcp) of them over TCP") }
            if !session.udpVideoActive || mac.leftUDP > 0 { fail("UDP was given up") }
        }
    case "repair":
        await pause(0.5)
        for (what, share, keeps, delay) in [("a small picture lost whole", 1, 0, 0), ("half of a picture lost, and the next seven come at once", 0.5, 0.07, 0),
                                            ("half of a picture lost, and the answer takes 80 ms", 0.5, 0, 0.08)] as [(String, Double, Double, Double)] {
            radio.set(delay: delay)
            await pause(0.5)
            _ = session.renderer?.snapshot(resetWindowMaximums: true)
            let before = (keyframes: mac.keyframes, asked: session.udpKeyframeReqCount, lost: radio.lost)
            radio.loseNext(share)
            if keeps > 0 { radio.set(keeps: true); await pause(keeps); radio.set(keeps: false) }
            await pause(0.4)
            radio.loseNext(0)
            let late = session.renderer!.snapshot().maximumLateNanoseconds / 1_000_000
            print("\(scenario): \(what): \(radio.lost - before.lost) datagrams lost, a picture up to \(late) ms late, \(mac.keyframes - before.keyframes) keyframes")
            if radio.lost == before.lost { fail("nothing was lost") }
            if mac.keyframes > before.keyframes || session.udpKeyframeReqCount > before.asked { fail("\(what): a keyframe was needed") }
        }
    case "udp-breaks":                                          // TCP works, and only the device sees what is wrong with UDP
        let from = now()
        radio.set(breaks: true)
        mac.capture!.requestUDPKeyframe()                       // and from then on every keyframe is in vain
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
cases=(udp-dies "silence tcp" silence still kept late large-lossy start large-start repair udp-breaks large large-fails large-old large-slow)
if [ $# -gt 0 ]; then cases=("$*"); fi
# The longest first, and no more than six at once: they measure how late pictures are, and share one encoder.
printf '%s\n' "${cases[@]}" | xargs -L 1 -P 6 "$build_dir/probe"

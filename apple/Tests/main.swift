import Foundation
import CoreGraphics
import CryptoKit
import Network

enum TestFailure: Error {
    case expectation(String)
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw TestFailure.expectation(message) }
}

func rejects(_ message: String, _ operation: () throws -> Void) throws {
    do {
        try operation()
    } catch {
        return
    }
    throw TestFailure.expectation(message)
}

let secret = Data(repeating: 0x11, count: 32)
let wrongSecret = Data(repeating: 0x22, count: 32)
let viewerNonce = Data(repeating: 0x33, count: 32)
let hostNonce = Data(repeating: 0x44, count: 32)
let freshNonce = Data(repeating: 0x55, count: 32)

func testHandshake() throws {
    let hello = try SessionCrypto.hello(secret: secret, nonce: viewerNonce)
    let roundTrip = try JSONDecoder().decode(HandshakeMessage.self, from: JSONEncoder().encode(hello))
    let response = try SessionCrypto.response(secret: secret, viewerNonce: viewerNonce, hostNonce: hostNonce)
    try expect(SessionCrypto.verifyViewer(roundTrip, secret: secret), "rejects valid viewer proof")
    try expect(SessionCrypto.verifyHost(response, secret: secret, viewerNonce: viewerNonce), "rejects valid host proof")
    try expect(!SessionCrypto.verifyViewer(hello, secret: wrongSecret), "accepts wrong viewer key")
    try expect(!SessionCrypto.verifyHost(response, secret: wrongSecret, viewerNonce: viewerNonce), "accepts wrong host key")
    try expect(!SessionCrypto.verifyHost(response, secret: secret, viewerNonce: freshNonce), "accepts different viewer nonce")
    let changedNonce = HandshakeMessage(v: 1, role: "host", nonce: freshNonce, proof: response.proof)
    try expect(!SessionCrypto.verifyHost(changedNonce, secret: secret, viewerNonce: viewerNonce), "accepts changed host nonce")
    let changedRole = HandshakeMessage(v: 1, role: "host", nonce: hello.nonce, proof: hello.proof)
    try expect(!SessionCrypto.verifyViewer(changedRole, secret: secret), "accepts wrong role")
    try expect(!SessionCrypto.verifyHost(changedRole, secret: secret, viewerNonce: viewerNonce), "accepts reflected viewer proof")
    let wrongVersion = HandshakeMessage(v: 2, role: "viewer", nonce: hello.nonce, proof: hello.proof)
    try expect(!SessionCrypto.verifyViewer(wrongVersion, secret: secret), "accepts unsupported handshake version")
    try rejects("accepts truncated nonce") {
        _ = try SessionCrypto.hello(secret: secret, nonce: Data(viewerNonce.dropLast()))
    }
}

func cipher(_ label: String = SessionCrypto.viewerDirection, nonce: Data = hostNonce) -> CipherDirection {
    let key = SessionCrypto.key(secret: secret, viewerNonce: viewerNonce, hostNonce: nonce, direction: label)
    return CipherDirection(key: key, label: label)
}

func testCipher() throws {
    let sender = cipher()
    let receiver = cipher()
    let first = Data([6])
    let second = Data([4, 42])
    let firstFrame = try sender.seal(first)
    let secondFrame = try sender.seal(second)
    try expect(firstFrame.prefix(12) == Data(repeating: 0, count: 12), "first frame nonce is not zero")
    try rejects("accepts out-of-order frame") { _ = try receiver.open(secondFrame) }
    var tampered = firstFrame
    tampered[12] ^= 1
    try rejects("accepts tampered ciphertext") { _ = try receiver.open(tampered) }
    try rejects("accepts truncated ciphertext") { _ = try receiver.open(Data(firstFrame.prefix(27))) }
    let opposite = cipher(SessionCrypto.hostDirection)
    try rejects("accepts reflected ciphertext") { _ = try opposite.open(firstFrame) }
    let key = SessionCrypto.key(secret: secret, viewerNonce: viewerNonce, hostNonce: hostNonce, direction: SessionCrypto.viewerDirection)
    let wrongContext = CipherDirection(key: key, label: SessionCrypto.hostDirection)
    try rejects("ignores authenticated direction label") { _ = try wrongContext.open(firstFrame) }
    let fresh = cipher(nonce: freshNonce)
    try rejects("accepts ciphertext from previous handshake") { _ = try fresh.open(firstFrame) }
    try expect(receiver.sequence == 0 && fresh.sequence == 0, "failed decrypt advances sequence")
    try expect(receiver.open(firstFrame) == first, "first plaintext differs")
    try rejects("accepts replayed ciphertext") { _ = try receiver.open(firstFrame) }
    try expect(receiver.open(secondFrame) == second, "second plaintext differs after replay rejection")
    try expect(receiver.sequence == 2 && sender.sequence == 2, "sequence differs after two frames")
}

func testInvites() throws {
    let direct = ConnectionInvite(host: "2001:db8::1", port: 65535, key: Data(repeating: 0xff, count: 32))
    try expect(ConnectionInvite.parse(" \(direct.url)\n") == direct, "IPv6 invite round trip differs")
    let room = Data(repeating: 0x66, count: 16).base64URL
    let ticket = wrongSecret.base64URL
    let relay = ConnectionInvite(host: "relay.example", port: 443, key: secret, relay: true, room: room, ticket: ticket)
    try expect(ConnectionInvite.parse(relay.url) == relay, "relay invite round trip differs")
    let reusable = ConnectionInvite(host: "100.64.0.1", port: 48732, key: secret, persistentID: UUID())
    try expect(ConnectionInvite.parse(reusable.url) == reusable, "reusable invite round trip differs")
    try expect(direct.displayEndpoint == "[2001:db8::1]:65535" && !direct.displayEndpoint.contains(direct.key.base64URL),
               "direct display endpoint mismatch or leaked credential")
    try expect(relay.displayEndpoint == "relay.example:443 (via relay)"
               && !relay.displayEndpoint.contains(secret.base64URL)
               && !relay.displayEndpoint.contains(ticket),
               "relay display endpoint mismatch or leaked credential")
    try expect(reusable.displayEndpoint == "100.64.0.1:48732", "reusable display endpoint mismatch")
    try rejects("accepts a reusable relay invitation") { _ = try ConnectionInvite.parse(relay.url + "&persist=\(reusable.persistentID!)") }
    try rejects("accepts malformed persistent identity") { _ = try ConnectionInvite.parse(direct.url + "&persist=1") }
    try rejects("accepts duplicate persistent identity") { _ = try ConnectionInvite.parse(reusable.url + "&persist=\(reusable.persistentID!)") }
    let invalid: [(String, String)] = [
        ("duplicate", direct.url + "&port=22"),
        ("unknown field", direct.url + "&extra=1"),
        ("fragment", direct.url + "#fragment"),
        ("path", direct.url.replacingOccurrences(of: "connect?", with: "connect/path?")),
        ("credentials", direct.url.replacingOccurrences(of: "//connect?", with: "//user@connect?")),
        ("version", direct.url.replacingOccurrences(of: "v=1", with: "v=2")),
        ("zero port", direct.url.replacingOccurrences(of: "65535", with: "0")),
        ("overflow port", direct.url.replacingOccurrences(of: "65535", with: "65536")),
        ("invalid host", direct.url.replacingOccurrences(of: "2001:db8::1", with: "%20")),
        ("short key", direct.url.replacingOccurrences(of: direct.key.base64URL, with: "AA")),
        ("padded key", direct.url + "="),
        ("noncanonical base64url", direct.url.replacingOccurrences(of: direct.key.base64URL, with: String(direct.key.base64URL.dropLast()) + "9")),
        ("invalid base64url alphabet", direct.url.replacingOccurrences(of: "_", with: "/")),
        ("missing relay ticket", relay.url.replacingOccurrences(of: "&ticket=\(ticket)", with: "")),
        ("short relay room", relay.url.replacingOccurrences(of: room, with: "AA")),
        ("relay fields in direct mode", relay.url.replacingOccurrences(of: "&relay=1", with: "")),
        ("https scheme", "https://example.com/connect"),
        ("wrong custom host", "eightremote://other?v=1"),
        ("oversized invite", direct.url + String(repeating: "a", count: 4097)),
    ]
    for (label, value) in invalid {
        try rejects("accepts \(label)") { _ = try ConnectionInvite.parse(value) }
    }
}

func testSavedHosts() throws {
    let id = UUID()
    let invite = ConnectionInvite(host: "100.64.0.1", port: 48732, key: secret, persistentID: id)
    let saved = SavedHost(id: id, name: "  Test Mac  ", invite: invite.url)
    let data = try SecurePersistence.encodeSavedHosts([saved])
    let decoded = try SecurePersistence.decodeSavedHosts(data)
    try expect(decoded.count == 1 && decoded[0].name == "Test Mac" && decoded[0].id == id, "saved host metadata differs")
    try expect(ConnectionInvite.parse(decoded[0].invite) == invite, "saved credential or endpoint differs")
    try expect(SecurePersistence.decodeSavedHosts(SecurePersistence.encodeSavedHosts([])).isEmpty, "empty host list differs")
    try rejects("saves a one-shot invite") {
        _ = try SavedHost(id: id, name: "Mac", invite: ConnectionInvite(host: "127.0.0.1", port: 12345, key: secret).url).validated()
    }
    try rejects("saves an inconsistent host identity") { _ = try SavedHost(id: UUID(), name: "Mac", invite: invite.url).validated() }
    for name in ["   ", String(repeating: "a", count: 65), "Mac\u{0000}Host"] {
        try rejects("accepts an invalid saved host name") { _ = try SavedHost(id: id, name: name, invite: invite.url).validated() }
    }
    try rejects("stores duplicate host identities") { _ = try SecurePersistence.encodeSavedHosts([saved, saved]) }
    try rejects("reads corrupt saved hosts") { _ = try SecurePersistence.decodeSavedHosts(Data("{broken".utf8)) }
    try rejects("reads oversized saved hosts") { _ = try SecurePersistence.decodeSavedHosts(Data(repeating: 0, count: 192 * 1024 + 1)) }
    try rejects("reads an unvalidated archive") {
        _ = try SecurePersistence.decodeSavedHosts(JSONEncoder().encode([SavedHost(id: UUID(), name: "Mac", invite: invite.url)]))
    }
    let tooMany = (0..<33).map { i -> SavedHost in
        let id = UUID()
        return SavedHost(id: id, name: "Mac \(i)", invite: ConnectionInvite(host: "100.64.0.1", port: 48732, key: secret, persistentID: id).url)
    }
    try rejects("stores more than 32 hosts") { _ = try SecurePersistence.encodeSavedHosts(tooMany) }
}

func testLocalRoutes() throws {
    let addresses = ["10.0.0.7", "172.16.0.1", "192.168.0.2", "fd12::2"]
    let routes = addresses.enumerated().map { index, address in
        LocalRouteCandidate(address: address, port: UInt16(49_152 + index))
    }
    for address in addresses {
        try expect(LocalRouteAddress.normalized(address) == address, "valid private literal rejected")
    }
    try expect(LocalRouteAddress.normalized("FD12:0:0:0:0:0:0:2") == "fd12::2", "ULA canonicalization differs")
    for address in ["1.1.1.1", "100.64.0.1", "127.0.0.1", "172.32.0.1", "192.168.0.02",
                    "2001:db8::1", "fe80::1", "fd12::2%en0", "::ffff:192.168.0.2",
                    "::ffff:c0a8:2", "host.local", "fd12::2\u{0}"] {
        try expect(LocalRouteAddress.normalized(address) == nil, "accepted an ineligible local route")
    }
    for value: LocalRouteControl in [.request, .offer([]), .offer(routes)] {
        let bytes = try value.encode()
        try expect(LocalRouteControl.decode(bytes) == value && LocalRouteControl.matches(bytes),
                   "local capability round trip differs")
        for length in 0..<bytes.count {
            try rejects("accepts truncated local capability") { _ = try LocalRouteControl.decode(Data(bytes.prefix(length))) }
        }
        try rejects("accepts trailing capability bytes") { _ = try LocalRouteControl.decode(bytes + Data([0])) }
        var badVersion = bytes
        badVersion[4] = 2
        try rejects("accepts unknown capability version") { _ = try LocalRouteControl.decode(badVersion) }
    }
    let offer = try LocalRouteControl.offer([routes[0]]).encode()
    var badUTF8 = offer
    badUTF8[8] = 0xff
    try rejects("accepts malformed route address") { _ = try LocalRouteControl.decode(badUTF8) }
    var badCount = offer
    badCount[6] = 5
    try rejects("accepts more than four route records") { _ = try LocalRouteControl.decode(badCount) }
    var badPort = offer
    badPort[badPort.count - 2] = 0
    badPort[badPort.count - 1] = 0
    try rejects("accepts zero advertised port") { _ = try LocalRouteControl.decode(badPort) }
    for invalid in [[routes[0], routes[0]], routes + [routes[0]],
                    [LocalRouteCandidate(address: "FD12::2", port: 48732)],
                    [LocalRouteCandidate(address: "1.1.1.1", port: 48732)]] {
        try rejects("encodes invalid or repeated route candidates") { _ = try LocalRouteControl.offer(invalid).encode() }
    }

    let id = UUID()
    let invite = ConnectionInvite(host: "100.64.0.1", port: 48732, key: secret, persistentID: id)
    let legacy = SavedHost(id: id, name: "Mac", invite: invite.url)
    let encoded = try SecurePersistence.encodeSavedHosts([legacy])
    let legacyArchive = try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]]
    try expect(legacyArchive?.first?["localRoutes"] == nil && legacyArchive?.first?["localRoutesUpdatedAt"] == nil,
               "legacy archive should omit optional cache fields")
    try expect(SecurePersistence.decodeSavedHosts(encoded) == [legacy], "legacy archive compatibility differs")
    let stamp = Date(timeIntervalSince1970: 1_800_000_000)
    var cached = legacy
    cached.localRoutes = routes
    cached.localRoutesUpdatedAt = stamp
    let decoded = try SecurePersistence.decodeSavedHosts(SecurePersistence.encodeSavedHosts([cached]))
    try expect(decoded == [cached], "cached route archive round trip differs")
    try expect(decoded[0].usableLocalRoutes(now: stamp) == routes, "fresh routes missing")
    try expect(decoded[0].usableLocalRoutes(now: stamp.addingTimeInterval(86_400)) == routes, "TTL boundary differs")
    try expect(decoded[0].usableLocalRoutes(now: stamp.addingTimeInterval(86_401)).isEmpty, "expired routes used")
    try expect(decoded[0].usableLocalRoutes(now: stamp.addingTimeInterval(-1)).isEmpty, "future routes used")
    for invalidRoutes in [[LocalRouteCandidate(address: addresses[0], port: 0)],
                          [routes[0], routes[0]], routes + [routes[0]]] {
        cached.localRoutes = invalidRoutes
        try rejects("decodes invalid cached route list") {
            _ = try SecurePersistence.decodeSavedHosts(JSONEncoder().encode([cached]))
        }
    }
    cached.localRoutes = routes
    cached.localRoutesUpdatedAt = nil
    try rejects("decodes unpaired cache fields") {
        _ = try SecurePersistence.decodeSavedHosts(JSONEncoder().encode([cached]))
    }
}

func testVideo() throws {
    let avcc = Data([0, 0, 0, 2, 0x65, 0x80, 0, 0, 0, 1, 0x06])
    let packet = VideoPacket(timestampUs: 0x0102030405060708, width: 1920, height: 1080, isKeyframe: true,
                             parameterSets: [Data([0x67, 0x01]), Data([0x68, 0x02])], avcc: avcc)
    let bytes = try packet.encode()
    try expect(bytes.prefix(14) == Data([1, 2, 3, 4, 5, 6, 7, 8, 7, 128, 4, 56, 1, 2]), "video header differs from wire format")
    let decoded = try VideoPacket.decode(bytes)
    try expect(decoded.timestampUs == packet.timestampUs && decoded.width == packet.width && decoded.height == packet.height
               && decoded.isKeyframe && decoded.parameterSets == packet.parameterSets && decoded.avcc == avcc,
               "decoded video fields differ")
    for length in 0..<bytes.count {
        try rejects("accepts truncated packet at byte \(length)") { _ = try VideoPacket.decode(Data(bytes.prefix(length))) }
    }
    try rejects("accepts trailing video bytes") { _ = try VideoPacket.decode(bytes + Data([0])) }

    let malformed: [(String, Int, UInt8)] = [
        ("excess width", 8, 0xff),
        ("unsupported flags", 12, 4),
        ("excess parameter sets", 13, 5),
        ("empty parameter set", 15, 0),
        ("excess AVCC length", 25, 0xff),
        ("empty NAL", 29, 0),
        ("oversized NAL", 29, 0xff),
    ]
    for (label, offset, value) in malformed {
        var changed = bytes
        changed[offset] = value
        try rejects("accepts \(label)") { _ = try VideoPacket.decode(changed) }
    }

    let hevc = VideoPacket(timestampUs: 999_001, width: 2360, height: 1532, isKeyframe: true,
                           parameterSets: [Data([0x40, 0x01]), Data([0x42, 0x01]), Data([0x44, 0x01])],
                           avcc: Data([0, 0, 0, 2, 0x26, 0x01]), codec: .hevc)
    let hevcBytes = try hevc.encode()
    try expect(hevcBytes[12] == 3, "HEVC keyframe wire flags differ")
    let decodedHEVC = try VideoPacket.decode(hevcBytes)
    try expect(decodedHEVC.codec == .hevc && decodedHEVC.isKeyframe
               && decodedHEVC.parameterSets == hevc.parameterSets && decodedHEVC.avcc == hevc.avcc,
               "decoded HEVC video packet differs")
    var hevcDependent = hevc
    hevcDependent.isKeyframe = false
    hevcDependent.parameterSets = []
    let hevcDependentBytes = try hevcDependent.encode()
    try expect(hevcDependentBytes[12] == 2 && (try VideoPacket.decode(hevcDependentBytes)).codec == .hevc,
               "HEVC dependent wire flags differ")

    for control in [VideoCodecControl.requestHEVC, .acceptedHEVC] {
        try expect(try VideoCodecControl.decode(control.encode()) == control, "codec control round trip differs")
    }
    for invalidControl in [Data(), Data([0x38, 0x52, 0x56, 0x43, 1]),
                           Data([0x38, 0x52, 0x56, 0x43, 2, 1]),
                           Data([0x38, 0x52, 0x56, 0x43, 1, 3]),
                           Data([0x38, 0x52, 0x56, 0x43, 1, 1, 0])] {
        try rejects("accepts invalid codec control") { _ = try VideoCodecControl.decode(invalidControl) }
    }

    var invalid = packet
    invalid.height = 0
    try rejects("encodes zero height") { _ = try invalid.encode() }
}

func testInput() throws {
    let valid: [InputMessage] = [
        .init(kind: "move", seq: 1, x: 0, y: 1),
        .init(kind: "down", seq: 2, x: 1, y: 0, button: 2),
        .init(kind: "up", seq: 3, x: 1, y: 0, button: 2),
        .init(kind: "scroll", seq: 4, dx: -1000, dy: 1000),
        .init(kind: "keyDown", seq: 5, keyCode: 127, modifiers: 0x00020000),
        .init(kind: "keyUp", seq: 6, keyCode: 127),
        .init(kind: "text", seq: 7, text: String(repeating: "é", count: 128)),
        .init(kind: "releaseAll", seq: 8),
        .init(kind: "relativeMove", seq: 9, dx: -12.5, dy: 8.25),
        .init(kind: "down", seq: 10, button: 0),
        .init(kind: "up", seq: 11, button: 0),
    ]
    for input in valid {
        try input.validate()
        try expect(JSONDecoder().decode(InputMessage.self, from: JSONEncoder().encode(input)) == input, "input JSON round trip differs")
    }
    let invalid: [InputMessage] = [
        .init(kind: "releaseAll", seq: 0),
        .init(kind: "move", seq: 1, x: 0),
        .init(kind: "move", seq: 1, x: .nan, y: 0),
        .init(kind: "move", seq: 1, x: 0, y: 1.01),
        .init(kind: "up", seq: 1, x: 0, y: 0, button: 3),
        .init(kind: "scroll", seq: 1, dx: .infinity, dy: 0),
        .init(kind: "scroll", seq: 1, dx: 0, dy: -1001),
        .init(kind: "keyDown", seq: 1, keyCode: 128),
        .init(kind: "keyUp", seq: 1, keyCode: 1, modifiers: 1),
        .init(kind: "text", seq: 1, text: ""),
        .init(kind: "text", seq: 1, text: String(repeating: "é", count: 129)),
        .init(kind: "unknown", seq: 1),
        .init(kind: "relativeMove", seq: 1, dx: 5),
        .init(kind: "relativeMove", seq: 1, dx: 1001, dy: 0),
        .init(kind: "down", seq: 1, x: 0.5, button: 0),
    ]
    for (index, input) in invalid.enumerated() {
        try rejects("accepts invalid input fixture \(index + 1)") { try input.validate() }
    }
    var wrongVersion = valid[0]
    wrongVersion.v = 2
    try rejects("accepts unsupported input version") { try wrongVersion.validate() }
}

func testPointer() throws {
    func map(_ x: Double, _ y: Double, remoteWidth: Double = 200, remoteHeight: Double = 100) -> CGPoint? {
        PointerGeometry.normalized(x: x, y: y, viewWidth: 200, viewHeight: 200, remoteWidth: remoteWidth, remoteHeight: remoteHeight)
    }
    try expect(map(100, 100) == CGPoint(x: 0.5, y: 0.5), "image center maps incorrectly")
    try expect(map(0, 50) == CGPoint.zero, "top image boundary maps incorrectly")
    try expect(map(200, 150) == CGPoint(x: 1, y: 1), "bottom image boundary maps incorrectly")
    try expect(map(100, 49) == nil && map(100, 151) == nil, "accepts horizontal bars")
    try expect(map(49, 100, remoteWidth: 100, remoteHeight: 200) == nil, "accepts vertical bar")
    try expect(map(.nan, 100) == nil && map(100, 100, remoteHeight: 0) == nil, "accepts invalid geometry")
}

func testViewport() throws {
    let view = CGSize(width: 200, height: 200)
    let remote = CGSize(width: 200, height: 100)
    let fit = VideoViewport()
    try expect(fit.imageRect(viewSize: view, remoteSize: remote) == CGRect(x: 0, y: 50, width: 200, height: 100), "fit rectangle differs")
    try expect(fit.normalized(CGPoint(x: 100, y: 49), viewSize: view, remoteSize: remote) == nil, "letterbox accepts a touch")
    let anchor = CGPoint(x: 70, y: 80)
    let zoomed = fit.zoomed(to: 3, around: anchor, viewSize: view, remoteSize: remote)
    let before = fit.normalized(anchor, viewSize: view, remoteSize: remote)!
    let after = zoomed.normalized(anchor, viewSize: view, remoteSize: remote)!
    try expect(abs(before.x - after.x) < 0.000001 && abs(before.y - after.y) < 0.000001, "zoom moved anchored remote pixel")
    let shifted = zoomed.panned(by: CGPoint(x: 20, y: 10), viewSize: view, remoteSize: remote)
    let shiftedPoint = shifted.normalized(CGPoint(x: anchor.x + 20, y: anchor.y + 10), viewSize: view, remoteSize: remote)!
    try expect(abs(before.x - shiftedPoint.x) < 0.000001 && abs(before.y - shiftedPoint.y) < 0.000001, "pan moved wrong image direction")
    for aspect in [remote, CGSize(width: 100, height: 200), CGSize(width: 300, height: 100)] {
        for zoom in [1.0, 1.5, 2, 4] {
            for delta in [-10000.0, 0, 10000] {
                let viewport = VideoViewport(zoom: zoom).panned(by: CGPoint(x: delta, y: -delta), viewSize: view, remoteSize: aspect)
                let rect = viewport.imageRect(viewSize: view, remoteSize: aspect)!
                try expect(rect.width < view.width || (rect.minX <= 0.000001 && rect.maxX >= view.width - 0.000001), "pan exposes horizontal blank space")
                try expect(rect.height < view.height || (rect.minY <= 0.000001 && rect.maxY >= view.height - 0.000001), "pan exposes vertical blank space")
                for point in [CGPoint(x: 50, y: 50), CGPoint(x: 100, y: 100), CGPoint(x: 150, y: 150)] {
                    if let mapped = viewport.normalized(point, viewSize: view, remoteSize: aspect) {
                        try expect(abs(rect.minX + mapped.x * rect.width - point.x) < 0.000001 && abs(rect.minY + mapped.y * rect.height - point.y) < 0.000001, "rendered pixel and pointer differ")
                    }
                }
                try expect(viewport.zoomed(to: 1, around: anchor, viewSize: view, remoteSize: aspect) == fit, "Fit did not reset pan")
            }
        }
    }
    try expect(zoomed.normalized(CGPoint(x: -1, y: 100), viewSize: view, remoteSize: remote) == nil, "offscreen touch accepted on zoomed image")
    try expect(fit.imageRect(viewSize: .zero, remoteSize: remote) == nil, "zero-size geometry accepted")
    try expect(fit.imageRect(viewSize: CGSize(width: CGFloat.infinity, height: 100), remoteSize: remote) == nil, "infinite geometry accepted")
    try expect(VideoViewport(zoom: .nan, center: CGPoint(x: CGFloat.nan, y: CGFloat.infinity)).constrained(viewSize: view, remoteSize: remote) == fit, "nonfinite viewport not reset")
    try expect(fit.zoomed(to: 99, around: anchor, viewSize: view, remoteSize: remote).zoom == 4, "zoom exceeds maximum")
    try expect(zoomed.panned(by: CGPoint(x: CGFloat.nan, y: 0), viewSize: view, remoteSize: remote) == zoomed, "invalid pan changed viewport")
}

func testRustGuard() throws {
    let guardrail = HostInputGuard()
    let down = InputMessage(kind: "down", seq: 1, x: 0.5, y: 0.5, button: 0)
    let up = InputMessage(kind: "up", seq: 2, x: 0.5, y: 0.5, button: 0)
    try expect(!guardrail.validate(down), "authorizes input before session begins")
    let generation = guardrail.begin()
    try expect(generation > 0, "returns an invalid session generation")
    try expect(!guardrail.validate(up), "accepts a sequence gap")
    let duplicate = Data(#"{"v":1,"seq":1,"seq":1,"kind":"releaseAll"}"#.utf8)
    try expect(!guardrail.validateJSON(duplicate), "accepts duplicate raw JSON fields")
    let padded = Data(#"{"v":1,"seq":1,"kind":"releaseAll"}"#.utf8) + Data(repeating: 0x20, count: 4096)
    try expect(!guardrail.validateJSON(padded), "accepts oversized raw JSON")
    try expect(guardrail.validate(down), "rejects first valid input after malformed input")
    try expect(!guardrail.validate(down), "accepts stale input")
    try expect(guardrail.validate(up), "rejects ordered release")
    let releaseAll = Data(#"{"v":1,"seq":3,"kind":"releaseAll"}"#.utf8)
    try expect(guardrail.validateJSON(releaseAll), "rejects valid raw JSON")
    guardrail.end()
    try expect(!guardrail.validate(down), "authorizes input after session ends")
    try expect(guardrail.begin() > generation, "session generation does not advance")
    try expect(guardrail.validate(down), "new session retains old sequence")
    guardrail.end()
}

func testChannelPayload() throws {
    let messages: [ChannelMessage] = [
        .video(Data([1])), .input(Data(repeating: 2, count: 4096)), .status(Data(repeating: 3, count: 65536)),
        .ping(Data(repeating: 4, count: 128)), .pong(Data(repeating: 5, count: 128)), .ready, .disconnect,
    ]
    for (index, message) in messages.enumerated() {
        try expect(message.payload.first == UInt8(index + 1), "wrong application message type")
        try expect(ChannelMessage.parse(message.payload).payload == message.payload, "application payload round trip differs")
        if index > 0 {
            try rejects("accepts overlong application payload type \(index + 1)") {
                _ = try ChannelMessage.parse(message.payload + Data([0]))
            }
        }
    }
    try rejects("accepts empty application payload") { _ = try ChannelMessage.parse(Data()) }
    try rejects("accepts unknown application type") { _ = try ChannelMessage.parse(Data([255])) }
}

func testVideoFeedback() throws {
    for value in [VideoFeedback.request, .accepted, .decoded(timestampUs: 42), .decoded(timestampUs: UInt64.max)] {
        try expect(VideoFeedback.decode(value.encode()) == value, "feedback round trip differs")
    }
    for value in [Data(), Data(VideoFeedback.request.encode().dropLast()),
                  VideoFeedback.request.encode() + Data([0]),
                  Data([0x38, 0x52, 0x56, 0x46, 2, 1]),
                  Data([0x38, 0x52, 0x56, 0x46, 1, 4]),
                  VideoFeedback.decoded(timestampUs: 42).encode() + Data([0])] {
        try rejects("accepts malformed or unsupported feedback") { _ = try VideoFeedback.decode(value) }
    }
    var credits = VideoCreditWindow()
    try rejects("ACK without a sent frame accepted") { _ = try credits.acknowledge(timestampUs: 1, at: 0) }
    try credits.sent(timestampUs: 1, at: 1_000_000)
    try credits.sent(timestampUs: 2, at: 2_000_000)
    try expect(credits.isFull && credits.count == 2, "feedback window exceeds two")
    try rejects("third unacknowledged frame accepted") { try credits.sent(timestampUs: 3, at: 3_000_000) }
    try rejects("out-of-order ACK accepted") { _ = try credits.acknowledge(timestampUs: 2, at: 3_000_000) }
    try expect(credits.count == 2, "rejected ACK consumed a credit")
    try expect(credits.oldestAgeMilliseconds(at: 12_000_000) == 11, "ACK age did not use the host clock")
    try expect(credits.acknowledge(timestampUs: 1, at: 12_000_000) == 11, "ACK latency differs")
    try rejects("duplicate ACK accepted") { _ = try credits.acknowledge(timestampUs: 1, at: 13_000_000) }
    try credits.sent(timestampUs: 3, at: 14_000_000)
    try expect(credits.contains(timestampUs: 3) && !credits.contains(timestampUs: 1), "credit identity differs")
    _ = try credits.acknowledge(timestampUs: 2, at: 15_000_000)
    _ = try credits.acknowledge(timestampUs: 3, at: 16_000_000)
    try expect(credits.count == 0 && credits.oldestAgeMilliseconds(at: 17_000_000) == nil, "ACK window did not drain")
    try rejects("old timestamp reused after drain") { try credits.sent(timestampUs: 3, at: 18_000_000) }
    for requested in [-1, 0, 1, 2, 4, Int.max] {
        try expect(VideoCreditWindow(maximumCount: requested).maximumCount == 2,
                   "unrecognized credit limit changed the bound")
    }
    var experimental = VideoCreditWindow(maximumCount: 3)
#if DEBUG
    try expect(experimental.maximumCount == 3, "Debug credit comparison unavailable")
#else
    try expect(experimental.maximumCount == 2, "Release credit limit changed")
#endif
    for timestamp in 1...experimental.maximumCount {
        try experimental.sent(timestampUs: UInt64(timestamp), at: UInt64(timestamp))
    }
    try expect(experimental.isFull, "configured window did not fill")
    try rejects("configured credit bound exceeded") {
        try experimental.sent(timestampUs: 4, at: 4)
    }
    try rejects("experimental window accepted out-of-order ACK") {
        _ = try experimental.acknowledge(timestampUs: 2, at: 5)
    }
}

func testLocalCursorControl() throws {
    let validStates: [LocalCursorControl] = [
        .request,
        .accepted,
        .state(x: 0, y: 1, kind: .arrow, visible: true),
        .state(x: 0.375, y: 0.625, kind: .iBeam, visible: false),
        .state(x: 1, y: 0, kind: .resizeNS, visible: true),
    ]
    for value in validStates {
        let encoded = try value.encode()
        try expect(LocalCursorControl.matches(encoded), "cursor control magic mismatch")
        try expect(LocalCursorControl.decode(encoded) == value, "cursor control round trip differs")
    }
    for bad in [
        LocalCursorControl.state(x: -0.01, y: 0.5, kind: .arrow, visible: true),
        LocalCursorControl.state(x: 0.5, y: 1.01, kind: .arrow, visible: true),
        LocalCursorControl.state(x: .nan, y: 0.5, kind: .arrow, visible: true),
        LocalCursorControl.state(x: .infinity, y: 0.5, kind: .arrow, visible: true),
    ] {
        try rejects("encoded invalid cursor coordinates") { _ = try bad.encode() }
    }
    let stateBytes = try LocalCursorControl.state(x: 0.5, y: 0.5, kind: .arrow, visible: true).encode()
    var badKind = [UInt8](stateBytes)
    badKind[14] = 99
    var badVisible = [UInt8](stateBytes)
    badVisible[15] = 2
    var badCoord = [UInt8](stateBytes)
    let negOne = Float(-1).bitPattern
    badCoord[6] = UInt8((negOne >> 24) & 0xff)
    badCoord[7] = UInt8((negOne >> 16) & 0xff)
    badCoord[8] = UInt8((negOne >> 8) & 0xff)
    badCoord[9] = UInt8(negOne & 0xff)
    for malformed in [
        Data(),
        Data([0x38, 0x52, 0x43, 0x55, 2, 1]),
        Data([0x38, 0x52, 0x43, 0x55, 1, 9]),
        Data([0x38, 0x52, 0x43, 0x55, 1, 1, 0]),
        Data(stateBytes.dropLast()),
        stateBytes + Data([0]),
        Data(badKind),
        Data(badVisible),
        Data(badCoord),
    ] {
        try rejects("decoded malformed local cursor message") { _ = try LocalCursorControl.decode(malformed) }
    }
}

func testScrollCoalescing() throws {
    let first = InputMessage(kind: "scroll", seq: 1, x: 0.5, y: 0.5, dx: 3, dy: 600, modifiers: 0)
    var next = InputMessage(kind: "scroll", seq: 2, x: 0.5, y: 0.5, dx: -2, dy: 400, modifiers: 0)
    let merged = first.coalescedScroll(with: next)
    try expect(merged?.dx == 1 && merged?.dy == 1000, "adjacent scroll lost its summed delta")
    next.dy = 401
    try expect(first.coalescedScroll(with: next) == nil, "scroll overflow must stay a separate event")
    next.dy = -500
    next.x = 0.6
    try expect(first.coalescedScroll(with: next) == nil, "scroll crossed a target change")
    next.x = first.x
    next.modifiers = 1 << 17
    try expect(first.coalescedScroll(with: next) == nil, "scroll crossed a modifier change")
    next.modifiers = first.modifiers
    next.kind = "keyUp"
    try expect(first.coalescedScroll(with: next) == nil, "scroll swallowed a key transition")
    next.kind = "scroll"
    next.dy = .nan
    try expect(first.coalescedScroll(with: next) == nil, "scroll accepted nonfinite deltas")
}

func testRelativeMouseControlAndCoalescing() throws {
    for value in [RelativeMouseControl.request, .accepted] {
        let encoded = value.encode()
        try expect(RelativeMouseControl.matches(encoded), "relative mouse magic mismatch")
        try expect(try RelativeMouseControl.decode(encoded) == value, "relative mouse round trip differs")
    }
    for malformed in [
        Data(),
        Data([0x38, 0x52, 0x52, 0x4d, 2, 1]),
        Data([0x38, 0x52, 0x52, 0x4d, 1, 9]),
        Data([0x38, 0x52, 0x52, 0x4d, 1, 1, 0]),
    ] {
        try rejects("decoded malformed relative mouse control") { _ = try RelativeMouseControl.decode(malformed) }
    }
    let first = InputMessage(kind: "relativeMove", seq: 1, dx: 3.5, dy: -600, modifiers: 0)
    var next = InputMessage(kind: "relativeMove", seq: 2, dx: -1.5, dy: -400, modifiers: 0)
    let merged = first.coalescedRelativeMove(with: next)
    try expect(merged?.dx == 2 && merged?.dy == -1000, "relative move lost summed delta")
    next.dy = -401
    try expect(first.coalescedRelativeMove(with: next) == nil, "relative move overflow must not merge")
    next.dy = 10
    next.modifiers = 1 << 17
    try expect(first.coalescedRelativeMove(with: next) == nil, "relative move crossed modifier change")
    next.modifiers = 0
    next.kind = "move"
    try expect(first.coalescedRelativeMove(with: next) == nil, "relative move merged with absolute move")
    next.kind = "relativeMove"
    next.dx = .infinity
    try expect(first.coalescedRelativeMove(with: next) == nil, "relative move accepted nonfinite delta")
}

func testLoopback(advertisesRoutes: Bool) throws {
    let parameters = SecureChannel.tcpParameters()
    try expect((parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay == true,
               "interactive TCP did not disable Nagle buffering")
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let listenerQueue = DispatchQueue(label: "com.eightremote.test-listener")
    let bound = DispatchSemaphore(value: 0)
    let hostReady = DispatchSemaphore(value: 0)
    let viewerReady = DispatchSemaphore(value: 0)
    let inputReceived = DispatchSemaphore(value: 0)
    let pongReceived = DispatchSemaphore(value: 0)
    let hostClosed = DispatchSemaphore(value: 0)
    let viewerClosedLocally = DispatchSemaphore(value: 0)
    let offerReceived = DispatchSemaphore(value: 0)
    let input = Data(#"{"v":1,"seq":1,"kind":"releaseAll"}"#.utf8)
    let ping = try LocalRouteControl.request.encode()
    let routes = [LocalRouteCandidate(address: "192.168.0.2", port: 49_152)]
    let offer = try LocalRouteControl.offer(routes).encode()
    var host: SecureChannel?
    var listening = false
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
            listening = true
            bound.signal()
        case .failed, .cancelled:
            listening = false
            bound.signal()
        default:
            break
        }
    }
    listener.newConnectionHandler = { connection in
        let channel = SecureChannel(connection: connection, role: .host, secret: secret)
        channel.onReady = { hostReady.signal() }
        channel.onMessage = { message in
            if case .input(let bytes) = message, bytes == input {
                inputReceived.signal()
            }
        }
        if advertisesRoutes {
            channel.onPing = { [weak channel] bytes in
                if (try? LocalRouteControl.decode(bytes)) == .request {
                    channel?.send(.status(offer))
                }
            }
        }
        channel.onCloseClassified = { kind, _ in
            if kind == .peerStopped { hostClosed.signal() }
        }
        host = channel
        channel.start()
    }
    listener.start(queue: listenerQueue)
    defer {
        listener.cancel()
        listenerQueue.sync { host?.close() }
    }

    let deadline = DispatchTime.now() + 5
    func awaitSignal(_ signal: DispatchSemaphore, _ failure: String) throws {
        try expect(signal.wait(timeout: deadline) == .success, failure)
    }
    try awaitSignal(bound, "loopback listener did not start")
    guard let port = listenerQueue.sync(execute: { listening ? listener.port : nil }) else {
        throw TestFailure.expectation("loopback listener could not bind")
    }
    let viewer = SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: SecureChannel.tcpParameters()),
                               role: .viewer, secret: secret)
    viewer.onReady = { viewerReady.signal() }
    viewer.onMessage = { message in
        if case .pong(let bytes) = message, bytes == ping {
            pongReceived.signal()
        }
        if case .status(let bytes) = message,
           !advertisesRoutes || (try? LocalRouteControl.decode(bytes)) == .offer(routes) {
            offerReceived.signal()
        }
    }
    viewer.onCloseClassified = { kind, _ in
        if kind == .local { viewerClosedLocally.signal() }
    }
    viewer.start()
    defer { viewer.close() }

    try awaitSignal(viewerReady, "viewer never authenticated")
    try awaitSignal(hostReady, "host never received encrypted ready")
    // An older host ignores optional feedback offers and continues its session.
    viewer.send(.status(VideoFeedback.request.encode()))
    viewer.send(.input(input))
    try awaitSignal(inputReceived, "host never received authenticated input")
    viewer.send(.ping(ping))
    try awaitSignal(pongReceived, "viewer never received matching pong")
    if advertisesRoutes {
        try awaitSignal(offerReceived, "viewer never received authenticated route offer")
        viewer.send(.disconnect)
        try awaitSignal(hostClosed, "host never classified peer disconnect")
    } else {
        try expect(offerReceived.wait(timeout: .now() + .milliseconds(100)) == .timedOut,
                   "legacy behavior sent a route status")
        try expect(viewerClosedLocally.wait(timeout: .now()) == .timedOut, "viewer closed before local action")
        viewer.close()
        try awaitSignal(viewerClosedLocally, "viewer never classified local close")
    }
}

func awaitNetwork(_ signal: DispatchSemaphore, _ failure: String) throws {
    try expect(signal.wait(timeout: .now() + 5) == .success, failure)
}

func testHeartbeatRTT() throws {
    let relay = try RelayFixture()
    defer { withExtendedLifetime(relay) {} }
    let host = relay.channel(role: .host, secret: secret)
    let viewer = relay.channel(role: .viewer, secret: secret)
    defer { host.close(); viewer.close() }

    let registered = DispatchSemaphore(value: 0)
    let viewerReady = DispatchSemaphore(value: 0)
    let rttReceived = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var measuredRTT: Double?
    viewer.onRTT = { rtt in
        lock.withLock { measuredRTT = rtt }
        rttReceived.signal()
    }
    host.onRelayReady = { registered.signal() }
    viewer.onReady = { viewerReady.signal() }
    host.start()
    try awaitNetwork(registered, "heartbeat host did not register")
    viewer.start()
    try awaitNetwork(viewerReady, "heartbeat viewer never authenticated")
    try awaitNetwork(rttReceived, "viewer never received heartbeat RTT")
    let rtt = lock.withLock { measuredRTT }
    try expect(rtt.map { $0 >= 0 && $0 < 5000 } == true, "measured RTT out of bounds")
}

func testRelayLoopback() throws {
    let relay = try RelayFixture()
    defer { withExtendedLifetime(relay) {} }
    let host = relay.channel(role: .host, secret: secret)
    let viewer = relay.channel(role: .viewer, secret: secret)
    defer { host.close(); viewer.close() }
    let registered = DispatchSemaphore(value: 0)
    let hostReady = DispatchSemaphore(value: 0)
    let viewerReady = DispatchSemaphore(value: 0)
    let inputReceived = DispatchSemaphore(value: 0)
    let videoReceived = DispatchSemaphore(value: 0)
    let hostClosed = DispatchSemaphore(value: 0)
    let viewerClosed = DispatchSemaphore(value: 0)
    let input = Data(#"{"v":1,"seq":1,"kind":"releaseAll"}"#.utf8)
    // A framing fixture larger than the relay's copy buffer; this is not decodable video.
    let video = Data(repeating: 0x5a, count: 512 * 1024)
    host.onRelayReady = { registered.signal() }
    host.onReady = { hostReady.signal() }
    host.onMessage = { message in
        if case .input(let data) = message, data == input { inputReceived.signal() }
    }
    viewer.onReady = { viewerReady.signal() }
    viewer.onMessage = { message in
        if case .video(let data) = message, data == video { videoReceived.signal() }
    }
    host.onClose = { reason in
        if reason == "Peer disconnected." { hostClosed.signal() }
    }
    viewer.onClose = { _ in viewerClosed.signal() }
    host.start()
    try awaitNetwork(registered, "relay never acknowledged host registration")
    try expect(hostReady.wait(timeout: .now()) == .timedOut, "relay WAIT authorized a host without a viewer")
    viewer.start()
    try awaitNetwork(hostReady, "relay host never received encrypted ready")
    try awaitNetwork(viewerReady, "relay viewer never authenticated")
    host.send(.video(video))
    viewer.send(.input(input))
    try awaitNetwork(videoReceived, "relayed video payload differs or did not arrive")
    try awaitNetwork(inputReceived, "relayed input differs or did not arrive")
    viewer.send(.disconnect)
    try awaitNetwork(hostClosed, "relay host did not receive disconnect")
    try awaitNetwork(viewerClosed, "relay did not propagate host EOF")
}

func testAsyncVideoBackpressure() throws {
    // Hold the video consumer open: input must still cross the encrypted relay,
    // while a second dependent video packet must not reach the consumer yet.
    for (prefetch, closeWhilePending) in [(false, false), (false, true), (true, false), (true, true)] {
        let relay = try RelayFixture()
        let host = relay.channel(role: .host, secret: secret)
        let viewer = relay.channel(role: .viewer, secret: secret)
        #if DEBUG
        viewer.debugVideoPrefetch = prefetch
        #endif
        defer { host.close(); viewer.close(); withExtendedLifetime(relay) {} }
        let registered = DispatchSemaphore(value: 0)
        let hostReady = DispatchSemaphore(value: 0)
        let viewerReady = DispatchSemaphore(value: 0)
        let delivered = DispatchSemaphore(value: 0)
        let inputReceived = DispatchSemaphore(value: 0)
        let viewerClosed = DispatchSemaphore(value: 0)
        let pingDelivered = DispatchSemaphore(value: 0)
        viewer.onPing = { _ in pingDelivered.signal() }
        let lock = NSLock()
        var deliveries: [(Data, (Bool) -> Void)] = []
        let input = Data(#"{"v":1,"seq":1,"kind":"scroll","dx":0,"dy":12}"#.utf8)
        host.onRelayReady = { registered.signal() }
        host.onReady = { hostReady.signal() }
        host.onMessage = { message in
            if case .input(let data) = message, data == input { inputReceived.signal() }
        }
        viewer.onReady = { viewerReady.signal() }
        viewer.onClose = { _ in viewerClosed.signal() }
        viewer.onVideo = { data, completion in
            lock.lock(); deliveries.append((data, completion)); lock.unlock()
            delivered.signal()
        }
        func delivery(_ index: Int) -> (Data, (Bool) -> Void) {
            lock.lock(); defer { lock.unlock() }
            return deliveries[index]
        }
        host.start()
        try awaitNetwork(registered, "async video host did not register")
        viewer.start()
        try awaitNetwork(hostReady, "async video host not ready")
        try awaitNetwork(viewerReady, "async video viewer not ready")
        for byte: UInt8 in [1, 2] { host.send(.video(Data([byte]))) }
        host.send(.ping(Data([9])))
        for byte: UInt8 in [3, 4] { host.send(.video(Data([byte]))) }
        try awaitNetwork(delivered, "first video not delivered")
        try expect(delivery(0).0 == Data([1]), "first video reordered")
        try expect(delivered.wait(timeout: .now() + 0.1) == .timedOut, "video consumer backlog exceeded one")
        viewer.send(.input(input))
        try awaitNetwork(inputReceived, "blocked video consumer also blocked reverse input")
        delivery(0).1(true)
        try awaitNetwork(delivered, "second video not resumed")
        try expect(delivery(1).0 == Data([2]), "second video reordered")
        // Reusing an older completion must neither close nor advance a new read.
        delivery(0).1(false)
        delivery(0).1(true)
        try expect(delivered.wait(timeout: .now() + 0.1) == .timedOut, "stale completion advanced another video")
        try expect(pingDelivered.wait(timeout: .now() + 0.1) == .timedOut, "lookahead delivered control before preceding video completion")
        delivery(1).1(true)
        try awaitNetwork(pingDelivered, "ordered control did not resume after video")
        try awaitNetwork(delivered, "third video not resumed")
        try expect(delivery(2).0 == Data([3]), "third video reordered")
        if closeWhilePending { viewer.close() } else { delivery(2).1(false) }
        try awaitNetwork(viewerClosed, "pending video failed to close")
        delivery(2).1(true)
        try expect(delivered.wait(timeout: .now() + 0.1) == .timedOut, "completion after close resumed video")
    }
}

func testAuthenticatedInputReceiveBackpressure() throws {
    // Real authenticated framing through the existing local relay fixture. Only
    // the first input pauses; the remaining inputs and ping must stay unread.
    for ending in ["resume", "close", "timeout"] {
        let relay = try RelayFixture()
        let host = relay.channel(role: .host, secret: secret)
        let viewer = relay.channel(role: .viewer, secret: secret)
        defer { host.close(); viewer.close(); withExtendedLifetime(relay) {} }
        let registered = DispatchSemaphore(value: 0)
        let hostReady = DispatchSemaphore(value: 0)
        let viewerReady = DispatchSemaphore(value: 0)
        let delivered = DispatchSemaphore(value: 0)
        let pongReceived = DispatchSemaphore(value: 0)
        let hostClosed = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var inputs: [Data] = []
        var resume: ((Bool) -> Void)?
        var closeReason: String?
        var fallbackInput = false
        let expected = (1...3).map { sequence in
            Data("{\"v\":1,\"seq\":\(sequence),\"kind\":\"releaseAll\"}".utf8)
        }
        let ping = Data([0x12, 0x34])
        host.onRelayReady = { registered.signal() }
        host.onReady = { hostReady.signal() }
        viewer.onReady = { viewerReady.signal() }
        host.onHostInput = { data, completion in
            lock.lock()
            inputs.append(data)
            let pause = inputs.count == 1
            if pause { resume = completion }
            lock.unlock()
            delivered.signal()
            return pause
        }
        host.onMessage = { message in
            if case .input = message { lock.lock(); fallbackInput = true; lock.unlock() }
        }
        host.onClose = { reason in
            lock.lock(); closeReason = reason; lock.unlock()
            hostClosed.signal()
        }
        viewer.onMessage = { message in
            if case .pong(let bytes) = message, bytes == ping { pongReceived.signal() }
        }
        host.start()
        try awaitNetwork(registered, "input-pause host did not register")
        viewer.start()
        try awaitNetwork(hostReady, "input-pause host not authenticated")
        try awaitNetwork(viewerReady, "input-pause viewer not authenticated")
        for input in expected { viewer.send(.input(input)) }
        viewer.send(.ping(ping))
        try awaitNetwork(delivered, "first authenticated input did not arrive")
        lock.lock(); let completion = resume; let first = inputs; lock.unlock()
        try expect(first == [expected[0]], "paused input reordered or drained further frames")
        guard let completion else { throw TestFailure.expectation("missing input resume callback") }
        // Stay well inside the 250ms pause cap; deterministic deadline edge
        // behavior belongs to SecureInputReceivePause's isolated unit tests.
        try expect(pongReceived.wait(timeout: .now() + .milliseconds(20)) == .timedOut,
                   "ping bypassed the paused authenticated input read")
        if ending == "resume" {
            completion(true)
            // Repeated callbacks must not start an extra reader or close the channel.
            completion(false)
            completion(true)
            try awaitNetwork(delivered, "second input did not resume")
            try awaitNetwork(delivered, "third input did not resume")
            try awaitNetwork(pongReceived, "queued ping did not receive pong after input resumed")
            lock.lock(); let received = inputs; let fallback = fallbackInput; lock.unlock()
            try expect(received == expected && !fallback, "resumed authenticated input lost FIFO or duplicated delivery")
            try expect(hostClosed.wait(timeout: .now()) == .timedOut,
                       "duplicate input completion closed an active channel")
        } else {
            if ending == "close" { host.close() }
            try awaitNetwork(hostClosed, "pending input did not close or time out")
            lock.lock(); let reason = closeReason; lock.unlock()
            try expect(reason == (ending == "timeout" ? "Input delivery timed out." : "Disconnected."),
                       "pending input closed for an unexpected reason")
            completion(true)
            completion(false)
            try expect(delivered.wait(timeout: .now() + .milliseconds(30)) == .timedOut,
                       "stale input completion after close restarted receive")
            lock.lock(); let received = inputs; let fallback = fallbackInput; lock.unlock()
            try expect(received == [expected[0]] && !fallback, "closed input pause delivered queued input")
            try expect(pongReceived.wait(timeout: .now()) == .timedOut,
                       "closed input pause answered queued ping")
        }
    }
}

func testNegotiatedVideoCredits() throws {
    let relay = try RelayFixture()
    let host = relay.channel(role: .host, secret: secret)
    let viewer = relay.channel(role: .viewer, secret: secret)
    defer { host.close(); viewer.close(); withExtendedLifetime(relay) {} }
    let registered = DispatchSemaphore(value: 0)
    let delivered = DispatchSemaphore(value: 0)
    let hostClosed = DispatchSemaphore(value: 0)
    let inputReceived = DispatchSemaphore(value: 0)
    let stateQueue = DispatchQueue(label: "8Remote.test.video-credits")
    let lock = NSLock()
    var deliveries: [(UInt64, (Bool) -> Void)] = []
    var invalidOrder = false
    var legacyDone = false
    var requested = false
    var accepted = false
    var viewerAccepted = false
    var credits = VideoCreditWindow()
    var nextTimestamp: UInt64 = 1
    var maximumOutstanding = 0
    let input = Data(#"{"v":1,"seq":1,"kind":"releaseAll"}"#.utf8)

    func pump() {
        while accepted && !credits.isFull && nextTimestamp <= 4 {
            let timestamp = nextTimestamp
            do { try credits.sent(timestampUs: timestamp, at: DispatchTime.now().uptimeNanoseconds) }
            catch { host.close(); return }
            maximumOutstanding = max(maximumOutstanding, credits.count)
            nextTimestamp += 1
            var payload = Data(); payload.appendBE(timestamp)
            host.send(.video(payload))
        }
    }
    func negotiate() {
        guard legacyDone, requested, !accepted else { return }
        accepted = true
        host.send(.status(VideoFeedback.accepted.encode())) { success in
            if success { stateQueue.async { pump() } }
            else { host.close() }
        }
    }
    host.onRelayReady = { registered.signal() }
    host.onReady = {
        // A pre-negotiation startup frame must appear before accepted and must
        // never consume the new protocol's credits.
        host.send(.video(Data([0]))) { success in
            stateQueue.async { legacyDone = success; negotiate() }
        }
    }
    host.onMessage = { message in
        if case .input(let data) = message, data == input { inputReceived.signal(); return }
        guard case .status(let data) = message else { return }
        stateQueue.sync {
            do {
                switch try VideoFeedback.decode(data) {
                case .request:
                    guard !requested else { throw TestFailure.expectation("duplicate request") }
                    requested = true; negotiate()
                case .decoded(let timestamp):
                    guard accepted else { throw TestFailure.expectation("early ACK") }
                    _ = try credits.acknowledge(timestampUs: timestamp, at: DispatchTime.now().uptimeNanoseconds)
                    pump()
                case .accepted: throw TestFailure.expectation("wrong feedback direction")
                }
            } catch { host.close() }
        }
    }
    host.onClose = { _ in hostClosed.signal() }
    viewer.onReady = { viewer.send(.status(VideoFeedback.request.encode())) }
    viewer.onMessage = { message in
        guard case .status(let data) = message else { return }
        if (try? VideoFeedback.decode(data)) == .accepted && !viewerAccepted { viewerAccepted = true }
        else { lock.lock(); invalidOrder = true; lock.unlock() }
    }
    viewer.onVideo = { data, completion in
        if data == Data([0]) {
            if viewerAccepted { lock.lock(); invalidOrder = true; lock.unlock() }
            completion(true)
            return
        }
        var reader = ByteReader(data: data)
        let timestamp: UInt64 = (try? reader.integer()) ?? 0
        lock.lock()
        if !viewerAccepted { invalidOrder = true }
        deliveries.append((timestamp, completion))
        lock.unlock()
        delivered.signal()
    }
    func delivery(_ index: Int) -> (UInt64, (Bool) -> Void) {
        lock.lock(); defer { lock.unlock() }
        return deliveries[index]
    }
    host.start()
    try awaitNetwork(registered, "credit host did not register")
    viewer.start()
    try awaitNetwork(delivered, "negotiated first frame not delivered")
    try expect(delivery(0).0 == 1, "first credited frame reordered")
    try expect(stateQueue.sync { credits.count == 2 && nextTimestamp == 3 }, "producer ignored the two-frame credit limit")
    viewer.send(.input(input))
    try awaitNetwork(inputReceived, "reverse input blocked while credits exhausted")
    for index in 0..<2 {
        let current = delivery(index)
        viewer.send(.status(VideoFeedback.decoded(timestampUs: current.0).encode()))
        current.1(true)
        try awaitNetwork(delivered, "ACK failed to resume bounded delivery")
        try expect(delivery(index + 1).0 == UInt64(index + 2), "credited frames reordered")
    }
    viewer.send(.status(VideoFeedback.decoded(timestampUs: 999).encode()))
    try awaitNetwork(hostClosed, "out-of-window ACK did not close the session")
    lock.lock(); let badOrder = invalidOrder; lock.unlock()
    try expect(!badOrder, "negotiation crossed the legacy/new video boundary")
    try expect(stateQueue.sync { maximumOutstanding == 2 }, "credit high-water mark differs")
    delivery(2).1(true)
}

func testRelayWrongTicket() throws {
    let relay = try RelayFixture()
    defer { withExtendedLifetime(relay) {} }
    let host = relay.channel(role: .host, secret: secret)
    let wrong = relay.channel(role: .viewer, secret: secret, ticket: wrongSecret.base64URL)
    let viewer = relay.channel(role: .viewer, secret: secret)
    defer { host.close(); wrong.close(); viewer.close() }
    let registered = DispatchSemaphore(value: 0)
    let rejected = DispatchSemaphore(value: 0)
    let unauthorized = DispatchSemaphore(value: 0)
    let hostReady = DispatchSemaphore(value: 0)
    let viewerReady = DispatchSemaphore(value: 0)
    host.onRelayReady = { registered.signal() }
    host.onReady = { hostReady.signal() }
    wrong.onReady = { unauthorized.signal() }
    wrong.onClose = { reason in
        if reason == "Relay rejected the session or the host is unavailable." { rejected.signal() }
    }
    viewer.onReady = { viewerReady.signal() }
    host.start()
    try awaitNetwork(registered, "relay host registration failed")
    wrong.start()
    try awaitNetwork(rejected, "relay accepted a wrong routing ticket")
    try expect(unauthorized.wait(timeout: .now()) == .timedOut, "wrong ticket authorized a viewer")
    try expect(hostReady.wait(timeout: .now()) == .timedOut, "wrong ticket consumed host registration")
    viewer.start()
    try awaitNetwork(viewerReady, "wrong ticket prevented the legitimate viewer from joining")
    try awaitNetwork(hostReady, "legitimate viewer did not authorize host")
}

func testRelayWrongSecret() throws {
    let relay = try RelayFixture()
    defer { withExtendedLifetime(relay) {} }
    let host = relay.channel(role: .host, secret: secret)
    let viewer = relay.channel(role: .viewer, secret: wrongSecret)
    defer { host.close(); viewer.close() }
    let registered = DispatchSemaphore(value: 0)
    let unauthorized = DispatchSemaphore(value: 0)
    let hostClosed = DispatchSemaphore(value: 0)
    let viewerClosed = DispatchSemaphore(value: 0)
    host.onRelayReady = { registered.signal() }
    host.onReady = { unauthorized.signal() }
    viewer.onReady = { unauthorized.signal() }
    host.onCloseClassified = { kind, reason in
        if kind == .protocolViolation && reason == "Authentication failed." { hostClosed.signal() }
    }
    viewer.onClose = { _ in viewerClosed.signal() }
    host.start()
    try awaitNetwork(registered, "relay host registration failed")
    viewer.start()
    try awaitNetwork(hostClosed, "relay ticket bypassed media authentication")
    try awaitNetwork(viewerClosed, "failed authentication did not close the viewer")
    try expect(unauthorized.wait(timeout: .now()) == .timedOut, "wrong media key authorized a session")
}

func testTCPParameters() throws {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    let expectedInteractiveVideo = environment["EIGHTREMOTE_INTERACTIVE_VIDEO"] == "1"
    let expectedAckStretchingDisabled = environment["EIGHTREMOTE_TCP_MORE_ACKS"] != "0"
    #else
    let expectedInteractiveVideo = false
    let expectedAckStretchingDisabled = true
    #endif
    let parameters = SecureChannel.tcpParameters()
    try expect(SecureChannel.interactiveVideoRequested == expectedInteractiveVideo, "incorrect interactive video opt-in")
    #if DEBUG
    let expectedServiceClass = QuicReplayTransport.trialServiceClass(environment: environment)
        ?? (expectedInteractiveVideo ? .interactiveVideo : .bestEffort)
    for (name, expected) in [("bestEffort", NWParameters.ServiceClass.bestEffort),
                              ("responsiveData", .responsiveData), ("interactiveVideo", .interactiveVideo)] {
        try expect(QuicReplayTransport.trialServiceClass(environment: ["EIGHTREMOTE_TRIAL_SERVICE_CLASS": name]) == expected,
                   "incorrect explicit trial service class")
    }
    try expect(QuicReplayTransport.trialServiceClass(environment: ["EIGHTREMOTE_TRIAL_SERVICE_CLASS": "responsiveAV"]) == nil,
               "unsupported trial service class accepted")
    #else
    let expectedServiceClass: NWParameters.ServiceClass = .bestEffort
    #endif
    try expect(parameters.serviceClass == expectedServiceClass, "incorrect TCP service class")
    guard let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options else {
        throw TestFailure.expectation("TCP transport options missing")
    }
    try expect(tcp.noDelay, "TCP noDelay disabled")
    try expect(tcp.disableAckStretching == expectedAckStretchingDisabled, "incorrect ACK stretching setting")
}

func testLiveQuicServiceClass() throws {
    #if DEBUG
    let live = ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_LIVE": "1"]
    try expect(try QuicReplayTransport.liveServiceClass(environment: live) == .responsiveData,
               "live QUIC did not default to responsive data")
    for (name, expected) in [("bestEffort", NWParameters.ServiceClass.bestEffort),
                              ("responsiveData", .responsiveData), ("interactiveVideo", .interactiveVideo)] {
        var environment = live
        environment["EIGHTREMOTE_TRIAL_SERVICE_CLASS"] = name
        try expect(try QuicReplayTransport.liveServiceClass(environment: environment) == expected,
                   "live QUIC explicit service class was not retained")
    }
    var invalid = live
    invalid["EIGHTREMOTE_TRIAL_SERVICE_CLASS"] = "responsiveAV"
    try rejects("live QUIC accepts unsupported service class") {
        _ = try QuicReplayTransport.liveServiceClass(environment: invalid)
    }
    for environment in [[:], ["EIGHTREMOTE_TEST_QUIC": "1"],
                         ["EIGHTREMOTE_TEST_QUIC_LIVE": "1"],
                         ["EIGHTREMOTE_TEST_QUIC": "1", "EIGHTREMOTE_TEST_QUIC_LIVE": "0"]] {
        try expect(try QuicReplayTransport.liveServiceClass(environment: environment) == nil,
                   "unrelated transport inherited live QUIC default")
        var overridden = environment
        overridden["EIGHTREMOTE_TRIAL_SERVICE_CLASS"] = "bestEffort"
        try rejects("non-live QUIC accepts live service-class override") {
            _ = try QuicReplayTransport.liveServiceClass(environment: overridden)
        }
    }
    #endif
}

func testV18ProtocolsAndUDPMediaCodec() throws {
    let sessionID = Data(repeating: 0xab, count: 16)
    for control: UDPMediaControl in [.request, .offer(port: 51234, sessionID: sessionID), .active(port: 51235), .keyframeRequest, .disable] {
        let encoded = try control.encode()
        try expect(UDPMediaControl.matches(encoded) && (try UDPMediaControl.decode(encoded)) == control, "8RUD round trip differs")
    }
    try rejects("accepts zero UDP offer port") { _ = try UDPMediaControl.offer(port: 0, sessionID: sessionID).encode() }

    var sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .hostToViewer)
    var opener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .hostToViewer, permitsParity: true)
    var reassembler = UDPMediaCodec.Reassembler()
    let payload = Data(repeating: 0x5c, count: 3000)
    let frameID = UDPMediaCodec.makeFrameID(gopID: 3, pIndex: 7)
    try expect(UDPMediaCodec.splitFrameID(frameID) == (3, 7), "frameID packing differs")
    let wires = try sealer.seal(frameID: frameID, payload: payload, addParity: true)
    try expect(wires.count == 4, "expected 3 data shards + 1 XOR parity shard")
    var rebuilt: Data?
    for index in [0, 2, 3] {
        let frag = try opener.open(wires[index])
        rebuilt = try reassembler.assemble(frag, at: 1_000_000)
        if index == 0 {
            try expect(reassembler.hasPartial(frameID: frameID), "expected partial state while awaiting remaining shards")
        }
    }
    try expect(!reassembler.hasPartial(frameID: frameID), "completed frame should clear partial state")
    try expect(rebuilt == payload && reassembler.parityRecoveredCount == 1, "XOR parity recovery failed")

    // Stride-2 interleaved FEC: 6 data + 2 parity = 8 datagrams, recover 2 consecutive drops (#2, #3).
    let p6Count = 6 * UDPMediaCodec.payloadBytes - 111
    let p6 = Data((0..<p6Count).map { UInt8(($0 * 37 + 13) & 0xff) })
    let f6ID = UDPMediaCodec.makeFrameID(gopID: 4, pIndex: 1)
    let w6 = try sealer.seal(frameID: f6ID, payload: p6, addParity: true)
    try expect(w6.count == 8, "expected 6 data + 2 stride-2 parity shards")
    var rebuilt6: Data?
    for index in 0..<w6.count where index != 2 && index != 3 {
        let frag = try opener.open(w6[index])
        rebuilt6 = try reassembler.assemble(frag, at: 2_000_000)
    }
    try expect(rebuilt6 == p6 && reassembler.parityRecoveredCount == 2 && reassembler.lastParityRecoveryFrameID == f6ID,
               "stride-2 interleaved FEC failed on 2 consecutive drops")

    // Stride-4 interleaved FEC: 16 data + 4 parity = 20 datagrams, recover 4 consecutive drops (#8..#11).
    let p16Count = 16 * UDPMediaCodec.payloadBytes - 333
    let p16 = Data((0..<p16Count).map { UInt8(($0 * 53 + 7) & 0xff) })
    let f16ID = UDPMediaCodec.makeFrameID(gopID: 4, pIndex: 2)
    let w16 = try sealer.seal(frameID: f16ID, payload: p16, addParity: true)
    try expect(w16.count == 20, "expected 16 data + 4 stride-4 parity shards")
    var rebuilt16: Data?
    for index in 0..<w16.count where !(8...11).contains(index) {
        let frag = try opener.open(w16[index])
        rebuilt16 = try reassembler.assemble(frag, at: 3_000_000)
    }
    try expect(rebuilt16 == p16 && reassembler.parityRecoveredCount == 3 && reassembler.lastParityRecoveryFrameID == f16ID,
               "stride-4 interleaved FEC failed on 4 consecutive drops")

    // Unrecoverable check: drop #0 and #4 (same stride-4 group 0) and deliver parity shard 16.
    let fUnrecID = UDPMediaCodec.makeFrameID(gopID: 4, pIndex: 3)
    let wUnrec = try sealer.seal(frameID: fUnrecID, payload: p16, addParity: true)
    for index in 0..<wUnrec.count where index != 0 && index != 4 {
        let frag = try opener.open(wUnrec[index])
        _ = try reassembler.assemble(frag, at: 4_000_000)
    }
    try expect(reassembler.isParityUnrecoverable(frameID: fUnrecID),
               "expected isParityUnrecoverable to flag 2 drops in same stride-4 group")

    try rejects("accepts replayed UDP fragment") { _ = try opener.open(wires[0]) }
    let wrongDir = try? UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .viewerToHost, permitsParity: true)
    var openerWrong = wrongDir!
    try rejects("accepts wrong-direction UDP fragment") { _ = try openerWrong.open(wires[1]) }

    try expect(UDPMediaCodec.pingFrameID == 2 && UDPMediaCodec.pingFrameID != UDPMediaCodec.probeFrameID,
               "pingFrameID must be reserved as 2 and distinct from probeFrameID")
    let pingPayload = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef])
    var v2hSealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .viewerToHost)
    var v2hOpener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .viewerToHost, permitsParity: false)
    let pingWires = try v2hSealer.seal(frameID: UDPMediaCodec.pingFrameID, payload: pingPayload, addParity: false)
    try expect(pingWires.count == 1, "expected single UDP ping datagram")
    let openedPing = try v2hOpener.open(pingWires[0])
    try expect(openedPing.frameID == UDPMediaCodec.pingFrameID && openedPing.count == 1 && openedPing.payload == pingPayload,
               "UDP ping viewerToHost round trip differs")
    var h2vEchoSealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .hostToViewer)
    var h2vEchoOpener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .hostToViewer, permitsParity: true)
    let echoWires = try h2vEchoSealer.seal(frameID: UDPMediaCodec.pingFrameID, payload: openedPing.payload, addParity: false)
    let openedEcho = try h2vEchoOpener.open(echoWires[0])
    try expect(openedEcho.frameID == UDPMediaCodec.pingFrameID && openedEcho.count == 1 && openedEcho.payload == pingPayload,
               "UDP ping echo hostToViewer round trip differs")

    for audio: AudioControl in [.request, .accepted(sampleRate: 48_000, channels: 2, bitsPerSample: 16),
                                .pcm(seq: 42, data: Data(repeating: 0x11, count: 1920)), .mute(true), .mute(false)] {
        let encoded = try audio.encode()
        try expect(AudioControl.matches(encoded) && (try AudioControl.decode(encoded)) == audio, "8RAU round trip differs")
    }
    try rejects("accepts unaligned PCM length") { _ = try AudioControl.pcm(seq: 1, data: Data([1, 2, 3])).encode() }

    for pad: GamepadControl in [.request, .accepted(backendReady: true), .accepted(backendReady: false),
                                .state(slot: 2, buttons: 0x1055, leftTrigger: 200, rightTrigger: 55, lx: -16384, ly: 16384, rx: 1, ry: -1),
                                .releaseAll] {
        let encoded = try pad.encode()
        try expect(GamepadControl.matches(encoded) && (try GamepadControl.decode(encoded)) == pad, "8RGP round trip differs")
    }
    try rejects("accepts out-of-range gamepad slot") {
        _ = try GamepadControl.state(slot: 4, buttons: 0, leftTrigger: 0, rightTrigger: 0, lx: 0, ly: 0, rx: 0, ry: 0).encode()
    }

    let teleSample = HostTelemetrySample(
        v: 1, seq: 12, fps: 59.5, capAvgMs: 2.1, capMaxMs: 6.4,
        encAvgMs: 3.3, encMaxMs: 8.2, sendMaxMs: 4.1, creditWaitMaxMs: 9.0,
        hostGapMaxMs: 20.5, ackRttMs: 7.2, out: 2, brMbps: 11.5,
        udp: true, gpuPrio: true, noNew: 1, idrSent: 2, idrSkip: 1,
        udpPkts: 120, udpMaxDg: 16, maxKB: 48
    )
    let teleReq = try HostTelemetryControl.request.encode()
    try expect(HostTelemetryControl.matches(teleReq) && (try HostTelemetryControl.decode(teleReq)) == .request, "8RTM request round trip differs")
    let teleEncoded = try HostTelemetryControl.sample(teleSample).encode()
    try expect(teleEncoded.count <= HostTelemetryControl.maximumBytes, "8RTM sample exceeded bound")
    try expect(HostTelemetryControl.matches(teleEncoded) && (try HostTelemetryControl.decode(teleEncoded)) == .sample(teleSample), "8RTM sample round trip differs")
    let teleKbSample = HostTelemetrySample(
        v: 1, seq: 13, fps: 59.5, capAvgMs: 2.1, capMaxMs: 6.4,
        encAvgMs: 3.3, encMaxMs: 8.2, sendMaxMs: 4.1, creditWaitMaxMs: 9.0,
        hostGapMaxMs: 20.5, ackRttMs: 7.2, out: 2, brMbps: 11.5,
        udp: true, gpuPrio: true, noNew: 1, idrSent: 2, idrSkip: 1,
        udpPkts: 120, udpMaxDg: 16, maxKB: 48,
        allowIn: true, keysRx: 4, inErr: 1, dispHz: 60.0, vblankLock: true
    )
    let teleKbEncoded = try HostTelemetryControl.sample(teleKbSample).encode()
    try expect(teleKbEncoded.count <= HostTelemetryControl.maximumBytes, "8RTM kb sample exceeded bound")
    try expect(HostTelemetryControl.matches(teleKbEncoded) && (try HostTelemetryControl.decode(teleKbEncoded)) == .sample(teleKbSample), "8RTM kb sample round trip differs")
    let legacyTeleWire = Data([0x38, 0x52, 0x54, 0x4d, 1, 2]) + Data(#"{"v":1,"seq":1,"fps":60,"capAvgMs":1,"capMaxMs":2,"encAvgMs":1,"encMaxMs":2,"sendMaxMs":1,"creditWaitMaxMs":0,"hostGapMaxMs":16,"ackRttMs":5,"out":1,"brMbps":12,"udp":true,"gpuPrio":true,"noNew":0,"idrSent":0,"idrSkip":0,"udpPkts":10,"udpMaxDg":2,"maxKB":20}"#.utf8)
    if case .sample(let legacyTele) = try HostTelemetryControl.decode(legacyTeleWire) {
        try expect(legacyTele.allowIn == nil && legacyTele.keysRx == nil && legacyTele.inErr == nil && legacyTele.dispHz == nil && legacyTele.vblankLock == nil, "8RTM legacy defaults differ")
    } else {
        try expect(false, "8RTM legacy sample decode failed")
    }
    let badTeleOversized = Data([0x38, 0x52, 0x54, 0x4d, 1, 2]) + Data(repeating: 0x20, count: HostTelemetryControl.maximumBytes)
    try rejects("accepts oversized 8RTM sample") { _ = try HostTelemetryControl.decode(badTeleOversized) }
    try rejects("accepts invalid 8RTM version") { _ = try HostTelemetryControl.decode(Data([0x38, 0x52, 0x54, 0x4d, 1, 2]) + Data(#"{"v":2}"#.utf8)) }
    try rejects("accepts malformed 8RTM request") { _ = try HostTelemetryControl.decode(Data([0x38, 0x52, 0x54, 0x4d, 1, 1, 0])) }

    let dp = DisplayProfileControl.profile(width: 2360, height: 1640, refreshHz: 60, flags: 1)
    let dpEncoded = try dp.encode()
    try expect(dpEncoded.count == 14 && DisplayProfileControl.matches(dpEncoded) && (try DisplayProfileControl.decode(dpEncoded)) == dp, "8RDP profile round trip differs")
    let dpAck = try DisplayProfileControl.accepted.encode()
    try expect(DisplayProfileControl.matches(dpAck) && (try DisplayProfileControl.decode(dpAck)) == .accepted, "8RDP accepted round trip differs")
    try rejects("accepts invalid 8RDP width") { _ = try DisplayProfileControl.profile(width: 100, height: 1640, refreshHz: 60, flags: 1).encode() }
    try rejects("accepts invalid 8RDP refresh") { _ = try DisplayProfileControl.profile(width: 2360, height: 1640, refreshHz: 300, flags: 1).encode() }
    try rejects("accepts truncated 8RDP") { _ = try DisplayProfileControl.decode(dpEncoded.prefix(13)) }
}

func testTransportV2AndRSFEC() throws {
    // 1. 8RU2 control negotiation round trip & bounds.
    let v2Req = UDPMediaV2Control.request(caps: UDPMediaV2Control.capAll).encode()
    try expect(v2Req.count == 8 && UDPMediaV2Control.matches(v2Req) && (try UDPMediaV2Control.decode(v2Req)) == .request(caps: UDPMediaV2Control.capAll), "8RU2 request round trip differs")
    let v2Acc = UDPMediaV2Control.accepted(caps: UDPMediaV2Control.capRSFEC | UDPMediaV2Control.capNACKRTX).encode()
    try expect((try UDPMediaV2Control.decode(v2Acc)) == .accepted(caps: 3), "8RU2 accepted round trip differs")
    try rejects("accepts truncated 8RU2") { _ = try UDPMediaV2Control.decode(v2Req.prefix(7)) }

    // 2. Deterministic cross-language RS-FEC vector matching Go `windows-host/rs_fec_test.go`.
    let shardLen = UDPMediaCodec.v2PayloadBytes
    var vecPayload = Data(count: 5000)
    for i in 0..<5000 { vecPayload[i] = UInt8((i * 37 + 13) & 0xff) }
    var vecData: [Data] = []
    for i in 0..<5 {
        let s = i * shardLen
        vecData.append(vecPayload.subdata(in: s..<min(s + shardLen, vecPayload.count)))
    }
    let vecParities = try GF256RS.encodeParity(dataShards: vecData, parityCount: 3, shardLen: shardLen)
    var hasher = SHA256()
    for p in vecParities { hasher.update(data: p) }
    let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    try expect(digest == "6905418bccd74b749bf2cab1bd6799cb43e584a0baabf68c526a1cfed756cd6a", "Swift RS-FEC parity SHA-256 mismatch vs Go: \(digest)")

    // 3. 8RDG v2 seal/open, NACK codec, 5-shard burst RS recovery, duplicate RTX shard ignore, and pure-UDP keyframe.
    let secret = Data(repeating: 0x71, count: 32)
    let sessionID = Data(repeating: 0x42, count: 16)
    var sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .hostToViewer)
    var opener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .hostToViewer, permitsParity: true)
    var reassembler = UDPMediaCodec.Reassembler()

    let fid = UDPMediaCodec.makeFrameID(gopID: 2, pIndex: 0)
    var kfPayload = Data(count: 20 * shardLen - 123)
    for i in 0..<kfPayload.count { kfPayload[i] = UInt8((i * 41 + 5) & 0xff) }
    let wires = try sealer.sealV2(frameID: fid, payload: kfPayload, parityCount: 6, flags: UDPMediaCodec.flagKeyframe)
    try expect(wires.count == 26, "expected 20 data + 6 RS parity shards")

    var assembled: Data?
    var lastParityRec: UInt64?
    for (idx, w) in wires.enumerated() {
        // Drop 5 consecutive data shards (#4..#8) -> recovered instantaneously on the 20th received shard!
        if (4...8).contains(idx) { continue }
        let frag = try opener.open(w)
        try expect(frag.version == 2 && frag.parityCount == 6 && (frag.flags & UDPMediaCodec.flagKeyframe) != 0, "unexpected v2 keyframe frag header")
        if assembled != nil {
            // Trailing extra parity shard after RS completion must be dropped as replay.
            try rejects("trailing shard after RS completion must be replay") {
                _ = try reassembler.assemble(frag, at: 1_000_000 + UInt64(idx * 100_000))
            }
            continue
        }
        if let done = try reassembler.assemble(frag, at: 1_000_000 + UInt64(idx * 100_000)) {
            assembled = done
            lastParityRec = reassembler.lastParityRecoveryFrameID
        }
    }
    try expect(assembled == kfPayload && lastParityRec == fid, "RS-FEC 5-shard burst recovery failed")

    // Test partial frame + gap NACK + harmless duplicate shard tolerance + RTX completion.
    let pFid = UDPMediaCodec.makeFrameID(gopID: 2, pIndex: 1)
    var pPayload = Data(count: 6 * shardLen - 99)
    for i in 0..<pPayload.count { pPayload[i] = UInt8((i * 19 + 3) & 0xff) }
    let pWires = try sealer.sealV2(frameID: pFid, payload: pPayload, parityCount: 1, flags: 0)
    let f0 = try opener.open(pWires[0])
    let f2 = try opener.open(pWires[2])
    try expect((try reassembler.assemble(f0, at: 5_000_000)) == nil, "partial shouldn't finish")
    try expect((try reassembler.assemble(f2, at: 5_100_000)) == nil, "partial shouldn't finish")
    // Duplicate shard 0 on v2 partial must be ignored cleanly (no throw).
    try expect((try reassembler.assemble(f0, at: 5_200_000)) == nil, "duplicate v2 shard should be ignored")
    let gapMissing = reassembler.missingDataIndicesForNACK(frameID: pFid, includeTail: false)
    try expect(gapMissing == [1], "expected gap NACK index [1], got \(gapMissing)")
    try expect(reassembler.partialDataCount(frameID: pFid) == 6, "expected partialDataCount == 6")
    let strictGap1 = reassembler.missingDataIndicesForNACK(frameID: pFid, includeTail: false, minReorderGap: 2)
    try expect(strictGap1.isEmpty, "expected 1-shard reorder gap ignored when minReorderGap=2, got \(strictGap1)")
    let nackBytes = try UDPMediaCodec.encodeNACK(frameID: pFid, missingIndices: gapMissing)
    let nackDecoded = UDPMediaCodec.decodeNACK(nackBytes)
    try expect(nackDecoded?.frameID == pFid && nackDecoded?.missingIndices == [1], "NACK codec mismatch")
    try expect(UDPMediaCodec.decodeNACK(nackBytes.dropLast()) == nil, "accepted truncated NACK")
    // Feed shard 3 (now gap behind highestSeenIndex=3 is 2 shards -> reported even with minReorderGap=2), then 4, 5 and RTX shard 1.
    let f3 = try opener.open(pWires[3])
    try expect((try reassembler.assemble(f3, at: 5_300_003)) == nil, "still missing shard 1")
    let strictGap2 = reassembler.missingDataIndicesForNACK(frameID: pFid, includeTail: false, minReorderGap: 2)
    try expect(strictGap2 == [1], "expected 2-shard gap [1] when minReorderGap=2, got \(strictGap2)")
    for idx in [4, 5] {
        let f = try opener.open(pWires[idx])
        try expect((try reassembler.assemble(f, at: 5_300_000 + UInt64(idx))) == nil, "still missing shard 1")
    }
    let f1Orig = try opener.open(pWires[1])
    let f1RTX = UDPMediaCodec.Fragment(
        frameID: f1Orig.frameID, index: f1Orig.index, count: f1Orig.count, totalBytes: f1Orig.totalBytes,
        payload: f1Orig.payload, version: 2, parityCount: 1, flags: UDPMediaCodec.flagRTX | UDPMediaCodec.flagRSFEC
    )
    let pDone = try reassembler.assemble(f1RTX, at: 6_000_000)
    try expect(pDone == pPayload && reassembler.lastRTXRecoveryFrameID == pFid, "RTX completion failed")

    // Verify 17-shard keyframe erasure recovery.
    var k60Payload = Data(count: 60 * shardLen - 555)
    for i in 0..<k60Payload.count { k60Payload[i] = UInt8((i * 97 + 31) & 0xff) }
    var k60Data: [Data] = []
    for i in 0..<60 {
        let s = i * shardLen
        k60Data.append(k60Payload.subdata(in: s..<min(s + shardLen, k60Payload.count)))
    }
    let k60Par = try GF256RS.encodeParity(dataShards: k60Data, parityCount: 17, shardLen: shardLen)
    var k60All: [Data?] = (k60Data + k60Par).map { Optional($0) }
    for drop in stride(from: 0, to: 51, by: 3) { k60All[drop] = nil } // 17 data shards erased
    let k60Rec = try GF256RS.decode(shards: &k60All, dataCount: 60, parityCount: 17, shardLen: shardLen, totalBytes: k60Payload.count)
    try expect(k60Rec == k60Payload, "17/60 keyframe RS recovery failed")

    // 8RTM v2 optional fields round trip.
    let v2Sample = HostTelemetrySample(
        v: 1, seq: 99, fps: 60, capAvgMs: 2, capMaxMs: 5,
        encAvgMs: 2, encMaxMs: 4, sendMaxMs: 3, creditWaitMaxMs: 0,
        hostGapMaxMs: 17, ackRttMs: 6, out: 1, brMbps: 18,
        udp: true, gpuPrio: true, noNew: 0, idrSent: 0, idrSkip: 0,
        udpPkts: 1800, udpMaxDg: 32, maxKB: 35, udpV2: true, rtxSent: 4,
        encDirect: true, rpiSent: 2, vsyncAdjUs: -180, vsyncLock: true,
        nvencErr: "init:8"
    )
    let v2Enc = try HostTelemetryControl.sample(v2Sample).encode()
    try expect((try HostTelemetryControl.decode(v2Enc)) == .sample(v2Sample), "8RTM v2 round trip differs")
    for badErr in ["bad/path", String(repeating: "a", count: 33)] {
        let badErrSample = HostTelemetrySample(
            v: 1, seq: 101, fps: 60, capAvgMs: 2, capMaxMs: 5,
            encAvgMs: 2, encMaxMs: 4, sendMaxMs: 3, creditWaitMaxMs: 0,
            hostGapMaxMs: 17, ackRttMs: 6, out: 1, brMbps: 18,
            udp: true, gpuPrio: true, noNew: 0, idrSent: 0, idrSkip: 0,
            udpPkts: 1800, udpMaxDg: 32, maxKB: 35, nvencErr: badErr
        )
        try rejects("encoded invalid nvencErr") { _ = try HostTelemetryControl.sample(badErrSample).encode() }
    }
    let badVsyncSample = HostTelemetrySample(
        v: 1, seq: 100, fps: 60, capAvgMs: 2, capMaxMs: 5,
        encAvgMs: 2, encMaxMs: 4, sendMaxMs: 3, creditWaitMaxMs: 0,
        hostGapMaxMs: 17, ackRttMs: 6, out: 1, brMbps: 18,
        udp: true, gpuPrio: true, noNew: 0, idrSent: 0, idrSkip: 0,
        udpPkts: 1800, udpMaxDg: 32, maxKB: 35, vsyncAdjUs: 2000
    )
    try rejects("encoded out-of-range vsyncAdjUs") { _ = try HostTelemetryControl.sample(badVsyncSample).encode() }

    // Milestone 2 & 3: RPI + VSync Phase Lock capability bits, frameID=8/9 codecs, and FlagRPI wire round trip.
    try expect(UDPMediaV2Control.capRPI == (1 << 3) && UDPMediaV2Control.capVSyncLock == (1 << 4) && UDPMediaV2Control.capAll == 0x003f, "unexpected capRPI/capVSyncLock/capAll")
    let vsync60 = try UDPMediaCodec.encodeVSync(arrivalToVsyncUs: 4166, periodUs: 16667)
    try expect(vsync60.count == 8, "expected 8-byte VSync payload")
    let vsync60Dec = UDPMediaCodec.decodeVSync(vsync60)
    try expect(vsync60Dec?.arrivalToVsyncUs == 4166 && vsync60Dec?.periodUs == 16667, "VSync 60Hz decode mismatch")
    let vsync120 = try UDPMediaCodec.encodeVSync(arrivalToVsyncUs: 2500, periodUs: 8333)
    let vsync120Dec = UDPMediaCodec.decodeVSync(vsync120)
    try expect(vsync120Dec?.arrivalToVsyncUs == 2500 && vsync120Dec?.periodUs == 8333, "VSync 120Hz decode mismatch")
    try expect(UDPMediaCodec.decodeVSync(vsync60.dropLast()) == nil, "accepted truncated VSync")
    try rejects("encoded VSync arrival >= period") { _ = try UDPMediaCodec.encodeVSync(arrivalToVsyncUs: 16667, periodUs: 16667) }
    try rejects("encoded VSync period < 3000") { _ = try UDPMediaCodec.encodeVSync(arrivalToVsyncUs: 1000, periodUs: 2999) }
    try rejects("encoded VSync period > 50000") { _ = try UDPMediaCodec.encodeVSync(arrivalToVsyncUs: 1000, periodUs: 50001) }

    let rpiLostFID = UDPMediaCodec.makeFrameID(gopID: 4, pIndex: 9)
    let rpiEnc = try UDPMediaCodec.encodeRPI(lastCleanTsUs: 123_456, lostFrameID: rpiLostFID)
    try expect(rpiEnc.count == 16, "expected 16-byte RPI payload")
    let rpiDec = UDPMediaCodec.decodeRPI(rpiEnc)
    try expect(rpiDec?.lastCleanTsUs == 123_456 && rpiDec?.lostFrameID == rpiLostFID, "RPI decode mismatch")
    try expect(UDPMediaCodec.decodeRPI(rpiEnc.dropLast()) == nil, "accepted truncated RPI")
    try expect(UDPMediaCodec.decodeRPI(Data(count: 16)) == nil, "accepted zero RPI")
    try rejects("encoded zero cleanTs RPI") { _ = try UDPMediaCodec.encodeRPI(lastCleanTsUs: 0, lostFrameID: rpiLostFID) }
    try rejects("encoded zero GOP RPI") { _ = try UDPMediaCodec.encodeRPI(lastCleanTsUs: 1, lostFrameID: 1) }

    let rpiPktWires = try sealer.sealV2(frameID: rpiLostFID &+ 1, payload: pPayload, parityCount: 2, flags: UDPMediaCodec.flagRPI)
    let rpiFrag = try opener.open(rpiPktWires[0])
    try expect((rpiFrag.flags & UDPMediaCodec.flagRPI) != 0 && (rpiFrag.flags & UDPMediaCodec.flagRSFEC) != 0, "expected flagRPI|flagRSFEC")
}

func testUDPMediaV2ParityAndPacing() throws {
    try expect(UDPMediaV2Control.capMacHostBase == 0x0037, "macOS host cap mask must omit capRPI")
    try expect((UDPMediaV2Control.capMacHostBase & UDPMediaV2Control.capRPI) == 0, "macOS host must not advertise RPI")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 0, isKeyframe: false, elevatedLoss: false) == 0, "0 shards parity")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 161, isKeyframe: true, elevatedLoss: false) == 0, "over max shards parity")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 1, isKeyframe: false, elevatedLoss: false) == 0, "normal 1 shard")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 2, isKeyframe: false, elevatedLoss: false) == 1, "normal 2 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 3, isKeyframe: false, elevatedLoss: false) == 1, "normal 3 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 4, isKeyframe: false, elevatedLoss: false) == 2, "normal 4 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 100, isKeyframe: false, elevatedLoss: false) == 15, "normal 100 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 1, isKeyframe: false, elevatedLoss: true) == 1, "elevated 1 shard")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 100, isKeyframe: false, elevatedLoss: true) == 25, "elevated 100 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 1, isKeyframe: true, elevatedLoss: false) == 1, "keyframe 1 shard")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 2, isKeyframe: true, elevatedLoss: false) == 2, "keyframe 2 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 4, isKeyframe: true, elevatedLoss: false) == 4, "keyframe 4 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 100, isKeyframe: true, elevatedLoss: false) == 28, "keyframe 100 shards")
    try expect(UDPMediaCodec.v2ParityCount(dataShards: 160, isKeyframe: true, elevatedLoss: false) == 45, "keyframe 160 shards")

    let small = UDPMediaCodec.v2MicroPacePlan(totalDatagrams: 8)
    try expect(small.batchSize == 8 && small.gapNs == 0, "small frame must not sleep")
    let medium = UDPMediaCodec.v2MicroPacePlan(totalDatagrams: 20)
    try expect(medium.batchSize == 7 && medium.gapNs == 380_000, "medium micro-pace plan mismatch")
    for total in [41, 80, 120, 205] {
        let plan = UDPMediaCodec.v2MicroPacePlan(totalDatagrams: total)
        let batches = (total + plan.batchSize - 1) / plan.batchSize
        let totalSpread = UInt64(max(0, batches - 1)) * plan.gapNs
        try expect(totalSpread <= 4_000_000, "micro-pace spread exceeded 4 ms for \(total) datagrams: \(totalSpread)")
    }
    let fastest = UDPMediaCodec.v2MicroPacePlan(totalDatagrams: 255)
    for total in [256, 356, 1_012, 2_131] {
        let plan = UDPMediaCodec.v2MicroPacePlan(totalDatagrams: total)
        try expect(plan == fastest, "\(total) datagrams go in batches of \(plan.batchSize) every \(plan.gapNs) ns, 255 in \(fastest.batchSize) every \(fastest.gapNs)")
    }
}

/// `sendto` answers ENOBUFS when the queue in front of the radio is full, which passes. It must not end UDP.
func testUDPFullQueue() throws {
    let batch = (0..<22).map { Data([UInt8($0)]) }
    var tried: [UInt8] = []
    let started = DispatchTime.now().uptimeNanoseconds
    try expect(UDPMediaHostSender.send(batch) { tried.append($0[0]); return ENOBUFS }, "a full queue ended UDP")
    try expect(tried == [0] + Array(0..<22), "must wait for room once and then offer the rest: \(tried)")
    try expect(DispatchTime.now().uptimeNanoseconds - started < 20_000_000, "a full queue held the sender up")
    tried = []
    try expect(UDPMediaHostSender.send(batch) { tried.append($0[0]); return tried.count == 5 ? ENOBUFS : 0 }, "one refusal ended UDP")
    try expect(tried == [0, 1, 2, 3, 4, 4] + Array(5..<22), "what was refused must be offered again: \(tried)")
    tried = []
    try expect(!UDPMediaHostSender.send(batch) { tried.append($0[0]); return tried.count < 3 ? 0 : EBADF }, "a closed socket counts as working")
    try expect(tried == [0, 1, 2], "went on with a closed socket")
    tried = []
    try expect(UDPMediaHostSender.send(batch) { tried.append($0[0]); return ECONNREFUSED }, "a port the device has closed ended UDP")
    try expect(tried == Array(0..<22), "each datagram is offered once to a closed port: \(tried)")
}

/// Groups of datagrams start at fixed times: what sending one takes is part of the pause before the next. It was added to it, and a
/// picture of 142 datagrams, planned for 3.9 ms, took 15 to 26 ms over Wi-Fi.
func testUDPSendingPace() throws {
    let gap: UInt64 = 350_000
    var clock: UInt64 = 0, starts: [UInt64] = [], sent: [Int] = [], slept = 0
    func run(_ count: Int, gap: UInt64, oversleep: UInt64 = 0, cost: (Int) -> UInt64) -> Bool {
        clock = 5_000_000; starts = []; sent = []; slept = 0
        return UDPMediaHostSender.inGroups(count, of: 12, everyNs: gap, now: { clock }, sleep: { slept += 1; clock += $0 + oversleep }) { group in
            starts.append(clock - 5_000_000); sent += group; clock += cost(starts.count - 1)
            return true
        }
    }
    try expect(run(142, gap: gap) { _ in 200_000 } && sent == Array(0..<142), "every datagram goes out once, in order")
    try expect(starts == (0..<12).map { UInt64($0) * gap }, "groups that take 0.2 ms must still start every 0.35 ms: \(starts)")
    try expect(run(142, gap: gap, oversleep: 50_000) { _ in 200_000 } && starts.last! <= 11 * gap + 50_000, "pauses that last longer add up: \(starts)")
    try expect(run(142, gap: gap) { _ in 500_000 } && slept == 0, "a sender slower than the pace must not pause: \(slept) pauses")
    try expect(run(142, gap: gap) { $0 == 2 ? 1_500_000 : 100_000 } && starts.last! == 11 * gap, "one late group must not delay the last one: \(starts)")
    try expect(run(30, gap: 0) { _ in 1 } && slept == 0 && starts.count == 3, "no pace, no pauses")
    var groups = 0
    try expect(!UDPMediaHostSender.inGroups(142, of: 12, everyNs: 0) { _ in groups += 1; return groups < 3 } && groups == 3, "went on after a failure")
}

/// Once a device is confirmed, the Host's socket is connected to it: over Wi-Fi a datagram then costs a fifth, and nobody else is
/// heard. A port that the device has closed must not count as a broken socket.
func testUDPSocketOfOneDevice() throws {
    for family in [AF_INET, AF_INET6] {
        let name = family == AF_INET ? "IPv4" : "IPv6", session = Data(repeating: 0xcd, count: 16), confirmed = DispatchSemaphore(value: 0)
        let sender = try UDPMediaHostSender(
            secret: secret, sessionID: session, expectedPeer: family == AF_INET ? .ipv4([127, 0, 0, 1]) : .ipv6([UInt8](repeating: 0, count: 15) + [1], scopeID: 0)
        ) { _ in confirmed.signal() }
        defer { sender.close() }
        sender.setOptions(addParity: true, paceBatches: false)
        func program() throws -> Int32 {
            let fd = Darwin.socket(family, SOCK_DGRAM, IPPROTO_UDP)
            var wait = timeval(tv_sec: 2, tv_usec: 0), v4 = sockaddr_in(), v6 = sockaddr_in6()
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            v4.sin_len = 16; v4.sin_family = sa_family_t(AF_INET); v4.sin_port = sender.localPort.bigEndian; v4.sin_addr.s_addr = inet_addr("127.0.0.1")
            v6.sin6_len = 28; v6.sin6_family = sa_family_t(AF_INET6); v6.sin6_port = sender.localPort.bigEndian; v6.sin6_addr = in6addr_loopback
            let ok = family == AF_INET
                ? withUnsafePointer(to: &v4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, 16) } }
                : withUnsafePointer(to: &v6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, 28) } }
            guard fd >= 0, ok == 0 else { throw TestFailure.expectation("\(name): no socket to the Host") }
            return fd
        }
        func send(_ wire: Data, from fd: Int32) { _ = wire.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) } }
        let device = try program(), stranger = try program()
        defer { Darwin.close(stranger) }
        var sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: session, direction: .viewerToHost)
        send(try sealer.seal(frameID: UDPMediaCodec.probeFrameID, payload: session)[0], from: device)
        try expect(confirmed.wait(timeout: .now() + .seconds(2)) == .success, "\(name): not confirmed")
        for _ in 0..<3 { send(Data(repeating: 9, count: 100), from: stranger) }
        send(try sealer.seal(frameID: UDPMediaCodec.pingFrameID, payload: Data(repeating: 5, count: 8))[0], from: device)
        var answer = [UInt8](repeating: 0, count: 1400)
        try expect(Darwin.recv(device, &answer, answer.count, 0) > 0, "\(name): the device's ping got no answer")
        try expect(sender.stats().rejected == 0, "\(name): \(sender.stats().rejected) of 3 datagrams from another port reached the Host")
        Darwin.close(device)
        for i in 1...20 {
            guard case .sent = sender.sendFrameV2(gopID: 1, frameIndex: UInt32(i), rawPacket: Data(repeating: 1, count: 20_000), isKeyframe: false) else {
                throw TestFailure.expectation("\(name): picture \(i) after the device closed its port ended UDP")
            }
        }
    }
}

/// A picture above 160 data shards (182 KB) is divided into blocks. Neighbouring datagrams belong to different ones.
func testUDPLargePictures() throws {
    let large = UDPMediaV2Control.capLargePictures
    try expect(large == 1 << 5 && UDPMediaV2Control.capMacHostBase & large != 0 && UDPMediaV2Control.capAll & large != 0, "capLargePictures")
    try expect(UDPMediaCodec.v2LargestPicture(caps: UDPMediaV2Control.capAll & ~large) == 182_080, "without the capability one block is the limit")
    try expect(UDPMediaCodec.v2LargestPicture(caps: UDPMediaV2Control.capAll) == UDPMediaCodec.maximumFrameBytes, "with it every picture fits")

    let secret = Data(repeating: 0x71, count: 32), sessionID = Data(repeating: 0x42, count: 16), size = UDPMediaCodec.v2PayloadBytes
    var sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .hostToViewer)
    var opener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .hostToViewer, permitsParity: true)
    func payload(_ bytes: Int, _ seed: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 8) &+ seed) }) }
    var next: UInt32 = 0
    func number() -> UInt64 { next += 1; return UDPMediaCodec.makeFrameID(gopID: 3, pIndex: next) }

    // 350,000 bytes are 308 data shards: two blocks of 154 with 24 spare shards each.
    let picture = payload(350_000, 1)
    let spare = UDPMediaCodec.v2ParityCount(dataShards: 154, isKeyframe: false, elevatedLoss: false)
    func pieces(_ picture: Data, parity: Int) throws -> [UDPMediaCodec.Fragment] {
        try sealer.sealV2(frameID: number(), payload: picture, parityCount: parity).map { try opener.open($0) }
    }
    let whole = try pieces(picture, parity: spare)
    try expect(spare == 24 && whole.count == 308 + 2 * 24, "350,000 bytes in \(whole.count) datagrams with \(spare) spare ones a block")

    // Nothing lost: it is complete with its last data shard and does not wait for the spare ones.
    var assembly = UDPMediaCodec.Reassembler()
    for (i, piece) in whole.prefix(308).enumerated() {
        let out = try assembly.assemble(piece, at: 1_000_000 + UInt64(i))
        try expect(i < 307 ? out == nil : out == picture, "picture after \(i + 1) of 308 data shards")
    }
    try expect(assembly.lastParityRecoveryFrameID == nil && assembly.partialFrameCount == 0, "nothing had to be repaired")

    // 48 in one piece are 24 of each block, and the spare ones repair them. The last data shard, a short one, is among them.
    for lost in [40..<88, 260..<308] {
        let sent = try pieces(picture, parity: spare)
        var out: Data?
        for (i, piece) in sent.enumerated() where !lost.contains(i) {
            out = try assembly.assemble(piece, at: 2_000_000 + UInt64(lost.lowerBound * 1_000 + i)) ?? out
        }
        try expect(out == picture && assembly.lastParityRecoveryFrameID == sent[0].frameID, "48 datagrams lost in one piece from \(lost.lowerBound)")
    }

    // One more, and only the block that misses 25 asks for them. One of those is enough.
    let sent = try pieces(picture, parity: spare), id = sent[0].frameID
    for (i, piece) in sent.enumerated() where !(40..<89).contains(i) {
        try expect(try assembly.assemble(piece, at: 3_000_000 + UInt64(i)) == nil, "complete although 25 of one block are missing")
    }
    let missing = assembly.missingDataIndicesForNACK(frameID: id, includeTail: true)
    try expect(missing == stride(from: 40, to: 89, by: 2).map(UInt16.init), "asks for \(missing)")
    try expect(try assembly.assemble(sent[88], at: 3_100_000) == picture, "not complete after one was sent again")

    // While datagrams keep coming, what has not come yet is not lost. A picture of one block is judged as before.
    var slow = UDPMediaCodec.Reassembler()
    let long = try pieces(picture, parity: spare), short = try pieces(payload(150_000, 2), parity: 0)
    var clock: UInt64 = 10_000_000
    for piece in long.prefix(300) {                              // 75 ms, more than the 64 of a picture of one block
        clock += 250_000
        _ = try slow.assemble(piece, at: clock)
    }
    try expect(slow.isStillArriving(frameID: long[0].frameID, at: clock + 3_000_000), "3 ms of quiet count as the end")
    try expect(!slow.isStillArriving(frameID: long[0].frameID, at: clock + 5_000_000), "5 ms of quiet do not count as the end")
    try expect(slow.hasPartial(frameID: long[0].frameID) && slow.expiredFrameCount == 0, "a large picture was given up while it was coming")
    _ = try slow.assemble(short[0], at: clock)
    try expect(!slow.isStillArriving(frameID: short[0].frameID, at: clock), "a picture of one block waits longer than before")
    try slow.expire(at: clock + 64_000_000)
    try expect(!slow.hasPartial(frameID: short[0].frameID) && !slow.hasPartial(frameID: long[0].frameID), "an incomplete picture is never given up")

    // The Mac Host keeps what it sent long enough to be asked for it after 0.1 s, the Windows Host for 75 ms.
    for (caps, milliseconds) in [(UDPMediaV2Control.capAll & ~UDPMediaV2Control.capLargePictures, 64), (UDPMediaV2Control.capAll, 150)] as [(UInt16, UInt64)] {
        var waits = UDPMediaCodec.Reassembler()
        waits.v2ExpiryNanoseconds = UDPMediaCodec.v2Expiry(caps: caps)
        let part = try pieces(payload(150_000, 2), parity: 0)[0]
        _ = try waits.assemble(part, at: 1_000_000_000)
        try waits.expire(at: 1_000_000_000 + milliseconds * 1_000_000 - 1)
        try expect(waits.hasPartial(frameID: part.frameID), "given up before \(milliseconds) ms")
        try waits.expire(at: 1_000_000_000 + milliseconds * 1_000_000)
        try expect(!waits.hasPartial(frameID: part.frameID), "not given up after \(milliseconds) ms")
    }

    // The largest there can be, and what must be refused.
    let largest = try pieces(payload(UDPMediaCodec.maximumFrameBytes, 3), parity: 24)
    try expect(largest.count == 1_843 + 12 * 24, "2 MB in \(largest.count) datagrams")
    var out: Data?
    for (i, piece) in largest.enumerated() where i % 11 != 4 && out == nil { out = try assembly.assemble(piece, at: 5_000_000 + UInt64(i)) }
    try expect(out == payload(UDPMediaCodec.maximumFrameBytes, 3), "2 MB with every eleventh datagram lost")
    try rejects("more than 2 MB") { _ = try UDPMediaCodec.prepareV2Shards(payload: Data(count: UDPMediaCodec.maximumFrameBytes + 1), parityCount: 0) }
    try rejects("more spare shards than a block can have") { _ = try UDPMediaCodec.prepareV2Shards(payload: picture, parityCount: 102) }
    let shard = Data(count: size)
    for index in [356, 400] as [UInt16] {
        try rejects("shard \(index) of 356") {
            _ = try sealer.sealV2PreparedShard(frameID: id, index: index, dataCount: 308, parityCount: 24, flags: 0, totalBytes: 350_000, shard: shard)
        }
    }
}

func testUDPAskingAgain() throws {
    let secret = Data(repeating: 0x71, count: 32), sessionID = Data(repeating: 0x42, count: 16), ms: UInt64 = 1_000_000
    var sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .hostToViewer)
    var opener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .hostToViewer, permitsParity: true)
    var assembly = UDPMediaCodec.Reassembler()
    /// When a picture is asked for if it never comes, in milliseconds after the first time.
    func times(_ id: UInt64) -> [UInt64] {
        var out: [UInt64] = []
        for at in 0..<200 where assembly.waitBeforeNACK(frameID: id, at: (1_000 + UInt64(at)) * ms, minIntervalNs: 8 * ms) == 0 {
            assembly.recordNACKSent(frameID: id, at: (1_000 + UInt64(at)) * ms)
            out.append(UInt64(at))
        }
        return out
    }
    let unseen = UDPMediaCodec.makeFrameID(gopID: 3, pIndex: 1)
    try expect(times(unseen) == [0, 8, 32, 80], "a picture of which nothing came")
    try expect(assembly.waitBeforeNACK(frameID: unseen, at: 2_000 * ms, minIntervalNs: 8 * ms) == nil, "asked for without end")
    let next = UDPMediaCodec.makeFrameID(gopID: 3, pIndex: 2)
    assembly.recordNACKSent(frameID: next, at: 1_000 * ms)
    try expect(assembly.waitBeforeNACK(frameID: next, at: 1_003 * ms, minIntervalNs: 8 * ms) == 5 * ms, "the wait after 3 of 8 ms")

    // One block of which a datagram came, and three blocks: each of them may need a request of its own.
    for (pIndex, bytes, expected) in [(3, 4_000, [0, 8, 32, 80]), (4, 400_000, [0, 8, 16, 24, 32, 40, 64, 112])] as [(UInt32, Int, [UInt64])] {
        let id = UDPMediaCodec.makeFrameID(gopID: 3, pIndex: pIndex)
        let first = try opener.open(try sealer.sealV2(frameID: id, payload: Data(count: bytes), parityCount: 0)[0])
        _ = try assembly.assemble(first, at: 999 * ms)
        try expect(times(id) == expected, "a picture of \(assembly.blockCount(frameID: id)) blocks was asked for after other times")
    }

    // Once a part of it is here it counts as any other, and nothing is remembered about it.
    _ = try assembly.assemble(try opener.open(try sealer.sealV2(frameID: next, payload: Data(count: 4_000), parityCount: 0)[0]), at: 1_004 * ms)
    try expect(assembly.unseenCount == 1, "\(assembly.unseenCount) pictures of which nothing came")

    // A new keyframe makes all of it pointless.
    assembly.prune(retiredGopID: 3)
    try expect(assembly.unseenCount == 0, "remembers what was asked for before the last keyframe")
}

func testUDPRTXCache() throws {
    let cache = UDPRTXCache()
    let shards = (0..<4).map { Data(repeating: UInt8($0 + 1), count: 100) }
    let t0: UInt64 = 1_000_000_000
    cache.put(frameID: UDPMediaCodec.makeFrameID(gopID: 1, pIndex: 1), gopID: 1,
              dataCount: 4, parityCount: 0, flags: 0, totalBytes: 400, shards: shards, nowNs: t0)
    let fid = UDPMediaCodec.makeFrameID(gopID: 1, pIndex: 1)

    let take1 = cache.takeForNACK(frameID: fid, currentGopID: 1, indices: [1, 1, 3], nowNs: t0 + 1_000_000, maxBudgetBytes: 1000)
    try expect(take1?.shards.count == 2 && take1?.shards[0].index == 1 && take1?.shards[1].index == 3, "RTX dedup failed")
    try expect(take1?.shards[0].data == shards[1], "RTX data mismatch")

    for attempt in 2...UInt64(UDPRTXCache.maxPerShard) {
        let more = cache.takeForNACK(frameID: fid, currentGopID: 1, indices: [1], nowNs: t0 + attempt * 1_000_000, maxBudgetBytes: 150)
        try expect(more?.shards.count == 1, "RTX attempt \(attempt) should succeed")
    }
    let last = cache.takeForNACK(frameID: fid, currentGopID: 1, indices: [1], nowNs: t0 + 9_000_000, maxBudgetBytes: 1000)
    try expect(last == nil, "a datagram was sent again more often than allowed")

    let capped = cache.takeForNACK(frameID: fid, currentGopID: 1, indices: [0, 2], nowNs: t0 + 9_000_000, maxBudgetBytes: 150)
    try expect(capped?.shards.count == 1 && capped?.shards[0].index == 0, "RTX budget cap failed")

    let expired = cache.takeForNACK(frameID: fid, currentGopID: 1, indices: [2], nowNs: t0 + UDPRTXCache.maxAgeNs + 1, maxBudgetBytes: 1000)
    try expect(expired == nil, "expired RTX entry must be evicted")

    // Test GOP prune and 16-frame capacity eviction
    for i in 1...18 {
        let gop: UInt32 = i <= 4 ? 1 : 2
        cache.put(frameID: UDPMediaCodec.makeFrameID(gopID: gop, pIndex: UInt32(i)), gopID: gop,
                  dataCount: 1, parityCount: 0, flags: 0, totalBytes: 100, shards: [shards[0]], nowNs: t0 + UInt64(i) * 1_000_000)
    }
    try expect(cache.countAndBytes().0 == UDPRTXCache.maxFrames, "RTX frame count cap mismatch")
    cache.pruneOldGOP(currentGopID: 2)
    try expect(cache.takeForNACK(frameID: UDPMediaCodec.makeFrameID(gopID: 1, pIndex: 4), currentGopID: 2,
                                 indices: [0], nowNs: t0 + 20_000_000, maxBudgetBytes: 1000) == nil, "old GOP must be pruned")

    // Test 4 MB byte budget eviction
    let bigShard = Data(repeating: 0xaa, count: 1_000_000)
    let bigCache = UDPRTXCache()
    for i in 1...5 {
        bigCache.put(frameID: UDPMediaCodec.makeFrameID(gopID: 1, pIndex: UInt32(i)), gopID: 1,
                     dataCount: 1, parityCount: 0, flags: 0, totalBytes: 1_000_000, shards: [bigShard], nowNs: t0 + UInt64(i) * 1000)
    }
    let (_, storedBytes) = bigCache.countAndBytes()
    try expect(storedBytes <= UDPRTXCache.maxBytes && storedBytes == 4_000_000, "RTX 4 MB cap mismatch: \(storedBytes)")
}

func testVSyncPLLAndPhaseGate() throws {
    try expect(VSyncPLL.targetLeadUs(periodUs: 16_667) == 4_166, "60 Hz target lead")
    try expect(VSyncPLL.targetLeadUs(periodUs: 8_333) == 2_500, "120 Hz target lead clamped")
    try expect(VSyncPLL.targetLeadUs(periodUs: 33_333) == 4_500, "30 Hz target lead clamped")
    try expect(VSyncPLL.wrappedPhaseErrorUs(arrivalToVsyncUs: 16_000, targetLeadUs: 4_166, periodUs: 16_667) == -4_833, "circular wrap")
    try expect(VSyncPLL.isPeriodCompatible(targetFPS: 60, periodUs: 16_667), "60/60 compatible")
    try expect(VSyncPLL.isPeriodCompatible(targetFPS: 60, periodUs: 8_333), "60/120 compatible")
    try expect(!VSyncPLL.isPeriodCompatible(targetFPS: 60, periodUs: 13_333), "60/75 incompatible")

    let pll60 = VSyncPLL(targetFPS: 60, enabled: true)
    let t0: UInt64 = 10_000_000_000
    try expect(pll60.observe(arrivalToVsyncUs: 4_400, periodUs: 16_667, nowNs: t0), "deadband observe")
    let dead = pll60.adjustment(nowNs: t0 + 1_000)
    try expect(dead.adjUs == 0 && dead.locked, "deadband must keep zero proportional adj and report locked")
    for i in 1...40 {
        _ = pll60.observe(arrivalToVsyncUs: 12_000, periodUs: 16_667, nowNs: t0 + UInt64(i) * 100_000_000)
    }
    let clamped = pll60.adjustment(nowNs: t0 + 4_100_000_000)
    try expect(abs(clamped.adjUs) <= 350, "60 fps PLL step cap exceeded: \(clamped.adjUs)")
    let stale = pll60.adjustment(nowNs: t0 + 6_000_000_000)
    try expect(stale.adjNs == 0 && stale.adjUs == 0 && !stale.locked, "stale PLL must fail closed to 0")

    let pll120 = VSyncPLL(targetFPS: 120, enabled: true)
    for i in 1...40 {
        _ = pll120.observe(arrivalToVsyncUs: 7_000, periodUs: 8_333, nowNs: t0 + UInt64(i) * 100_000_000)
    }
    let clamped120 = pll120.adjustment(nowNs: t0 + 4_050_000_000)
    try expect(abs(clamped120.adjUs) <= 200, "120 fps PLL step cap exceeded: \(clamped120.adjUs)")

    // VBlank-locked gates never drop frames
    var locked60 = MacCapturePhaseGate(targetFPS: 60, displayRefreshHz: 60)
    locked60.active = true
    locked60.setPhaseOffset(ns: 350_000)
    try expect(locked60.vblankLocked && locked60.phaseOffsetNs == 0, "60 Hz must stay vblankLocked")
    for k in 0..<20 {
        try expect(locked60.shouldAdmit(capturedAtNs: UInt64(k) * 16_666_667), "vblankLocked must never drop")
    }
    let locked120 = MacCapturePhaseGate(targetFPS: 120, displayRefreshHz: 120)
    try expect(locked120.vblankLocked, "120->120 must stay vblankLocked")

    // 120 Hz -> 60 fps steady pacing with +/- 1 ms jitter
    var gate = MacCapturePhaseGate(targetFPS: 60, displayRefreshHz: 120)
    gate.active = true
    let slot: UInt64 = 8_333_333
    var admittedSlots: [Int] = []
    for s in 0..<30 {
        let jitter: Int64 = s % 2 == 0 ? 1_000_000 : -1_000_000
        let ts = UInt64(max(0, Int64(UInt64(s) * slot) + jitter + 5_000_000))
        if gate.shouldAdmit(capturedAtNs: ts) { admittedSlots.append(s) }
    }
    try expect(admittedSlots == Array(stride(from: 0, to: 30, by: 2)), "jittered 120->60 must admit even slots only: \(admittedSlots)")

    // Advance slip (-350 us) slips cleanly once and re-centers without flickering
    gate.reset()
    gate.setPhaseOffset(ns: -350_000)
    var advDeltas: [Int] = []
    var lastAdvSlot: Int?
    for s in 0..<30 {
        if gate.shouldAdmit(capturedAtNs: 5_000_000 + UInt64(s) * slot) {
            if let last = lastAdvSlot { advDeltas.append(s - last) }
            lastAdvSlot = s
        }
    }
    let advSlips = advDeltas.filter { $0 == 1 }.count
    try expect(advSlips == 1 && advDeltas.allSatisfy { $0 == 1 || $0 == 2 }, "advance slip must re-center cleanly: \(advDeltas)")

    // Retard slip (+350 us) skips one slot cleanly and re-centers without flickering
    gate.reset()
    gate.setPhaseOffset(ns: 350_000)
    var retDeltas: [Int] = []
    var lastRetSlot: Int?
    for s in 0..<30 {
        if gate.shouldAdmit(capturedAtNs: 5_000_000 + UInt64(s) * slot) {
            if let last = lastRetSlot { retDeltas.append(s - last) }
            lastRetSlot = s
        }
    }
    let retSlips = retDeltas.filter { $0 == 3 }.count
    try expect(retSlips == 1 && retDeltas.allSatisfy { $0 == 2 || $0 == 3 }, "retard slip must re-center cleanly: \(retDeltas)")

    // Idle gap re-anchors immediately
    try expect(gate.shouldAdmit(capturedAtNs: 500_000_000), "idle gap must admit immediately")
}

func testCreditWindowLossTolerant() throws {
    var cw = VideoCreditWindow(nativePipelineCapacity: 2)
    cw.setUDPCapacity(8)
    try expect(cw.maximumCount == 8, "UDP credit window should expand to 8")
    for i in 1...8 {
        try cw.sent(timestampUs: UInt64(i * 1000), at: UInt64(i) * 1_000_000)
    }
    try expect(cw.isFull, "window must be full at 8")
    let cum = try cw.acknowledgeUpTo(timestampUs: 5000, at: 9_000_000)
    try expect(cum.popped == 5 && cum.elapsedMs == 4.0 && cw.count == 3, "cumulative ACK mismatch")
    try rejects("rejects unknown timestamp in acknowledgeUpTo") {
        _ = try cw.acknowledgeUpTo(timestampUs: 9999, at: 10_000_000)
    }
    cw.clearOutstanding()
    try expect(cw.count == 0 && cw.highestSentTimestamp == 8000, "clearOutstanding must preserve highestSentTimestamp")
    try cw.sent(timestampUs: 9000, at: 11_000_000)
    try cw.sent(timestampUs: 10000, at: 12_000_000)
    try rejects("strict FIFO acknowledge still rejects out-of-order") {
        _ = try cw.acknowledge(timestampUs: 10000, at: 13_000_000)
    }
}

func testBytesOnTheWay() throws {
    var window = VideoCreditWindow()
    window.setUDPCapacity(8)
    try expect(window.hasRoom(staged: 0), "a picture of any size may follow when nothing is on the way")
    try window.sent(timestampUs: 1, at: 1, bytes: 450_000)
    try expect(window.hasRoom(staged: 249_999), "less than the limit is on the way")
    try expect(!window.hasRoom(staged: 250_000), "what is encoded and not sent yet counts too")
    try window.sent(timestampUs: 2, at: 2, bytes: 250_000)
    try expect(!window.hasRoom(staged: 0) && !window.isFull, "two pictures can be as much as may be on the way")
    try window.sent(timestampUs: 3, at: 3, bytes: 2_000_000)
    _ = try window.acknowledgeUpTo(timestampUs: 2, at: 4)
    try expect(!window.hasRoom(staged: 0), "one very large picture is still on the way")
    _ = try window.acknowledgeUpTo(timestampUs: 3, at: 5)
    try expect(window.hasRoom(staged: 0), "everything was answered")
    for i in 4...10 { try window.sent(timestampUs: UInt64(i), at: UInt64(i), bytes: 60_000) }
    try expect(window.hasRoom(staged: 0), "ordinary pictures are held back only by their number")
    try window.sent(timestampUs: 11, at: 11, bytes: 700_000)
    window.clearOutstanding()
    try expect(window.hasRoom(staged: 0), "nothing is on the way after a new start")
}

func testUDPMediaHostSenderLoopback() throws {
    let sessID = Data(repeating: 0xab, count: 16)
    let clientFd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard clientFd >= 0 else { throw TestFailure.expectation("client UDP socket failed") }
    defer { Darwin.close(clientFd) }
    let flags = Darwin.fcntl(clientFd, F_GETFL, 0)
    _ = Darwin.fcntl(clientFd, F_SETFL, flags | O_NONBLOCK)
    var recvBuf: Int32 = 262_144
    _ = Darwin.setsockopt(clientFd, SOL_SOCKET, SO_RCVBUF, &recvBuf, socklen_t(MemoryLayout<Int32>.size))
    var bindAddr = sockaddr_in()
    bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    bindAddr.sin_family = sa_family_t(AF_INET)
    bindAddr.sin_port = 0
    bindAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let brc = withUnsafePointer(to: &bindAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(clientFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard brc == 0 else { throw TestFailure.expectation("client UDP bind failed") }

    let confirmedSem = DispatchSemaphore(value: 0)
    let ackSem = DispatchSemaphore(value: 0)
    let vsyncSem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var confirmedPort: UInt16 = 0
    var receivedAck: UInt64 = 0
    var receivedVSync: (UInt32, UInt32)?
    var receivedInputs: [String] = []

    let boundPort: UInt16
    do {
    let sender = try UDPMediaHostSender(
        secret: secret, sessionID: sessID, expectedPeer: .ipv4([127, 0, 0, 1]), preferredPort: 0
    ) { port in
        lock.withLock { confirmedPort = port }
        confirmedSem.signal()
    }
    defer { sender.close() }
    boundPort = sender.localPort
    sender.enableV2(caps: UDPMediaV2Control.capMacHostBase)
    sender.setOptions(addParity: true, paceBatches: false)
    sender.setTargetBitrate(16_000_000)
    sender.setHandlers(
        onDecodedAck: { ts in
            lock.withLock { receivedAck = ts }
            ackSem.signal()
        },
        onVSync: { lead, period in
            lock.withLock { receivedVSync = (lead, period) }
            vsyncSem.signal()
        },
        onInput: { _, msg in
            lock.withLock { receivedInputs.append("\(msg.kind):\(msg.seq)") }
        }
    )

    var hostAddr = sockaddr_in()
    hostAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    hostAddr.sin_family = sa_family_t(AF_INET)
    hostAddr.sin_port = sender.localPort.bigEndian
    hostAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    func sendRaw(_ wire: Data) {
        _ = wire.withUnsafeBytes { raw in
            withUnsafePointer(to: &hostAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(clientFd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func recvOne(timeoutMs: Int) -> Data? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        var buf = [UInt8](repeating: 0, count: 1400)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(clientFd, raw.baseAddress, raw.count, 0)
            }
            if n > 0 { return Data(buf[0..<n]) }
            usleep(500)
        }
        return nil
    }

    var clientSealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessID, direction: .viewerToHost)
    var clientOpener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessID, direction: .hostToViewer, permitsParity: true)

    // 1. Probe handshake
    let probe = try clientSealer.seal(frameID: UDPMediaCodec.probeFrameID, payload: sessID, addParity: false)[0]
    sendRaw(probe)
    try expect(confirmedSem.wait(timeout: .now() + .seconds(2)) == .success, "UDP probe not confirmed")
    try expect(lock.withLock({ confirmedPort > 0 }) && sender.isConfirmed, "confirmed state invalid")

    // 2. Ping echo
    let pingPayload = Data([0, 1, 2, 3, 4, 5, 6, 7])
    let pingWire = try clientSealer.seal(frameID: UDPMediaCodec.pingFrameID, payload: pingPayload, addParity: false)[0]
    sendRaw(pingWire)
    guard let pongWire = recvOne(timeoutMs: 1000) else { throw TestFailure.expectation("missing ping echo") }
    let pongFrag = try clientOpener.open(pongWire)
    try expect(pongFrag.frameID == UDPMediaCodec.pingFrameID && pongFrag.payload == pingPayload, "ping echo mismatch")

    // 3. sendFrameV2 RS-FEC recovery (drop 2 data shards)
    let keyPayload = Data((0..<12_000).map { UInt8(($0 &* 29 + 7) & 0xff) })
    let kfResult = sender.sendFrameV2(gopID: 1, frameIndex: 0, rawPacket: keyPayload, isKeyframe: true)
    guard case .sent(let kfDg, _) = kfResult else { throw TestFailure.expectation("sendFrameV2 keyframe failed") }
    var kfFrags: [UDPMediaCodec.Fragment] = []
    for _ in 0..<kfDg {
        guard let wire = recvOne(timeoutMs: 1000) else { throw TestFailure.expectation("missing keyframe datagram") }
        kfFrags.append(try clientOpener.open(wire))
    }
    var kfReasm = UDPMediaCodec.Reassembler()
    var kfAssembled: Data?
    var kfNow: UInt64 = 1_000_000
    for frag in kfFrags where frag.index != 1 && frag.index != 4 {
        kfNow += 1_000
        if let out = try kfReasm.assemble(frag, at: kfNow) {
            kfAssembled = out
            break
        }
    }
    try expect(kfAssembled == keyPayload && kfReasm.lastParityRecoveryFrameID != nil, "RS-FEC recovery failed on loopback")

    // 4. Over-the-wire NACK/RTX recovery (drop parityCount + 1 data shards, NACK 1 shard)
    let pPayload = Data((0..<18_000).map { UInt8(($0 &* 13 + 3) & 0xff) })
    let pResult = sender.sendFrameV2(gopID: 1, frameIndex: 1, rawPacket: pPayload, isKeyframe: false)
    guard case .sent(let pDg, _) = pResult else { throw TestFailure.expectation("sendFrameV2 P-frame failed") }
    var pFrags: [UDPMediaCodec.Fragment] = []
    for _ in 0..<pDg {
        guard let wire = recvOne(timeoutMs: 1000) else { throw TestFailure.expectation("missing P-frame datagram") }
        pFrags.append(try clientOpener.open(wire))
    }
    let pc = pFrags[0].parityCount
    let dropCount = pc + 1
    var pReasm = UDPMediaCodec.Reassembler()
    var pAssembled: Data?
    var pNow: UInt64 = 2_000_000
    for frag in pFrags where frag.index >= dropCount {
        pNow += 1_000
        if let out = try pReasm.assemble(frag, at: pNow) { pAssembled = out }
    }
    try expect(pAssembled == nil, "frame should be incomplete before NACK/RTX")
    let pFID = UDPMediaCodec.makeFrameID(gopID: 1, pIndex: 1)
    let nackPayload = try UDPMediaCodec.encodeNACK(frameID: pFID, missingIndices: [0])
    let nackWire = try clientSealer.seal(frameID: UDPMediaCodec.nackFrameID, payload: nackPayload, addParity: false)[0]
    sendRaw(nackWire)
    guard let rtxWire = recvOne(timeoutMs: 1000) else { throw TestFailure.expectation("missing RTX datagram") }
    let rtxFrag = try clientOpener.open(rtxWire)
    try expect((rtxFrag.flags & UDPMediaCodec.flagRTX) != 0 && rtxFrag.index == 0, "RTX flag or index mismatch")
    let recovered = try pReasm.assemble(rtxFrag, at: pNow + 1_000)
    try expect(recovered == pPayload && pReasm.lastRTXRecoveryFrameID == pFID, "over-the-wire NACK/RTX recovery failed")

    // A picture of more than one block goes only to a Viewer that asked for it. Its last shard, number 307, can be sent again.
    var room: Int32 = 2 << 20
    setsockopt(clientFd, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
    let bigPayload = Data((0..<350_000).map { UInt8(truncatingIfNeeded: ($0 &* 17) ^ ($0 >> 9)) })
    sender.enableV2(caps: UDPMediaV2Control.capMacHostBase & ~UDPMediaV2Control.capLargePictures)
    guard case .tooLarge = sender.sendFrameV2(gopID: 1, frameIndex: 2, rawPacket: bigPayload, isKeyframe: false) else {
        throw TestFailure.expectation("sent a picture in blocks to a Viewer that did not ask for them")
    }
    sender.enableV2(caps: UDPMediaV2Control.capMacHostBase)
    guard case .sent(let bigDg, _) = sender.sendFrameV2(gopID: 1, frameIndex: 2, rawPacket: bigPayload, isKeyframe: false) else {
        throw TestFailure.expectation("sendFrameV2 refused 350,000 bytes")
    }
    let spare = UDPMediaCodec.v2ParityCount(dataShards: 154, isKeyframe: false, elevatedLoss: true)
    try expect(bigDg == 308 + 2 * spare, "350,000 bytes in \(bigDg) datagrams")
    var bigReasm = UDPMediaCodec.Reassembler(), bigAssembled: Data?
    for number in 0..<bigDg {
        guard let wire = recvOne(timeoutMs: 1000) else { throw TestFailure.expectation("missing datagram \(number) of \(bigDg)") }
        let frag = try clientOpener.open(wire)
        if frag.index >= 307 { continue }
        bigAssembled = try bigReasm.assemble(frag, at: 4_000_000) ?? bigAssembled
    }
    let bigFID = UDPMediaCodec.makeFrameID(gopID: 1, pIndex: 2)
    try expect(bigAssembled == nil && bigReasm.missingDataIndicesForNACK(frameID: bigFID, includeTail: true) == [307], "only shard 307 must be missing")
    sendRaw(try clientSealer.seal(frameID: UDPMediaCodec.nackFrameID, payload: try UDPMediaCodec.encodeNACK(frameID: bigFID, missingIndices: [307]), addParity: false)[0])
    guard let bigWire = recvOne(timeoutMs: 1000) else { throw TestFailure.expectation("shard 307 was not sent again") }
    try expect(try bigReasm.assemble(try clientOpener.open(bigWire), at: 4_100_000) == bigPayload, "350,000 bytes differ after the repair")

    // 5. UDP ACK, VSync hint, and fail-closed input whitelist
    var ackBytes = Data(count: 8)
    let expectedAck: UInt64 = 42_000
    for i in 0..<8 { ackBytes[i] = UInt8((expectedAck >> UInt64((7 - i) * 8)) & 0xff) }
    sendRaw(try clientSealer.seal(frameID: UDPMediaCodec.ackFrameID, payload: ackBytes, addParity: false)[0])
    try expect(ackSem.wait(timeout: .now() + .seconds(2)) == .success && lock.withLock({ receivedAck == expectedAck }), "UDP ACK failed")

    let vsyncPayload = try UDPMediaCodec.encodeVSync(arrivalToVsyncUs: 4166, periodUs: 16667)
    sendRaw(try clientSealer.seal(frameID: UDPMediaCodec.vsyncFrameID, payload: vsyncPayload, addParity: false)[0])
    try expect(vsyncSem.wait(timeout: .now() + .seconds(2)) == .success, "UDP VSync failed")
    try expect(lock.withLock({ receivedVSync?.0 == 4166 && receivedVSync?.1 == 16667 }), "UDP VSync values mismatch")

    let enc = JSONEncoder()
    let inputs: [InputMessage] = [
        InputMessage(kind: "relativeMove", seq: 1, dx: 4, dy: -2),
        InputMessage(kind: "scroll", seq: 2, dx: 0, dy: 12),
        InputMessage(kind: "move", seq: 5, x: 0.5, y: 0.5),
        InputMessage(kind: "move", seq: 3, x: 0.1, y: 0.1), // stale -> rejected
        InputMessage(kind: "keyDown", seq: 6, keyCode: 0), // forbidden -> rejected
        InputMessage(kind: "down", seq: 7, x: 0.5, y: 0.5, button: 0), // forbidden -> rejected
        InputMessage(kind: "releaseAll", seq: 8), // forbidden -> rejected
    ]
    for msg in inputs {
        let data = try enc.encode(msg)
        sendRaw(try clientSealer.seal(frameID: UDPMediaCodec.inputFrameID, payload: data, addParity: false)[0])
    }
    usleep(80_000)
    let gotInputs = lock.withLock { receivedInputs }
    try expect(gotInputs == ["relativeMove:1", "scroll:2", "move:5"], "UDP input whitelist mismatch: \(gotInputs)")
    let v2Stats = sender.drainV2Stats()
    try expect(v2Stats.rtxSent >= 1 && v2Stats.nackRecv >= 1, "RTX/NACK stats mismatch")
    }

    // 6. Verify immediate deallocation after close() still closes the UDP FD (no leak).
    let rebindDeadline = DispatchTime.now().uptimeNanoseconds + 500_000_000
    var rebound = false
    while DispatchTime.now().uptimeNanoseconds < rebindDeadline {
        let probeFd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        if probeFd >= 0 {
            var reuseAddr = sockaddr_in()
            reuseAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            reuseAddr.sin_family = sa_family_t(AF_INET)
            reuseAddr.sin_port = boundPort.bigEndian
            reuseAddr.sin_addr = in_addr(s_addr: INADDR_ANY)
            let rc = withUnsafePointer(to: &reuseAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(probeFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            Darwin.close(probeFd)
            if rc == 0 {
                rebound = true
                break
            }
        }
        usleep(5_000)
    }
    try expect(rebound, "UDP socket FD leaked after close() + immediate release (port \(boundPort))")
}

func testRustRSFECBitExactAndFast() throws {
    let saved = GF256RS.currentPayloadParityEncoder()
    defer { GF256RS.setPayloadParityEncoder(saved) }
    RustCoreRSFEC.install()
    let shardLen = UDPMediaCodec.v2PayloadBytes
    let cases: [(k: Int, p: Int, len: Int)] = [
        (1, 1, 500),
        (3, 2, 3000),
        (33, 5, 33 * shardLen - 19),
        (159, 32, 159 * shardLen - 7),
    ]
    for c in cases {
        let payload = Data((0..<c.len).map { UInt8((($0 &* 131 &+ ($0 >> 3)) ^ 0x5d) & 0xff) })
        var dataShards: [Data] = []
        dataShards.reserveCapacity(c.k)
        for i in 0..<c.k {
            let start = i * shardLen
            dataShards.append(payload.subdata(in: start..<min(start + shardLen, payload.count)))
        }
        guard let rustParities = RustCoreRSFEC.encodeParity(payload: payload, parityCount: c.p, shardLen: shardLen) else {
            throw TestFailure.expectation("RustCoreRSFEC returned nil for k=\(c.k) p=\(c.p)")
        }
        let hookParities = try GF256RS.encodeParity(payload: payload, parityCount: c.p, shardLen: shardLen)
        let swiftParities = try GF256RS.encodeParity(dataShards: dataShards, parityCount: c.p, shardLen: shardLen)
        try expect(rustParities == swiftParities, "Rust RS-FEC mismatch vs Swift for k=\(c.k) p=\(c.p)")
        try expect(hookParities == swiftParities, "Hook RS-FEC mismatch vs Swift for k=\(c.k) p=\(c.p)")

        var shards: [Data?] = dataShards.map { Optional($0) } + rustParities.map { Optional($0) }
        shards[0] = nil
        if c.p >= 2 && c.k >= 2 { shards[c.k - 1] = nil }
        let decoded = try GF256RS.decode(shards: &shards, dataCount: c.k, parityCount: c.p, shardLen: shardLen, totalBytes: c.len)
        try expect(decoded == payload, "GF256RS.decode failed on Rust parities for k=\(c.k) p=\(c.p)")
    }

    // Verify pure-Swift payload fallback matches reference.
    GF256RS.setPayloadParityEncoder(nil)
    let fallbackPayload = Data((0..<3000).map { UInt8(($0 &* 37 &+ 11) & 0xff) })
    var fallbackShards: [Data] = []
    for i in 0..<3 {
        let start = i * shardLen
        fallbackShards.append(fallbackPayload.subdata(in: start..<min(start + shardLen, fallbackPayload.count)))
    }
    let fallbackOut = try GF256RS.encodeParity(payload: fallbackPayload, parityCount: 2, shardLen: shardLen)
    let fallbackRef = try GF256RS.encodeParity(dataShards: fallbackShards, parityCount: 2, shardLen: shardLen)
    try expect(fallbackOut == fallbackRef, "Pure-Swift payload RS-FEC fallback mismatch")

    // Performance regression check under unoptimized Swift (-Onone).
    RustCoreRSFEC.install()
    let maxLen = 159 * shardLen - 7
    let maxPayload = Data((0..<maxLen).map { UInt8(($0 &* 29 &+ 3) & 0xff) })
    let t0 = DispatchTime.now().uptimeNanoseconds
    let perfOut = try GF256RS.encodeParity(payload: maxPayload, parityCount: 32, shardLen: shardLen)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
    try expect(perfOut.count == 32, "Rust RS-FEC perf output count mismatch")
    print(String(format: "  Rust RS-FEC k=159 p=32: %.2f ms", elapsedMs))
    try expect(elapsedMs < 25.0, "Rust RS-FEC k=159 p=32 too slow: \(elapsedMs) ms")
}

var tests: [(String, () throws -> Void)] = [
    ("Handshake authentication", testHandshake),
    ("AEAD direction and sequence", testCipher),
    ("Pairing invites", testInvites),
    ("Saved host credentials and archive bounds", testSavedHosts),
    ("Local route capabilities and cached hints", testLocalRoutes),
    ("Video wire format", testVideo),
    ("Input validation", testInput),
    ("Aspect-fit pointer mapping", testPointer),
    ("Zoomed viewport and pointer mapping", testViewport),
    ("Rust input guard FFI", testRustGuard),
    ("Application payload bounds", testChannelPayload),
    ("TCP service class respects Debug opt-in", testTCPParameters),
    ("Live QUIC service class remains scoped", testLiveQuicServiceClass),
    ("Scroll batching preserves deltas and transitions", testScrollCoalescing),
    ("Video feedback parsing and bounded credits", testVideoFeedback),
    ("Local cursor control encoding and bounds", testLocalCursorControl),
    ("Relative mouse control and coalescing", testRelativeMouseControlAndCoalescing),
    ("v1.8 UDP FEC, audio, and gamepad protocols", testV18ProtocolsAndUDPMediaCodec),
    ("Transport v2 (8RU2, 8RDG v2, RS-FEC, NACK/RTX)", testTransportV2AndRSFEC),
    ("UDP v2 parity schedule and micro-pacing", testUDPMediaV2ParityAndPacing),
    ("UDP pictures of more than one block", testUDPLargePictures),
    ("UDP asking again for lost pictures", testUDPAskingAgain),
    ("UDP goes on when the network queue is full", testUDPFullQueue),
    ("UDP groups start at fixed times", testUDPSendingPace),
    ("UDP socket of one device", testUDPSocketOfOneDevice),
    ("UDP RTX cache bounds and eviction", testUDPRTXCache),
    ("VSync PLL and 120->60 capture phase gate", testVSyncPLLAndPhaseGate),
    ("VideoCreditWindow loss-tolerant extensions", testCreditWindowLossTolerant),
    ("Bytes on the way over UDP", testBytesOnTheWay),
    ("UDPMediaHostSender real loopback (FEC, NACK/RTX, ACK, VSync, input)", testUDPMediaHostSenderLoopback),
    ("Rust NEON RS-FEC bit-exact and fast", testRustRSFECBitExactAndFast),
]

guard CommandLine.arguments.dropFirst().allSatisfy({ $0 == "--network" }) else {
    fputs("Usage: test-shared [--network]\n", stderr)
    exit(2)
}
if CommandLine.arguments.contains("--network") {
    tests.append(("SecureChannel legacy capability ping compatibility", { try testLoopback(advertisesRoutes: false) }))
    tests.append(("SecureChannel authenticated local-route offer", { try testLoopback(advertisesRoutes: true) }))
    tests.append(("SecureChannel through Rust relay", testRelayLoopback))
    tests.append(("Bounded async video preserves responsive input", testAsyncVideoBackpressure))
    tests.append(("Authenticated host input pauses and resumes FIFO receive", testAuthenticatedInputReceiveBackpressure))
    tests.append(("Negotiated decoded-frame credits through relay", testNegotiatedVideoCredits))
    tests.append(("Relay rejects wrong routing ticket", testRelayWrongTicket))
    tests.append(("Relay cannot bypass media authentication", testRelayWrongSecret))
    tests.append(("SecureChannel live heartbeat RTT callback", testHeartbeatRTT))
} else {
    print("SKIP TCP and Rust relay integration (opt in with --network)")
}

var passed = 0
for (name, test) in tests {
    do {
        try test()
        passed += 1
        print("PASS \(name)")
    } catch TestFailure.expectation(let message) {
        print("FAIL \(name): \(message)")
    } catch {
        print("FAIL \(name): unexpected error \(error)")
    }
}
print("\(passed)/\(tests.count) passed")
exit(passed == tests.count ? 0 : 1)

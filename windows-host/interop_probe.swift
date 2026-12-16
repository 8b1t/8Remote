import Foundation
import CoreMedia
import CoreVideo
import Network
import VideoToolbox

private final class Signal<Value>: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Result<Value, Error>?

    func resolve(_ v: Result<Value, Error>) {
        lock.lock()
        if value == nil { value = v }
        lock.unlock()
        sem.signal()
    }

    func wait(_ name: String, seconds: Double = 8) throws -> Value {
        guard sem.wait(timeout: .now() + seconds) == .success else {
            throw RemoteError.invalid("Timed out waiting for \(name)")
        }
        lock.lock()
        defer { lock.unlock() }
        return try value!.get()
    }
}

private func makeSyntheticH264AnnexB(width: Int, height: Int) throws -> Data {
    let session = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: 4_000_000, frameRate: 30, signalRec709: true)
    defer { VTCompressionSessionInvalidate(session) }

    var image: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image) == kCVReturnSuccess,
          let image else {
        throw RemoteError.invalid("CVPixelBufferCreate failed")
    }
    CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVPixelBufferLockBaseAddress(image, [])
    memset(CVPixelBufferGetBaseAddressOfPlane(image, 0), 96, CVPixelBufferGetBytesPerRowOfPlane(image, 0) * height)
    memset(CVPixelBufferGetBaseAddressOfPlane(image, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * (height / 2))
    CVPixelBufferUnlockBaseAddress(image, [])

    let sig = Signal<CMSampleBuffer>()
    let pts = CMTime(value: 1, timescale: 30)
    let st = VTCompressionSessionEncodeFrame(
        session, imageBuffer: image, presentationTimeStamp: pts, duration: pts,
        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
        infoFlagsOut: nil
    ) { status, flags, sample in
        if status == noErr, !flags.contains(.frameDropped), let sample {
            sig.resolve(.success(sample))
        } else {
            sig.resolve(.failure(RemoteError.invalid("encode failed \(status)")))
        }
    }
    guard st == noErr else { throw RemoteError.invalid("VT submit failed \(st)") }
    let sample = try sig.wait("hardware H.264 encode")
    guard let fmt = sample.formatDescription, let blk = sample.dataBuffer else {
        throw RemoteError.invalid("Missing encoded sample format or data")
    }

    var out = Data()
    let startCode = Data([0, 0, 0, 1])
    var psCount = 0
    guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &psCount, nalUnitHeaderLengthOut: nil) == noErr else {
        throw RemoteError.invalid("Missing SPS/PPS")
    }
    for i in 0..<psCount {
        var ptr: UnsafePointer<UInt8>?
        var len = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              let ptr else {
            throw RemoteError.invalid("Read SPS/PPS failed")
        }
        out.append(startCode)
        out.append(ptr, count: len)
    }
    let totalLen = CMBlockBufferGetDataLength(blk)
    var avcc = Data(count: totalLen)
    avcc.withUnsafeMutableBytes {
        _ = CMBlockBufferCopyDataBytes(blk, atOffset: 0, dataLength: totalLen, destination: $0.baseAddress!)
    }
    var offset = 0
    while offset + 4 <= avcc.count {
        let nLen = Int(UInt32(avcc[offset]) << 24 | UInt32(avcc[offset + 1]) << 16 | UInt32(avcc[offset + 2]) << 8 | UInt32(avcc[offset + 3]))
        offset += 4
        out.append(startCode)
        out.append(avcc.subdata(in: offset..<(offset + nLen)))
        offset += nLen
    }
    return out
}

@main
struct WindowsInteropProbe {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--emit-annexb" {
            let annexB = try makeSyntheticH264AnnexB(width: 320, height: 180)
            try annexB.write(to: URL(fileURLWithPath: args[1]))
            return
        }
        guard args.count == 1 else {
            throw RemoteError.invalid("Usage: interop-probe <invite-url> | --emit-annexb <path>")
        }
        let invite = try ConnectionInvite.parse(args[0])
        let conn = NWConnection(host: NWEndpoint.Host(invite.host), port: NWEndpoint.Port(rawValue: invite.port)!, using: SecureChannel.tcpParameters())
        let ch = SecureChannel(connection: conn, role: .viewer, secret: invite.key)

        let ready = Signal<Void>()
        let pongSig = Signal<Data>()
        let acceptedSig = Signal<Void>()
        let decodedSig = Signal<(Int, Int, UInt64)>()
        let closedSig = Signal<String>()

        let decoder = VideoDecoder(preferNV12: true) { _, _ in }

        ch.onReady = {
            ch.send(.ping(Data("win-ping".utf8)))
            ch.send(.status(VideoFeedback.request.encode()))
            ready.resolve(.success(()))
        }
        ch.onMessage = { msg in
            switch msg {
            case .pong(let d):
                pongSig.resolve(.success(d))
            case .status(let d):
                if case .accepted = try? VideoFeedback.decode(d) {
                    acceptedSig.resolve(.success(()))
                }
            case .video(let payload):
                do {
                    let pkt = try VideoPacket.decode(payload)
                    let px = try decoder.decode(pkt)
                    decodedSig.resolve(.success((CVPixelBufferGetWidth(px), CVPixelBufferGetHeight(px), pkt.timestampUs)))
                } catch {
                    decodedSig.resolve(.failure(error))
                }
            default:
                break
            }
        }
        ch.onClose = { reason in
            closedSig.resolve(.success(reason))
        }
        ch.start()

        try ready.wait("SecureChannel handshake with Go host")
        let pong = try pongSig.wait("ping/pong roundtrip")
        guard pong == Data("win-ping".utf8) else { throw RemoteError.invalid("Pong mismatch") }
        try acceptedSig.wait("8RVF feedback accepted")
        let (dw, dh, ts) = try decodedSig.wait("decoded H.264 IDR from Go host")
        guard dw == 320 && dh == 180 else {
            throw RemoteError.invalid("Unexpected decoded dimensions \(dw)x\(dh)")
        }
        ch.send(.status(VideoFeedback.decoded(timestampUs: ts).encode()))
        let inputBytes = try JSONEncoder().encode(InputMessage(kind: "move", seq: 1, x: 0.5, y: 0.5))
        ch.send(.input(inputBytes))
        ch.send(.disconnect)
        _ = try? closedSig.wait("clean disconnect", seconds: 3)
        print("PASS Go<->Swift live SecureChannel handshake, 8RVF feedback, H.264 AVCC IDR decode (\(dw)x\(dh)), input & disconnect")
    }
}

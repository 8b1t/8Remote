import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

@main
struct TransportReplayFixtureGenerator {
    private static let width = 1662
    private static let height = 1080
    private static let frameRate = 60
    private static let bitrate = 12_000_000
    private static let textHeight = 216

    // The encoder burst probe uses the same deterministic moving luma pattern.
    private static let glyphs: [[UInt8]] = [
        [14,17,17,31,17,17,17], [30,17,17,30,17,17,30],
        [14,17,16,16,16,17,14], [30,17,17,17,17,17,30],
        [31,16,16,30,16,16,31], [31,16,16,30,16,16,16],
        [14,17,23,21,17,17,14], [17,17,17,31,17,17,17],
    ]

    private final class Callback: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: (OSStatus, VTEncodeInfoFlags, CMSampleBuffer?)?

        func finish(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?) {
            lock.withLock { result = (status, flags, sample) }
            ready.signal()
        }

        func take() throws -> (OSStatus, VTEncodeInfoFlags, CMSampleBuffer?) {
            guard ready.wait(timeout: .now() + .seconds(3)) == .success,
                  let result = lock.withLock({ result }) else {
                throw RemoteError.invalid("VideoToolbox encode callback timed out.")
            }
            return result
        }
    }

    private struct Metadata: Encodable {
        let sha256: String
        let width: Int
        let height: Int
        let frameRate: Int
        let frameCount: Int
        let archiveBytes: Int
        let payloadBytes: Int
        let keyframePayloadBytes: [Int]
        let dependentFramePayloadBytes: [Int]
        let hardwareDecodedFrames: Int
    }

    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 1 || (arguments.count == 2 && arguments[1] == "--long-gop") else {
            throw RemoteError.invalid("Provide the fixture output directory and optional --long-gop.")
        }
        let longGOP = arguments.count == 2
        let frameCount = longGOP ? 1800 : 600
        let output = URL(fileURLWithPath: arguments[0], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let packets = try generate(frameCount: frameCount)
        let archive = try TransportReplayFixture(packets: packets, forMediaRecovery: longGOP).encode()
        let fixture = try TransportReplayFixture.decode(archive, forMediaRecovery: longGOP)
        guard fixture.packets.count == frameCount,
              fixture.packets.first?.isKeyframe == true else {
            throw RemoteError.invalid("Expected \(frameCount) fixture frames beginning with an IDR.")
        }
        if longGOP {
            guard fixture.packets.filter(\.isKeyframe).count == 1,
                  fixture.packets.dropFirst().allSatisfy({ !$0.isKeyframe }) else {
                throw RemoteError.invalid("Long GOP fixture must contain exactly one IDR and 1799 dependent frames.")
            }
        }
        let decoder = VideoDecoder(preferNV12: true) { _, _ in }
        for (index, packet) in fixture.packets.enumerated() {
            guard packet.timestampUs == UInt64(index + 1) * 1_000_000 / UInt64(frameRate) else {
                throw RemoteError.invalid("Fixture timestamp did not match 60 fps cadence.")
            }
            let pixels = try decoder.decode(packet)
            guard CVPixelBufferGetWidth(pixels) == width, CVPixelBufferGetHeight(pixels) == height else {
                throw RemoteError.invalid("Hardware-decoded fixture dimensions changed.")
            }
        }
        let metadata = Metadata(
            sha256: fixture.digest.map { String(format: "%02x", $0) }.joined(),
            width: width, height: height, frameRate: frameRate, frameCount: fixture.packets.count,
            archiveBytes: archive.count, payloadBytes: fixture.packets.reduce(0) { $0 + $1.avcc.count },
            keyframePayloadBytes: fixture.packets.filter(\.isKeyframe).map { $0.avcc.count },
            dependentFramePayloadBytes: fixture.packets.filter { !$0.isKeyframe }.map { $0.avcc.count },
            hardwareDecodedFrames: fixture.packets.count)
        let json = JSONEncoder()
        json.outputFormatting = [.prettyPrinted, .sortedKeys]
        try archive.write(to: output.appendingPathComponent("fixture.bin"), options: .atomic)
        try json.encode(metadata).write(to: output.appendingPathComponent("metadata.json"), options: .atomic)
    }

    private static func generate(frameCount: Int) throws -> [VideoPacket] {
        let encoder = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: bitrate,
                                                       frameRate: frameRate, signalRec709: true, realTime: false)
        defer { VTCompressionSessionInvalidate(encoder) }
        var packets: [VideoPacket] = []
        packets.reserveCapacity(frameCount)
        for index in 0..<frameCount {
            let image = try makeImage(index: index)
            let callback = Callback()
            let submitted = VTCompressionSessionEncodeFrame(
                encoder, imageBuffer: image,
                presentationTimeStamp: CMTime(value: Int64(index + 1), timescale: Int32(frameRate)),
                duration: CMTime(value: 1, timescale: Int32(frameRate)),
                frameProperties: index == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                infoFlagsOut: nil
            ) { status, flags, sample in
                callback.finish(status: status, flags: flags, sample: sample)
            }
            guard submitted == noErr else { throw RemoteError.invalid("Encoder submission error \(submitted).") }
            let (status, flags, sample) = try callback.take()
            guard status == noErr, !flags.contains(.frameDropped), let sample else {
                throw RemoteError.invalid("Encoder failed fixture frame \(index), status \(status).")
            }
            packets.append(try makePacket(sample))
        }
        return packets
    }

    private static func makeImage(index: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw RemoteError.invalid("Could not allocate and lock synthetic source.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            throw RemoteError.invalid("Synthetic NV12 planes unavailable.")
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let luma = yBase.assumingMemoryBound(to: UInt8.self)
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
        for y in 0..<height {
            if y < textHeight {
                let row = y % 14
                for x in 0..<width {
                    let column = (x + index * 2) % 8
                    let glyph = glyphs[((x + index * 2) / 8 + y / 14) % glyphs.count]
                    let ink = row >= 3 && row < 10 && column < 5
                        && glyph[row - 3] & (1 << (4 - column)) != 0
                    luma[y * stride + x] = ink ? 26 : 219
                }
            } else {
                let shiftedY = y + index * 5
                for x in 0..<width {
                    let shiftedX = x + index * 11
                    let tiles = (shiftedX / 21) ^ (shiftedY / 17)
                    let texture = (shiftedX * 7 + shiftedY * 13 + (tiles & 15) * 41) & 127
                    luma[y * stride + x] = UInt8(42 + texture + ((tiles & 1) * 55))
                }
            }
        }
        return buffer
    }

    private static func makePacket(_ sample: CMSampleBuffer) throws -> VideoPacket {
        guard let isKeyframe = HostVideoEncoder.keyframeFlag(for: sample),
              let format = sample.formatDescription, let block = sample.dataBuffer else {
            throw RemoteError.invalid("Encoded sample metadata unavailable.")
        }
        var sets: [Data] = []
        if isKeyframe {
            var count = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                  parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count,
                  nalUnitHeaderLengthOut: nil) == noErr, count >= 2 else {
                throw RemoteError.invalid("Encoded keyframe SPS/PPS unavailable.")
            }
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                      parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil,
                      nalUnitHeaderLengthOut: nil) == noErr, let pointer, size > 0 else {
                    throw RemoteError.invalid("Encoded parameter set unavailable.")
                }
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        let size = CMBlockBufferGetDataLength(block)
        guard size > 0, size <= VideoPacket.maximumBytes else { throw RemoteError.invalid("Invalid encoded sample size.") }
        var bytes = Data(count: size)
        let copied = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }
        let timestamp = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000, method: .roundTowardZero)
        guard copied == noErr, timestamp.isNumeric, timestamp.value > 0 else {
            throw RemoteError.invalid("Could not copy or timestamp the encoded sample.")
        }
        return VideoPacket(timestampUs: UInt64(timestamp.value), width: UInt16(width), height: UInt16(height),
                           isKeyframe: isKeyframe, parameterSets: sets, avcc: bytes)
    }

}

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

@main
struct AdaptiveBitrateProbe {
    static func main() throws {
        try checkPolicy()
        print("PASS adaptive policy")
        try expect(HostAdaptiveBitratePolicy.tiers(for: 48_000_000) == [48_000_000, 34_000_000, 22_000_000, 12_000_000],
                   "Native 120 adaptive tiers mismatch")
        try expect(HostAdaptiveBitratePolicy.tiers(for: 32_000_000) == [32_000_000, 22_000_000, 14_000_000, 8_000_000],
                   "iPad 1:1 120 adaptive tiers mismatch")
        print("PASS generalized adaptive tiers for high-bitrate presets")
        for realTime in [true, false] {
            try checkEncoder(realTime: realTime, codec: .h264)
            print("PASS in-place H.264 bitrate transitions and hardware decode, RealTime=\(realTime)")
            if HostVideoEncoder.supportsHardwareHEVC && VideoDecoder.supportsHardwareHEVC {
                try checkEncoder(realTime: realTime, codec: .hevc)
                print("PASS in-place HEVC bitrate transitions and hardware decode, RealTime=\(realTime)")
            }
        }
    }

    private static func checkPolicy() throws {
        var policy = HostAdaptiveBitratePolicy()
        var now: UInt64 = 0
        func tick(acks: Int = 0, latency: Double = 0, oldest: Double = 0, replacements: Int = 0) -> Int? {
            now += HostAdaptiveBitratePolicy.windowNanoseconds
            return policy.evaluate(at: now, ackCount: acks, maximumACKMs: latency,
                                   oldestOutstandingMs: oldest, creditReplacements: replacements)
        }
        for _ in 0..<40 { try expect(tick() == nil, "idle must not change bitrate") }
        try expect(tick(acks: 12, latency: 100) == nil, "isolated late ACK must not lower bitrate")
        try expect(tick(oldest: 200) == nil, "single stall window")
        try expect(tick(oldest: 450) == 9_000_000, "ongoing no-ACK stall must lower bitrate")
        policy.didApply(9_000_000, at: now)
        try expect(tick(acks: 8, latency: 80, replacements: 2) == nil, "rolling pressure window")
        try expect(tick(acks: 8, latency: 80, replacements: 2) == nil, "downward cooldown")
        try expect(tick(acks: 8, latency: 80, replacements: 2) == 6_000_000, "continued credit pressure")
        policy.didApply(6_000_000, at: now)
        for _ in 0..<2 { try expect(tick(oldest: 230) == nil, "cooldown before floor") }
        try expect(tick(oldest: 230) == 4_000_000, "floor transition")
        policy.didApply(4_000_000, at: now)
        for _ in 0..<40 { try expect(tick(oldest: 230) == nil, "bitrate floor") }
        for _ in 0..<20 { try expect(tick(acks: 9, latency: 30) == nil, "recovery must be slow") }
        try expect(tick() == nil, "idle resets recovery")
        for _ in 0..<30 { try expect(tick(acks: 9, latency: 30) == nil, "prior health must not count") }
        now += 1_000_000_000
        for _ in 0..<32 { try expect(tick(acks: 9, latency: 30) == nil, "missed timer resets recovery") }
        try expect(tick(acks: 9, latency: 30) == 6_000_000, "sustained recovery raises one step")
        policy.didApply(6_000_000, at: now)
        for _ in 0..<32 { try expect(tick(acks: 9, latency: 30) == nil, "recovery restarts after increase") }
        try expect(tick(acks: 9, latency: 30) == 9_000_000, "second recovery step")
        policy.didApply(9_000_000, at: now)
        for _ in 0..<32 { try expect(tick(acks: 9, latency: 30) == nil, "recovery restarts again") }
        try expect(tick(acks: 9, latency: 30) == 12_000_000, "recovery to ceiling")
        policy.didApply(12_000_000, at: now)
        for _ in 0..<40 { try expect(tick(acks: 9, latency: 30) == nil, "bitrate ceiling") }
    }

    private static func checkEncoder(realTime: Bool, codec: VideoCodec = .h264) throws {
        let width = 1662, height = 1080
        let session = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: 12_000_000,
                                                       frameRate: 60, codec: codec, signalRec709: true, realTime: realTime)
        defer { VTCompressionSessionInvalidate(session) }
        let decoder = VideoDecoder(preferNV12: true) { _, _ in }
        var bootstrap: VideoPacket?
        var previous = 12_000_000
        for (step, target) in [12_000_000, 9_000_000, 6_000_000, 4_000_000, 6_000_000, 9_000_000, 12_000_000].enumerated() {
            if target != previous {
                try expect(HostVideoEncoder.updateBitrate(target, previous: previous, encoder: session) == target,
                           "in-place \(codec.label) bitrate readback \(previous)→\(target), RT=\(realTime)")
            }
            previous = target
            for offset in 0..<5 {
                let index = step * 5 + offset + 1
                let image = try makeImage(width: width, height: height, index: index)
                let sample = try encode(image, session: session, index: index)
                let packet = try packet(sample, width: width, height: height, codec: codec)
                if index == 1 { bootstrap = packet }
                try expect(packet.isKeyframe == (index == 1), "unexpected reference-chain restart")
                let pixels = try decoder.decode(packet)
                try expect(CVPixelBufferGetWidth(pixels) == width && CVPixelBufferGetHeight(pixels) == height,
                           "decoded geometry changed")
            }
        }
        guard let bootstrap else { throw RemoteError.invalid("Missing reset bootstrap.") }
        try checkReset(decoder, bootstrap: bootstrap)
        print("PASS hardware decoder reset and same parameter-set IDR bootstrap (\(codec.label)), RT=\(realTime)")
    }

    private static func checkReset(_ decoder: VideoDecoder, bootstrap: VideoPacket) throws {
        decoder.resetForRecovery()
        let pixels = try decoder.decode(bootstrap)
        try expect(CVPixelBufferGetWidth(pixels) == Int(bootstrap.width), "reset IDR did not reconstruct decoder")
    }

    private static func makeImage(width: Int, height: Int, index: Int) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        guard status == kCVReturnSuccess, let image, CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
            throw RemoteError.invalid("Could not allocate encoder probe image.")
        }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1) else {
            throw RemoteError.invalid("Missing encoder probe image planes.")
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * CVPixelBufferGetHeightOfPlane(image, 1))
        for y in 0..<height {
            for x in 0..<width {
                luma[y * stride + x] = UInt8(24 + (((x + index * 7) / 8 ^ (y + index * 3) / 7) & 127))
            }
        }
        return image
    }

    private final class Output: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: CMSampleBuffer?

        func store(_ sample: CMSampleBuffer?) {
            lock.withLock { result = sample }
            ready.signal()
        }

        func sample() throws -> CMSampleBuffer {
            guard ready.wait(timeout: .now() + .seconds(3)) == .success,
                  let result = lock.withLock({ result }) else {
                throw RemoteError.invalid("Missing encoder probe output.")
            }
            return result
        }
    }

    private static func encode(_ image: CVPixelBuffer, session: VTCompressionSession, index: Int) throws -> CMSampleBuffer {
        let output = Output()
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: image, presentationTimeStamp: CMTime(value: Int64(index), timescale: 60),
            duration: CMTime(value: 1, timescale: 60),
            frameProperties: index == 1 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { status, flags, buffer in
            output.store(status == noErr && !flags.contains(.frameDropped) ? buffer : nil)
        }
        try expect(status == noErr, "encoder submission status \(status)")
        return try output.sample()
    }

    private static func packet(_ sample: CMSampleBuffer, width: Int, height: Int, codec: VideoCodec = .h264) throws -> VideoPacket {
        guard let key = HostVideoEncoder.keyframeFlag(for: sample),
              let format = sample.formatDescription, let block = sample.dataBuffer else {
            throw RemoteError.invalid("Missing encoder probe packet metadata.")
        }
        var sets: [Data] = []
        if key {
            let expectedCount = codec == .hevc ? 3 : 2
            for index in 0..<expectedCount {
                var bytes: UnsafePointer<UInt8>?
                var count = 0
                let status: OSStatus = codec == .hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &count,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &count,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard status == noErr, let bytes, count > 0 else { throw RemoteError.invalid("Missing parameter sets.") }
                sets.append(Data(bytes: bytes, count: count))
            }
        }
        let count = CMBlockBufferGetDataLength(block)
        try expect(count > 0, "empty encoded probe packet")
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!)
        }
        try expect(status == noErr, "encoded probe packet copy")
        let time = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000, method: .roundTowardZero)
        return VideoPacket(timestampUs: UInt64(time.value), width: UInt16(width), height: UInt16(height),
                           isKeyframe: key, parameterSets: sets, avcc: bytes, codec: codec)
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw RemoteError.invalid(message) }
    }
}

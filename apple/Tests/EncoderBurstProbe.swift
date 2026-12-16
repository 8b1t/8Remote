import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

@main
struct EncoderBurstProbe {
    private static let entropyComparison = CommandLine.arguments.dropFirst().contains("--native-entropy")
    private static let native = entropyComparison || CommandLine.arguments.dropFirst().contains("--native")
    private static let width = native ? 3024 : 1662
    private static let height = native ? 1964 : 1080
    private static let frameCount = native ? 180 : 120
    private static let submissionRate: Int32 = native && !entropyComparison ? 65 : 60
    private static let encoderHint = native && !entropyComparison ? 120 : 60
    private static let textHeight = 216
    private static let forcedIndices = native ? [0, 60, 120] : [0, 40, 80]
    private static let glyphs: [[UInt8]] = [
        [14,17,17,31,17,17,17], [30,17,17,30,17,17,30],
        [14,17,16,16,16,17,14], [30,17,17,17,17,17,30],
        [31,16,16,30,16,16,31], [31,16,16,30,16,16,16],
        [14,17,23,21,17,17,14], [17,17,17,31,17,17,17],
    ]

    private struct Distribution: Encodable {
        let count: Int
        let mean: Double
        let p95: Double
        let maximum: Double

        init(_ values: [Double]) {
            let ordered = values.sorted()
            count = ordered.count
            mean = ordered.isEmpty ? 0 : ordered.reduce(0, +) / Double(ordered.count)
            p95 = ordered.isEmpty ? 0 : ordered[Int(ceil(0.95 * Double(ordered.count))) - 1]
            maximum = ordered.last ?? 0
        }
    }

    private struct Result: Encodable {
        let entropyRequest: String
        let observedKeyframeEntropyModes: [String]
        let targetBitrate: Int
        let submittedFrames: Int
        let outputFrames: Int
        let encoderDroppedFrames: Int
        let recoveredFrames: Int
        let keyframeIndices: [Int]
        let keyframeBytes: Distribution
        let dependentFrameBytes: Distribution
        let localEncodeCallbackMilliseconds: Distribution
        let keyframeEncodeCallbackMilliseconds: Distribution
        let effectivePayloadMbps: Double
        let allLumaRMSE: Double
        let textLumaRMSE: Double
        let allLumaPSNR: Double?
        let textLumaPSNR: Double?
        let textEdgeLumaRMSE: Double
        let textEdgeContrastRatio: Double?
    }

    private struct Report: Encodable {
        let width: Int
        let height: Int
        let frameRate: Int
        let realTime: Bool
        let encoderFPSHint: Int?
        let keyframeDurationSeconds: Int
        let forcedIndices: [Int]
        let trials: [Result]
        let limits: [String]
    }

    private final class Callback: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: (OSStatus, VTEncodeInfoFlags, CMSampleBuffer?, Double)?

        func finish(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?, milliseconds: Double) {
            lock.withLock { result = (status, flags, sample, milliseconds) }
            ready.signal()
        }

        func take() throws -> (OSStatus, VTEncodeInfoFlags, CMSampleBuffer?, Double) {
            guard ready.wait(timeout: .now() + .seconds(3)) == .success,
                  let result = lock.withLock({ result }) else {
                throw RemoteError.invalid("VideoToolbox encode callback timed out.")
            }
            return result
        }
    }

    private struct LumaError {
        var squaredError = 0.0
        var count = 0

        mutating func record(_ original: UInt8, _ decoded: UInt8) {
            let error = Double(Int(original) - Int(decoded))
            squaredError += error * error
            count += 1
        }

        var rmse: Double { count == 0 ? 0 : sqrt(squaredError / Double(count)) }
        var psnr: Double? { rmse == 0 ? nil : 20 * log10(219 / rmse) }
    }

    static func main() throws {
        guard CommandLine.arguments.dropFirst().allSatisfy({ $0 == "--native" || $0 == "--native-entropy" }),
              CommandLine.arguments.count <= 2 else {
            throw RemoteError.invalid("Usage: EncoderBurstProbe [--native | --native-entropy]")
        }
        let targets = native ? [48_000_000, 36_000_000, 36_000_000, 48_000_000] :
                               [12_000_000, 9_000_000, 9_000_000, 12_000_000]
        let previousEntropy = ProcessInfo.processInfo.environment["EIGHTREMOTE_H264_ENTROPY"]
        defer {
            if let previousEntropy { setenv("EIGHTREMOTE_H264_ENTROPY", previousEntropy, 1) }
            else { unsetenv("EIGHTREMOTE_H264_ENTROPY") }
        }
        let trials: [Result]
        if entropyComparison {
            trials = try ["auto", "cavlc", "cavlc", "auto"].map { entropy in
                setenv("EIGHTREMOTE_H264_ENTROPY", entropy, 1)
                return try measure(bitrate: 36_000_000)
            }
        } else { trials = try targets.map(measure) }
        let limits = entropyComparison ? [
            "180 deterministic synthetic frames per trial; auto/CAVLC/CAVLC/auto at identical 36 Mbps, Native 3024x1964, 60 fps timestamps, 60 fps encoder hint, RealTime=true and forced IDRs 0/60/120.",
            "DEBUG entropy override is requested per encoder creation. Entropy property readback is required; auto means the encoder default and is not an assertion of CABAC.",
            "One encode callback and hardware decode at a time, unpaced; excludes capture, transport, iPad decode and presentation. No user content is sampled.",
            "Text uses synthetic 5x7 glyphs. Edge RMSE compares neighboring luma differences at reference glyph boundaries; contrast ratio is signed decoded/reference boundary contrast. PSNR peak is 219. These metrics do not establish perceived readability. Payload is AVCC only."
        ] : native ? [
            "180 deterministic synthetic frames per trial; A48/B36/B36/A48 Mbps; identical Native 3024x1964 source, forced IDRs 0/60/120, hardware H264 and GOP10.",
            "Source timestamps use exact 1/65 s intervals approximating observed Native median cadence; encoder ExpectedFrameRate 120 and RealTime=true. Execution is unpaced.",
            "One encode callback followed by one hardware decode at a time; this differs from production Native depth 2 and cannot establish live transport or input-response latency.",
            "Bitrate is the only requested encoder/source setting varied between trials. Payload includes AVCC only, not framing or repeated parameter sets.",
            "Luma PSNR uses a 219-code-value peak, dense synthetic fine-text region and two-pixel grid elsewhere. It does not establish equal perceived quality or real-desktop readability."
        ] : [
            "Each trial is 120 bounded synthetic frames with identical 60 fps timestamps and forced refresh indices.",
            "Encode callbacks are timed without pacing or per-frame flush. Screen Capture, transport and display are absent.",
            "Payload rates exclude wire framing and SPS/PPS repetition. Luma errors use every interior pixel in the text region and a two-pixel grid elsewhere.",
            "PSNR uses a 219-code-value nominal video-range luma peak. It does not establish perceived text readability, color quality or real-content latency."
        ]
        let report = Report(width: width, height: height, frameRate: Int(submissionRate), realTime: native,
                            encoderFPSHint: native ? encoderHint : nil,
                            keyframeDurationSeconds: 10, forcedIndices: forcedIndices, trials: trials,
                            limits: limits)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report))
        print()
    }

    private static func measure(bitrate: Int) throws -> Result {
        let encoder = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: bitrate,
                                                       frameRate: encoderHint, signalRec709: true, realTime: native,
                                                       keyframeIntervalSeconds: native ? 10 : nil)
        defer { VTCompressionSessionInvalidate(encoder) }
        if native {
            for (key, expected) in [(kVTCompressionPropertyKey_AverageBitRate, bitrate),
                                    (kVTCompressionPropertyKey_ExpectedFrameRate, encoderHint),
                                    (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 10),
                                    (kVTCompressionPropertyKey_RealTime, 1),
                                    (kVTCompressionPropertyKey_AllowFrameReordering, 0)] {
                var value: Unmanaged<CFTypeRef>?
                guard VTSessionCopyProperty(encoder, key: key, allocator: nil, valueOut: &value) == noErr,
                      let number = value?.takeRetainedValue() as? NSNumber, number.intValue == expected else {
                    throw RemoteError.invalid("Native encoder property readback mismatch.")
                }
            }
        }
        let entropyRequest = ProcessInfo.processInfo.environment["EIGHTREMOTE_H264_ENTROPY"] ?? "auto"
        if entropyComparison {
            var entropyValue: Unmanaged<CFTypeRef>?
            guard VTSessionCopyProperty(encoder, key: kVTCompressionPropertyKey_H264EntropyMode,
                                        allocator: nil, valueOut: &entropyValue) == noErr,
                  let actual = entropyValue?.takeRetainedValue(),
                  entropyRequest != "cavlc" || CFEqual(actual, kVTH264EntropyMode_CAVLC) else {
                throw RemoteError.invalid("Entropy property readback failed or CAVLC was not applied; compile with DEBUG entropy support.")
            }
        }
        let decoder = VideoDecoder(preferNV12: true) { _, _ in }
        var allError = LumaError()
        var textError = LumaError()
        var edgeError = LumaError()
        var edgeContrast = 0.0
        var referenceContrast = 0.0
        var entropyModes = Set<String>()
        var keyframeIndices: [Int] = []
        var keyframeBytes: [Double] = []
        var dependentBytes: [Double] = []
        var encodeTimes: [Double] = []
        var keyframeTimes: [Double] = []
        var drops = 0
        var recover = false
        var recoveries = 0

        for index in 0..<frameCount {
            let image = try makeImage(index: index)
            let force = recover || forcedIndices.contains(index)
            let callback = Callback()
            let start = DispatchTime.now().uptimeNanoseconds
            let submitted = VTCompressionSessionEncodeFrame(
                encoder, imageBuffer: image, presentationTimeStamp: CMTime(value: Int64(index + 1), timescale: submissionRate),
                duration: CMTime(value: 1, timescale: submissionRate),
                frameProperties: force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                infoFlagsOut: nil
            ) { status, flags, sample in
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                callback.finish(status: status, flags: flags, sample: sample, milliseconds: elapsed)
            }
            guard submitted == noErr else { throw RemoteError.invalid("Encoder submission error \(submitted).") }
            let (status, flags, sample, milliseconds) = try callback.take()
            guard status == noErr else { throw RemoteError.invalid("Encoder callback error \(status).") }
            if flags.contains(.frameDropped) {
                drops += 1
                recover = true
                continue
            }
            guard let sample else { throw RemoteError.invalid("Encoder callback returned no frame.") }
            let packet = try makePacket(sample)
            guard !force || packet.isKeyframe else {
                throw RemoteError.invalid("A forced keyframe was not emitted as sync.")
            }
            encodeTimes.append(milliseconds)
            if packet.isKeyframe {
                if entropyComparison {
                    let proof = HostVideoEncoder.entropyCodingProof(parameterSets: packet.parameterSets, avcc: packet.avcc)
                    guard let mode = proof.mode, entropyRequest != "cavlc" || mode == "cavlc" else {
                        throw RemoteError.invalid("Could not prove requested entropy from IDR PPS: \(proof.status).")
                    }
                    entropyModes.insert(mode)
                }
                keyframeIndices.append(index)
                keyframeBytes.append(Double(packet.avcc.count))
                keyframeTimes.append(milliseconds)
            } else {
                dependentBytes.append(Double(packet.avcc.count))
            }
            if recover { recoveries += 1; recover = false }
            let decoded = try decoder.decode(packet)
            try recordError(original: image, decoded: decoded, all: &allError, text: &textError, edge: &edgeError, contrast: &edgeContrast, referenceContrast: &referenceContrast)
        }

        guard !keyframeBytes.isEmpty, !dependentBytes.isEmpty else {
            throw RemoteError.invalid("The probe did not produce both keyframe and dependent samples.")
        }
        let bytes = keyframeBytes.reduce(0, +) + dependentBytes.reduce(0, +)
        return Result(entropyRequest: entropyRequest, observedKeyframeEntropyModes: entropyModes.sorted(), targetBitrate: bitrate, submittedFrames: frameCount, outputFrames: encodeTimes.count,
                      encoderDroppedFrames: drops, recoveredFrames: recoveries, keyframeIndices: keyframeIndices,
                      keyframeBytes: Distribution(keyframeBytes), dependentFrameBytes: Distribution(dependentBytes),
                      localEncodeCallbackMilliseconds: Distribution(encodeTimes),
                      keyframeEncodeCallbackMilliseconds: Distribution(keyframeTimes),
                      effectivePayloadMbps: bytes * 8 * Double(submissionRate) / Double(frameCount) / 1_000_000,
                      allLumaRMSE: allError.rmse, textLumaRMSE: textError.rmse,
                      allLumaPSNR: allError.psnr, textLumaPSNR: textError.psnr,
                      textEdgeLumaRMSE: edgeError.rmse,
                      textEdgeContrastRatio: referenceContrast == 0 ? nil : edgeContrast / referenceContrast)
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

    private static func recordError(original: CVPixelBuffer, decoded: CVPixelBuffer,
                                    all: inout LumaError, text: inout LumaError, edge: inout LumaError,
                                    contrast: inout Double, referenceContrast: inout Double) throws {
        guard CVPixelBufferGetPixelFormatType(decoded) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetWidth(decoded) == width, CVPixelBufferGetHeight(decoded) == height,
              CVPixelBufferLockBaseAddress(original, .readOnly) == kCVReturnSuccess else {
            throw RemoteError.invalid("Unexpected decoded format or unavailable synthetic reference.")
        }
        defer { CVPixelBufferUnlockBaseAddress(original, .readOnly) }
        guard CVPixelBufferLockBaseAddress(decoded, .readOnly) == kCVReturnSuccess else {
            throw RemoteError.invalid("Could not lock decoded luma.")
        }
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        guard let x = CVPixelBufferGetBaseAddressOfPlane(original, 0)?.assumingMemoryBound(to: UInt8.self),
              let y = CVPixelBufferGetBaseAddressOfPlane(decoded, 0)?.assumingMemoryBound(to: UInt8.self) else {
            throw RemoteError.invalid("NV12 luma unavailable.")
        }
        let originalStride = CVPixelBufferGetBytesPerRowOfPlane(original, 0)
        let decodedStride = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        for row in stride(from: 0, to: height, by: 2) {
            for column in stride(from: 0, to: width, by: 2) {
                all.record(x[row * originalStride + column], y[row * decodedStride + column])
            }
        }
        for row in 0..<textHeight {
            for column in 0..<width {
                text.record(x[row * originalStride + column], y[row * decodedStride + column])
                // Measure both horizontal and vertical reference glyph boundaries.
                for (dx, dy) in [(1, 0), (0, 1)] where column + dx < width && row + dy < textHeight {
                    let reference = Int(x[(row + dy) * originalStride + column + dx]) - Int(x[row * originalStride + column])
                    guard reference != 0 else { continue }
                    let reconstructed = Int(y[(row + dy) * decodedStride + column + dx]) - Int(y[row * decodedStride + column])
                    let error = Double(reference - reconstructed)
                    edge.squaredError += error * error
                    edge.count += 1
                    contrast += Double(reconstructed * (reference > 0 ? 1 : -1))
                    referenceContrast += Double(abs(reference))
                }
            }
        }
    }
}

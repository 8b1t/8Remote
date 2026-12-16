import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Compares hardware codecs on the same pre-generated SDR NV12 frames.
@main
struct CodecComparison {
    private enum Codec: String {
        case h264 = "H.264 High"
        case hevc = "HEVC Main"

        var type: CMVideoCodecType { self == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC }
        var profile: CFString {
            self == .h264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
        }

        func parameterSet(in format: CMVideoFormatDescription, index: Int,
                          bytes: UnsafeMutablePointer<UnsafePointer<UInt8>?>? = nil,
                          size: UnsafeMutablePointer<Int>? = nil, count: UnsafeMutablePointer<Int>? = nil,
                          headerLength: UnsafeMutablePointer<Int32>? = nil) -> OSStatus {
            switch self {
            case .h264:
                return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: bytes,
                    parameterSetSizeOut: size, parameterSetCountOut: count, nalUnitHeaderLengthOut: headerLength
                )
            case .hevc:
                return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: bytes,
                    parameterSetSizeOut: size, parameterSetCountOut: count, nalUnitHeaderLengthOut: headerLength
                )
            }
        }

        func rebuildFormat(from sets: [Data]) throws -> CMVideoFormatDescription {
            let storage = sets.map { $0 as NSData }
            let pointers = storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let lengths = storage.map(\.length)
            var result: CMFormatDescription?
            try withExtendedLifetime(storage) {
                let status: OSStatus
                switch self {
                case .h264:
                    status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                        parameterSetSizes: lengths, nalUnitHeaderLength: 4, formatDescriptionOut: &result
                    )
                case .hevc:
                    status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                        parameterSetSizes: lengths, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &result
                    )
                }
                try check(status, "Parameter set reconstruction")
            }
            guard let result, CMFormatDescriptionGetMediaSubType(result) == type else {
                throw ProbeFailure("Reconstructed format did not match the selected codec.")
            }
            let tags: [(CFString, CFString)] = [
                (kCMFormatDescriptionExtension_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
                (kCMFormatDescriptionExtension_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
                (kCMFormatDescriptionExtension_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            ]
            for (key, expected) in tags {
                guard (CMFormatDescriptionGetExtension(result, extensionKey: key) as? String) == (expected as String) else {
                    throw ProbeFailure("Reconstructed format did not signal Rec.709.")
                }
            }
            return result
        }
    }

    private struct Mode {
        let width: Int
        let height: Int
        let bitrate: Int
    }

    private struct RateHints {
        let expected: Int
        let maximum: Int?
        var realTime = true
        static let baseline = Self(expected: 60, maximum: nil)
    }

    private struct UnsupportedRateHint: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            "MaximumRealTimeFrameRate could not be set (OSStatus \(status)). This case was skipped."
        }
    }

    private struct ProbeFailure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Measurements {
        var encode: [Double] = []
        var decode: [Double] = []
        var bytes = 0
        var keyframes = 0
        var peakKeyframeBytes = 0
        var encodeDrops = 0
        var decodeDrops = 0
        var pacingLateness: [Double] = []
        var keyframeBytes: [Int] = []
        var dependentBytes: [Int] = []
        var keyframeEncode: [Double] = []
        var dependentEncode: [Double] = []
        var pacedElapsedSeconds: Double?

        func description(_ name: String, _ observations: [Double]) -> String {
            let sorted = observations.sorted()
            guard let max = sorted.last else { return "\(name): no outputs" }
            func percentile(_ fraction: Double) -> Double {
                sorted[Int(ceil(Double(sorted.count) * fraction)) - 1]
            }
            return String(format: "%@: n=%d p50=%.3fms p95=%.3fms max=%.3fms",
                          name, sorted.count, percentile(0.5), percentile(0.95), max)
        }

        func printResult(codec: Codec, mode: Mode, run: Int) {
            print("\(mode.width)x\(mode.height) 60 fps timestamps, \(mode.bitrate) bps target, \(codec.rawValue), run \(run)")
            print("  \(description("Encode callback", encode))")
            print("  \(description("Decode callback", decode))")
            print("  Measured payload bytes=\(bytes), keyframes=\(keyframes), largest keyframe bytes=\(peakKeyframeBytes), encode drops=\(encodeDrops), decode drops=\(decodeDrops)")
            if !keyframeBytes.isEmpty {
                for (name, sizes, times) in [("Sync", keyframeBytes, keyframeEncode),
                                            ("Dependent", dependentBytes, dependentEncode)] {
                    let ordered = sizes.sorted()
                    guard !ordered.isEmpty else { continue }
                    print("  \(name) payload n=\(ordered.count) bytes p50=\(ordered[(ordered.count - 1) / 2]) p95=\(ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1]) max=\(ordered.last!) total=\(ordered.reduce(0,+))")
                    print("  \(description(name + " encode", times))")
                }
            }
            if let pacedElapsedSeconds, !pacingLateness.isEmpty {
                let mean = pacingLateness.reduce(0, +) / Double(pacingLateness.count)
                print(String(format: "  Paced measurement elapsed=%.3fs, mean deadline lateness=%.3fms",
                             pacedElapsedSeconds, mean))
                print("  \(description("Deadline lateness", pacingLateness))")
            }
        }
    }

    private final class EncodeCallback: @unchecked Sendable {
        struct Output {
            let status: OSStatus
            let sample: CMSampleBuffer?
            let dropped: Bool
            let milliseconds: Double
        }

        private let lock = NSLock()
        private let completed = DispatchSemaphore(value: 0)
        private var output: Output?

        func finish(_ output: Output) {
            lock.withLock { self.output = output }
            completed.signal()
        }

        func wait() throws -> Output {
            guard completed.wait(timeout: .now() + 3) == .success,
                  let output = lock.withLock({ self.output }) else {
                throw ProbeFailure("Hardware encode callback timed out.")
            }
            return output
        }
    }

    private static let duration = CMTime(value: 1, timescale: 60)

    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments == ["--rate-hints"] || arguments == ["--rate-hints", "--paced"] {
                try runRateHints(paced: arguments.contains("--paced"))
                return
            }
            if arguments == ["--keyframe-bursts"] {
                try runKeyframeBursts()
                return
            }
            guard arguments.isEmpty else {
                throw ProbeFailure("Usage: compare-codecs [--rate-hints [--paced] | --keyframe-bursts]")
            }
            print("Synthetic matched 8-bit Rec.709 NV12. Hardware-only encode and decode, no frame reordering, 120 warm-up + 240 measured frames per run.")
            for mode in [Mode(width: 1662, height: 1080, bitrate: 12_000_000),
                         Mode(width: 3024, height: 1964, bitrate: 36_000_000)] {
                let ring = try (0..<12).map { try makeFrame(mode: mode, index: $0) }
                for (index, codec) in [Codec.h264, .hevc, .hevc, .h264].enumerated() {
                    let measured = try measure(codec: codec, mode: mode, ring: ring)
                    measured.printResult(codec: codec, mode: mode, run: index + 1)
                }
            }
            print("This compares the same material and target bitrates. Payload sizes alone do not establish equal visual quality, and callback timing does not measure live capture, transport, or presentation.")
        } catch {
            print(error.localizedDescription)
            exit(2)
        }
    }

    private static func runRateHints(paced: Bool) throws {
        let mode = Mode(width: 1662, height: 1080, bitrate: 12_000_000)
        let ring = try (0..<12).map { try makeFrame(mode: mode, index: $0) }
        let high = RateHints(expected: 120, maximum: 120)
        let configurations: [RateHints] = paced
            ? [.baseline, high, .init(expected: 60, maximum: nil, realTime: false),
               .init(expected: 120, maximum: 120, realTime: false), .baseline]
            : [.baseline, .init(expected: 60, maximum: 120), high, .baseline]
        print("H.264 High rate hints. Each run uses identical pre-generated Rec.709 NV12 frames with 60 fps timestamps, 120 warm-up + 240 measured frames.")
        print(paced ? "Submit at 60 Hz wall-clock pace without catch-up." : "Submit as soon as the prior frame finishes.")
        for (index, hints) in configurations.enumerated() {
            let maximum = hints.maximum.map(String.init) ?? "default"
            print("Rate hints run \(index + 1): realtime=\(hints.realTime), expected=\(hints.expected), maximum=\(maximum)")
            if !hints.realTime && hints.maximum != nil {
                print("  The SDK documents MaximumRealTimeFrameRate for real-time sessions only.")
            }
            do {
                let result = try measure(codec: .h264, mode: mode, ring: ring, rateHints: hints, paced: paced)
                result.printResult(codec: .h264, mode: mode, run: index + 1)
            } catch let error as UnsupportedRateHint {
                print("  \(error.localizedDescription)")
            } catch {
                guard !hints.realTime else { throw error }
                print("  Non-realtime run could not complete this one-frame pipeline: \(error.localizedDescription)")
            }
        }
        print("Callback timing excludes capture, transport, and presentation. Payload bytes do not establish equal visual quality.")
    }

    private static func verifyBurstProperties(_ encoder: VTCompressionSession) throws {
        let expected: [(CFString, Double)] = [
            (kVTCompressionPropertyKey_RealTime, 0),
            (kVTCompressionPropertyKey_AllowFrameReordering, 0),
            (kVTCompressionPropertyKey_ExpectedFrameRate, 60),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 10)
        ]
        for (key, value) in expected {
            var copied: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(encoder, key: key, allocator: nil, valueOut: &copied)
            let observed = copied?.takeRetainedValue()
            guard status == noErr, let numeric = observed as? NSNumber, numeric.doubleValue == value else {
                throw ProbeFailure("Keyframe burst property readback failed for \(key): OSStatus \(status), expected \(value), observed \(observed.map(String.init(describing:)) ?? "unavailable").")
            }
            print("  Observed \(key)=\(numeric)")
        }
    }

    private static func runKeyframeBursts() throws {
        let mode = Mode(width: 1662, height: 1080, bitrate: 12_000_000)
        let ring = try (0..<12).map { try makeFrame(mode: mode, index: $0) }
        print("Keyframe burst comparison: 1662x1080, 12Mbps target, 60Hz, hardware-only, realTime=false, no reordering.")
        print("Each ABBA run uses 120 warm-up plus 900 measured frames (15s nominal). Force sync at measured ordinals 60/240/420/600/780; max interval 10s.")
        for (index, codec) in [Codec.h264, .hevc, .hevc, .h264].enumerated() {
            let result = try measure(codec: codec, mode: mode, ring: ring,
                                     rateHints: .init(expected: 60, maximum: nil, realTime: false),
                                     paced: true, keyframeBursts: true)
            result.printResult(codec: codec, mode: mode, run: index + 1)
            print("  Outputs encoded=\(result.encode.count)/900 decoded=\(result.decode.count)/900, paced deadline misses >1ms=\(result.pacingLateness.filter { $0 > 1 }.count)")
        }
        print("Synthetic cyclic SDR source; decoded size/format and Rec.709 format are checked. No perceptual or text-quality metric; payload size does not establish equal quality. Callback times exclude live capture, transport and display.")
    }

    private static func makeFrame(mode: Mode, index: Int) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        try check(CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      attributes, &result), "Synthetic NV12 allocation")
        guard let frame = result else { throw ProbeFailure("Synthetic NV12 allocation had no output.") }
        CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(frame, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(frame, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try check(CVPixelBufferLockBaseAddress(frame, []), "Synthetic NV12 lock")
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(frame, plane) else {
                throw ProbeFailure("Synthetic NV12 plane has no storage.")
            }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
            let height = CVPixelBufferGetHeightOfPlane(frame, plane)
            for row in 0..<height {
                let bytes = base.advanced(by: row * stride)
                if plane == 0 {
                    memset(bytes, Int32(32 + (row + index * 5) % 160), stride)
                    let offset = (index * 53 + row / 2) % (mode.width / 2)
                    memset(bytes.advanced(by: offset), 220, mode.width / 3)
                } else {
                    memset(bytes, Int32(104 + (row / 20 + index) % 40), stride)
                }
            }
        }
        return frame
    }

    private static func makeEncoder(codec: Codec, mode: Mode,
                                    rateHints: RateHints?, keyframeIntervalSeconds: Int = 2) throws -> VTCompressionSession {
        let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var result: VTCompressionSession?
        try check(VTCompressionSessionCreate(
            allocator: nil, width: Int32(mode.width), height: Int32(mode.height), codecType: codec.type,
            encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &result
        ), "Hardware encoder creation")
        guard let session = result else { throw ProbeFailure("Hardware encoder creation had no session.") }
        do {
            let properties: [CFString: CFTypeRef] = [
                kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse,
                kVTCompressionPropertyKey_ProfileLevel: codec.profile,
                kVTCompressionPropertyKey_AverageBitRate: mode.bitrate as CFNumber,
                kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: keyframeIntervalSeconds as CFNumber,
                kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
                kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2
            ]
            let realTimeStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime,
                                                       value: rateHints?.realTime == false ? kCFBooleanFalse : kCFBooleanTrue)
            if rateHints != nil { print("  RealTime setter OSStatus=\(realTimeStatus)") }
            try check(realTimeStatus, "Encoder real-time mode")
            for (key, value) in properties {
                try check(VTSessionSetProperty(session, key: key, value: value), "Encoder property \(key)")
            }
            let expectedStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                                                       value: (rateHints?.expected ?? 60) as CFNumber)
            if rateHints != nil { print("  ExpectedFrameRate setter OSStatus=\(expectedStatus)") }
            try check(expectedStatus, "Encoder expected frame rate")
            if let maximum = rateHints?.maximum {
                let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaximumRealTimeFrameRate,
                                                  value: maximum as CFNumber)
                print("  MaximumRealTimeFrameRate setter OSStatus=\(status)")
                guard status == noErr else { throw UnsupportedRateHint(status: status) }
            }
            try check(VTCompressionSessionPrepareToEncodeFrames(session), "Hardware encoder preparation")
            return session
        } catch {
            VTCompressionSessionInvalidate(session)
            throw error
        }
    }

    private static func encode(_ frame: CVPixelBuffer, index: Int, forceKeyframe: Bool,
                               session: VTCompressionSession) throws -> EncodeCallback.Output {
        let completion = EncodeCallback()
        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let start = DispatchTime.now().uptimeNanoseconds
        let pts = CMTime(value: Int64(index + 1), timescale: duration.timescale)
        try check(VTCompressionSessionEncodeFrame(
            session, imageBuffer: frame, presentationTimeStamp: pts, duration: duration,
            frameProperties: properties, infoFlagsOut: nil
        ) { status, flags, sample in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            completion.finish(.init(status: status, sample: sample, dropped: flags.contains(.frameDropped),
                                    milliseconds: elapsed))
        }, "Encode submission")
        let output = try completion.wait()
        try check(output.status, "Encode callback")
        return output
    }

    private static func syncFrame(_ sample: CMSampleBuffer) throws -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first else {
            throw ProbeFailure("Encoded frame had no sync metadata.")
        }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    private static func parameterSets(codec: Codec, format: CMVideoFormatDescription) throws -> [Data] {
        var count = 0
        var header: Int32 = 0
        try check(codec.parameterSet(in: format, index: 0, count: &count, headerLength: &header), "Parameter set query")
        guard (2...4).contains(count), header == 4, codec == .h264 || count >= 3 else {
            throw ProbeFailure("Unsupported parameter set or NAL length configuration.")
        }
        let sets = try (0..<count).map { index in
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            try check(codec.parameterSet(in: format, index: index, bytes: &pointer, size: &size), "Parameter set read")
            guard let pointer, (1...65_535).contains(size) else {
                throw ProbeFailure("Invalid parameter set.")
            }
            return Data(bytes: pointer, count: size)
        }
        let expectedProfile: Bool
        switch codec {
        case .h264:
            // AVC SPS NAL header, followed by profile_idc (100 = High).
            expectedProfile = sets.contains { $0.count >= 2 && ($0[0] & 0x1f) == 7 && $0[1] == 100 }
        case .hevc:
            // HEVC SPS starts with a two-byte NAL header and one byte of SPS fields.
            // general_profile_idc is the low five bits of the following profile-tier-level byte.
            expectedProfile = sets.contains { $0.count >= 4 && (($0[0] >> 1) & 0x3f) == 33 && ($0[3] & 0x1f) == 1 }
        }
        guard expectedProfile else { throw ProbeFailure("Encoded parameter sets did not match the requested profile.") }
        return sets
    }

    private static func makeDecoder(format: CMVideoFormatDescription) throws -> VTDecompressionSession {
        var result: VTDecompressionSession?
        let specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary
        try check(VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: specification,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &result
        ), "Hardware decoder creation")
        guard let result else { throw ProbeFailure("Hardware decoder creation had no session.") }
        return result
    }

    private static func decode(_ sample: CMSampleBuffer, format: CMVideoFormatDescription,
                               mode: Mode, session: VTDecompressionSession) throws -> Double? {
        guard let data = sample.dataBuffer else { throw ProbeFailure("Encoded sample has no payload.") }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: sample.presentationTimeStamp,
                                        decodeTimeStamp: .invalid)
        var size = CMBlockBufferGetDataLength(data)
        var reconstructed: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: data, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &reconstructed
        ), "Decode sample reconstruction")
        guard let reconstructed else { throw ProbeFailure("Decode sample reconstruction had no output.") }

        // No asynchronous or temporal processing flags: VideoToolbox invokes the
        // output closure before this call returns, as in the native viewer.
        nonisolated(unsafe) var result: Result<Double?, Error>?
        var flags = VTDecodeInfoFlags()
        let start = DispatchTime.now().uptimeNanoseconds
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: reconstructed, flags: [], infoFlagsOut: &flags) {
            status, info, image, _, _ in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            result = Result {
                try check(status, "Decode callback")
                guard !info.contains(.frameDropped) else { return nil }
                guard let image, CVPixelBufferGetWidth(image) == mode.width,
                      CVPixelBufferGetHeight(image) == mode.height,
                      CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
                    throw ProbeFailure("Hardware decoder did not produce the expected NV12 output.")
                }
                return elapsed
            }
        }, "Decode submission")
        if flags.contains(.frameDropped) { return nil }
        guard let result else { throw ProbeFailure("No synchronous decode callback.") }
        return try result.get()
    }

    private static func measure(codec: Codec, mode: Mode, ring: [CVPixelBuffer],
                                rateHints: RateHints? = nil, paced: Bool = false,
                                keyframeBursts: Bool = false) throws -> Measurements {
        let encoder = try makeEncoder(codec: codec, mode: mode, rateHints: rateHints,
                                      keyframeIntervalSeconds: keyframeBursts ? 10 : 2)
        defer { VTCompressionSessionInvalidate(encoder) }
        if keyframeBursts { try verifyBurstProperties(encoder) }
        var currentFormat: CMVideoFormatDescription?
        var currentSets: [Data] = []
        var decoder: VTDecompressionSession?
        defer { if let decoder { VTDecompressionSessionInvalidate(decoder) } }
        var forceKeyframe = true
        var measured = Measurements()
        var nextSubmission = DispatchTime.now().uptimeNanoseconds
        var measuredStarted: UInt64?
        let nanosecondsPerFrame: UInt64 = 16_666_667
        for index in 0..<(keyframeBursts ? 1020 : 360) {
            let warm = index < 120
            let forceAtOrdinal = keyframeBursts && [60, 240, 420, 600, 780].contains(index - 120)
            let requestedSync = forceKeyframe || forceAtOrdinal
            if paced {
                var now = DispatchTime.now().uptimeNanoseconds
                while now < nextSubmission {
                    Thread.sleep(forTimeInterval: Double(nextSubmission - now) / 1_000_000_000)
                    now = DispatchTime.now().uptimeNanoseconds
                }
                if !warm {
                    if measuredStarted == nil { measuredStarted = now }
                    measured.pacingLateness.append(Double(now - nextSubmission) / 1_000_000)
                }
                nextSubmission = now + nanosecondsPerFrame
            }
            let encoded = try encode(ring[index % ring.count], index: index, forceKeyframe: requestedSync, session: encoder)
            guard !encoded.dropped else {
                if !warm { measured.encodeDrops += 1 }
                forceKeyframe = true
                continue
            }
            guard let sample = encoded.sample, let format = sample.formatDescription,
                  let data = sample.dataBuffer else { throw ProbeFailure("Hardware encoder callback had no frame.") }
            let keyframe = try syncFrame(sample)
            guard !requestedSync || keyframe else { throw ProbeFailure("Encoder did not produce a requested keyframe.") }
            let bytes = CMBlockBufferGetDataLength(data)
            if !warm {
                measured.encode.append(encoded.milliseconds)
                measured.bytes += bytes
                if keyframeBursts {
                    if keyframe {
                        measured.keyframeBytes.append(bytes)
                        measured.keyframeEncode.append(encoded.milliseconds)
                    } else {
                        measured.dependentBytes.append(bytes)
                        measured.dependentEncode.append(encoded.milliseconds)
                    }
                }
                if keyframe {
                    measured.keyframes += 1
                    measured.peakKeyframeBytes = max(bytes, measured.peakKeyframeBytes)
                }
            }
            if keyframe {
                let sets = try parameterSets(codec: codec, format: format)
                if currentSets != sets || decoder == nil {
                    let rebuilt = try codec.rebuildFormat(from: sets)
                    if let previous = decoder { VTDecompressionSessionInvalidate(previous) }
                    decoder = nil
                    decoder = try makeDecoder(format: rebuilt)
                    currentFormat = rebuilt
                    currentSets = sets
                }
            }
            guard let decoder, let currentFormat else { throw ProbeFailure("No decoder for encoded frame.") }
            if let elapsed = try decode(sample, format: currentFormat, mode: mode, session: decoder) {
                if !warm { measured.decode.append(elapsed) }
                forceKeyframe = false
            } else {
                if !warm { measured.decodeDrops += 1 }
                forceKeyframe = true
            }
        }
        if let measuredStarted {
            measured.pacedElapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - measuredStarted) / 1_000_000_000
        }
        guard !measured.encode.isEmpty, !measured.decode.isEmpty else {
            throw ProbeFailure("No measured hardware output.")
        }
        return measured
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw ProbeFailure("\(operation) failed, OSStatus \(status).") }
    }
}

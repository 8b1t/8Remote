import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import Metal

/// Synthetic hardware test. Does not capture the screen or post input events.
@main
struct HardwareProbe {
    static func main() {
        #if DEBUG
        if Array(CommandLine.arguments.dropFirst()) == ["--forced-sync-30"] {
            do {
                try testForcedSync(expectedInterval: 30, width: 1662, height: 1080, bitrate: 12_000_000)
                return
            } catch {
                fputs("Hardware probe failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        #endif
        if Array(CommandLine.arguments.dropFirst()) == ["--lower-latency-encoder"] {
            do {
                for realTime in [true, false] {
                    try testForcedSync(width: 1662, height: 1080, bitrate: 12_000_000, realTime: realTime)
                    try testForcedSync(expectedInterval: 30, width: 1662, height: 1080,
                                       bitrate: 12_000_000, realTime: realTime, explicitInterval: 30)
                }
                return
            } catch {
                fputs("Hardware probe failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        guard CommandLine.arguments.dropFirst().allSatisfy({ $0 == "--network" || $0 == "--profiles" }) else {
            fputs("Usage: hardware-probe [--network] [--profiles] | hardware-probe --lower-latency-encoder\n", stderr)
            exit(2)
        }
        let device = MTLCreateSystemDefaultDevice()
        print("Metal device: \(device == nil ? "unavailable" : "available")")
        let network = CommandLine.arguments.dropFirst().contains("--network")
        let status: Int32
        do {
            if CommandLine.arguments.contains("--profiles") { try testProfiles() }
            let packet = try encode()
            guard let colorRenderer = VideoRenderer(device), colorRenderer.supportsNV12 else {
                throw RemoteError.invalid("Could not initialize the native video Metal pipeline.")
            }
            try testColorConversion(colorRenderer)
            try testChromaSiting(colorRenderer)
            try decode(packet, renderer: colorRenderer, preferNV12: true)
            guard colorRenderer.snapshot().nv12Frames == 1 else {
                throw RemoteError.invalid("The SDR fixture did not use native NV12 hardware decode.")
            }
            print("PASS native NV12 hardware decode and two-plane Metal import")
            try decode(encode(tagColor: false), renderer: colorRenderer, preferNV12: true)
            guard colorRenderer.snapshot().nv12Frames == 0 else {
                throw RemoteError.invalid("Untagged color unexpectedly selected the native conversion path.")
            }
            print("PASS untagged H.264 color retains BGRA hardware conversion")
            if network {
                guard let renderer = VideoRenderer(device) else {
                    throw RemoteError.invalid("Could not initialize the Metal shader pipeline.")
                }
                try testRelay(packet, renderer: renderer)
                print("PASS synthetic hardware H.264 through authenticated loopback relay, hardware decode and Metal texture creation")
                print("PASS reverse fixture input accepted by the Rust guard")
            } else {
                try decode(VideoPacket.decode(packet.encode()))
                print("PASS synthetic hardware encode → wire packet → hardware decode")
            }
            if HostVideoEncoder.supportsHardwareHEVC && VideoDecoder.supportsHardwareHEVC {
                let hevcPacket = try encode(codec: .hevc)
                try decode(VideoPacket.decode(hevcPacket.encode()), renderer: colorRenderer, preferNV12: true)
                guard colorRenderer.snapshot().nv12Frames == 1 else {
                    throw RemoteError.invalid("The HEVC SDR fixture did not use native NV12 hardware decode.")
                }
                print("PASS hardware HEVC encode → wire packet → NV12 decode → Metal import")
                if CommandLine.arguments.contains("--profiles") {
                    try benchmarkCodecs()
                }
            }
            status = device == nil ? 2 : 0
        } catch {
            print(error.localizedDescription)
            status = 2
        }
        print("This synthetic check does not verify real screen capture, Metal presentation, or actual input injection.")
        exit(status)
    }

    private static let width = 1280
    private static let height = 720

    private static func encode(width: Int = 1280, height: Int = 720, frameRate: Int = 30,
                               bitrate: Int = 4_000_000, duration: CMTime? = nil, tagColor: Bool = true,
                               codec: VideoCodec = .h264) throws -> VideoPacket {
        let session = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: bitrate,
                                                      frameRate: frameRate, codec: codec, signalRec709: tagColor)
        defer { VTCompressionSessionInvalidate(session) }
        let image = try makeImage(width: width, height: height, tagColor: tagColor)
        let presentationTime = CMTime(value: 1, timescale: Int32(frameRate))
        let sample = try encodeSample(session, image: image, presentationTime: presentationTime,
                                      duration: duration ?? presentationTime, forceKeyframe: true)
        return try makePacket(sample, width: width, height: height, codec: codec)
    }

    private static func makeImage(width: Int, height: Int, tagColor: Bool, luma: UInt8 = 96) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let created = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &image)
        guard created == kCVReturnSuccess, let image else { throw RemoteError.invalid("Pixel buffer unavailable.") }
        if tagColor {
            CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        guard CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
            throw RemoteError.invalid("Could not fill the synthetic pixel buffer.")
        }
        for plane in 0..<CVPixelBufferGetPlaneCount(image) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) {
                memset(base, plane == 0 ? Int32(luma) : 128,
                       CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }

    private static func encodeSample(_ session: VTCompressionSession, image: CVPixelBuffer,
                                     presentationTime: CMTime, duration: CMTime,
                                     forceKeyframe: Bool) throws -> CMSampleBuffer {
        let callback = CallbackResult<CMSampleBuffer>()
        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let encoded = VTCompressionSessionEncodeFrame(session, imageBuffer: image,
            presentationTimeStamp: presentationTime, duration: duration,
            frameProperties: properties, infoFlagsOut: nil) { status, flags, sample in
                callback.resolve(Result {
                    guard status == noErr, !flags.contains(.frameDropped), let sample else {
                        throw RemoteError.invalid("Encoder callback failed, OSStatus \(status).")
                    }
                    return sample
                })
            }
        guard encoded == noErr else {
            throw RemoteError.invalid("Encode submission failed, OSStatus \(encoded).")
        }
        // The production pipeline does not flush the encoder between frames.
        return try callback.wait(for: "hardware encoder callback")
    }

    private static func isSync(_ sample: CMSampleBuffer) throws -> Bool {
        guard let isKeyframe = HostVideoEncoder.keyframeFlag(for: sample) else {
            throw RemoteError.invalid("Encoded frame has malformed sync metadata.")
        }
        return isKeyframe
    }

    private static func makePacket(_ sample: CMSampleBuffer, width: Int, height: Int, codec: VideoCodec = .h264) throws -> VideoPacket {
        let timestamp = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000, method: .roundTowardZero)
        guard try isSync(sample), let format = sample.formatDescription, let block = sample.dataBuffer,
              timestamp.isNumeric, timestamp.value >= 0 else {
            throw RemoteError.invalid("Expected an encoded sync frame with format, payload, and timestamp.")
        }
        var count = 0
        let status: OSStatus = codec == .hevc
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil)
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil)
        guard status == noErr else { throw RemoteError.invalid("No parameter sets") }
        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var length = 0
            let status: OSStatus = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &length, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &length, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil)
            guard status == noErr, let pointer else { throw RemoteError.invalid("Parameter set missing") }
            sets.append(Data(bytes: pointer, count: length))
        }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= VideoPacket.maximumBytes else {
            throw RemoteError.invalid("Invalid synthetic encoded sample size.")
        }
        var avcc = Data(count: length)
        let copied = avcc.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard copied == noErr else { throw RemoteError.invalid("Could not copy encoded sample") }
        return VideoPacket(timestampUs: UInt64(timestamp.value), width: UInt16(width), height: UInt16(height),
                           isKeyframe: true, parameterSets: sets, avcc: avcc, codec: codec)
    }

    private static func benchmarkCodecs() throws {
        let cases: [(label: String, width: Int, height: Int, bitrate: Int)] = [
            ("Native 3024x1964", 3024, 1964, 48_000_000),
            ("iPad 1:1 2360x1532", 2360, 1532, 32_000_000),
        ]
        for entry in cases {
            var images: [CVPixelBuffer] = []
            for frame in 0..<15 {
                images.append(try makeImage(width: entry.width, height: entry.height, tagColor: true, luma: UInt8(80 + frame * 3)))
            }
            for codec in [VideoCodec.h264, .hevc] {
                let session = try HostVideoEncoder.makeEncoder(
                    width: entry.width, height: entry.height, bitrate: entry.bitrate, frameRate: 120,
                    codec: codec, signalRec709: true, realTime: false)
                defer { VTCompressionSessionInvalidate(session) }
                var encodeMs: [Double] = []
                var dependentBytes: [Int] = []
                for (index, image) in images.enumerated() {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    let sample = try encodeSample(session, image: image,
                        presentationTime: CMTime(value: Int64(index + 1), timescale: 120),
                        duration: CMTime(value: 1, timescale: 120), forceKeyframe: index == 0)
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    let bytes = sample.dataBuffer.map(CMBlockBufferGetDataLength) ?? 0
                    if index > 0 {
                        encodeMs.append(Double(t1 - t0) / 1_000_000)
                        dependentBytes.append(bytes)
                    }
                }
                encodeMs.sort()
                dependentBytes.sort()
                let medianMs = encodeMs[encodeMs.count / 2]
                let medianBytes = dependentBytes[dependentBytes.count / 2]
                print("BENCH \(entry.label) \(codec.label): encodeMedian=\(String(format: "%.2f", medianMs)) ms depMedian=\(medianBytes) B")
            }
        }
    }

    private static func testForcedSync(expectedInterval: Int = HostVideoEncoder.backstopKeyFrameIntervalSeconds,
                                       width: Int = HardwareProbe.width,
                                       height: Int = HardwareProbe.height, bitrate: Int = 6_000_000,
                                       realTime: Bool? = nil, explicitInterval: Int? = nil) throws {
        let session = try HostVideoEncoder.makeEncoder(
            width: width, height: height, bitrate: bitrate, frameRate: 60, signalRec709: true,
            realTime: realTime ?? HostVideoEncoder.effectiveRealTime(preferredRealTime: true),
            keyframeIntervalSeconds: explicitInterval)
        defer { VTCompressionSessionInvalidate(session) }
        if let realTime {
            for (property, expected) in [(kVTCompressionPropertyKey_RealTime, realTime),
                                         (kVTCompressionPropertyKey_AllowFrameReordering, false)] {
                var effective: Unmanaged<CFTypeRef>?
                let status = VTSessionCopyProperty(session, key: property, allocator: nil, valueOut: &effective)
                guard status == noErr,
                      (effective?.takeRetainedValue() as? NSNumber)?.boolValue == expected else {
                    throw RemoteError.invalid("Could not verify \(property) = \(expected) (OSStatus \(status)).")
                }
            }
        }
        let key = kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration
        var effective: Unmanaged<CFTypeRef>?
        let read = VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &effective)
        guard read == noErr, (effective?.takeRetainedValue() as? NSNumber)?.intValue == expectedInterval else {
            throw RemoteError.invalid("Could not verify the \(expectedInterval)-second GOP (OSStatus \(read)).")
        }
        // The standard-rate-control quantizer floor must be accepted by this Mac's encoder.
        guard HostVideoEncoder.appliedMinimumFrameQP(session) == HostVideoEncoder.minimumFrameQP,
              HostVideoEncoder.minimumFrameQP == 12 else {
            throw RemoteError.invalid("Could not verify the encoder's minimum frame quantizer.")
        }
        if expectedInterval == HostVideoEncoder.backstopKeyFrameIntervalSeconds {
            var frames: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                                               allocator: nil, valueOut: &frames)
            let expectedFrames = HostVideoEncoder.backstopKeyFrameCount(frameRate: 60)
            guard status == noErr, (frames?.takeRetainedValue() as? NSNumber)?.intValue == expectedFrames else {
                throw RemoteError.invalid("Could not verify the \(expectedFrames)-frame GOP backstop (OSStatus \(status)).")
            }
        }

        let duration = CMTime(value: 1, timescale: 60)
        func frame(_ index: Int, force: Bool) throws -> CMSampleBuffer {
            let image = try makeImage(width: width, height: height, tagColor: true, luma: UInt8(95 + index))
            return try encodeSample(session, image: image, presentationTime: CMTime(value: Int64(index), timescale: 60),
                                    duration: duration, forceKeyframe: force)
        }
        let initial = try frame(1, force: true)
        let dependent = try frame(2, force: false)
        guard try isSync(initial), try !isSync(dependent) else {
            throw RemoteError.invalid("Expected a startup sync frame followed by an unforced dependent frame.")
        }
        if realTime != nil {
            let startupPacket = try makePacket(initial, width: width, height: height)
            try decode(VideoPacket.decode(startupPacket.encode()), preferNV12: true)
        }
        let forced = try frame(3, force: true)
        guard let format = forced.formatDescription, let data = forced.dataBuffer else {
            throw RemoteError.invalid("Forced IDR had no format or encoded data.")
        }
        var timing = CMSampleTimingInfo(duration: forced.duration,
                                        presentationTimeStamp: forced.presentationTimeStamp,
                                        decodeTimeStamp: forced.decodeTimeStamp)
        var size = CMBlockBufferGetDataLength(data)
        var unmarked: CMSampleBuffer?
        let cloneStatus = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &unmarked)
        guard cloneStatus == noErr, let unmarked,
              CMSampleBufferGetSampleAttachmentsArray(unmarked, createIfNecessary: false) == nil,
              try isSync(unmarked) else {
            throw RemoteError.invalid("The encoded IDR without sample attachments must be treated as sync.")
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(unmarked, createIfNecessary: true),
              try isSync(unmarked) else {
            throw RemoteError.invalid("An empty attachment dictionary must be treated as sync.")
        }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let notSync = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        for (value, expected) in [(kCFBooleanTrue, false), (kCFBooleanFalse, true)] {
            CFDictionarySetValue(dictionary, notSync, Unmanaged.passUnretained(value!).toOpaque())
            guard try isSync(unmarked) == expected else {
                throw RemoteError.invalid("Explicit NotSync did not override the default sync state.")
            }
        }
        let malformed = NSNumber(value: 1)
        CFDictionarySetValue(dictionary, notSync, Unmanaged.passUnretained(malformed).toOpaque())
        guard HostVideoEncoder.keyframeFlag(for: unmarked) == nil else {
            throw RemoteError.invalid("Non-Boolean NotSync must be rejected.")
        }
        let source = try makePacket(forced, width: width, height: height)
        let packet = try VideoPacket.decode(source.encode())
        let parameterTypes = Set(packet.parameterSets.compactMap { $0.first.map { $0 & 0x1f } })
        guard packet.isKeyframe, parameterTypes.isSuperset(of: [7, 8]) else {
            throw RemoteError.invalid("Forced noninitial sync frame did not carry an SPS and PPS.")
        }
        var reader = ByteReader(data: packet.avcc)
        var containsIDR = false
        while reader.remaining > 0 {
            let length: UInt32 = try reader.integer()
            let nal = try reader.bytes(Int(length))
            if let header = nal.first, header & 0x1f == 5 { containsIDR = true }
        }
        guard containsIDR else { throw RemoteError.invalid("Forced noninitial frame did not contain an IDR.") }
        // Start a fresh decoder at the noninitial IDR, without feeding it either earlier frame.
        try decode(packet, preferNV12: true)
        if let realTime {
            print("PASS RealTime=\(realTime), frame reordering disabled")
        }
        print("PASS \(expectedInterval)-second GOP forces a noninitial hardware IDR with SPS/PPS and fresh decode")
    }

    private static func testProfiles() throws {
        // Pure quantization only: never construct HostInput or post CGEvents.
        var scroll = ScrollQuantizer()
        var horizontal = 0
        var vertical = 0
        for _ in 0..<100 {
            let pixels = scroll.quantize(dx: 0.125, dy: -0.375)
            horizontal += Int(pixels.horizontal)
            vertical += Int(pixels.vertical)
        }
        guard abs(Double(horizontal) - 12.5) <= 0.5,
              abs(Double(vertical) + 37.5) <= 0.5 else {
            throw RemoteError.invalid("Fractional scroll displacement was lost.")
        }
        for _ in 0..<100 {
            let pixels = scroll.quantize(dx: -0.125, dy: 0.375)
            horizontal += Int(pixels.horizontal)
            vertical += Int(pixels.vertical)
        }
        guard horizontal == 0, vertical == 0 else {
            throw RemoteError.invalid("Reversing scroll displacement introduced drift.")
        }
        _ = scroll.quantize(dx: 0.375, dy: -0.375)
        scroll = ScrollQuantizer()
        let resetPixels = scroll.quantize(dx: 0.25, dy: -0.25)
        guard resetPixels.horizontal == 0, resetPixels.vertical == 0 else {
            throw RemoteError.invalid("Scroll carry survived a reset.")
        }
        for step in 0..<10_000 {
            let sign = step.isMultiple(of: 2) ? 1.0 : -1.0
            let pixels = scroll.quantize(dx: 1000 * sign, dy: -1000 * sign)
            guard abs(Int(pixels.horizontal)) <= 1001, abs(Int(pixels.vertical)) <= 1001 else {
                throw RemoteError.invalid("Scroll carry escaped its bounded range.")
            }
        }
        print("PASS fractional scroll conservation, reversal, reset and bounds without input injection")
        let earlier = VideoRenderer.Statistics(width: 1920, height: 1080, frames: 10, presentedFrames: 8, encodedBytes: 100)
        let active = VideoRenderer.Statistics(width: 1920, height: 1080, frames: 130, presentedFrames: 108, encodedBytes: 4_000_100)
        let rates = active.rates(since: earlier, elapsed: 2)
        guard rates.decodedFPS == 60, rates.displayedFPS == 50, rates.videoMbps == 16,
              active.rates(since: active, elapsed: 1) == VideoRenderer.Rates(),
              active.rates(since: earlier, elapsed: 0.5) == VideoRenderer.Rates(),
              earlier.rates(since: active, elapsed: 1) == VideoRenderer.Rates(),
              active.rates(since: earlier, elapsed: .nan) == VideoRenderer.Rates() else {
            throw RemoteError.invalid("Video rates failed active, idle, short or reset sampling.")
        }
        print("PASS local video rate sampling and idle/reset behavior")
        let timedStart = VideoRenderer.Statistics(timedDecodeCount: 10, totalDecodeNanoseconds: 20_000_000)
        let timedEnd = VideoRenderer.Statistics(timedDecodeCount: 14, totalDecodeNanoseconds: 34_000_000)
        guard timedEnd.rates(since: timedStart, elapsed: 1).meanDecodeMs == 3.5,
              timedEnd.rates(since: timedEnd, elapsed: 1).meanDecodeMs == 0,
              timedStart.rates(since: timedEnd, elapsed: 1) == VideoRenderer.Rates() else {
            throw RemoteError.invalid("Decode timing samples mixed intervals or reset generations.")
        }
        if let renderer = VideoRenderer() {
            let generation = UUID()
            renderer.reset(to: generation)
            renderer.recordDecodeDuration(startedAt: 0, completedAt: 2_000_000, generation: generation)
            renderer.recordDecodeDuration(startedAt: 0, completedAt: 99_000_000, generation: UUID())
            guard renderer.snapshot().timedDecodeCount == 1,
                  renderer.snapshot().totalDecodeNanoseconds == 2_000_000 else {
                throw RemoteError.invalid("Stale decode timing reached a newer renderer generation.")
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1" {
                renderer.recordDecodeDuration(startedAt: 25_000_000, completedAt: 27_000_000, generation: generation)
                let first = renderer.snapshot(resetWindowMaximums: true)
                renderer.recordDecodeDuration(startedAt: 51_000_000, completedAt: 53_000_000, generation: generation)
                let second = renderer.snapshot()
                guard first.decodedCompletionGaps == 0, first.maximumDecodedCompletionGapNanoseconds == 25_000_000,
                      second.decodedCompletionGaps == 1, second.maximumDecodedCompletionGapNanoseconds == 26_000_000 else {
                    throw RemoteError.invalid("Decode completion cadence lost its sample-boundary interval.")
                }
                let fresh = UUID()
                renderer.reset(to: fresh)
                renderer.recordDecodeDuration(startedAt: 100_000_000, completedAt: 102_000_000, generation: fresh)
                guard renderer.snapshot().decodedCompletionGaps == 0,
                      renderer.snapshot().maximumDecodedCompletionGapNanoseconds == 0 else {
                    throw RemoteError.invalid("Decode completion cadence survived renderer reset.")
                }
                print("PASS decode completion cadence threshold, sample boundary and generation reset")
            }
            #endif
            renderer.reset(to: UUID())
            guard renderer.snapshot().timedDecodeCount == 0 else {
                throw RemoteError.invalid("Decode timings survived renderer reset.")
            }
        }
        print("PASS decode timing means and generation isolation")
        let presentationStart = VideoRenderer.Statistics(timedPresentationCount: 10,
            totalPresentationSeconds: 0.100, presentationGaps: 2)
        let presentationEnd = VideoRenderer.Statistics(timedPresentationCount: 12,
            totalPresentationSeconds: 0.150, maximumPresentationSeconds: 0.030, presentationGaps: 3)
        let presentationRates = presentationEnd.rates(since: presentationStart, elapsed: 1)
        guard abs(presentationRates.meanPresentationMs - 25) < 0.0001,
              presentationRates.maximumPresentationMs == 30,
              presentationRates.presentationGaps == 1,
              presentationEnd.rates(since: presentationEnd, elapsed: 1) == VideoRenderer.Rates(),
              presentationStart.rates(since: presentationEnd, elapsed: 1) == VideoRenderer.Rates() else {
            throw RemoteError.invalid("Presentation timing mixed idle intervals or reset generations.")
        }
        print("PASS local presentation timing and gap interval sampling (no actual drawable presentation)")
        let retina = HostVideoGeometry.outputSize(sourceWidth: 3024, sourceHeight: 1964, maxWidth: 2560, maxHeight: 1440)
        guard retina?.width == 2216, retina?.height == 1440 else {
            throw RemoteError.invalid("Retina capture did not preserve native pixel detail within the preset.")
        }
        let native = HostVideoGeometry.outputSize(sourceWidth: 3024, sourceHeight: 1964, maxWidth: 3840, maxHeight: 2160)
        guard native?.width == 3024, native?.height == 1964,
              HostVideoGeometry.outputSize(sourceWidth: .nan, sourceHeight: 100, maxWidth: 100, maxHeight: 100) == nil,
              HostVideoGeometry.outputSize(sourceWidth: 0, sourceHeight: 100, maxWidth: 100, maxHeight: 100) == nil else {
            throw RemoteError.invalid("Capture geometry upscaled or accepted invalid dimensions.")
        }
        print("PASS Retina pixel sizing and no-upscale bounds")
        let sampleDuration = CMTime(value: 1, timescale: 120)
        guard HostFrameRate.fps60.captureInterval == CMTime(value: 1, timescale: 61),
              HostFrameRate.fps60.encodeDuration(sampleDuration: .invalid) == CMTime(value: 1, timescale: 60),
              HostFrameRate.fps120.captureInterval == CMTime(value: 1, timescale: 124),
              HostFrameRate.fps144.captureInterval == CMTime(value: 1, timescale: 144),
              HostFrameRate.fps144.encodeDuration(sampleDuration: sampleDuration) == sampleDuration,
              HostFrameRate.fps144.bitrate(base: 24_000_000) == 48_000_000,
              HostFrameRate.allCases.map(\.rawValue) == [60, 120, 144],
              HostFrameRate.fromPreferences(30, custom: 0) == .fps60,
              HostFrameRate.fromPreferences(-1, custom: 0) == .fps120,
              HostFrameRate.fromPreferences(240, custom: 0) == .fps144,
              HostFrameRate.fromPreferences(-2, custom: 90) == .fps60,
              HostFrameRate.fromPreferences(-2, custom: 132) == .fps120,
              HostFrameRate.fromPreferences(-2, custom: 133) == .fps144,
              HostFrameRate.fromPreferences(-2, custom: 0) == .fps120,
              HostFrameRate.fromPreferences(0, custom: 0) == .fps120,
              HostFrameRate.fromPreferences(60, custom: 0) == .fps60 else {
            throw RemoteError.invalid("Frame-rate presets, timing or preference migration are invalid.")
        }
        print("PASS 60/120/144 timing, bounded bitrate and legacy preference migration")
        for (width, height, baseBitrate) in [(1920, 1080, 8_000_000), (2560, 1440, 12_000_000), (3024, 1964, 24_000_000), (3840, 2160, 24_000_000)] {
            for rate in HostFrameRate.allCases {
                let bitrate = rate.bitrate(base: baseBitrate)
                let packet = try encode(width: width, height: height, frameRate: rate.encoderHint, bitrate: bitrate,
                                        duration: rate.encodeDuration(sampleDuration: .invalid))
                guard let sps = packet.parameterSets.first, sps.count > 1, sps[1] == 100 else {
                    throw RemoteError.invalid("The encoder did not emit H.264 High profile.")
                }
                try decode(VideoPacket.decode(packet.encode()))
                print("PASS hardware H.264 High \(width)×\(height), configured \(rate.label) / \(bitrate / 1_000_000) Mbps")
            }
        }
        guard HostVideoEncoder.maximumKeyFrameIntervalSeconds(for: 30) == 2,
              HostVideoEncoder.maximumKeyFrameIntervalSeconds(for: 60) == 240,
              HostVideoEncoder.maximumKeyFrameIntervalSeconds(for: 120) == 240,
              HostVideoEncoder.maximumKeyFrameIntervalSeconds(for: 144) == 240,
              HostVideoEncoder.backstopKeyFrameCount(frameRate: 60) == 14_400,
              HostVideoEncoder.backstopKeyFrameCount(frameRate: 144) == 34_560 else {
            throw RemoteError.invalid("The production keyframe durations changed.")
        }
        try testForcedSync()
        print("Profile checks use short synthetic runs, not measured sustained frame rates.")
    }

    private static func testColorConversion(_ renderer: VideoRenderer) throws {
        // Fixed 8-bit reference color-bar codes, independent of the shader's coefficients.
        // Sample inside each uniform patch to exclude 4:2:0 edge/chroma-siting effects.
        let matrices: [(CFString, [[UInt8]], [[UInt8]])] = [
            (kCVImageBufferYCbCrMatrix_ITU_R_601_4,
             [[81,90,240], [145,54,34], [41,240,110]],
             [[76,85,255], [150,44,21], [29,255,107]]),
            (kCVImageBufferYCbCrMatrix_ITU_R_709_2,
             [[63,102,240], [173,42,26], [32,240,118]],
             [[54,99,255], [182,30,12], [18,255,116]]),
            (kCVImageBufferYCbCrMatrix_ITU_R_2020,
             [[74,97,240], [164,47,25], [29,240,119]],
             [[67,92,255], [173,36,11], [15,255,118]])
        ]
        let expected: [[UInt8]] = [[0,0,0,255], [255,255,255,255], [0,0,255,255],
                                   [0,255,0,255], [255,0,0,255], [128,128,128,255]]
        let width = 48, height = 10
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let target = renderer.device.makeTexture(descriptor: descriptor) else {
            throw RemoteError.invalid("Could not allocate the color readback texture.")
        }
        for (matrix, videoColors, fullColors) in matrices {
            for fullRange in [false, true] {
                let colors: [[UInt8]] = [[fullRange ? 0 : 16,128,128], [fullRange ? 255 : 235,128,128]]
                    + (fullRange ? fullColors : videoColors) + [[fullRange ? 128 : 126,128,128]]
                var pixels: CVPixelBuffer?
                let format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                       : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                guard CVPixelBufferCreate(nil, width, height, format,
                    [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
                        as CFDictionary, &pixels) == kCVReturnSuccess, let pixels,
                    CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else {
                    throw RemoteError.invalid("Could not allocate the color patch buffer.")
                }
                CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
                for plane in 0..<2 {
                    guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane) else {
                        CVPixelBufferUnlockBaseAddress(pixels, [])
                        throw RemoteError.invalid("The color patch plane is unavailable.")
                    }
                    let bytes = base.assumingMemoryBound(to: UInt8.self)
                    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
                    memset(base, 0, stride * CVPixelBufferGetHeightOfPlane(pixels, plane))
                    for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                        for x in 0..<width {
                            bytes[y * stride + x] = colors[x / 8][plane == 0 ? 0 : 1 + x % 2]
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(pixels, [])
                try renderer.renderFrameForTesting(pixels, to: target)
                var output = [UInt8](repeating: 0, count: width * height * 4)
                output.withUnsafeMutableBytes {
                    target.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                }
                for patch in 0..<6 {
                    let offset = (5 * width + patch * 8 + 4) * 4
                    for channel in 0..<4 where abs(Int(output[offset + channel]) - Int(expected[patch][channel])) > 2 {
                        throw RemoteError.invalid("GPU color conversion mismatch: matrix \(matrix), full \(fullRange), patch \(patch), channel \(channel), value \(output[offset + channel]).")
                    }
                }
            }
        }
        print("PASS real Metal NV12 color readback: 601/709/2020 SDR coefficients, full/video range, black/white/R/G/B/gray within 2 codes")
    }

    private static func testChromaSiting(_ renderer: VideoRenderer) throws {
        // Blue-channel reference values for a neutral-Y Rec.709 Cb step 96→160.
        // At 1:1 scale these distinguish half-pixel chroma phase from color-matrix errors.
        let center = [60,94,162,196], leading = [60,128,196,196], trailing = [60,60,128,196]
        let sites: [(CFString, [Int], [Int])] = [
            (kCVImageBufferChromaLocation_Center, center, center),
            (kCVImageBufferChromaLocation_Left, leading, center),
            (kCVImageBufferChromaLocation_TopLeft, leading, leading),
            (kCVImageBufferChromaLocation_Top, center, leading),
            (kCVImageBufferChromaLocation_BottomLeft, leading, trailing),
            (kCVImageBufferChromaLocation_Bottom, center, trailing)
        ]
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 4, height: 4, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let target = renderer.device.makeTexture(descriptor: descriptor) else {
            throw RemoteError.invalid("Could not allocate the chroma readback texture.")
        }
        for (site, horizontal, vertical) in sites {
            for alongX in [true, false] {
                var buffer: CVPixelBuffer?
                guard CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
                        as CFDictionary, &buffer) == kCVReturnSuccess, let buffer,
                    CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                    throw RemoteError.invalid("Could not allocate the chroma edge fixture.")
                }
                CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, site, .shouldPropagate)
                guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                      let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    throw RemoteError.invalid("Missing chroma fixture planes.")
                }
                memset(yBase, 126, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * 4)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
                let chroma = cBase.assumingMemoryBound(to: UInt8.self)
                for y in 0..<2 {
                    for x in 0..<2 {
                        chroma[y * stride + 2 * x] = (alongX ? x : y) == 0 ? 96 : 160
                        chroma[y * stride + 2 * x + 1] = 128
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                try renderer.renderFrameForTesting(buffer, to: target)
                var output = [UInt8](repeating: 0, count: 64)
                output.withUnsafeMutableBytes {
                    target.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
                }
                for index in 0..<4 {
                    let offset = (alongX ? 4 + index : index * 4 + 1) * 4
                    let expected = (alongX ? horizontal : vertical)[index]
                    guard abs(Int(output[offset]) - expected) <= 2,
                          abs(Int(output[offset + 2]) - 128) <= 2, output[offset + 3] == 255 else {
                        throw RemoteError.invalid("GPU chroma phase mismatch: \(site), horizontal \(alongX), pixel \(index), blue \(output[offset]).")
                    }
                }
            }
        }
        print("PASS real Metal horizontal/vertical chroma-edge readback for six progressive positions")
    }

    private static func decode(_ packet: VideoPacket, renderer: VideoRenderer? = nil, preferNV12: Bool = false) throws {
        let generation = UUID()
        renderer?.reset(to: generation)
        let decoder = VideoDecoder(preferNV12: preferNV12) { frame, _ in
            guard CVPixelBufferGetWidth(frame) == Int(packet.width), CVPixelBufferGetHeight(frame) == Int(packet.height) else {
                throw RemoteError.invalid("Unexpected decoded dimensions.")
            }
            try renderer?.submit(frame, generation: generation)
        }
        try decoder.decode(packet)
        if let stats = renderer?.snapshot() {
            guard stats.frames == 1, stats.width == Int(packet.width), stats.height == Int(packet.height) else {
                throw RemoteError.invalid("Metal did not accept the decoded frame dimensions.")
            }
        }
    }

    private static func testRelay(_ packet: VideoPacket, renderer: VideoRenderer) throws {
        let fixture = try RelayFixture()
        let secret = Data(repeating: 42, count: 32)
        let host = fixture.channel(role: .host, secret: secret)
        let viewer = fixture.channel(role: .viewer, secret: secret)
        let inputGuard = HostInputGuard()
        let input = Data(#"{"v":1,"seq":1,"kind":"move","x":0.25,"y":0.75}"#.utf8)
        let registration = CallbackResult<Void>()
        let hostReady = CallbackResult<Void>()
        let viewerReady = CallbackResult<Void>()
        let videoReceived = CallbackResult<Data>()
        let inputReceived = CallbackResult<Data>()
        let hostClosed = CallbackResult<Void>()
        let viewerClosed = CallbackResult<Void>()

        host.onRelayReady = { registration.resolve(.success(())) }
        host.onReady = { hostReady.resolve(.success(())) }
        viewer.onReady = { viewerReady.resolve(.success(())) }
        host.onMessage = { if case .input(let bytes) = $0 { inputReceived.resolve(.success(bytes)) } }
        viewer.onMessage = { if case .video(let bytes) = $0 { videoReceived.resolve(.success(bytes)) } }
        host.onClose = { reason in
            let error = RemoteError.invalid(reason)
            registration.resolve(.failure(error))
            hostReady.resolve(.failure(error))
            inputReceived.resolve(.failure(error))
            hostClosed.resolve(reason == "Peer disconnected." ? .success(()) : .failure(error))
        }
        viewer.onClose = { reason in
            let error = RemoteError.invalid(reason)
            viewerReady.resolve(.failure(error))
            videoReceived.resolve(.failure(error))
            viewerClosed.resolve(.success(()))
        }
        defer {
            host.close()
            viewer.close()
            inputGuard.end()
            withExtendedLifetime(fixture) {}
        }
        host.start()
        try registration.wait(for: "relay registration")
        viewer.start()
        try viewerReady.wait(for: "authenticated viewer")
        try hostReady.wait(for: "authenticated host")
        guard inputGuard.begin() != 0 else {
            throw RemoteError.invalid("Could not initialize the host input guard.")
        }
        let encoded = try packet.encode()
        try send(.video(encoded), over: host)
        let received = try videoReceived.wait(for: "relayed video")
        guard received == encoded else { throw RemoteError.invalid("Relayed video bytes differed.") }
        try decode(VideoPacket.decode(received), renderer: renderer)
        try send(.input(input), over: viewer)
        let receivedInput = try inputReceived.wait(for: "relayed input")
        guard receivedInput == input, inputGuard.validateJSON(receivedInput) else {
            throw RemoteError.invalid("Rust host input guard rejected the relayed fixture.")
        }

        viewer.send(.disconnect)
        try hostClosed.wait(for: "host disconnect")
        try viewerClosed.wait(for: "viewer relay EOF")
    }

    private static func send(_ message: ChannelMessage, over channel: SecureChannel) throws {
        let sent = CallbackResult<Void>()
        channel.send(message) { success in
            sent.resolve(success ? .success(()) : .failure(RemoteError.invalid("Secure channel send failed.")))
        }
        try sent.wait(for: "secure channel send")
    }

    private final class CallbackResult<Value> {
        private let lock = NSLock()
        private let completed = DispatchSemaphore(value: 0)
        private var result: Result<Value, Error>?

        func resolve(_ value: Result<Value, Error>) {
            lock.lock()
            defer { lock.unlock() }
            guard result == nil else { return }
            result = value
            completed.signal()
        }

        func wait(for operation: String) throws -> Value {
            guard completed.wait(timeout: .now() + 5) == .success else {
                throw RemoteError.invalid("Timed out waiting for \(operation).")
            }
            lock.lock()
            defer { lock.unlock() }
            guard let result else { throw RemoteError.invalid("Missing result for \(operation).") }
            return try result.get()
        }
    }
}

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum HostFrameRate: Int, CaseIterable, Identifiable {
    case fps60 = 60
    case fps120 = 120
    case fps144 = 144

    static func fromPreferences(_ stored: Int, custom: Int) -> Self {
        // Unset (0) and the old Unlimited (-1) both select 120 fps, the measured best
        // pairing for a 60 Hz Viewer: it captures every 120 Hz update and halves frame age.
        if stored == -1 || stored == 0 { return .fps120 }
        let previous = stored == -2 ? ((1...300).contains(custom) ? custom : 120) : stored
        switch previous {
        case 91...132: return .fps120
        case 133...300: return .fps144
        default: return .fps60
        }
    }

    var id: Self { self }
    var label: String { "\(rawValue) fps" }
    var encoderHint: Int { rawValue }
    var encoderDepth: Int {
        switch self {
        case .fps60: return 1
        case .fps120: return 2
        case .fps144: return 4
        }
    }
    var videoCredits: Int { self == .fps60 ? 2 : encoderDepth + 2 }

    var captureInterval: CMTime {
        // Leave about 0.27 ms of throttle margin below the 60 and 120 Hz refresh
        // periods, so a refresh that arrives slightly early is not skipped. An
        // exact 1/120 s interval lost about 6% of 120 Hz updates in one run.
        switch self {
        case .fps60: return CMTime(value: 1, timescale: 61)
        case .fps120: return CMTime(value: 1, timescale: 124)
        case .fps144: return CMTime(value: 1, timescale: 144)
        }
    }

    func encodeDuration(sampleDuration: CMTime) -> CMTime {
        if self != .fps144 {
            return CMTime(value: 1, timescale: Int32(rawValue))
        }
        return sampleDuration.isNumeric && sampleDuration > .zero ? sampleDuration : .invalid
    }

    func bitrate(base: Int) -> Int {
        self == .fps60 ? base * 3 / 2 : base * 2
    }
}

enum HostVideoEncoder {
    // Limit explicit entropy selection to the Native comparison geometries.
    static func entropyCodingRequest(width: Int, height: Int) -> String {
        #if DEBUG
        guard (width == 3024 && height == 1964) || (width == 2464 && height == 1600) else { return "auto" }
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_H264_ENTROPY"] {
        case "cavlc": return "cavlc"
        case "cabac": return "cabac"
        default: return "auto"
        }
        #else
        return "auto"
        #endif
    }

    struct EntropyCodingProof {
        let status: String
        let mode: String?
        let pictureParameterSetID: Int?
        let sequenceParameterSetID: Int?
    }

    // Inspect only bounded syntax fields; never retain or report encoded contents.
    // Resolve the PPS actually referenced by every IDR slice, rather than trusting
    // a requested VideoToolbox property or an unused parameter set.
    static func entropyCodingProof(parameterSets: [Data], avcc: Data) -> EntropyCodingProof {
        func failure(_ status: String) -> EntropyCodingProof {
            EntropyCodingProof(status: status, mode: nil, pictureParameterSetID: nil, sequenceParameterSetID: nil)
        }
        guard parameterSets.count <= 8, avcc.count <= 8 * 1024 * 1024 else { return failure("bounds") }
        var sequences = Set<Int>()
        var pictures: [Int: (sequence: Int, cabac: Bool)] = [:]
        for nal in parameterSets {
            guard !nal.isEmpty, nal.count <= 65536, nal[0] & 0x80 == 0,
                  var bits = H264Bits(nal: nal) else { return failure("malformed_parameter_set") }
            switch nal[0] & 31 {
            case 7:
                guard bits.read(24) != nil, let id = bits.ue(), id <= 31,
                      sequences.insert(id).inserted else { return failure("malformed_sps") }
            case 8:
                guard let id = bits.ue(), id <= 255, let sequence = bits.ue(), sequence <= 31,
                      let entropy = bits.read(1), pictures[id] == nil else { return failure("malformed_pps") }
                pictures[id] = (sequence, entropy == 1)
            default: return failure("unexpected_parameter_set")
            }
        }
        var offset = 0
        var selectedID: Int?
        var nalCount = 0
        while offset < avcc.count {
            guard avcc.count - offset >= 4, nalCount < 65536 else { return failure("malformed_avcc") }
            let size = (0..<4).reduce(0) { ($0 << 8) | Int(avcc[offset + $1]) }
            offset += 4
            guard size > 0, size <= avcc.count - offset, avcc[offset] & 0x80 == 0 else { return failure("malformed_avcc") }
            let type = avcc[offset] & 31
            if type == 5 {
                // The three Exp-Golomb fields fit in this bounded prefix even at
                // their maximum accepted widths. No full-frame copy is needed.
                let prefix = Data(avcc[offset..<offset + min(size, 64)])
                guard var bits = H264Bits(nal: prefix, prefixOnly: true), bits.ue() != nil,
                      let sliceType = bits.ue(), sliceType <= 9, let id = bits.ue(), id <= 255 else {
                    return failure("malformed_idr")
                }
                if let selectedID, selectedID != id { return failure("multiple_slice_pps") }
                selectedID = id
            } else if (1...4).contains(type) { return failure("non_idr_slice") }
            offset += size
            nalCount += 1
        }
        guard let id = selectedID else { return failure("no_idr_slice") }
        guard let picture = pictures[id], sequences.contains(picture.sequence) else { return failure("missing_parameter_set") }
        return EntropyCodingProof(status: "verified_idr_pps", mode: picture.cabac ? "cabac" : "cavlc",
                                  pictureParameterSetID: id, sequenceParameterSetID: picture.sequence)
    }

    private struct H264Bits {
        var bytes: [UInt8] = []
        var position = 0
        init?(nal: Data, prefixOnly: Bool = false) {
            let raw = Array(nal.dropFirst())
            var zeros = 0
            var index = 0
            while index < raw.count {
                if prefixOnly && bytes.count >= 16 { break }
                let byte = raw[index]
                if zeros >= 2 {
                    if byte == 3 {
                        guard index + 1 < raw.count, raw[index + 1] <= 3 else { return nil }
                        zeros = 0
                        index += 1
                        continue
                    }
                    guard byte > 2 else { return nil }
                }
                bytes.append(byte)
                zeros = byte == 0 ? zeros + 1 : 0
                index += 1
            }
        }
        mutating func read(_ count: Int) -> Int? {
            guard count >= 0, position + count <= bytes.count * 8 else { return nil }
            var value = 0
            for _ in 0..<count {
                value = (value << 1) | Int((bytes[position / 8] >> (7 - position % 8)) & 1)
                position += 1
            }
            return value
        }
        mutating func ue() -> Int? {
            var zeros = 0
            while true {
                guard let bit = read(1) else { return nil }
                if bit == 1 { break }
                zeros += 1
                guard zeros <= 30 else { return nil }
            }
            guard let suffix = read(zeros) else { return nil }
            return (1 << zeros) - 1 + suffix
        }
    }

    static func keyframeFlag(for sample: CMSampleBuffer) -> Bool? {
        // Core Media defaults an unmarked sample to sync.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) else {
            return true
        }
        guard let dictionaries = attachments as? [[CFString: Any]], dictionaries.count == 1,
              let first = dictionaries.first else { return nil }
        guard let value = first[kCMSampleAttachmentKey_NotSync] else { return true }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return !number.boolValue
    }

    static func maximumKeyFrameIntervalSeconds(for frameRate: Int, preferred: Int? = nil) -> Int {
        #if DEBUG
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_KEYFRAME_SECONDS"] {
        case "0": return 0
        case "2": return 2
        case "10": return 10
        case "30": return 30
        default: break
        }
        #endif
        // Reliable, ordered transport retains every encoded reference frame, and
        // the Viewer ends the session on any decode failure instead of waiting
        // for a later sync frame. Fresh sessions and encoder-reported drops still
        // force a sync frame. A periodic IDR only adds a large burst and a decode
        // gap, so ordinary sessions keep just a four-minute backstop.
        return preferred ?? (frameRate >= HostFrameRate.fps60.encoderHint ? backstopKeyFrameIntervalSeconds : 2)
    }

    /// Ordinary periodic sync backstop. The encoder also receives the matching
    /// frame count, as the hardware otherwise derives a frame budget itself.
    static let backstopKeyFrameIntervalSeconds = 240

    #if DEBUG
    /// Experiments may postpone the ordinary ten-second IDR during scrolling,
    /// but never remove the encoder's independent twelve-second fallback.
    struct ScrollKeyframeDeferral {
        static let maximumIntervalSeconds = 12
        private(set) var lastKeyframeUs: UInt64?
        private(set) var lastScrollNs: UInt64?
        private var requestedTimestampUs: UInt64?

        mutating func scrollPosted(at time: UInt64) { lastScrollNs = time }

        mutating func keyframeEncoded(timestampUs: UInt64) {
            lastKeyframeUs = timestampUs
            requestedTimestampUs = nil
        }

        mutating func requestPeriodic(timestampUs: UInt64, nowNs: UInt64) -> Bool {
            guard requestedTimestampUs == nil, let lastKeyframeUs,
                  timestampUs >= lastKeyframeUs else { return false }
            let age = timestampUs - lastKeyframeUs
            let idle = lastScrollNs.map { nowNs >= $0 && nowNs - $0 >= 200_000_000 } ?? true
            guard age >= 12_000_000 || (age >= 10_000_000 && idle) else { return false }
            requestedTimestampUs = timestampUs
            return true
        }
    }
    #endif

    private static let highRateHintEnabled: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["EIGHTREMOTE_ENCODER_FPS_HINT"] == "120"
        #else
        return false
        #endif
    }()

    static func effectiveRealTime(preferredRealTime: Bool) -> Bool {
        #if DEBUG
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_ENCODER_REALTIME"] {
        case "0": return false
        case "1": return true
        default: break
        }
        #endif
        return preferredRealTime
    }

    static func expectedFrameRate(for requestedRate: Int) -> Int {
        if requestedRate == 300 { return requestedRate }
        return highRateHintEnabled ? 120 : requestedRate
    }

    static func backstopKeyFrameCount(frameRate: Int) -> Int {
        backstopKeyFrameIntervalSeconds * expectedFrameRate(for: frameRate)
    }

    /// Quantizer floor for standard rate control. Below it, extra bits no longer change
    /// what the Viewer shows, but they enlarge every frame. On 23 Nov 2026 at Native
    /// 3024 x 1964 scrolling text, the floor cut dependent frames from about 60 kB to
    /// 10 kB at 58.7 dB luma PSNR (64.7 dB without it). Over three paired runs, scroll
    /// p50 fell from 94.4 to 84.2 ms, p95 from 210 to 160 ms and p99 from 338 to 173 ms.
    /// The floor bounds quality, not frame size: harder content still fills the bitrate target.
    static let minimumFrameQP = 12

    static func effectiveMinimumFrameQP() -> Int? {
        #if DEBUG
        if let text = ProcessInfo.processInfo.environment["EIGHTREMOTE_TRIAL_MIN_QP"] {
            if text == "0" { return nil }
            if let qp = Int(text), String(qp) == text, (1...51).contains(qp) { return qp }
        }
        #endif
        return minimumFrameQP
    }

    /// The floor this encoder actually accepted, or nil if the hardware ignored it.
    static func appliedMinimumFrameQP(_ encoder: VTCompressionSession) -> Int? {
        var value: Unmanaged<CFTypeRef>?
        guard VTSessionCopyProperty(encoder, key: kVTCompressionPropertyKey_MinAllowedFrameQP,
                                    allocator: nil, valueOut: &value) == noErr else { return nil }
        return (value?.takeRetainedValue() as? NSNumber)?.intValue
    }

    static func updateBitrate(_ target: Int, previous: Int, encoder: VTCompressionSession) -> Int? {
        let key = kVTCompressionPropertyKey_AverageBitRate
        func readback() -> Int? {
            var value: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(encoder, key: key, allocator: nil, valueOut: &value)
            let number = value?.takeRetainedValue() as? NSNumber
            guard status == noErr else { return nil }
            return number?.intValue
        }

        // Leave the working compression session in place if this device does not
        // support changing the target while encoding.
        guard readback() == previous else { return nil }
        let status = VTSessionSetProperty(encoder, key: key, value: target as CFNumber)
        guard status == noErr else { return nil }
        if readback() == target { return target }
        _ = VTSessionSetProperty(encoder, key: key, value: previous as CFNumber)
        return nil
    }

    /// Probes once whether VideoToolbox can create a hardware HEVC encoder on this Mac.
    static let supportsHardwareHEVC: Bool = {
        #if os(iOS)
        guard #available(iOS 17.4, *) else { return false }
        #endif
        var session: VTCompressionSession?
        let spec: [CFString: Bool] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 64, height: 64,
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        return status == noErr && session != nil
    }()

    static func makeEncoder(width: Int, height: Int, bitrate: Int = 4_000_000, frameRate: Int = 30,
                            codec: VideoCodec = .h264,
                            signalRec709: Bool = false,
                            realTime: Bool = HostVideoEncoder.effectiveRealTime(preferredRealTime: true),
                            keyframeIntervalSeconds: Int? = nil,
                            burstLimitBytes: Int? = nil, prioritizeSpeed: Bool = false) throws
        -> VTCompressionSession {
        let interval = keyframeIntervalSeconds ?? maximumKeyFrameIntervalSeconds(for: frameRate)
        #if DEBUG
        let supportedInterval = [0, 2, 10, ScrollKeyframeDeferral.maximumIntervalSeconds, 30,
                                 backstopKeyFrameIntervalSeconds].contains(interval)
        #else
        let supportedInterval = [0, 2, 10, 30, backstopKeyFrameIntervalSeconds].contains(interval)
        #endif
        guard supportedInterval else { throw EncoderError(status: kVTParameterErr, codec: codec) }
        // Standard hardware rate control encoded large frames faster in the 60 fps probe
        // and avoided the frame drops observed with the low-latency variant at 120 fps.
        if frameRate >= HostFrameRate.fps60.encoderHint {
            return try makeEncoder(width: width, height: height, bitrate: bitrate, frameRate: frameRate,
                                   codec: codec, signalRec709: signalRec709, realTime: realTime,
                                   keyframeIntervalSeconds: interval, lowLatency: false,
                                   burstLimitBytes: burstLimitBytes, prioritizeSpeed: prioritizeSpeed)
        }
        do {
            return try makeEncoder(width: width, height: height, bitrate: bitrate, frameRate: frameRate,
                                   codec: codec, signalRec709: signalRec709, realTime: realTime,
                                   keyframeIntervalSeconds: interval, lowLatency: true)
        } catch {
            return try makeEncoder(width: width, height: height, bitrate: bitrate, frameRate: frameRate,
                                   codec: codec, signalRec709: signalRec709, realTime: realTime,
                                   keyframeIntervalSeconds: interval, lowLatency: false)
        }
    }

    private static func makeEncoder(width: Int, height: Int, bitrate: Int, frameRate: Int,
                                    codec: VideoCodec = .h264,
                                    signalRec709: Bool, realTime: Bool, keyframeIntervalSeconds: Int, lowLatency: Bool,
                                    burstLimitBytes: Int? = nil, prioritizeSpeed: Bool = false) throws -> VTCompressionSession {
        #if os(iOS)
        guard #available(iOS 17.4, *) else { throw EncoderError(status: kVTPropertyNotSupportedErr, codec: codec) }
        #endif
        var session: VTCompressionSession?
        var specification: [CFString: Bool] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        if lowLatency { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        let codecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let creationStatus = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codecType, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard creationStatus == noErr, let session else {
            if let session { VTCompressionSessionInvalidate(session) }
            throw EncoderError(status: creationStatus, codec: codec)
        }
        // MaxFrameDelayCount is not supported by every hardware encoder.
        // HostCapture bounds admitted work to one pending frame without this optional setting.
        let profileLevel = codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_High_AutoLevel
        var properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, realTime ? kCFBooleanTrue : kCFBooleanFalse),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, profileLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, expectedFrameRate(for: frameRate) as CFNumber),
            (kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyframeIntervalSeconds as CFNumber)
        ]
        if keyframeIntervalSeconds == backstopKeyFrameIntervalSeconds {
            properties.append((kVTCompressionPropertyKey_MaxKeyFrameInterval,
                               backstopKeyFrameCount(frameRate: frameRate) as CFNumber))
        }
        if codec == .h264 {
            let entropy = entropyCodingRequest(width: width, height: height)
            if entropy == "cavlc" {
                properties.append((kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CAVLC))
            } else if entropy == "cabac" {
                properties.append((kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC))
            }
        }
        if #available(macOS 15, iOS 18, *), realTime && (highRateHintEnabled || frameRate == 300) {
            properties.append((kVTCompressionPropertyKey_MaximumRealTimeFrameRate,
                               expectedFrameRate(for: frameRate) as CFNumber))
        }
        if signalRec709 {
            properties += [
                (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
                (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
                (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            ]
        }
        let burstWindow = 0.1
        if prioritizeSpeed {
            properties.append((kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue))
        }
        if let burstLimitBytes {
            let limits = [NSNumber(value: burstLimitBytes), NSNumber(value: burstWindow)]
            properties.append((kVTCompressionPropertyKey_DataRateLimits, limits as CFArray))
        }
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value)
            guard status == noErr else {
                VTCompressionSessionInvalidate(session)
                throw EncoderError(status: status, codec: codec)
            }
        }
        if !lowLatency, let floor = effectiveMinimumFrameQP() {
            // Optional: hardware without this property keeps its working encoder.
            _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: floor as CFNumber)
        }
        let preparationStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard preparationStatus == noErr else {
            VTCompressionSessionInvalidate(session)
            throw EncoderError(status: preparationStatus, codec: codec)
        }
        if let burstLimitBytes {
            var value: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                               allocator: nil, valueOut: &value)
            let limits = value?.takeRetainedValue() as? [NSNumber]
            guard status == noErr, let limits, limits.count == 2, limits[0].intValue == burstLimitBytes,
                  abs(limits[1].doubleValue - burstWindow) < 0.0001 else {
                VTCompressionSessionInvalidate(session)
                throw EncoderError(status: status == noErr ? kVTPropertyNotSupportedErr : status, codec: codec)
            }
        }
        if prioritizeSpeed {
            var value: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                                               allocator: nil, valueOut: &value)
            let supported = value?.takeRetainedValue() as? Bool
            guard status == noErr, supported == true else {
                VTCompressionSessionInvalidate(session)
                throw EncoderError(status: status == noErr ? kVTPropertyNotSupportedErr : status, codec: codec)
            }
        }
        return session
    }

    struct EncoderError: LocalizedError {
        let status: OSStatus
        var codec: VideoCodec = .h264

        var errorDescription: String? { "Could not configure hardware \(codec.label) encoding (VideoToolbox \(status))" }
    }
}


enum HostVideoGeometry {
    static func outputSize(sourceWidth: Double, sourceHeight: Double, maxWidth: Int, maxHeight: Int)
        -> (width: Int, height: Int)? {
        guard sourceWidth.isFinite, sourceHeight.isFinite, sourceWidth >= 2, sourceHeight >= 2,
              maxWidth >= 2, maxHeight >= 2 else { return nil }
        let scale = min(Double(maxWidth) / sourceWidth, Double(maxHeight) / sourceHeight, 1)
        let width = min(sourceWidth * scale, Double(maxWidth))
        let height = min(sourceHeight * scale, Double(maxHeight))
        guard width >= 2, height >= 2, width < Double(Int.max), height < Double(Int.max) else { return nil }
        return (Int(width) / 2 * 2, Int(height) / 2 * 2)
    }
}

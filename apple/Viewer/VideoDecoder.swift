import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum NV12ChromaLocation: Int {
    case unspecified = 0
    case center, left, topLeft, top, bottomLeft, bottom, dv420, other

    private static let tags = [
        kCVImageBufferChromaLocation_Center as String, kCVImageBufferChromaLocation_Left as String,
        kCVImageBufferChromaLocation_TopLeft as String, kCVImageBufferChromaLocation_Top as String,
        kCVImageBufferChromaLocation_BottomLeft as String, kCVImageBufferChromaLocation_Bottom as String,
        kCVImageBufferChromaLocation_DV420 as String
    ]

    init(tag: String?) {
        guard let tag else {
            self = .unspecified
            return
        }
        self = Self.tags.firstIndex(of: tag).flatMap { Self(rawValue: $0 + 1) } ?? .other
    }

    /// Offset in luma pixels from a chroma sample's declared location to the center of its 2×2 block.
    var offset: SIMD2<Float>? {
        switch self {
        case .unspecified, .center: return SIMD2(0, 0)
        case .left: return SIMD2(0.5, 0)
        case .topLeft: return SIMD2(0.5, 0.5)
        case .top: return SIMD2(0, 0.5)
        case .bottomLeft: return SIMD2(0.5, -0.5)
        case .bottom: return SIMD2(0, -0.5)
        case .dv420, .other: return nil
        }
    }
}

// The lock guards decompression state. The viewer submits packets in wire order.
final class VideoDecoder: @unchecked Sendable {
    enum Failure: LocalizedError {
        case invalidFormat
        case invalidTimestamp
        case missingFrame
        case decoding(codec: VideoCodec, stage: String, status: OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidFormat: return "The host sent an unsupported video format."
            case .invalidTimestamp: return "The host sent an invalid video timestamp."
            case .missingFrame: return "The hardware decoder did not produce a frame."
            case .decoding(let codec, let stage, let status):
                return "Video decoding failed (\(codec.label) \(stage) \(status))."
            }
        }
    }

    static var supportsHardwareHEVC: Bool {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    }

    struct FormatMetadata: Equatable, Sendable {
        let pixelFormat: OSType
        let chromaLocation: Int
        let chromaLocationSource: Int
        let colorPrimaries: Int32
        let transferFunction: Int32
        let matrix: Int32
        let formatColorPrimaries: Int32
        let formatTransferFunction: Int32
        let formatMatrix: Int32

        init(image: CVPixelBuffer, description: CMVideoFormatDescription) {
            pixelFormat = CVPixelBufferGetPixelFormatType(image)
            func formatTag(_ extensionKey: CFString) -> String? {
                CMFormatDescriptionGetExtension(description, extensionKey: extensionKey) as? String
            }
            func tags(_ key: CFString, _ extensionKey: CFString) -> (value: String?, source: Int) {
                if let value = CVBufferCopyAttachment(image, key, nil) as? String { return (value, 1) }
                if let value = formatTag(extensionKey) {
                    return (value, 2)
                }
                return (nil, 0)
            }

            let chroma = tags(kCVImageBufferChromaLocationTopFieldKey, kCMFormatDescriptionExtension_ChromaLocationTopField)
            chromaLocation = NV12ChromaLocation(tag: chroma.value).rawValue
            chromaLocationSource = chroma.source
            colorPrimaries = CVColorPrimariesGetIntegerCodePointForString(
                tags(kCVImageBufferColorPrimariesKey, kCMFormatDescriptionExtension_ColorPrimaries).value.map { $0 as CFString }
            )
            transferFunction = CVTransferFunctionGetIntegerCodePointForString(
                tags(kCVImageBufferTransferFunctionKey, kCMFormatDescriptionExtension_TransferFunction).value.map { $0 as CFString }
            )
            matrix = CVYCbCrMatrixGetIntegerCodePointForString(
                tags(kCVImageBufferYCbCrMatrixKey, kCMFormatDescriptionExtension_YCbCrMatrix).value.map { $0 as CFString }
            )
            formatColorPrimaries = CVColorPrimariesGetIntegerCodePointForString(
                formatTag(kCMFormatDescriptionExtension_ColorPrimaries).map { $0 as CFString }
            )
            formatTransferFunction = CVTransferFunctionGetIntegerCodePointForString(
                formatTag(kCMFormatDescriptionExtension_TransferFunction).map { $0 as CFString }
            )
            formatMatrix = CVYCbCrMatrixGetIntegerCodePointForString(
                formatTag(kCMFormatDescriptionExtension_YCbCrMatrix).map { $0 as CFString }
            )
        }
    }

    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var activeCodec: VideoCodec?
    private var parameterSets: [Data] = []
    private var timestamp: UInt64?
    private let preferNV12: Bool
    private let formatObserver: (@Sendable (FormatMetadata) -> Void)?
    private var lastObservedPixelFormat: OSType?
    private let output: @Sendable (CVPixelBuffer, CMTime) throws -> Void

    init(preferNV12: Bool = false, formatObserver: (@Sendable (FormatMetadata) -> Void)? = nil,
         output: @escaping @Sendable (CVPixelBuffer, CMTime) throws -> Void) {
        self.preferNV12 = preferNV12
        self.formatObserver = formatObserver
        self.output = output
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// Resets VideoToolbox immediately before decoding a validated keyframe after
    /// hybrid UDP packet loss recovery so dependent frames cannot reuse stale refs.
    func resetForRecovery() {
        lock.lock()
        defer { lock.unlock() }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        activeCodec = nil
        parameterSets.removeAll()
        timestamp = nil
        lastObservedPixelFormat = nil
    }

    @discardableResult
    func decode(_ packet: VideoPacket) throws -> CVPixelBuffer {
        lock.lock()
        defer { lock.unlock() }
        guard packet.timestampUs <= UInt64(Int64.max),
              timestamp.map({ packet.timestampUs > $0 }) ?? true else {
            throw Failure.invalidTimestamp
        }
        timestamp = packet.timestampUs

        let dims = format.map { CMVideoFormatDescriptionGetDimensions($0) }
        if packet.isKeyframe,
           (packet.codec != activeCodec || packet.parameterSets != parameterSets
                || dims?.width != Int32(packet.width) || dims?.height != Int32(packet.height)) {
            try configure(packet)
        }
        guard let session, let format, activeCodec == packet.codec else { throw Failure.invalidFormat }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width == Int32(packet.width), dimensions.height == Int32(packet.height) else {
            throw Failure.invalidFormat
        }

        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: packet.avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: packet.avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ), codec: packet.codec, stage: "block")
        guard let block else { throw Failure.invalidFormat }
        try packet.avcc.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.invalidFormat }
            try check(CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                    offsetIntoDestination: 0, dataLength: bytes.count),
                      codec: packet.codec, stage: "blockCopy")
        }

        let time = CMTime(value: Int64(packet.timestampUs), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = packet.avcc.count
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample
        ), codec: packet.codec, stage: "sample")
        guard let sample else { throw Failure.invalidFormat }

        // With asynchronous decompression and temporal processing disabled, VideoToolbox
        // finishes the output handler before this call returns.
        nonisolated(unsafe) var result: Result<(CVPixelBuffer, CMTime), Failure> = .failure(.missingFrame)
        var decodeInfo = VTDecodeInfoFlags()
        let codec = packet.codec
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &decodeInfo) {
            status, info, image, presentationTime, _ in
            if status != noErr {
                result = .failure(.decoding(codec: codec, stage: "frame", status: status))
            } else if let image, !info.contains(.frameDropped) {
                result = .success((image, presentationTime))
            }
        }, codec: codec, stage: "decode")
        let (image, presentationTime) = try result.get()
        guard !decodeInfo.contains(.frameDropped) else { throw Failure.missingFrame }
        let pixelFormat = CVPixelBufferGetPixelFormatType(image)
        if let formatObserver, packet.isKeyframe || lastObservedPixelFormat != pixelFormat {
            lastObservedPixelFormat = pixelFormat
            formatObserver(FormatMetadata(image: image, description: format))
        }
        if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            if CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil) == nil,
               let matrix = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) {
                CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            }
            if CVBufferCopyAttachment(image, kCVImageBufferChromaLocationTopFieldKey, nil) == nil {
                // H.264 Annex E infers chroma location type 0 (left) when the VUI omits it.
                let location = CMFormatDescriptionGetExtension(
                    format, extensionKey: kCMFormatDescriptionExtension_ChromaLocationTopField
                ) as? String
                CVBufferSetAttachment(
                    image, kCVImageBufferChromaLocationTopFieldKey,
                    location.map { $0 as CFString } ?? kCVImageBufferChromaLocation_Left, .shouldPropagate
                )
            }
        }
        try output(image, presentationTime)
        return image
    }

    private func configure(_ packet: VideoPacket) throws {
        let sets = packet.parameterSets
        let minimumSets = packet.codec == .hevc ? 3 : 2
        guard sets.count >= minimumSets, sets.allSatisfy({ !$0.isEmpty }) else { throw Failure.invalidFormat }
        var description: CMFormatDescription?
        // NSData keeps the byte storage valid across the format-description call.
        let storage = sets.map { $0 as NSData }
        let pointers = storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = storage.map(\.length)
        try withExtendedLifetime(storage) {
            switch packet.codec {
            case .h264:
                try check(CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                ), codec: packet.codec, stage: "format")
            case .hevc:
                try check(CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                    extensions: nil, formatDescriptionOut: &description
                ), codec: packet.codec, stage: "format")
            }
        }
        let expectedSubtype = packet.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        guard let description, CMFormatDescriptionGetMediaSubType(description) == expectedSubtype else {
            throw Failure.invalidFormat
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        guard dimensions.width == Int32(packet.width), dimensions.height == Int32(packet.height) else {
            throw Failure.invalidFormat
        }
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        if preferNV12, let format = nv12PixelFormat(for: description),
           let nativeSession = try? makeSession(description, pixelFormat: format, codec: packet.codec) {
            session = nativeSession
        } else {
            session = try makeSession(description, pixelFormat: kCVPixelFormatType_32BGRA, codec: packet.codec)
        }
        format = description
        activeCodec = packet.codec
        parameterSets = sets
    }

    private func nv12PixelFormat(for description: CMVideoFormatDescription) -> OSType? {
        let fieldCount = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_FieldCount
        ) as? Int ?? 1
        let location = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_ChromaLocationTopField
        ) as? String
        guard fieldCount == 1, NV12ChromaLocation(tag: location).offset != nil else { return nil }

        let primaries = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
        ) as? String
        let transfer = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? String
        let matrix = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix
        ) as? String

        // Use the measured SDR path only when the compressed format identifies Rec.709.
        // Preserve VideoToolbox's BGRA conversion for untagged and other sources.
        let rec709Transfer = kCVImageBufferTransferFunction_ITU_R_709_2 as String
        let alternateTransfer = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_AlternativeTransferCharacteristics
        ) as? String
        guard primaries == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String),
              transfer == rec709Transfer,
              matrix == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String),
              alternateTransfer == nil || alternateTransfer == rec709Transfer else { return nil }

        let fullRange = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo
        ) as? Bool ?? false
        return fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    private func makeSession(_ description: CMVideoFormatDescription, pixelFormat: OSType, codec: VideoCodec) throws -> VTDecompressionSession {
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary
        var session: VTDecompressionSession?
        try check(VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description,
            decoderSpecification: [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &session
        ), codec: codec, stage: "session")
        guard let session else { throw Failure.invalidFormat }
        return session
    }

    private func check(_ status: OSStatus, codec: VideoCodec, stage: String) throws {
        guard status == noErr else { throw Failure.decoding(codec: codec, stage: stage, status: status) }
    }
}

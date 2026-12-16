import CoreMedia
import Foundation
import VideoToolbox

/// Synthetic timestamps advance at 60 fps. Actual execution is deliberately unpaced.
@main
struct KeyframeIntervalProbe {
    private struct Keyframe: Encodable {
        let ordinal: Int
        let timestampSeconds: Double
        let bytes: Int
        let explicitlyForced: Bool
    }

    private struct Report: Encodable {
        let requestedSeconds: Int
        let width = 1662
        let height = 1080
        let framesPerSecond = 60
        let submittedFrames: Int
        let emittedFrames: Int
        let mediaDurationSeconds: Double
        let wallSeconds: Double
        let forcedOrdinal: Int
        let maximumObservedKeyframeGapSeconds: Double
        let trailingKeyframeGapSeconds: Double
        let withinNominalInterval: Bool
        let keyframes: [Keyframe]
        let freshDecoderRecovered: Bool
    }

    static func main() throws {
        let backstop = HostVideoEncoder.backstopKeyFrameIntervalSeconds
        guard CommandLine.arguments.count == 2, let interval = Int(CommandLine.arguments[1]),
              [10, 30, backstop].contains(interval) else {
            throw RemoteError.invalid("Expected keyframe interval 10, 30 or \(backstop).")
        }
        let session = try HostVideoEncoder.makeEncoder(
            width: 1662, height: 1080, bitrate: 12_000_000, frameRate: 60, signalRec709: true, realTime: false)
        defer { VTCompressionSessionInvalidate(session) }
        var expectedProperties: [(CFString, Double)] = [
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, Double(interval)),
            (kVTCompressionPropertyKey_AllowFrameReordering, 0),
            (kVTCompressionPropertyKey_RealTime, 0),
        ]
        if interval == backstop {
            expectedProperties.append((kVTCompressionPropertyKey_MaxKeyFrameInterval,
                                       Double(HostVideoEncoder.backstopKeyFrameCount(frameRate: 60))))
        }
        for (property, expected) in expectedProperties {
            var result: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(session, key: property, allocator: nil, valueOut: &result)
            guard status == noErr, (result?.takeRetainedValue() as? NSNumber)?.doubleValue == expected else {
                throw RemoteError.invalid("Unexpected hardware encoder property readback.")
            }
        }

        // Reuse the bounded existing hardware fixture to keep source and callback behavior consistent.
        let images = try (0..<4).map {
            try HardwareProbe.makeImage(width: 1662, height: 1080, tagColor: true, luma: UInt8(94 + $0 * 3))
        }
        let totalFrames = 3120
        let forcedOrdinal = 1200
        var keyframes: [Keyframe] = []
        var previousKeyframeTime: Double?
        var maximumGap = 0.0
        var recovered = false
        let start = DispatchTime.now().uptimeNanoseconds
        for ordinal in 0..<totalFrames {
            let explicitlyForced = ordinal == 0 || ordinal == forcedOrdinal
            let sample = try HardwareProbe.encodeSample(
                session, image: images[ordinal % images.count],
                presentationTime: CMTime(value: Int64(ordinal), timescale: 60),
                duration: CMTime(value: 1, timescale: 60), forceKeyframe: explicitlyForced)
            let sync = try HardwareProbe.isSync(sample)
            guard !explicitlyForced || sync else {
                throw RemoteError.invalid("Hardware failed to emit an explicitly forced sync frame.")
            }
            guard let block = sample.dataBuffer else { throw RemoteError.invalid("Missing encoded payload.") }
            let time = sample.presentationTimeStamp.seconds
            guard time.isFinite else { throw RemoteError.invalid("Invalid output timestamp.") }
            if sync {
                let packet = try VideoPacket.decode(HardwareProbe.makePacket(sample, width: 1662, height: 1080).encode())
                let types = Set(packet.parameterSets.compactMap { $0.first.map { $0 & 0x1f } })
                guard types.isSuperset(of: [7, 8]) else { throw RemoteError.invalid("Sync frame missing SPS/PPS.") }
                if let previousKeyframeTime { maximumGap = max(maximumGap, time - previousKeyframeTime) }
                previousKeyframeTime = time
                keyframes.append(Keyframe(ordinal: ordinal, timestampSeconds: time,
                                         bytes: CMBlockBufferGetDataLength(block), explicitlyForced: explicitlyForced))
                if explicitlyForced {
                    try HardwareProbe.decode(packet, preferNV12: true)
                    if ordinal == forcedOrdinal { recovered = true }
                }
            }
            // Check intervals continuously, including any unclosed trailing GOP.
            guard let previousKeyframeTime, time - previousKeyframeTime <= Double(interval) * 2 else {
                throw RemoteError.invalid("Observed keyframe duration exceeded twice the requested interval.")
            }
        }
        if interval == backstop {
            // The 52-second sequence is far shorter than the backstop: only forced frames may be sync.
            guard recovered, keyframes.allSatisfy(\.explicitlyForced), keyframes.count == 2 else {
                throw RemoteError.invalid("The backstop sequence emitted an unrequested sync frame.")
            }
        } else {
            guard recovered, keyframes.contains(where: { !$0.explicitlyForced && $0.ordinal > forcedOrdinal }) else {
                throw RemoteError.invalid("The sequence did not verify periodic sync after forced recovery.")
            }
        }
        let trailingGap = Double(totalFrames - 1) / 60 - (previousKeyframeTime ?? 0)
        let nominalBound = Double(interval) + 0.1
        let withinNominal = max(maximumGap, trailingGap) <= nominalBound + 0.000_001
        let wallSeconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        let report = Report(requestedSeconds: interval, submittedFrames: totalFrames, emittedFrames: totalFrames,
                            mediaDurationSeconds: Double(totalFrames) / 60, wallSeconds: wallSeconds,
                            forcedOrdinal: forcedOrdinal, maximumObservedKeyframeGapSeconds: maximumGap, trailingKeyframeGapSeconds: trailingGap,
                            withinNominalInterval: withinNominal,
                            keyframes: keyframes, freshDecoderRecovered: recovered)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report))
        print()
    }
}

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

@main
struct EncoderConcurrencyProbe {
    final class Results: @unchecked Sendable {
        let lock = NSLock()
        var times: [Double] = []
        var drops = 0
        var failures = 0
        var bytes = 0
        func append(status: OSStatus, dropped: Bool, sample: CMSampleBuffer?, start: UInt64) {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            lock.withLock {
                if status != noErr { failures += 1 }
                else if dropped || sample == nil { drops += 1 }
                else {
                    times.append(elapsed)
                    bytes += sample?.dataBuffer.map(CMBlockBufferGetDataLength) ?? 0
                }
            }
        }
    }

    final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        let started = DispatchTime.now().uptimeNanoseconds

        func finish(status: OSStatus, dropped: Bool, sample: CMSampleBuffer?,
                    results: Results, slots: DispatchSemaphore, jobs: DispatchGroup) {
            let admitted = lock.withLock {
                guard !finished else { return false }
                finished = true
                return true
            }
            guard admitted else { return }
            results.append(status: status, dropped: dropped, sample: sample, start: started)
            slots.signal()
            jobs.leave()
        }
    }

    static func image(index: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 3024, 1964, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess,
            let buffer else { throw RemoteError.invalid("Pixel allocation failed.") }
        for (key, tag) in [(kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2),
                           (kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2),
                           (kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2)] {
            CVBufferSetAttachment(buffer, key, tag, .shouldPropagate)
        }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw RemoteError.invalid("Pixel lock failed.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let height = CVPixelBufferGetHeightOfPlane(buffer, plane)
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
                throw RemoteError.invalid("Pixel plane missing.")
            }
            for row in 0..<height {
                let bytes = base.advanced(by: row * stride)
                memset(bytes, plane == 0 ? Int32(32 + row % 160) : 128, stride)
                if plane == 0 {
                    let offset = (index * 53 + row / 2) % 1500
                    memset(bytes.advanced(by: offset), 220, 1000)
                    for column in Swift.stride(from: 0, to: 2900, by: 80) {
                        memset(bytes.advanced(by: column), Int32((row / 8 + column / 80) % 2 == 0 ? 40 : 180), 24)
                    }
                }
            }
        }
        return buffer
    }

    static func run(limit: Int, ring: [CVPixelBuffer]) throws {
        let encoder = try HostVideoEncoder.makeEncoder(
            width: 3024, height: 1964, bitrate: 48_000_000, frameRate: 120,
            signalRec709: true, realTime: true, keyframeIntervalSeconds: 10
        )
        defer { VTCompressionSessionInvalidate(encoder) }
        let slots = DispatchSemaphore(value: limit)
        let jobs = DispatchGroup()
        let results = Results()
        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<360 {
            guard slots.wait(timeout: .now() + 5) == .success else {
                throw RemoteError.invalid("Encode slot timeout.")
            }
            jobs.enter()
            let job = Job()
            var immediateFlags = VTEncodeInfoFlags()
            let properties = index == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let status = VTCompressionSessionEncodeFrame(
                encoder, imageBuffer: ring[index % ring.count],
                presentationTimeStamp: CMTime(value: Int64(index), timescale: 120),
                duration: CMTime(value: 1, timescale: 120),
                frameProperties: properties, infoFlagsOut: &immediateFlags
            ) { status, flags, sample in
                job.finish(status: status, dropped: flags.contains(.frameDropped), sample: sample,
                           results: results, slots: slots, jobs: jobs)
            }
            if status != noErr || immediateFlags.contains(.frameDropped) {
                job.finish(status: status, dropped: immediateFlags.contains(.frameDropped), sample: nil,
                           results: results, slots: slots, jobs: jobs)
            }
        }
        let drainStatus = VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        guard drainStatus == noErr, jobs.wait(timeout: .now() + 10) == .success else {
            throw RemoteError.invalid("Encode drain failed or timed out.")
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let snapshot = results.lock.withLock {
            (times: results.times.sorted(), drops: results.drops,
             failures: results.failures, bytes: results.bytes)
        }
        let sorted = snapshot.times
        guard !sorted.isEmpty else { throw RemoteError.invalid("No successful encoder output.") }
        let report: [String: Any] = [
            "outstandingLimit": limit, "submitted": 360, "outputs": sorted.count,
            "drops": snapshot.drops, "errors": snapshot.failures, "elapsedSeconds": elapsed,
            "outputsPerSecond": Double(sorted.count) / elapsed,
            "meanEncodeMs": sorted.reduce(0, +) / Double(sorted.count),
            "p50EncodeMs": sorted[(sorted.count - 1) / 2],
            "p95EncodeMs": sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1],
            "maxEncodeMs": sorted.last!, "payloadBytes": snapshot.bytes,
            "maximumKeyFrameIntervalSeconds": 10
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: .sortedKeys),
                     as: UTF8.self))
    }

    static func main() throws {
        let ring = try (0..<12).map(image)
        print("Synthetic Native NV12, H264 High 48Mbps/120 hint, realTime=true, reorder disabled; unpaced throughput, no capture/network/display.")
        for limit in 1...6 { try run(limit: limit, ring: ring) }
    }
}

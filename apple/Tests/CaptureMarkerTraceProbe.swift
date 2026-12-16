import CoreVideo
import Foundation

@main
struct CaptureMarkerTraceProbe {
    static func main() {
        onlyACanonicalRunNumberSwitchesTheTraceOn()
        theMarkerIsReadFromAPaddedCaptureSurface()
        aPictureWithoutThisRunsMarkerReadsAsNone()
        everyPictureIsRecordedWithItsTimesAndSource()
        theContentCheckSeesAChangeAndIgnoresPadding()
        everyStreamCallbackIsNotedWithItsStatus()
        aPictureDroppedAsOlderIsRecordedApart()
        theTraceIsBounded()
        print("PASS capture marker trace: switch, marker reading on padded surfaces, rows, content check, callbacks, dropped pictures, bounds and report")
    }

    /// An NV12 video-range picture with a dark background and, optionally, the fixture's marker.
    static func picture(width: Int, height: Int, runID: UInt16? = nil, pixels: UInt16 = 0) -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attributes, &created) == kCVReturnSuccess)
        let buffer = created!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        // Padding bytes get another value than the picture, so a reader that ignores the stride fails.
        for y in 0..<height {
            for x in 0..<stride { base[y * stride + x] = x < width ? 30 : 200 }
        }
        guard let runID else { return buffer }
        let cells = ScrollResponseMarker.cells(runID: runID, verticalPixels: pixels)
        let rect = ScrollResponseMarker.normalizedRect
        let cellWidth = rect.width * Double(width) / Double(ScrollResponseMarker.columns)
        let cellHeight = rect.height * Double(height) / Double(ScrollResponseMarker.rows)
        for row in 0..<ScrollResponseMarker.rows {
            for column in 0..<ScrollResponseMarker.columns {
                let value: UInt8 = cells[row * ScrollResponseMarker.columns + column] ? 235 : 16
                let x0 = Int((rect.minX * Double(width) + Double(column) * cellWidth).rounded())
                let x1 = Int((rect.minX * Double(width) + Double(column + 1) * cellWidth).rounded())
                let y0 = Int((rect.minY * Double(height) + Double(row) * cellHeight).rounded())
                let y1 = Int((rect.minY * Double(height) + Double(row + 1) * cellHeight).rounded())
                for y in y0..<y1 { for x in x0..<x1 { base[y * stride + x] = value } }
            }
        }
        return buffer
    }

    static func onlyACanonicalRunNumberSwitchesTheTraceOn() {
        for bad in [nil, "", "0", "007", "65536", "-1", "12a", " 12"] as [String?] {
            precondition(HostCaptureMarkerTrace(setting: bad) == nil, "\(bad ?? "nil") must not switch the trace on")
        }
        precondition(HostCaptureMarkerTrace(setting: "4242")?.runID == 4242)
        precondition(HostCaptureMarkerTrace(setting: "65535")?.runID == 65535)
    }

    static func theMarkerIsReadFromAPaddedCaptureSurface() {
        var sawPadding = false
        for (width, height) in [(3024, 1964), (1512, 982), (2360, 1532)] {
            for pixels: UInt16 in [0, 3, 855, 4_200, 8_400] {
                let image = picture(width: width, height: height, runID: 4242, pixels: pixels)
                sawPadding = sawPadding || CVPixelBufferGetBytesPerRowOfPlane(image, 0) != width
                precondition(HostCaptureMarkerTrace.markerPixels(in: image, runID: 4242) == pixels,
                             "\(width)x\(height) value \(pixels)")
            }
        }
        precondition(sawPadding, "At least one test surface must have rows longer than the picture")
    }

    static func aPictureWithoutThisRunsMarkerReadsAsNone() {
        precondition(HostCaptureMarkerTrace.markerPixels(in: picture(width: 3024, height: 1964), runID: 4242) == nil)
        let other = picture(width: 3024, height: 1964, runID: 4243, pixels: 300)
        precondition(HostCaptureMarkerTrace.markerPixels(in: other, runID: 4242) == nil, "Another run's marker is not this run's")
        // Too small for the marker's cells.
        precondition(HostCaptureMarkerTrace.markerPixels(in: picture(width: 160, height: 100, runID: 4242, pixels: 3), runID: 4242) == nil)
        var packed: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 640, 400, kCVPixelFormatType_32BGRA, nil, &packed) == kCVReturnSuccess)
        precondition(HostCaptureMarkerTrace.markerPixels(in: packed!, runID: 4242) == nil, "Only two-plane pictures are read")
    }

    static func everyPictureIsRecordedWithItsTimesAndSource() {
        var trace = HostCaptureMarkerTrace(setting: "4242")!
        let first = picture(width: 1512, height: 982, runID: 4242, pixels: 300)
        let still = picture(width: 1512, height: 982)
        trace.record(image: first, timestampUs: 5_000_000, capturedNs: 5_004_000_000)
        trace.record(image: first, timestampUs: 5_016_000, capturedNs: 5_020_000_000)
        trace.record(image: still, timestampUs: 5_033_000, capturedNs: 5_037_000_000)
        trace.record(image: first, timestampUs: 5_100_000, capturedNs: 5_158_000_000)
        let report = trace.report()
        precondition(report["version"] as? Int == 3 && report["runID"] as? Int == 4242 && report["omitted"] as? Int == 0)
        let rows = report["rows"] as! [[UInt64]]
        // [presentation time in microseconds, arrival in nanoseconds, marker value plus one,
        //  a reserved 0, content check]
        precondition(rows.map { Array($0.prefix(4)) } == [[5_000_000, 5_004_000_000, 301, 0], [5_016_000, 5_020_000_000, 301, 0],
                                                          [5_033_000, 5_037_000_000, 0, 0], [5_100_000, 5_158_000_000, 301, 0]], "\(rows)")
        precondition(rows.allSatisfy { $0.count == 5 })
        precondition(rows[0][4] == rows[1][4] && rows[0][4] == rows[3][4], "The same picture has the same content check")
        precondition(rows[2][4] != rows[0][4], "Another picture has another content check")
        precondition(JSONSerialization.isValidJSONObject(report))
    }

    /// The content check is a checksum of every eighth luma row. It tells "the picture changed"
    /// from "the same picture again"; a change that touches none of those rows is not seen.
    static func theContentCheckSeesAChangeAndIgnoresPadding() {
        let first = picture(width: 1512, height: 982, runID: 4242, pixels: 300)
        let same = picture(width: 1512, height: 982, runID: 4242, pixels: 300)
        precondition(HostCaptureMarkerTrace.contentCheck(of: first) == HostCaptureMarkerTrace.contentCheck(of: same))
        precondition(HostCaptureMarkerTrace.contentCheck(of: first) != nil)
        // Padding bytes beyond the picture's width must not count.
        CVPixelBufferLockBaseAddress(same, [])
        let stride = CVPixelBufferGetBytesPerRowOfPlane(same, 0)
        precondition(stride > 1512, "This test needs a padded surface")
        let base = CVPixelBufferGetBaseAddressOfPlane(same, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<982 { for x in 1512..<stride { base[y * stride + x] = 7 } }
        CVPixelBufferUnlockBaseAddress(same, [])
        precondition(HostCaptureMarkerTrace.contentCheck(of: first) == HostCaptureMarkerTrace.contentCheck(of: same))
        // An 8-pixel-high change anywhere touches exactly one checked row: every eighth, no coarser.
        for top in [1, 337, 969] {
            let changed = picture(width: 1512, height: 982, runID: 4242, pixels: 300)
            CVPixelBufferLockBaseAddress(changed, [])
            let pixels = CVPixelBufferGetBaseAddressOfPlane(changed, 0)!.assumingMemoryBound(to: UInt8.self)
            for y in top..<(top + 8) { for x in 700..<760 { pixels[y * stride + x] = 180 } }
            CVPixelBufferUnlockBaseAddress(changed, [])
            precondition(HostCaptureMarkerTrace.contentCheck(of: first) != HostCaptureMarkerTrace.contentCheck(of: changed), "change at row \(top)")
        }
        // A change between two checked rows is not seen, as documented.
        let between = picture(width: 1512, height: 982, runID: 4242, pixels: 300)
        CVPixelBufferLockBaseAddress(between, [])
        let unseen = CVPixelBufferGetBaseAddressOfPlane(between, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 337..<344 { for x in 700..<760 { unseen[y * stride + x] = 180 } }
        CVPixelBufferUnlockBaseAddress(between, [])
        precondition(HostCaptureMarkerTrace.contentCheck(of: first) == HostCaptureMarkerTrace.contentCheck(of: between))
        var packed: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 640, 400, kCVPixelFormatType_32BGRA, nil, &packed) == kCVReturnSuccess)
        precondition(HostCaptureMarkerTrace.contentCheck(of: packed!) == nil, "Only two-plane pictures are checked")
    }

    /// Idle callbacks carry no picture, but they are what the silence watch reads.
    static func everyStreamCallbackIsNotedWithItsStatus() {
        var trace = HostCaptureMarkerTrace(setting: "4242")!
        // Status is ScreenCaptureKit's frame status plus one: 1 complete, 2 idle, 3 blank ...; 0 when unreadable.
        trace.noteCallback(status: 1, arrivedNs: 5_000_000_000)
        trace.noteCallback(status: 2, arrivedNs: 5_014_000_000)
        trace.noteCallback(status: 0, arrivedNs: 5_028_000_000)
        let report = trace.report()
        precondition(report["callbacks"] as! [[UInt64]] == [[5_000_000_000, 1], [5_014_000_000, 2], [5_028_000_000, 0]])
        precondition(report["omittedCallbacks"] as? Int == 0)
        precondition((report["rows"] as! [[UInt64]]).isEmpty, "A callback is not a picture")
        var full = HostCaptureMarkerTrace(setting: "4242")!
        for index in 0..<(HostCaptureMarkerTrace.maximumCallbacks + 3) { full.noteCallback(status: 2, arrivedNs: UInt64(index)) }
        precondition((full.report()["callbacks"] as! [[UInt64]]).count == HostCaptureMarkerTrace.maximumCallbacks)
        precondition(full.report()["omittedCallbacks"] as? Int == 3)
        precondition(HostCaptureMarkerTrace.maximumCallbacks == 262_144)
    }

    /// A stream picture whose presentation time is not later than the last accepted one never
    /// reaches the encoder. What it showed is kept, so that such a drop can be judged.
    static func aPictureDroppedAsOlderIsRecordedApart() {
        var trace = HostCaptureMarkerTrace(setting: "4242")!
        let image = picture(width: 1512, height: 982, runID: 4242, pixels: 300)
        trace.record(image: image, timestampUs: 5_100_000, capturedNs: 5_158_000_000)
        trace.recordDropped(image: image, timestampUs: 5_041_000, capturedNs: 5_190_000_000)
        let report = trace.report()
        precondition((report["rows"] as! [[UInt64]]).count == 1)
        let dropped = report["dropped"] as! [[UInt64]]
        precondition(dropped.count == 1 && Array(dropped[0].prefix(3)) == [5_041_000, 5_190_000_000, 301] && dropped[0].count == 4)
        precondition(dropped[0][3] == (report["rows"] as! [[UInt64]])[0][4], "The same content check as an accepted picture")
        var full = HostCaptureMarkerTrace(setting: "4242")!
        for index in 0..<(HostCaptureMarkerTrace.maximumDropped + 2) {
            full.recordDropped(image: image, timestampUs: UInt64(index), capturedNs: UInt64(index))
        }
        precondition((full.report()["dropped"] as! [[UInt64]]).count == HostCaptureMarkerTrace.maximumDropped)
        precondition(full.report()["omittedDropped"] as? Int == 2)
    }

    static func theTraceIsBounded() {
        var trace = HostCaptureMarkerTrace(setting: "7")!
        let image = picture(width: 640, height: 400, runID: 7, pixels: 9)
        for index in 0..<(HostCaptureMarkerTrace.maximumRows + 5) {
            trace.record(image: image, timestampUs: UInt64(index), capturedNs: UInt64(index) * 1_000)
        }
        let report = trace.report()
        precondition((report["rows"] as! [[UInt64]]).count == HostCaptureMarkerTrace.maximumRows)
        precondition(report["omitted"] as? Int == 5)
        precondition(HostCaptureMarkerTrace.maximumRows == 65_536)
    }
}

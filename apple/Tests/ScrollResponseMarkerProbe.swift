import Foundation

@main
enum ScrollResponseMarkerProbe {
    static func main() {
        for run in [UInt16(1), 0x1234, 0xffff] {
            for pixels in stride(from: 0, through: 6000, by: 3) {
                let cells = ScrollResponseMarker.cells(runID: run, verticalPixels: UInt16(pixels))
                let luma: [UInt8] = cells.enumerated().map { index, white in
                    // Limited-range video levels with deterministic codec-like center noise.
                    UInt8((white ? 230 : 20) + index % 7 - 3)
                }
                precondition(ScrollResponseMarker.decode(luma: luma, runID: run) == UInt16(pixels))
                precondition(ScrollResponseMarker.decode(luma: luma, runID: run ^ 1) == nil)
            }
        }
        let valid = ScrollResponseMarker.cells(runID: 7, verticalPixels: 5397).map { UInt8($0 ? 235 : 16) }
        for index in 0..<64 {
            var changed = valid
            changed[index] = changed[index] == 235 ? 16 : 235
            precondition(ScrollResponseMarker.decode(luma: changed, runID: 7) == nil)
        }
        for index in 64..<80 {
            var changed = valid
            changed[index] = 128
            precondition(ScrollResponseMarker.decode(luma: changed, runID: 7) == nil)
        }
        precondition(ScrollResponseMarker.decode(luma: valid, runID: 0) == nil)
        precondition(ScrollResponseMarker.decode(luma: Array(valid.dropLast()), runID: 7) == nil)
        precondition(ScrollResponseMarker.decode(luma: valid + [0], runID: 7) == nil)
        for level in [UInt8(0), 16, 128, 235, 255] {
            precondition(ScrollResponseMarker.decode(luma: [UInt8](repeating: level, count: 80), runID: 7) == nil)
        }
        let lowContrast = valid.map { UInt8($0 == 235 ? 150 : 100) }
        precondition(ScrollResponseMarker.decode(luma: lowContrast, runID: 7) == nil)
        var ambiguous = valid
        ambiguous[5] = 128
        precondition(ScrollResponseMarker.decode(luma: ambiguous, runID: 7) == nil)
        print("Scroll response marker passed numeric roundtrips, nonce, CRC, contrast and malformed-input checks")
    }
}

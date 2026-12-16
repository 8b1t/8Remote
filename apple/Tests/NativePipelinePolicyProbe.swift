import Foundation
import Darwin

@main
struct NativePipelinePolicyProbe {
    static func main() {
        let names = ["EIGHTREMOTE_ENCODE_DEPTH", "EIGHTREMOTE_NATIVE_CREDITS", "EIGHTREMOTE_VIDEO_CREDITS"]
        let original = names.map { ProcessInfo.processInfo.environment[$0] }
        defer {
            for (name, value) in zip(names, original) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }
        for name in names { unsetenv(name) }
        let expected: [HostFrameRate: (Int, Int)] = [.fps60: (1, 2), .fps120: (2, 4), .fps144: (4, 6)]
        for quality in HostStreamQuality.allCases {
            for rate in HostFrameRate.allCases {
                let (depth, credits) = expected[rate]!
                precondition(HostCapture.configuredEncoderDepth(quality: quality, frameRate: rate) == depth)
                precondition(HostCapture.configuredCreditWindow(quality: quality, frameRate: rate).maximumCount == credits)
            }
        }
        for invalid in ["0", "7", "02", " 2", "invalid"] {
            setenv(names[0], invalid, 1)
            setenv(names[1], invalid, 1)
            precondition(HostCapture.configuredEncoderDepth(quality: .native, frameRate: .fps144) == 4)
            precondition(HostCapture.configuredCreditWindow(quality: .native, frameRate: .fps144).maximumCount == 6)
        }
        setenv(names[0], "6", 1)
        setenv(names[1], "5", 1)
        setenv(names[2], "3", 1)
        #if DEBUG
        let expectedDepth = 6
        let nativeCredits = 5
        let comparisonCredits = 3
        #else
        let expectedDepth = 4
        let nativeCredits = 6
        let comparisonCredits = 6
        #endif
        precondition(HostCapture.configuredEncoderDepth(quality: .native, frameRate: .fps144) == expectedDepth)
        precondition(HostCapture.configuredCreditWindow(quality: .native, frameRate: .fps144).maximumCount == nativeCredits)
        precondition(HostCapture.configuredEncoderDepth(quality: .balanced, frameRate: .fps120) == 2)
        unsetenv(names[1])
        precondition(HostCapture.configuredCreditWindow(quality: .native, frameRate: .fps144).maximumCount == comparisonCredits)
        // Throttle intervals leave margin below 60 and 120 Hz refresh periods.
        let intervals: [HostFrameRate: Int32] = [.fps60: 61, .fps120: 124, .fps144: 144]
        for (rate, timescale) in intervals {
            precondition(rate.captureInterval.value == 1 && rate.captureInterval.timescale == timescale)
        }
        print("PASS automatic 1/2/4 encoder depths at 60/120/144, capture intervals and bounded diagnostic overrides")
    }
}

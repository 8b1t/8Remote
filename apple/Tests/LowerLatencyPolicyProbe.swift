import Foundation

@main
struct LowerLatencyPolicyProbe {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        guard arguments.count == 1, let expectation = arguments.first else {
            preconditionFailure("Expected one policy expectation")
        }
        let override: Bool?
        switch expectation {
        case "preference": override = nil
        case "realtime": override = true
        case "nonrealtime": override = false
        default: preconditionFailure("Expected preference, realtime, or nonrealtime")
        }

        for frameRate in HostFrameRate.allCases {
            let actual = HostCapture.freshnessAdmissionThresholdMilliseconds(for: frameRate)
            precondition(abs(actual - 35) < 0.001, "Unexpected freshness threshold at \(frameRate)")
        }
        for quality in HostStreamQuality.allCases {
            for frameRate in HostFrameRate.allCases {
                let eligible = quality == .balanced && frameRate == .fps60
                precondition(quality.isBalanced60(at: frameRate) == eligible)
                for preference in [false, true] {
                    // Native and iPad 1:1 use RealTime=false at every frame rate; Balanced / 60
                    // does so with Lower latency. Every other profile keeps real-time mode.
                    let nonRealTime = quality == .native || quality == .panelMatched
                    let expected = override ?? !(eligible && preference || nonRealTime)
                    let actual = HostCapture.usesRealTimeEncoder(quality: quality, frameRate: frameRate,
                                                                 lowerLatency: preference)
                    // The former Faster Native encoding choice is always in effect and no longer offered.
                    precondition(!quality.supportsFastNativeEncoder(at: frameRate))
                    let fastRealTime = HostCapture.usesRealTimeEncoder(quality: quality, frameRate: frameRate,
                                                                       lowerLatency: preference, fastNativeEncoder: true)
                    precondition(fastRealTime == expected)
                    let normalInterval = HostVideoEncoder.backstopKeyFrameIntervalSeconds
                    precondition(normalInterval == 240)
                    #if DEBUG
                    let configured = ProcessInfo.processInfo.environment["EIGHTREMOTE_KEYFRAME_SECONDS"]
                    let expectedInterval = ["0", "2", "10", "30"].contains(configured ?? "")
                        ? Int(configured!)! : normalInterval
                    #else
                    let expectedInterval = normalInterval
                    #endif
                    precondition(HostCapture.keyframeInterval(quality: quality, frameRate: frameRate,
                                                              lowerLatency: preference) == expectedInterval)
                    precondition(actual == expected, "Unexpected encoder mode for \(quality) at \(frameRate)")
                }
            }
        }

        print("PASS Lower latency policy for every quality and frame rate (\(expectation))")
    }
}

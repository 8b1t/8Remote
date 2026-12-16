import Foundation

@main
struct ScrollKeyframeDeferralProbe {
    static func main() {
        typealias Policy = HostVideoEncoder.ScrollKeyframeDeferral
        precondition(Policy.maximumIntervalSeconds == 12)
        var policy = Policy()
        // Startup and recovery stay owned by the existing immediate IDR path.
        precondition(!policy.requestPeriodic(timestampUs: 100_000_000, nowNs: 1))
        policy.keyframeEncoded(timestampUs: 1_000_000)
        precondition(!policy.requestPeriodic(timestampUs: 10_999_999, nowNs: 1))
        precondition(policy.requestPeriodic(timestampUs: 11_000_000, nowNs: 1))
        precondition(!policy.requestPeriodic(timestampUs: 13_000_000, nowNs: 2))

        policy.keyframeEncoded(timestampUs: 11_000_000)
        policy.scrollPosted(at: 2_000_000_000)
        precondition(!policy.requestPeriodic(timestampUs: 21_000_000, nowNs: 2_199_999_999))
        precondition(policy.requestPeriodic(timestampUs: 21_100_000, nowNs: 2_200_000_000))

        policy.keyframeEncoded(timestampUs: 21_100_000)
        policy.scrollPosted(at: 3_000_000_000)
        precondition(!policy.requestPeriodic(timestampUs: 33_099_999, nowNs: 3_000_000_001))
        // Continued scrolling cannot extend the hard periodic deadline.
        precondition(policy.requestPeriodic(timestampUs: 33_100_000, nowNs: 3_000_000_002))
        policy.keyframeEncoded(timestampUs: 33_100_000)
        precondition(!policy.requestPeriodic(timestampUs: 33_099_999, nowNs: 2_000_000_000))
        print("Scroll keyframe deferral policy passed")
    }
}

import Foundation

@main
struct StreamSilenceWatchProbe {
    typealias Watch = HostCapture.StreamSilenceWatch
    static let ms: UInt64 = 1_000_000
    /// The 120 fps preset's capture interval, 1/124 s.
    static let interval124: UInt64 = 8_064_516

    static func main() {
        silenceThresholdFollowsTheCaptureInterval()
        healthyTailNeverAsksForRepair()
        lostUpdateWithNoCallbackAsksOnce()
        lostUpdateWithOneIdleCallbackAsksOnce()
        aStreamThatNeverShowedAnIdleTailIsNotTrusted()
        idleCallbacksBeforeAnyFrameProveNothing()
        idleCallbacksOutOfCadenceAreNotATail()
        aLateIdleCallbackRestartsTheTail()
        nothingIsAskedInTheFirstSecondsOfAStream()
        continuousMotionNeverAsks()
        aLongStillScreenAsksNothingMore()
        repairsAreSpacedAndCapped()
        repeatedRepairsWithoutAHealthyTailBackOff()
        twoFailedRepairsSwitchTheWatchOff()
        aClockThatStepsBackIsIgnored()
        resetForgetsTheEpisodeAndRestartsTheGrace()
        theAnswerOfARequestIsJudgedNotShown()
        theDocumentedBoundsAreTheOnesInForce()
        aResetKeepsTheBounds()
        print("PASS stream silence watch: thresholds, healthy tail, lost update, proof, grace, bounds, back-off, failures, clock, reset and repair outcome")
    }

    /// A stream that has run for five seconds and has shown one healthy idle tail, ending at `now`.
    static func trustedWatch(interval: UInt64 = interval124, endingAt now: UInt64) -> Watch {
        var watch = Watch(captureIntervalNs: interval)
        let start = now - 5_000 * ms
        watch.streamFrame(at: start)
        for tick in 1...Watch.settledIdleCallbacks { watch.streamIdle(at: start + UInt64(tick) * 14 * ms) }
        return watch
    }

    static func silenceThresholdFollowsTheCaptureInterval() {
        // Four missed idle callbacks plus 10 ms; idle callbacks never come faster than every 12.5 ms.
        precondition(Watch(captureIntervalNs: interval124).silenceNs == 60 * ms)
        precondition(Watch(captureIntervalNs: 6_944_444).silenceNs == 60 * ms)
        precondition(Watch(captureIntervalNs: 16_393_442).silenceNs == 4 * 16_393_442 + 10 * ms)
    }

    /// After a change the stream keeps calling back with idle status about every 14-17 ms.
    static func healthyTailNeverAsksForRepair() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        watch.streamFrame(at: 11_000 * ms)
        precondition(watch.nextCheck() == 11_060 * ms, "A frame arms the watch for one silence period")
        precondition(!watch.repairDue(at: 11_010 * ms))
        watch.streamIdle(at: 11_014 * ms)
        precondition(watch.nextCheck() == 11_074 * ms, "An idle callback moves the deadline but does not settle")
        watch.streamIdle(at: 11_028 * ms)
        watch.streamIdle(at: 11_042 * ms)
        precondition(watch.nextCheck() != nil)
        watch.streamIdle(at: 11_056 * ms)
        precondition(watch.nextCheck() == nil, "Four idle callbacks show a live, settled stream")
        for tick in 0..<300 { watch.streamIdle(at: (11_070 + UInt64(tick) * 14) * ms) }
        precondition(!watch.repairDue(at: 19_000 * ms), "Silence after a full idle tail is the normal resting state")
    }

    static func lostUpdateWithNoCallbackAsksOnce() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        watch.streamFrame(at: 11_000 * ms)
        precondition(!watch.repairDue(at: 11_059 * ms))
        precondition(watch.repairDue(at: 11_060 * ms), "60 ms without any callback after a frame")
        precondition(watch.nextCheck() == nil)
        precondition(!watch.repairDue(at: 11_500 * ms), "One repair per episode")
        precondition(!watch.repairDue(at: 70_000 * ms))
    }

    /// Four of nine recorded stalls ended with a single idle callback 12.5 ms after the last frame.
    static func lostUpdateWithOneIdleCallbackAsksOnce() {
        var watch = trustedWatch(endingAt: 12_000 * ms)
        watch.streamFrame(at: 12_000 * ms)
        watch.streamIdle(at: 12_012 * ms + 500_000)
        precondition(!watch.repairDue(at: 12_060 * ms), "The silence is counted from the last callback")
        precondition(watch.repairDue(at: 12_072 * ms + 500_000))
        precondition(!watch.repairDue(at: 12_200 * ms))
    }

    /// The rule rests on the idle tail. Where a system sends none, silence means nothing and nothing is asked.
    static func aStreamThatNeverShowedAnIdleTailIsNotTrusted() {
        var watch = Watch(captureIntervalNs: interval124)
        var now: UInt64 = 10_000 * ms
        for _ in 0..<50 {
            watch.streamFrame(at: now)
            precondition(!watch.repairDue(at: now + 400 * ms))
            now += 1_000 * ms
        }
        // Three idle callbacks are not yet the tail.
        watch.streamFrame(at: now)
        for tick in 1...3 { watch.streamIdle(at: now + UInt64(tick) * 14 * ms) }
        precondition(!watch.repairDue(at: now + 200 * ms))
    }

    /// Callbacks ran late only in the first two seconds of recorded streams.
    static func nothingIsAskedInTheFirstSecondsOfAStream() {
        var watch = Watch(captureIntervalNs: interval124)
        watch.streamFrame(at: 11_000 * ms)
        for tick in 1...4 { watch.streamIdle(at: (11_000 + UInt64(tick) * 14) * ms) }
        watch.streamFrame(at: 12_000 * ms)
        precondition(watch.nextCheck() == nil, "A frame inside the startup grace starts no episode")
        precondition(!watch.repairDue(at: 12_100 * ms))
        watch.streamFrame(at: 14_000 * ms)
        precondition(watch.repairDue(at: 14_060 * ms), "Three seconds after the first frame the watch works")
    }

    static func continuousMotionNeverAsks() {
        var watch = trustedWatch(endingAt: 15_000 * ms)
        var now: UInt64 = 15_000 * ms
        for frame in 0..<2_000 {
            watch.streamFrame(at: now)
            precondition(!watch.repairDue(at: now + 7 * ms))
            if frame % 3 == 0 { watch.streamIdle(at: now + 4 * ms) }
            now += (frame % 4 == 0 ? 19 : 8) * ms
        }
    }

    /// One request per silence: nothing more is asked while the screen stays still.
    static func aLongStillScreenAsksNothingMore() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        watch.streamFrame(at: 11_000 * ms)
        precondition(watch.repairDue(at: 11_065 * ms))
        for second in 12...600 { precondition(!watch.repairDue(at: UInt64(second) * 1_000 * ms)) }
        precondition(watch.nextCheck() == nil)
    }

    static func repairsAreSpacedAndCapped() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        // Two episodes 120 ms apart: the second is too close to the first repair and is dropped, not delayed.
        watch.streamFrame(at: 11_000 * ms)
        precondition(watch.repairDue(at: 11_060 * ms))
        watch.streamFrame(at: 11_120 * ms)
        precondition(!watch.repairDue(at: 11_180 * ms), "Repairs keep a minimum spacing")
        precondition(watch.nextCheck() == nil, "A refused episode is over: the watch fails closed")
        // An episode every 300 ms, each followed by a healthy tail: the ceiling per minute holds, then the window slides.
        var granted = 0
        var now: UInt64 = 100_000 * ms
        for _ in 0..<150 {
            watch.streamFrame(at: now)
            if watch.repairDue(at: now + 60 * ms) { granted += 1 }
            watch.streamFrame(at: now + 100 * ms)
            for tick in 1...4 { watch.streamIdle(at: now + (100 + UInt64(tick) * 14) * ms) }
            now += 300 * ms
        }
        precondition(granted == Watch.maximumPerMinute, "At most \(Watch.maximumPerMinute) repairs in any minute, got \(granted)")
        now += 61_000 * ms
        watch.streamFrame(at: now)
        precondition(watch.repairDue(at: now + 60 * ms), "The ceiling is a sliding minute")
    }

    /// A repair can provoke a stream frame that is again followed by silence. Without a healthy tail
    /// in between, each further repair must wait twice as long as the one before.
    static func repeatedRepairsWithoutAHealthyTailBackOff() {
        var watch = trustedWatch(endingAt: 20_000 * ms)
        var now: UInt64 = 20_000 * ms
        var grantedAt: [UInt64] = []
        // A frame every 100 ms, never followed by an idle callback, for 20 seconds.
        for _ in 0..<200 {
            watch.streamFrame(at: now)
            if watch.repairDue(at: now + 60 * ms) { grantedAt.append(now + 60 * ms) }
            now += 100 * ms
        }
        let gaps = zip(grantedAt, grantedAt.dropFirst()).map { ($1 - $0) / ms }
        precondition(grantedAt.count >= 3 && grantedAt.count <= 7, "A chain is cut short: \(grantedAt.count) repairs in 20 s")
        precondition(gaps == gaps.sorted() && gaps.first! >= 200 && gaps.last! >= 3_200, "Spacing doubles: \(gaps)")
        // One healthy tail restores the ordinary spacing.
        watch.streamFrame(at: now)
        for tick in 1...4 { watch.streamIdle(at: now + UInt64(tick) * 14 * ms) }
        now += 7_000 * ms
        watch.streamFrame(at: now)
        precondition(watch.repairDue(at: now + 60 * ms))
        watch.streamFrame(at: now + 300 * ms)
        precondition(watch.repairDue(at: now + 360 * ms))
    }

    static func twoFailedRepairsSwitchTheWatchOff() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        func healthyTail(after frame: UInt64) {
            watch.streamFrame(at: frame)
            for tick in 1...4 { watch.streamIdle(at: frame + UInt64(tick) * 14 * ms) }
        }
        watch.streamFrame(at: 11_000 * ms)
        precondition(watch.repairDue(at: 11_060 * ms))
        watch.repairFinished(succeeded: false)
        precondition(!watch.isSwitchedOff, "One failure does not stop the watch")
        healthyTail(after: 15_000 * ms)
        watch.streamFrame(at: 19_000 * ms)
        precondition(watch.repairDue(at: 19_060 * ms))
        watch.repairFinished(succeeded: true)
        healthyTail(after: 22_000 * ms)
        watch.streamFrame(at: 25_000 * ms)
        precondition(watch.repairDue(at: 25_060 * ms))
        watch.repairFinished(succeeded: false)
        precondition(!watch.isSwitchedOff, "A success in between clears the count")
        healthyTail(after: 28_000 * ms)
        watch.streamFrame(at: 31_000 * ms)
        precondition(watch.repairDue(at: 31_060 * ms))
        watch.repairFinished(succeeded: false)
        precondition(watch.isSwitchedOff, "Two failures in a row end the watch for this stream")
        watch.streamFrame(at: 40_000 * ms)
        precondition(watch.nextCheck() == nil && !watch.repairDue(at: 40_500 * ms))
        watch.reset()
        precondition(watch.isSwitchedOff, "A reset does not switch it back on")
    }

    static func aClockThatStepsBackIsIgnored() {
        var watch = trustedWatch(endingAt: 15_000 * ms)
        watch.streamFrame(at: 15_000 * ms)
        precondition(!watch.repairDue(at: 14_000 * ms))
        precondition(watch.repairDue(at: 15_060 * ms), "A later, valid check still works")
    }

    static func resetForgetsTheEpisodeAndRestartsTheGrace() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        watch.streamFrame(at: 11_000 * ms)
        watch.reset()
        precondition(watch.nextCheck() == nil)
        precondition(!watch.repairDue(at: 12_000 * ms))
        // After a blank or suspended stretch the stream starts afresh.
        watch.streamFrame(at: 20_000 * ms)
        precondition(!watch.repairDue(at: 20_100 * ms), "The grace starts again")
        watch.streamFrame(at: 23_000 * ms)
        precondition(watch.repairDue(at: 23_060 * ms), "The idle tail seen before the reset still counts")
    }

    /// A tail is idle callbacks at the stream's own cadence. Four that straggle in prove nothing.
    static func idleCallbacksOutOfCadenceAreNotATail() {
        var watch = Watch(captureIntervalNs: interval124)
        watch.streamFrame(at: 10_000 * ms)
        for tick in 1...8 { watch.streamIdle(at: (10_000 + UInt64(tick) * 45) * ms) }
        watch.streamFrame(at: 15_000 * ms)
        precondition(watch.nextCheck() == nil && !watch.repairDue(at: 15_200 * ms), "No trust from stragglers")
        // Exactly half the silence threshold apart still counts.
        for tick in 1...4 { watch.streamIdle(at: (15_000 + UInt64(tick) * 30) * ms) }
        watch.streamFrame(at: 20_000 * ms)
        precondition(watch.repairDue(at: 20_060 * ms))
    }

    static func aLateIdleCallbackRestartsTheTail() {
        var watch = trustedWatch(endingAt: 11_000 * ms)
        watch.streamFrame(at: 11_000 * ms)
        for offset: UInt64 in [14, 28, 42] { watch.streamIdle(at: (11_000 + offset) * ms) }
        watch.streamIdle(at: 11_090 * ms)                      // 48 ms after the last one: not part of a tail
        precondition(watch.nextCheck() == 11_150 * ms, "Still watched, counted from the late callback")
        for offset: UInt64 in [104, 118, 132] { watch.streamIdle(at: (11_000 + offset) * ms) }
        precondition(watch.nextCheck() != nil, "Three in cadence after the late one are not yet four")
        watch.streamIdle(at: 11_146 * ms)
        precondition(watch.nextCheck() == nil, "Four in cadence settle it")
    }

    /// The tail is what follows a frame. Idle callbacks on their own say nothing about it.
    static func idleCallbacksBeforeAnyFrameProveNothing() {
        var watch = Watch(captureIntervalNs: interval124)
        for tick in 0..<50 { watch.streamIdle(at: (10_000 + UInt64(tick) * 14) * ms) }
        watch.streamFrame(at: 11_000 * ms)
        watch.streamFrame(at: 15_000 * ms)
        precondition(watch.nextCheck() == nil && !watch.repairDue(at: 15_200 * ms))
    }

    /// A repair is a capture request whose picture is never shown: the request itself makes the
    /// stream deliver. Its answer only says how the request ended. The stream stamps its frames
    /// with the time the screen showed them, in microseconds on the request's clock.
    static func theAnswerOfARequestIsJudgedNotShown() {
        let asked: UInt64 = 5_000_000_123
        func outcome(picture: Bool = true, matches: Bool = true, newest: UInt64?) -> Watch.RepairOutcome {
            Watch.repairOutcome(hasPicture: picture, pictureMatchesStream: matches,
                                requestedAtNs: asked, newestStreamTimestampUs: newest)
        }
        precondition(outcome(newest: nil) == .streamStillSilent)
        precondition(outcome(newest: 4_999_999) == .streamStillSilent, "The stream's newest frame is older than the request")
        precondition(outcome(newest: 4_940_000) == .streamStillSilent)
        precondition(outcome(newest: 5_000_000) == .superseded, "The stream delivered content shown at or after the request")
        precondition(outcome(newest: 5_025_000) == .superseded)
        precondition(outcome(picture: false, matches: false, newest: nil) == .failed)
        precondition(outcome(picture: false, matches: false, newest: 5_025_000) == .failed)
        // A picture in another size or colour format is reported as such, whatever the stream did.
        precondition(outcome(matches: false, newest: nil) == .rejected)
        precondition(outcome(matches: false, newest: 5_025_000) == .rejected)
        // Only a request the system did not answer with a picture counts against the watch.
        for answered: Watch.RepairOutcome in [.streamStillSilent, .superseded, .rejected] { precondition(answered.systemAnswered) }
        for unanswered: Watch.RepairOutcome in [.failed, .watchedOnly, .unanswered] { precondition(!unanswered.systemAnswered) }
        precondition(Watch.RepairOutcome.streamStillSilent.rawValue == 1 && Watch.RepairOutcome.failed.rawValue == 2
            && Watch.RepairOutcome.superseded.rawValue == 3 && Watch.RepairOutcome.rejected.rawValue == 4
            && Watch.RepairOutcome.watchedOnly.rawValue == 5 && Watch.RepairOutcome.unanswered.rawValue == 6,
            "The repair log's outcome numbers are fixed")
    }

    /// The documented numbers themselves.
    static func theDocumentedBoundsAreTheOnesInForce() {
        precondition(Watch.startupGraceNs == 3_000 * ms && Watch.minimumSpacingNs == 200 * ms)
        precondition(Watch.maximumPerMinute == 20 && Watch.settledIdleCallbacks == 4 && Watch.failuresThatSwitchOff == 2)
        // The grace ends exactly three seconds after the first frame.
        var early = trustedWatch(endingAt: 20_000 * ms)
        early.reset()
        early.streamFrame(at: 30_000 * ms)
        early.streamFrame(at: 32_999 * ms)
        precondition(early.nextCheck() == nil, "2.999 s after the first frame is still inside the grace")
        early.streamFrame(at: 33_000 * ms)
        precondition(early.nextCheck() != nil)
        // 199 ms after the last repair is refused, 200 ms is granted.
        for (gap, granted) in [(199, false), (200, true)] {
            var watch = trustedWatch(endingAt: 11_000 * ms)
            watch.streamFrame(at: 11_000 * ms)
            precondition(watch.repairDue(at: 11_060 * ms))
            watch.streamFrame(at: 11_100 * ms)
            for tick in 1...4 { watch.streamIdle(at: (11_100 + UInt64(tick) * 5) * ms) }   // a healthy tail: ordinary spacing
            watch.streamFrame(at: (11_060 + UInt64(gap) - 60) * ms)
            precondition(watch.repairDue(at: (11_060 + UInt64(gap)) * ms) == granted, "\(gap) ms after the last repair")
        }
        // The twenty-first repair is refused until a full minute has passed since the first.
        var watch = trustedWatch(endingAt: 100_000 * ms)
        var now: UInt64 = 100_000 * ms
        for _ in 0..<20 {
            watch.streamFrame(at: now)
            precondition(watch.repairDue(at: now + 60 * ms))
            watch.streamFrame(at: now + 100 * ms)
            for tick in 1...4 { watch.streamIdle(at: now + (100 + UInt64(tick) * 14) * ms) }
            now += 1_000 * ms
        }
        let first: UInt64 = 100_060 * ms
        watch.streamFrame(at: first + 59_800 * ms)
        precondition(!watch.repairDue(at: first + 59_900 * ms), "59.9 s after the first of twenty")
        watch.streamFrame(at: first + 59_940 * ms)
        precondition(watch.repairDue(at: first + 60_000 * ms), "a full minute after the first of twenty")
    }

    /// A blank or suspended stream resets the episode. It must not give back what the bounds took away.
    static func aResetKeepsTheBounds() {
        var off = trustedWatch(endingAt: 11_000 * ms)
        for frame: UInt64 in [11_000, 15_000] {
            off.streamFrame(at: frame * ms)
            precondition(off.repairDue(at: (frame + 60) * ms))
            off.repairFinished(succeeded: false)
            off.streamFrame(at: (frame + 1_000) * ms)
            for tick in 1...4 { off.streamIdle(at: (frame + 1_000 + UInt64(tick) * 14) * ms) }
        }
        precondition(off.isSwitchedOff)
        off.reset()
        precondition(off.isSwitchedOff, "A reset does not switch the watch back on")
        off.streamFrame(at: 50_000 * ms)
        off.streamFrame(at: 54_000 * ms)
        precondition(!off.repairDue(at: 54_060 * ms))
        // The ceiling per minute survives a reset too.
        var capped = trustedWatch(endingAt: 100_000 * ms)
        var now: UInt64 = 100_000 * ms
        for _ in 0..<20 {
            capped.streamFrame(at: now)
            precondition(capped.repairDue(at: now + 60 * ms))
            capped.streamFrame(at: now + 100 * ms)
            for tick in 1...4 { capped.streamIdle(at: now + (100 + UInt64(tick) * 14) * ms) }
            now += 1_000 * ms
        }
        capped.reset()
        capped.streamFrame(at: now)
        capped.streamFrame(at: now + 3_000 * ms)
        precondition(!capped.repairDue(at: now + 3_060 * ms), "Twenty in the last minute: still refused after a reset")
    }
}

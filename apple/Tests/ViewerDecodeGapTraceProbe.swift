import Foundation

var pending = ViewerDecodeGapTrace.PendingTiming()
assert(pending.consume() == nil)
pending.set(.init(header: 5_000_000, body: 7_000_000, decrypt: 1_000_000))
let firstTiming = pending.consume()
assert(firstTiming?.header == 5_000_000 && pending.consume() == nil)
pending.set(.init(header: 2, body: 3, decrypt: 4))
pending.set(.init(header: 7, body: 8, decrypt: 9))
assert(pending.consume() == nil && pending.consume() == nil)

let trace = ViewerDecodeGapTrace(sessionStartUptime: 1)
trace.record(completedAt: 1_010_000_000, decodeNanoseconds: 2_000_000,
             receiveTiming: nil, payloadTimestampUs: 15, payloadBytes: 2000, keyframe: false)
trace.record(completedAt: 1_035_000_000, decodeNanoseconds: 2_000_000,
             receiveTiming: nil, payloadTimestampUs: 20, payloadBytes: 2000, keyframe: false)
trace.record(completedAt: 1_061_000_000, decodeNanoseconds: 3_000_000,
             receiveTiming: firstTiming, payloadTimestampUs: 25, payloadBytes: 3000, keyframe: true)
trace.record(completedAt: 1_091_000_000, decodeNanoseconds: 4_000_000,
             receiveTiming: pending.consume(), payloadTimestampUs: 30, payloadBytes: 3100, keyframe: false)
let sample = trace.snapshot(at: 1.09)
assert(sample.completedFrames == 4 && sample.totalGaps == 2 && sample.omittedGaps == 0)
assert(abs(sample.elapsedSeconds - 0.091) < 1e-9)
let matched = sample.frames[0]
assert(matched.gapMs == 26 && matched.headerReadMs == 5 && matched.bodyReadMs == 7 && matched.decryptMs == 1)
assert(matched.decodeMs == 3 && matched.payloadTimestampUs == 25 && matched.payloadBytes == 3000 && matched.keyframe == 1)
assert(matched.previousPayloadTimestampUs == 20)
let missing = sample.frames[1]
assert(missing.gapMs == 30 && missing.headerReadMs == nil && missing.bodyReadMs == nil && missing.decryptMs == nil)
for index in 1...130 {
    trace.record(completedAt: 1_091_000_000 + UInt64(index) * 26_000_000, decodeNanoseconds: 1_000_000,
                 receiveTiming: nil, payloadTimestampUs: UInt64(30 + index), payloadBytes: 100, keyframe: false)
}
let bounded = trace.snapshot(at: 5)
assert(bounded.completedFrames == 134 && bounded.totalGaps == 132 && bounded.frames.count == 128 && bounded.omittedGaps == 4)
trace.close()
trace.record(completedAt: 5_000_000_000, decodeNanoseconds: 1_000_000,
             receiveTiming: nil, payloadTimestampUs: 500, payloadBytes: 100, keyframe: false)
assert(trace.snapshot(at: 5).completedFrames == 134)
let nextSession = ViewerDecodeGapTrace(sessionStartUptime: 5)
nextSession.record(completedAt: 5_050_000_000, decodeNanoseconds: 1_000_000,
                   receiveTiming: nil, payloadTimestampUs: 0, payloadBytes: 100, keyframe: true)
let reset = nextSession.snapshot(at: 5.1)
assert(reset.completedFrames == 1 && reset.totalGaps == 0 && reset.frames.isEmpty)
print("PASS same-frame decode gap association, missing and duplicate timing, bound and session isolation")

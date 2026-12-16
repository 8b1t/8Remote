let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let path = directory.appendingPathComponent("report.json")
let digest = Data(repeating: 0xa9, count: 32)
let timing = ViewerDecodeGapTrace.ReceiveTiming(header: 1_200_000, body: 4_000_000, decrypt: 200_000)

func packet(_ timestamp: UInt64, keyframe: Bool = false) -> VideoPacket {
    VideoPacket(timestampUs: timestamp, width: 640, height: 480, isKeyframe: keyframe, parameterSets: [],
                avcc: Data([0, 0, 0, 1, 0x65]))
}

func readReport() throws -> [String: Any] {
    ViewerTransportReplay.waitForReports()
    return try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
}

func check(_ condition: Bool, _ message: String) {
    precondition(condition, message)
}

private let replay = ViewerTransportReplay(directLAN: false) { path }
replay.writeInitialReport()
check(!replay.begin(runID: 0, limit: 1800, fps: 60, digest: digest), "zero run ID")
check(replay.begin(runID: 120, limit: 1800, fps: 60, digest: digest), "valid begin")
check(replay.record(packet: packet(1, keyframe: true), bytes: 55, timing: timing,
                    receivedAt: 1_000_000_000, parseNanoseconds: 300_000), "first packet")
check(replay.record(packet: packet(18_000), bytes: 25, timing: timing,
                    receivedAt: 1_027_000_000, parseNanoseconds: 350_000), "second packet")
check(replay.finish(count: 2), "receipt count may be below offered slot count")
check(!replay.abort(reason: 4), "finish cannot be overwritten by disconnect")
let complete = try readReport()
check(complete["complete"] as? Bool == true && complete["runID"] as? UInt64 == 120, "current final run ID")
check(complete["frameLimit"] as? Int == 1800 && complete["receivedCount"] as? Int == 2, "offered vs received")
check(complete["receiptGapsOver25Ms"] as? Int == 1 && complete["maximumReceiptGapMs"] as? Double == 27, "receipt gap")
let rows = complete["frames"] as! [[String: Any]]
check(rows[1]["headerReadMs"] as? Double == 1.2 && rows[1]["receiptElapsedMs"] as? Double == 27, "same-frame stages")

private let aborted = ViewerTransportReplay(directLAN: true) { path }
aborted.writeInitialReport()
check(aborted.begin(runID: 121, limit: 600, fps: 60, digest: digest), "new candidate")
check(!aborted.begin(runID: 122, limit: 600, fps: 60, digest: digest), "duplicate begin")
check(!aborted.record(packet: packet(0, keyframe: true), bytes: 55, timing: timing,
                     receivedAt: 1, parseNanoseconds: 1), "zero first timestamp")
check(!aborted.record(packet: packet(10, keyframe: true), bytes: 55, timing: nil,
                     receivedAt: 1, parseNanoseconds: 1), "missing receive timing")
check(!aborted.record(packet: packet(10), bytes: 55, timing: timing,
                     receivedAt: 1, parseNanoseconds: 1), "non-keyframe start")
check(aborted.record(packet: packet(10, keyframe: true), bytes: 55, timing: timing,
                    receivedAt: 1, parseNanoseconds: 1), "valid initial keyframe")
check(!aborted.record(packet: packet(9), bytes: 55, timing: timing,
                     receivedAt: 2, parseNanoseconds: 1), "out-of-order source timestamp")
check(!aborted.finish(count: 2), "inconsistent finish")
check(aborted.abort(reason: 3) && !aborted.finish(count: 1), "abort is terminal")
let incomplete = try readReport()
check(incomplete["complete"] as? Bool == false && incomplete["runID"] as? UInt64 == 121,
      "incomplete current report replaces old complete report")
check(incomplete["terminalReason"] as? Int == 3 && incomplete["receivedCount"] as? Int == 1, "failure state")
print("PASS replay viewer run binding, skipped slots, packet validation, terminal state, and ordered reports")

import Foundation

@main
struct HostFrameTraceProbe {
    static func main() throws {
        let mailbox = HostFrameTraceMailbox<String>()
        let old = mailbox.beginSession()!
        precondition(mailbox.submit("old header", generation: old))
        let takenOld = mailbox.take()!
        let newest = mailbox.beginSession()!
        precondition(!mailbox.isCurrent(takenOld.0))
        precondition(!mailbox.submit("new header", generation: newest))
        precondition(!mailbox.submit("late old stop", generation: old))
        let current = mailbox.take()!
        precondition(current.0 == newest && current.1 == "new header")
        precondition(mailbox.take() == nil)
        precondition(mailbox.submit("new stop", generation: newest))
        precondition(!mailbox.submit("even later old stop", generation: old))
        precondition(mailbox.take()!.1 == "new stop")
        precondition(mailbox.take() == nil)
        var trace = HostFrameTraceBuffer()
        trace.begin(timestamp: 42, captured: 100, submitted: 110)
        trace.begin(timestamp: 42, captured: 999, submitted: 999)
        trace.update(42) { $0.encodeCallbackNs = 120; $0.encodeHandledNs = 121 }
        trace.update(42) { $0.sendEnqueueNs = 130; $0.encodedBytes = 1024; $0.keyframe = 1 }
        // ACK is permitted to precede local completion handling.
        trace.update(42) { $0.decodedACKEntryNs = 140; $0.decodedACKValidatedNs = 141 }
        trace.update(42) { $0.localSendCompletionNs = 139; $0.localSendHandledNs = 150; $0.localSendSucceeded = 1 }
        trace.update(99) { _ in preconditionFailure("Unknown timestamp must not create an entry") }
        precondition(trace.frames.count == 1 && trace.frames[0].capturedNs == 100)
        precondition(trace.frames[0].decodedACKValidatedNs == 141 && trace.frames[0].localSendHandledNs == 150)
        for id in 1...HostFrameTraceBuffer.maximumFrames where id != 42 {
            trace.begin(timestamp: UInt64(id), captured: 100, submitted: 110)
        }
        precondition(trace.frames.count == HostFrameTraceBuffer.maximumFrames)
        trace.begin(timestamp: 99_999, captured: 100, submitted: 110)
        precondition(trace.frames.count == HostFrameTraceBuffer.maximumFrames && trace.omittedFrames == 1)
        trace.update(42) { $0.discarded = 1 }
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trace)) as! [String: Any]
        precondition(object["indices"] == nil && object["omittedFrames"] as? Int == 1)
        let frames = object["frames"] as! [[String: Any]]
        precondition(frames.count == HostFrameTraceBuffer.maximumFrames && frames[0]["timestampUs"] as? Int == 42)
        precondition(frames[0]["discarded"] as? Int == 1)
        print("PASS actual frame trace buffer: bound, exact key, sparse updates, ACK-before-completion and numeric encoding")
    }
}

import Foundation

@main
struct ScrollCommandTraceProbe {
    static func main() throws {
        var env = ["EIGHTREMOTE_SCROLL_COMMAND_TRACE": "1", "EIGHTREMOTE_HOST_DIAGNOSTICS": "1",
                   "EIGHTREMOTE_SCROLL_BENCHMARK_PID": "123", "EIGHTREMOTE_SCROLL_COMMAND_RUN": "1234"]
        precondition(HostScrollCommandTrace(environment: env) != nil)
        for key in Array(env.keys) {
            var missing = env
            missing.removeValue(forKey: key)
            precondition(HostScrollCommandTrace(environment: missing) == nil)
        }
        for bad in ["0", "65536", "01", "-1", "bad"] {
            env["EIGHTREMOTE_SCROLL_COMMAND_RUN"] = bad
            precondition(HostScrollCommandTrace(environment: env) == nil)
        }
        precondition(HostScrollCommandTraceBuffer.displacement(kind: "scroll", dx: 0, dy: 3) == 3)
        precondition(HostScrollCommandTraceBuffer.displacement(kind: "scroll", dx: 0, dy: 999) == 999)
        for value in [-3.0, 0, 1, 3.5, .nan, .infinity] {
            precondition(HostScrollCommandTraceBuffer.displacement(kind: "scroll", dx: 0, dy: value) == nil)
        }
        precondition(HostScrollCommandTraceBuffer.displacement(kind: "text", dx: 0, dy: 3) == nil)
        precondition(HostScrollCommandTraceBuffer.displacement(kind: "scroll", dx: 1, dy: 3) == nil)
        var buffer = HostScrollCommandTraceBuffer()
        var posted = HostScrollCommandTraceBuffer.Record(seq: 10, receivedNs: 100, mainEntryNs: 110, validatedNs: 115, dyPixels: 6)
        posted.postStartNs = 120
        posted.postEndNs = 121
        posted.postedPixels = 6
        posted.finishedNs = 122
        posted.disposition = 1
        buffer.append(posted)
        var denied = posted
        denied.disposition = 2
        buffer.append(denied)
        precondition(buffer.records.map(\.cumulativePostedPixels) == [6, 6])
        for _ in 2..<HostScrollCommandTraceBuffer.maximumRecords { buffer.append(denied) }
        buffer.append(posted)
        precondition(buffer.records.count == 12_000 && buffer.omitted == 1)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(buffer)) as! [String: Any]
        precondition(object["omitted"] as? Int == 1 && object["cumulativePostedPixels"] == nil)
        print("PASS actual scroll-command trace gates, synthetic-only classification, posted-only accumulation and bound")
    }
}

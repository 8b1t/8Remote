@main
struct EncoderCompletionOrderProbe {
    static func main() {
        let ordered = CompletionHarness()
        ordered.pendingEncodes = [1, 2, 3]
        var output: [UInt64] = []
        func completion(_ id: UInt64) -> () -> Void {
            { output.append(id); precondition(ordered.pendingEncodes.removeFirst() == id) }
        }
        ordered.completedEncodes[3] = completion(3)
        ordered.completedEncodes[2] = completion(2)
        ordered.drainEncodedCallbacks()
        precondition(output.isEmpty && ordered.pendingEncodes.count == 3)
        ordered.completedEncodes[1] = completion(1)
        ordered.drainEncodedCallbacks()
        precondition(output == [1, 2, 3] && ordered.pendingEncodes.isEmpty)

        let dropped = CompletionHarness()
        dropped.pendingEncodes = [10, 11, 12]
        var forbiddenOutputs = 0
        dropped.completedEncodes[10] = { dropped.discardDroppedEncode(10) }
        dropped.completedEncodes[12] = { forbiddenOutputs += 1 }
        dropped.drainEncodedCallbacks()
        precondition(dropped.forceKeyframe && dropped.invalidatingEncodes)
        precondition(dropped.pendingEncodes == [11, 12] && dropped.pumpCalls == 0)
        dropped.completedEncodes[11] = { forbiddenOutputs += 1 }
        dropped.drainEncodedCallbacks()
        precondition(forbiddenOutputs == 0 && dropped.pendingEncodes.isEmpty)
        precondition(!dropped.invalidatingEncodes && dropped.forceKeyframe && dropped.pumpCalls == 1)

        let middle = CompletionHarness()
        middle.pendingEncodes = [40, 41, 42]
        var preserved: [UInt64] = []
        middle.completedEncodes[42] = { preconditionFailure("Dependent output survived drop") }
        middle.completedEncodes[41] = { middle.discardDroppedEncode(41) }
        middle.completedEncodes[40] = {
            preserved.append(40)
            precondition(middle.pendingEncodes.removeFirst() == 40)
        }
        middle.drainEncodedCallbacks()
        precondition(preserved == [40] && middle.pendingEncodes.isEmpty)
        precondition(middle.forceKeyframe && !middle.invalidatingEncodes && middle.pumpCalls == 1)

        let first = CompletionHarness()
        first.pendingEncodes = [20]
        first.completedEncodes[20] = { first.discardDroppedEncode(20) }
        first.drainEncodedCallbacks()
        precondition(first.forceKeyframe && !first.invalidatingEncodes && first.pumpCalls == 1)

        // On a still screen a wanted keyframe is made from the last picture. If the encoder refuses that picture,
        // it must not be given the same one again and again.
        let refused = CompletionHarness()
        refused.forceKeyframe = true
        refused.onPump = {
            guard refused.lastRawFrame != nil, refused.pumpCalls < 50 else { return }
            refused.pendingEncodes.append(50)
            refused.completedEncodes[50] = { refused.discardDroppedEncode(50) }
            refused.drainEncodedCallbacks()
        }
        refused.pump()
        precondition(refused.pumpCalls == 2 && refused.forceKeyframe, "A refused picture was encoded \(refused.pumpCalls - 1) times")

        for stop in [true, false] {
            let retired = CompletionHarness()
            retired.pendingEncodes = [30, 31]
            retired.completedEncodes[30] = { preconditionFailure("Retired callback executed") }
            retired.stopped = stop
            retired.failed = !stop
            retired.drainEncodedCallbacks()
            precondition(retired.pendingEncodes == [30, 31] && retired.pumpCalls == 0)
        }
        print("PASS production completion ordering, delayed drop barrier, depth-one recovery, stop/failure guards")
    }
}

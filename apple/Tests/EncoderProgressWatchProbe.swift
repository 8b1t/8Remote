import Foundation

@main
struct EncoderProgressWatchProbe {
    static func main() {
        let limit = EncoderProgressWatch.limitNanoseconds
        // Far above a healthy encode (about 4–30 ms) and no later than the 3 s ACK watchdog.
        precondition(limit >= 1_000_000_000 && limit <= 3_000_000_000)

        // Nothing pending: an old clock never trips, however long the encoder was idle.
        var watch = EncoderProgressWatch()
        precondition(watch.stall(at: 50 * limit, pending: 0) == nil)
        watch.submitted(at: 1_000, idleBefore: true)
        precondition(watch.stall(at: 1_000 + 10 * limit, pending: 0) == nil)

        // One frame held without a callback trips exactly at the limit.
        watch = EncoderProgressWatch()
        watch.submitted(at: 1_000, idleBefore: true)
        precondition(watch.stall(at: 1_000 + limit - 1, pending: 1) == nil)
        precondition(watch.stall(at: 1_000 + limit, pending: 1) == limit)

        // A handled callback is progress, even while later frames stay pending.
        watch.progressed(at: 1_000 + limit / 2)
        precondition(watch.stall(at: 1_000 + limit, pending: 2) == nil)
        precondition(watch.stall(at: 1_000 + limit / 2 + limit, pending: 2) == limit)

        // Submissions queued behind a silent encoder do not hide the stall.
        watch = EncoderProgressWatch()
        watch.submitted(at: 0, idleBefore: true)
        watch.submitted(at: limit - 1, idleBefore: false)
        precondition(watch.stall(at: limit, pending: 2) == limit)

        // A submission into an idle encoder starts a fresh clock.
        watch = EncoderProgressWatch()
        watch.submitted(at: 0, idleBefore: true)
        watch.progressed(at: 10)
        watch.submitted(at: 10 * limit, idleBefore: true)
        precondition(watch.stall(at: 11 * limit - 1, pending: 1) == nil)
        precondition(watch.stall(at: 11 * limit, pending: 1) == limit)

        // A clock reading before the last progress is not a stall.
        precondition(watch.stall(at: 1, pending: 1) == nil)
        print("Encoder progress watch passed")
    }
}

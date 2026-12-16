import Foundation

@main
struct HostInputDeliveryProbe {
    private static func ticket(_ route: HostInputDelivery) -> HostInputDelivery.Ticket {
        guard case .accepted(let ticket) = route.admit() else {
            preconditionFailure("Expected available input slot")
        }
        return ticket
    }

    @MainActor
    static func main() async {
        let route = HostInputDelivery()
        let stale = ticket(route)
        route.controlChanged()
        let disabled = ticket(route)
        route.controlChanged()
        let current = ticket(route)
        precondition(!route.permitsPosting(stale))
        precondition(!route.permitsPosting(disabled))
        precondition(route.permitsPosting(current))
        precondition(!HostInputDelivery().permitsPosting(current))
        for _ in 0..<3 { route.complete() }

        let bounded = HostInputDelivery()
        let inFlight = ticket(bounded)
        for _ in 1..<16 { _ = ticket(bounded) }
        precondition(bounded.permitsPosting(inFlight))
        guard case .overflow = bounded.admit() else { preconditionFailure("Expected overflow") }
        precondition(bounded.didOverflow() && !bounded.permitsPosting(inFlight))
        for _ in 0..<16 { bounded.complete() }
        guard case .retired = bounded.admit() else { preconditionFailure("Overflow must retire route") }

        let mismatchedCompletion = HostInputDelivery()
        _ = ticket(mismatchedCompletion)
        mismatchedCompletion.complete()
        mismatchedCompletion.complete()
        guard case .retired = mismatchedCompletion.admit() else {
            preconditionFailure("Unmatched completion must retire route")
        }

        // No pause/callback below the cap. At the cap, resume only at the low watermark.
        let paced = HostInputDelivery()
        var results: [Bool] = []
        _ = ticket(paced)
        precondition(!paced.pauseIfFull { results.append($0) })
        for _ in 1..<16 { _ = ticket(paced) }
        precondition(paced.pauseIfFull { results.append($0) })
        for _ in 0..<7 { paced.complete() }
        precondition(results.isEmpty)
        paced.complete()
        precondition(results == [true] && paced.resumeReading())
        precondition(!paced.resumeReading())
        for _ in 0..<8 { paced.complete() }
        precondition(results == [true])

        let cancelled = HostInputDelivery()
        let cancelledTicket = ticket(cancelled)
        for _ in 1..<16 { _ = ticket(cancelled) }
        precondition(cancelled.pauseIfFull { results.append($0) })
        cancelled.retire()
        cancelled.retire()
        precondition(results == [true, false])
        precondition(!cancelled.resumeReading() && !cancelled.permitsPosting(cancelledTicket))
        for _ in 0..<16 { cancelled.complete() }
        precondition(results == [true, false])

        // Revocation also wins after drain has queued a successful resume but before
        // the channel consumes it. Buffered input cannot obtain a new control epoch.
        let toggled = HostInputDelivery()
        let oldEpoch = ticket(toggled)
        for _ in 1..<16 { _ = ticket(toggled) }
        var drained = false
        precondition(toggled.pauseIfFull { drained = $0 })
        for _ in 0..<8 { toggled.complete() }
        precondition(drained)
        toggled.controlChanged()
        precondition(!toggled.resumeReading() && !toggled.permitsPosting(oldEpoch))
        guard case .retired = toggled.admit() else { preconditionFailure("Paused toggle must retire") }

        let duplicatePause = HostInputDelivery()
        for _ in 0..<16 { _ = ticket(duplicatePause) }
        var rejected: [Bool] = []
        precondition(duplicatePause.pauseIfFull { rejected.append($0) })
        precondition(duplicatePause.pauseIfFull { rejected.append($0) })
        precondition(rejected == [false, false] && !duplicatePause.isActive())

        var pause = SecureInputReceivePause()
        let start: UInt64 = 1_000
        let deadline = start + SecureInputReceivePause.maximumStallNs
        precondition(pause.begin(token: 1, now: start))
        precondition(!pause.begin(token: 2, now: start))
        precondition(pause.complete(token: 2, now: start) == .ignored)
        precondition(!pause.expire(token: 1, now: deadline - 1))
        precondition(pause.complete(token: 1, now: deadline - 1) == .resume)
        precondition(pause.complete(token: 1, now: deadline - 1) == .ignored)
        precondition(pause.begin(token: 2, now: start))
        precondition(pause.complete(token: 2, now: deadline) == .expired)
        precondition(!pause.expire(token: 2, now: deadline))
        precondition(pause.begin(token: 3, now: start))
        precondition(pause.expire(token: 3, now: deadline))
        precondition(pause.complete(token: 3, now: deadline) == .ignored)
        precondition(pause.begin(token: 4, now: start))
        pause.retire()
        precondition(pause.complete(token: 4, now: start) == .ignored)
        precondition(!pause.expire(token: 4, now: deadline) && !pause.begin(token: 5, now: start))

        let serial = DispatchQueue(label: "input.delivery.probe")
        let ordered = HostInputDelivery()
        let retired = HostInputDelivery()
        let order: [Int] = await withCheckedContinuation { continuation in
            let observed = ObservedOrder()
            serial.async {
                for index in 0..<16 {
                    let item = ticket(ordered)
                    DispatchQueue.main.async {
                        defer { ordered.complete() }
                        guard ordered.permitsPosting(item) else { preconditionFailure("Lost active input") }
                        observed.values.append(index)
                    }
                }
                let delayed = ticket(retired)
                retired.retire()
                DispatchQueue.main.async {
                    defer { retired.complete() }
                    precondition(!retired.permitsPosting(delayed))
                    precondition(!retired.didOverflow())
                    continuation.resume(returning: observed.values)
                }
            }
        }
        precondition(order == Array(0..<16))
        _ = ticket(ordered)
        ordered.complete()
        print("Host input delivery passed bounds, FIFO, epochs, pause/drain, toggle/retire, and timeout token races")
    }

    @MainActor
    private final class ObservedOrder {
        var values: [Int] = []
    }
}

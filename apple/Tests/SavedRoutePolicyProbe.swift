import Foundation

let expected = [1, 2, 4, 8, 15]
for (index, delay) in expected.enumerated() {
    let retry = SavedRoutePolicy.retry(at: 100, index: index, deadline: nil)
    precondition(retry?.0 == delay && retry?.1 == 160)
}
precondition(SavedRoutePolicy.retry(at: 100, index: 5, deadline: nil) == nil)
precondition(SavedRoutePolicy.retry(at: 145, index: 4, deadline: 160) == nil)
precondition(SavedRoutePolicy.retry(at: 144.9, index: 4, deadline: 160)?.1 == 160)
precondition(SavedRoutePolicy.timeout(usingLocal: true) == 1.5)
precondition(SavedRoutePolicy.timeout(usingLocal: false) == 8)
precondition(SavedRoutePolicy.afterClose(kind: .protocolViolation, usingLocal: true, authenticated: false, timedOut: false) == .rejectLocalHint)
precondition(SavedRoutePolicy.afterClose(kind: .protocolViolation, usingLocal: false, authenticated: false, timedOut: false) == .stop)
precondition(SavedRoutePolicy.afterClose(kind: .protocolViolation, usingLocal: true, authenticated: true, timedOut: false) == .stop)
precondition(SavedRoutePolicy.afterClose(kind: .peerStopped, usingLocal: true, authenticated: true, timedOut: false) == .stop)
precondition(SavedRoutePolicy.afterClose(kind: .local, usingLocal: true, authenticated: false, timedOut: false) == .stop)
precondition(SavedRoutePolicy.afterClose(kind: .local, usingLocal: true, authenticated: false, timedOut: true) == .nextCandidate)
precondition(SavedRoutePolicy.afterClose(kind: .transport, usingLocal: true, authenticated: false, timedOut: false) == .nextCandidate)
precondition(SavedRoutePolicy.afterClose(kind: .transport, usingLocal: false, authenticated: true, timedOut: false) == .retry)
print("PASS saved-route retry budget, timeout, authentication failure, and explicit-stop policy")

let v4 = LocalRouteCandidate(address: "192.168.0.2", port: 48732)
let v6 = LocalRouteCandidate(address: "fd80::2", port: 48732)
let offers = SavedRouteOfferMailbox()
precondition(offers.stage([]))
precondition(offers.take() == [])
precondition(!offers.stage([]))
precondition(offers.stage([v4]))
precondition(!offers.stage([v4]))
precondition(!offers.stage([v4, v6]))
precondition(!offers.stage([v6]))
precondition(offers.take() == [v6] && offers.take() == nil)
precondition(!offers.stage([v6]))
precondition(offers.stage([]) && offers.take() == [])
precondition(SavedRoutePolicy.migrationCandidates([v4, v6], attempted: [v4],
                                                  usingLocal: false, alreadyMigrated: false) == [v6, v4])
// A cached local attempt can fail before the host listener or Wi-Fi is ready.
// Once VPN authenticates and advertises that same endpoint, retry it once.
precondition(SavedRoutePolicy.migrationCandidates([v4], attempted: [v4],
                                                  usingLocal: false, alreadyMigrated: false) == [v4])
precondition(SavedRoutePolicy.migrationCandidates([v4], attempted: [v4],
                                                  usingLocal: false, alreadyMigrated: true).isEmpty)
precondition(SavedRoutePolicy.migrationCandidates([], attempted: [v4],
                                                  usingLocal: false, alreadyMigrated: false).isEmpty)
let changedPort = LocalRouteCandidate(address: v4.address, port: 49200)
precondition(SavedRoutePolicy.migrationCandidates([v4, changedPort], attempted: [v4],
                                                  usingLocal: false, alreadyMigrated: false) == [changedPort, v4])
precondition(SavedRoutePolicy.migrationCandidates([v6], attempted: [],
                                                  usingLocal: false, alreadyMigrated: true).isEmpty)
precondition(SavedRoutePolicy.migrationCandidates([v6], attempted: [],
                                                  usingLocal: true, alreadyMigrated: false).isEmpty)
print("PASS consecutive route offers, duplicate coalescing, and single bounded migration including freshly confirmed cached routes")

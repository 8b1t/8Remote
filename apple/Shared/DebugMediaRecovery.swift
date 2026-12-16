#if DEBUG
import Foundation

/// Serialized, bounded decoder admission for an experimental media transport.
struct DebugMediaRecovery {
    enum Action: Equatable {
        case decodeKeyframe(epoch: UInt64, bytes: Data)
        case decodeDependent(epoch: UInt64, ordinal: UInt64, bytes: Data)
        case acknowledgeKeyframe(epoch: UInt64)
        case requestRecovery(afterEpoch: UInt64)
        case close
    }

    private enum RecoveryReason: UInt64 { case gap = 1, capacity = 2, decodeFailure = 3 }
    private(set) var lastRecoveryReason: UInt64 = 0
    private(set) var lastRecoveryCompletedObjects = 0
    struct RecoveryContext {
        let triggeringOrdinal: UInt64
        let decodingOrdinal: UInt64
        let decodeAgeNs: UInt64
        let lowestPendingOrdinal: UInt64
        let highestPendingOrdinal: UInt64
        let missingAgeNs: UInt64
    }
    private(set) var lastRecoveryContext: RecoveryContext?
    private(set) var peakCompletedObjects = 0
    private(set) var reservedSlotDiscards = 0
    private(set) var latePredecessorAdmissions = 0
    private let reorderBurst: Bool
    private let acceptsArrivedPredecessor: Bool
    private(set) var gapRecoveries = 0
    private(set) var capacityRecoveries = 0
    private(set) var decodeFailureRecoveries = 0
    private enum Phase { case bootstrap, keyframe, active, recovery, closed }
    let generation: UUID
    private let maximumCompletedObjects: Int
    private(set) var ignoredObjects = 0
    private(set) var epoch: UInt64 = 0
    private var phase: Phase = .bootstrap
    private var pending: [UInt64: Data] = [:]
    private var decoding: UInt64?
    private var decodeStartedAt: UInt64?
    private var nextOrdinal: UInt64 = 1
    var nextExpectedOrdinal: UInt64 { nextOrdinal }
    private var watermark: UInt64 = 0
    var highestObservedOrdinal: UInt64 { watermark }
    private var missingSince: UInt64?
    private var recoverySince: UInt64?
    private var lastRequest: UInt64?
    private var requested = false
    private var clock: UInt64 = 0
    static let maximumBytes = 2 * 1024 * 1024

    var isSettled: Bool {
        phase == .active && pending.isEmpty && decoding == nil && nextOrdinal > watermark
    }

    /// A repair may race the ordinary arrival without extending the gap deadline.
    func dependentRepairCandidate(at now: UInt64) -> UInt64? {
        guard phase == .active, decoding == nil, let missingSince,
              now >= clock, now >= missingSince,
              now - missingSince >= 15_000_000,
              now - missingSince < 50_000_000,
              pending[nextOrdinal] == nil else { return nil }
        return nextOrdinal
    }

    init(generation: UUID, maximumCompletedObjects: Int = 3, reorderBurst: Bool = false,
         acceptsArrivedPredecessor: Bool = false) {
        precondition(reorderBurst ? maximumCompletedObjects == 8 : [3, 4].contains(maximumCompletedObjects))
        self.reorderBurst = reorderBurst
        self.acceptsArrivedPredecessor = acceptsArrivedPredecessor
        self.generation = generation
        self.maximumCompletedObjects = maximumCompletedObjects
    }

    private mutating func enter(_ generation: UUID, at now: UInt64) -> Bool {
        guard generation == self.generation, phase != .closed else { return false }
        guard now >= clock else { return false }
        clock = now
        return true
    }

    mutating func installKeyframe(generation: UUID, epoch incoming: UInt64, ordinal: UInt64 = 0,
                                  bytes: Data, at now: UInt64) -> [Action] {
        guard enter(generation, at: now) else { return [] }
        if phase == .recovery, let since = recoverySince, now - since >= 3_000_000_000 { return close() }
        guard ordinal == 0, !bytes.isEmpty, bytes.count <= Self.maximumBytes else { return close() }
        guard incoming > epoch, (phase == .bootstrap && incoming == 1) || phase == .recovery || phase == .active else {
            ignoredObjects += 1; return []
        }
        epoch = incoming; phase = .keyframe
        pending.removeAll(); decoding = nil; decodeStartedAt = nil; nextOrdinal = 1; watermark = 0; missingSince = nil
        recoverySince = recoverySince ?? now
        return [.decodeKeyframe(epoch: incoming, bytes: bytes)]
    }

    mutating func keyframeDecoded(generation: UUID, epoch incoming: UInt64, success: Bool,
                                  at now: UInt64) -> [Action] {
        guard enter(generation, at: now), incoming == epoch, phase == .keyframe else { return [] }
        guard let since = recoverySince, now - since < 3_000_000_000, success else { return close() }
        phase = .active; recoverySince = nil; requested = false
        return [.acknowledgeKeyframe(epoch: epoch)]
    }

    mutating func receive(generation: UUID, epoch incoming: UInt64, ordinal: UInt64,
                          bytes: Data, at now: UInt64) -> [Action] {
        guard enter(generation, at: now) else { return [] }
        guard phase == .active, incoming == epoch else { ignoredObjects += 1; return [] }
        // If the actual missing picture is already here, immediately finish the
        // same ordered chain. The timeout still runs at 50 ms if it never arrives.
        let fillsMissingPredecessor = decoding == nil && ordinal == nextOrdinal
        let canAdmitAtDeadline = acceptsArrivedPredecessor && fillsMissingPredecessor
            && (missingSince.map { (50_000_000...60_000_000).contains(now - $0) } ?? false)
        if !reorderBurst, let missingSince, now - missingSince >= 50_000_000, !canAdmitAtDeadline {
            return recover(at: now, reason: .gap, triggeringOrdinal: ordinal)
        }
        guard ordinal > 0, ordinal < UInt64.max, !bytes.isEmpty, bytes.count <= Self.maximumBytes else { return close() }
        guard ordinal >= nextOrdinal, ordinal != decoding, pending[ordinal] == nil else { ignoredObjects += 1; return [] }
        if reorderBurst, !fillsMissingPredecessor, let missingSince, now - missingSince >= 50_000_000 {
            return recover(at: now, reason: .gap, triggeringOrdinal: ordinal)
        }
        // Preserve room for the exact predecessor so reordering alone cannot fill
        // the bounded queue before the object that lets decoding resume.
        if reorderBurst, decoding == nil, ordinal > nextOrdinal, pending.count >= maximumCompletedObjects - 1 {
            watermark = max(watermark, ordinal)
            reservedSlotDiscards += 1; return []
        }
        guard pending.count + (decoding == nil ? 0 : 1) < maximumCompletedObjects else {
            return recover(at: now, reason: .capacity, triggeringOrdinal: ordinal)
        }
        if canAdmitAtDeadline { latePredecessorAdmissions += 1 }
        pending[ordinal] = bytes
        peakCompletedObjects = max(peakCompletedObjects, pending.count + (decoding == nil ? 0 : 1))
        watermark = max(watermark, ordinal)
        return pump(at: now)
    }

    mutating func dependentDecoded(generation: UUID, epoch incoming: UInt64, ordinal: UInt64,
                                   success: Bool, at now: UInt64) -> [Action] {
        guard enter(generation, at: now), phase == .active, incoming == epoch, decoding == ordinal else { return [] }
        guard success else { return recover(at: now, reason: .decodeFailure, triggeringOrdinal: ordinal) }
        decoding = nil; decodeStartedAt = nil; nextOrdinal = ordinal + 1
        return pump(at: now)
    }

    mutating func observeWatermark(generation: UUID, epoch incoming: UInt64, lastOrdinal: UInt64,
                                  at now: UInt64) -> [Action] {
        guard enter(generation, at: now), phase == .active, incoming == epoch else { return [] }
        guard lastOrdinal < UInt64.max else { return close() }
        watermark = max(watermark, lastOrdinal)
        return pump(at: now)
    }

    mutating func tick(generation: UUID, at now: UInt64) -> [Action] {
        guard enter(generation, at: now) else { return [] }
        if phase == .recovery || phase == .keyframe {
            guard let since = recoverySince, now - since < 3_000_000_000 else { return close() }
            if phase == .recovery { return request(at: now) }
        }
        if phase == .active, let missingSince, now - missingSince >= 50_000_000 {
            return recover(at: now, reason: .gap)
        }
        return []
    }

    private mutating func pump(at now: UInt64) -> [Action] {
        guard decoding == nil else { return [] }
        if let bytes = pending.removeValue(forKey: nextOrdinal) {
            decoding = nextOrdinal; decodeStartedAt = now; missingSince = nil
            return [.decodeDependent(epoch: epoch, ordinal: nextOrdinal, bytes: bytes)]
        }
        if watermark >= nextOrdinal { missingSince = missingSince ?? now }
        else { missingSince = nil }
        return []
    }

    private mutating func recover(at now: UInt64, reason: RecoveryReason, triggeringOrdinal: UInt64 = 0) -> [Action] {
        guard phase != .recovery else { return request(at: now) }
        lastRecoveryReason = reason.rawValue
        lastRecoveryCompletedObjects = pending.count + (decoding == nil ? 0 : 1)
        lastRecoveryContext = RecoveryContext(triggeringOrdinal: triggeringOrdinal, decodingOrdinal: decoding ?? 0,
            decodeAgeNs: decodeStartedAt.map { now - $0 } ?? 0, lowestPendingOrdinal: pending.keys.min() ?? 0,
            highestPendingOrdinal: pending.keys.max() ?? 0, missingAgeNs: missingSince.map { now - $0 } ?? 0)
        switch reason {
        case .gap: gapRecoveries += 1
        case .capacity: capacityRecoveries += 1
        case .decodeFailure: decodeFailureRecoveries += 1
        }
        phase = .recovery; pending.removeAll(); decoding = nil; decodeStartedAt = nil; missingSince = nil
        recoverySince = now; requested = false
        return request(at: now)
    }

    private mutating func request(at now: UInt64) -> [Action] {
        guard !requested, lastRequest.map({ now - $0 >= 250_000_000 }) ?? true else { return [] }
        requested = true; lastRequest = now
        return [.requestRecovery(afterEpoch: epoch)]
    }

    private mutating func close() -> [Action] {
        phase = .closed; pending.removeAll(); decoding = nil; decodeStartedAt = nil
        return [.close]
    }
}
#endif

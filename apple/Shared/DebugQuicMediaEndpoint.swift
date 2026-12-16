#if DEBUG
import CryptoKit
import Foundation
import Network

/// Synthetic, pinned-QUIC recovery pilot. It is not a MoQT wire implementation.
final class DebugQuicMediaEndpoint: @unchecked Sendable {
    enum EndReason: Int {
        case complete = 0, unspecifiedFailure, callerStopped, sceneInactive, sceneBackground, viewDisappeared
        case transportFailure, protocolFailure, startupTimeout, keyframeTimeout, overallTimeout, recoveryClosed, sendFailure
    }
    typealias Decode = (VideoPacket, Bool, @escaping (Bool, Double) -> Void) -> Void
    typealias HedgeKeyframe = (Data, @escaping (Bool) -> Void) -> Void

    private struct PendingIDRHedge {
        let epoch: UInt64
        let deadline: UInt64
        let bytes: Data
        var primaryProcessed = false
    }

    private let queue = DispatchQueue(label: "8Remote.quic-media", qos: .userInteractive)
    private let io = DispatchQueue(label: "8Remote.quic-media-report", qos: .utility)
    private let config: DebugDatagramConfiguration
    private let environment: [String: String]
    private let fixture: TransportReplayFixture?
    private let output: URL
    private let decode: Decode?
    private let decodedCreditsEnabled: Bool
    private let acceptsArrivedPredecessor: Bool
    private var liveDecodedFeedback: ((UInt64) -> Void)?
    private struct UnacknowledgedDependent {
        let timestampUs: UInt64
        let submittedNs: UInt64
        let repairBytes: Data?
    }
    private var liveUnacknowledgedDependents: [UInt64: UnacknowledgedDependent] = [:]
    private var lastLiveDecodedOrdinal: UInt64 = 0
    private var decodedCreditsSent = 0, decodedCreditsReceived = 0
    private var peakLiveUnacknowledgedDependents = 0
    private let dependentRepairEnabled: Bool
    private let dependentRepairAdjacentEnabled: Bool
    private var lastDependentRepairRequested: (epoch: UInt64, ordinal: UInt64, time: UInt64, adjacent: Bool)?
    private var lastDependentRepairAdmittedNs: UInt64?
    private var lastDependentRepairServed: (epoch: UInt64, ordinal: UInt64)?
    private var dependentRepairSendInFlight = false
    private var dependentRepairRequestsSent = 0, dependentRepairResponsesSent = 0, dependentRepairAdmitted = 0
    private var dependentRepairAdjacentRequestsSent = 0
    private var dependentRepairRecords: [[String: UInt64]] = []
    private let xorNonblockingEnabled: Bool
    private var parityDatagramInFlight = false
    private var parityDatagramsSuppressed = 0
    private var parityDatagramSendFailures = 0
    private let xorParityEnabled: Bool
    private var parityDatagramsSent = 0
    private var parityRecoveredObjects = 0
    private var parityRecoveryRecords: [[String: UInt64]] = []
    private var omittedParityRecoveryRecords = 0
    private let pacesLiveDatagrams: Bool
    private let fragmentPacingWindowUs: UInt64
    private let fragmentPacingOnPressure: Bool
    private var fragmentPacingPressureStartedNs: UInt64?
    private var fragmentPacingPressureEntered = 0, fragmentPacingPressureExited = 0
    private var fragmentPacingPressureNanosecondsTotal: UInt64 = 0
    private var fragmentPacingEligibleFramesUnderPressure = 0
    private var fragmentPacedFrames = 0, fragmentPacingSleeps = 0
    private var fragmentPacingDelayNanosecondsTotal: UInt64 = 0
    private var fragmentPacingMaximumDelayNanoseconds: UInt64 = 0
    private var fragmentPacingMaximumLatenessNanoseconds: UInt64 = 0
    private var fragmentDispatchSpans = 0
    private var fragmentDispatchSpanNanosecondsTotal: UInt64 = 0
    private let liveSource: Bool
    private let liveMode: Bool
    private static let scrollShadowFrameID: UInt64 = 2 // 1 is association; media frames carry a positive epoch.
    private static let scrollShadowRecordLimit = 4096
    private let scrollShadowRun: UInt16?
    private let scrollShadowSlots = DispatchSemaphore(value: 8)
    private let scrollShadowAdmissionLock = NSLock()
    private var scrollShadowAdmissionSkipped = 0
    private var scrollShadowRecords: [[String: UInt64]] = []
    private var scrollShadowSequences: Set<UInt64> = []
    private var scrollShadowDuplicates = 0, scrollShadowOmitted = 0
    private var scrollShadowSkipped = 0, scrollShadowSendFailures = 0
    private let onEnd: ((EndReason) -> Void)?
    private var lastReport: UInt64 = 0
    private let sourceReady: (() -> Void)?
    private let requestKeyframe: (() -> Void)?
    private var needsLiveKeyframe = true
    private var liveKeyCompletion: ((Int?) -> Void)?
    private var liveKeyBytes = 0
    private var liveLocalSuppressions = 0
    private var liveDependentOffered = 0
    private var liveSubmissionFailures = 0
    private var isSender: Bool { fixture != nil || liveSource }
    private let injectLoss: Bool
    private let liveLossOrdinal: Int
    private let idrReceiveCredit: Int?
    private let idrIncrementalRead: Bool
    private let requestsIDRPriority: Bool
    private let idrHedgeEnabled: Bool
    private let idrHedgeWaitsForDecodedACK: Bool
    private let idrHedgeDelayMilliseconds: UInt64
    private let hedgeKeyframe: HedgeKeyframe?
    private let delaysTestIDR: Bool
    private let measuresIDRStages: Bool
    private let completedCapacity: Int
    private let reorderBurst: Bool
    private let generation = UUID()
    private var recovery: DebugMediaRecovery!
    private var listener: NWListener?
    private var datagramListener: NWListener?
    private var group: NWConnectionGroup?
    private var channel: SecureChannel?
    private var datagram: NWConnection?
    private var timer: DispatchSourceTimer?
    private var pacer: DispatchSourceTimer?
    private var sealer: DebugDatagramCodec.Sealer
    private var opener: DebugDatagramCodec.Opener
    private var assembly = DebugDatagramCodec.Reassembler()
    private var previousExpired = 0
    private var pendingReliableResume: ((Bool) -> Void)?
    private var digest = Data(repeating: 0, count: 32)
    private var started: UInt64 = 0
    private var measurementStarted: UInt64?
    private var lastWatermark: UInt64 = 0
    private var keySentAt: UInt64?
    private var recoveryStarted: UInt64?
    private var firstDecoded: UInt64?
    private var lastDecoded: UInt64?
    private var finishingAt: UInt64?
    private var finishReceivedAt: UInt64?
    private var epoch: UInt64 = 0, ordinal: UInt64 = 0
    private var lastRequestedEpoch: UInt64 = 0
    private var recoveredEpoch: UInt64 = 0
    private var injectedEpoch: UInt64 = 0, injectedOrdinal: UInt64 = 0, injectionHostUptimeNs: UInt64 = 0
    private var injectedDatagrams = 0
    private var recoveryReceivedUptimeNs: UInt64?
    private var pendingIDRReceiveTiming: SecureChannel.VideoReceiveTiming?
    private var idrStages: [UInt64: [String: UInt64]] = [:]
    private var idrPriorityApplied = false
    private var pendingIDRHedge: PendingIDRHedge?
    private var idrHedgeInFlight = false
    private var idrFingerprints: [UInt64: SHA256.Digest] = [:]
    private var idrHedgesSent = 0, idrHedgeAccepted = 0, idrHedgeDuplicates = 0, idrHedgeFailures = 0
    private var idrHedgesAfterPrimaryProcessed = 0
    private var recoveryRecords: [[String: UInt64]] = []
    private var omittedRecoveryRecords = 0
    private var frameCount = 0
    private var timestamp: UInt64 = 0
    private var inFlight = 0
    private var channelReady = false, datagramReady = false, helloSent = false
    private var datagramAuthenticated = false
    private var lastDatagramHello: UInt64 = 0
    private var authenticated = false, beginReceived = false, waitingKeyACK = true
    private var stopped = false, finishSent = false, finishReceived = false, doneSent = false
    private var endReason = EndReason.complete
    private var offered = 0, skipped = 0, epochsSent = 0, keyframesSent = 0, keyframesDecoded = 0, keyACKs = 0
    private var skippedKey = 0, skippedAdmission = 0, skippedSchedule = 0, skippedBoundary = 0
    private var requestsSent = 0, requestsReceived = 0, injected = 0
    private var dependentSent = 0, dependentCompleted = 0, dependentDecoded = 0, afterRecovery = 0
    private var fragmentsReceived = 0, fragmentsSent = 0, discarded = 0, decodeErrors = 0, sendFailures = 0
    private var decodeTotal = 0.0, decodeMaximum = 0.0, gapMaximum = 0.0, decodeGaps = 0
    private var initialKeyframeMs = 0.0, recoveryMaximumMs = 0.0

    init(environment: [String: String], fixture: TransportReplayFixture?, reportURL: URL,
         allowLoopbackForTesting: Bool = false, decode: Decode? = nil,
         liveSource: Bool = false, liveMode: Bool = false, hedgeKeyframe: HedgeKeyframe? = nil,
         onReady: (() -> Void)? = nil, requestKeyframe: (() -> Void)? = nil,
         onEnd: ((EndReason) -> Void)? = nil) throws {
        guard environment["EIGHTREMOTE_QUIC_MEDIA_PROBE"] == "1",
              environment["EIGHTREMOTE_DATAGRAM_PROBE"] == nil,
              [nil, "0", "1"].contains(environment["EIGHTREMOTE_MEDIA_INJECT_LOSS"]),
              fixture != nil || decode != nil || liveSource else { throw RemoteError.invalid("Invalid QUIC media diagnostic configuration.") }
        let parityFlag = environment["EIGHTREMOTE_QUIC_LIVE_XOR_PARITY"]
        guard parityFlag == nil || (parityFlag == "1" && liveMode && fixture == nil
            && environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
            && (!liveSource || environment["EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS"] == "1")) else {
            throw RemoteError.invalid("XOR parity requires the guarded paced live-media trial.")
        }
        xorParityEnabled = parityFlag == "1"
        let nonblockingFlag = environment["EIGHTREMOTE_QUIC_XOR_NONBLOCKING"]
        guard nonblockingFlag == nil || (nonblockingFlag == "1" && parityFlag == "1" && liveSource
            && environment["EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS"] == "1") else {
            throw RemoteError.invalid("Nonblocking parity requires the guarded paced XOR sender.")
        }
        xorNonblockingEnabled = nonblockingFlag == "1"
        let reorderFlag = environment["EIGHTREMOTE_QUIC_LIVE_REORDER_BURST"]
        let reorderEnabled = reorderFlag == "1"
        guard reorderFlag == nil || (reorderEnabled && liveMode && !liveSource && fixture == nil
            && environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"),
              let capacity = Int(environment["EIGHTREMOTE_MEDIA_COMPLETED_CAPACITY"] ?? "3"),
              reorderEnabled ? capacity == 8 : [3, 4].contains(capacity) else {
            throw RemoteError.invalid("Invalid completed media object capacity.")
        }
        let decodedFlag = environment["EIGHTREMOTE_QUIC_DECODED_CREDITS"]
        guard decodedFlag == nil || (decodedFlag == "1" && liveMode && fixture == nil
            && parityFlag == "1" && !reorderEnabled && capacity == 4
            && environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
            && (!liveSource || environment["EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS"] == "1")) else {
            throw RemoteError.invalid("Decoded credits require the guarded paced four-object XOR trial.")
        }
        decodedCreditsEnabled = decodedFlag == "1"
        let arrivedFlag = environment["EIGHTREMOTE_QUIC_ACCEPT_ARRIVED_PREDECESSOR"]
        guard arrivedFlag == nil || (arrivedFlag == "1" && decodedFlag == "1" && !liveSource) else {
            throw RemoteError.invalid("Arrived predecessor handling requires the guarded decoded-credit receiver.")
        }
        acceptsArrivedPredecessor = arrivedFlag == "1"
        completedCapacity = capacity
        reorderBurst = reorderEnabled
        var configuration = environment
        configuration["EIGHTREMOTE_DATAGRAM_PROBE"] = "1"
        config = try DebugDatagramConfiguration(environment: configuration, allowLoopbackForTesting: allowLoopbackForTesting)
        guard config.port.rawValue < UInt16.max else { throw RemoteError.invalid("Media diagnostic needs two adjacent private ports.") }
        guard !liveSource || (liveMode && fixture == nil && requestKeyframe != nil),
              !liveMode || fixture == nil else { throw RemoteError.invalid("Invalid live media role.") }
        self.liveSource = liveSource; self.liveMode = liveMode
        if let requested = environment["EIGHTREMOTE_QUIC_SCROLL_SHADOW"] {
            guard requested == "1", liveMode, fixture == nil, decodedCreditsEnabled, xorParityEnabled,
                  environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1",
                  environment["EIGHTREMOTE_SCROLL_FLOATING_FIXTURE"] == "1",
                  environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1",
                  let text = environment["EIGHTREMOTE_SCROLL_COMMAND_RUN"],
                  let run = UInt16(text), run > 0, String(run) == text,
                  liveSource ? environment["EIGHTREMOTE_HOST_DIAGNOSTICS"] == "1" :
                      (environment["EIGHTREMOTE_SCROLL_RESPONSE_RUN"] == text &&
                       environment["EIGHTREMOTE_SCROLL_BENCHMARK_SECONDS"] == "45") else {
                throw RemoteError.invalid("Scroll shadow requires the guarded credited Native scroll trial.")
            }
            scrollShadowRun = run
        } else {
            scrollShadowRun = nil
        }
        pacesLiveDatagrams = liveSource && environment["EIGHTREMOTE_LIVE_MEDIA_PACE_DATAGRAMS"] == "1"
        if let window = environment["EIGHTREMOTE_QUIC_FRAGMENT_PACING_WINDOW_US"] {
            guard ["2000", "4000"].contains(window), let microseconds = UInt64(window),
                  pacesLiveDatagrams, liveMode, fixture == nil, decodedCreditsEnabled, xorNonblockingEnabled,
                  environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1",
                  environment["EIGHTREMOTE_SCROLL_FLOATING_FIXTURE"] == "1", scrollShadowRun == nil else {
                throw RemoteError.invalid("Fragment pacing requires the guarded credited Native XOR sender.")
            }
            fragmentPacingWindowUs = microseconds
        } else {
            fragmentPacingWindowUs = 0
        }
        let pressurePacing = environment["EIGHTREMOTE_QUIC_FRAGMENT_PACING_ON_PRESSURE"]
        guard pressurePacing == nil || (pressurePacing == "1" && fragmentPacingWindowUs == 2000) else {
            throw RemoteError.invalid("Pressure-based fragment pacing requires the guarded 2 ms sender.")
        }
        fragmentPacingOnPressure = pressurePacing == "1"
        let repair = environment["EIGHTREMOTE_QUIC_DEPENDENT_REPAIR"]
        guard repair == nil || (repair == "1" && liveMode && fixture == nil && decodedCreditsEnabled
              && xorParityEnabled && (!liveSource || xorNonblockingEnabled) && fragmentPacingWindowUs == 0
              && scrollShadowRun == nil && environment["EIGHTREMOTE_QUIC_IDR_HEDGE"] == "1"
              && environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
              && environment["EIGHTREMOTE_SCROLL_FLOATING_FIXTURE"] == "1") else {
            throw RemoteError.invalid("Dependent repair requires the guarded unpaced Native XOR trial.")
        }
        dependentRepairEnabled = repair == "1"
        let adjacentRepair = environment["EIGHTREMOTE_QUIC_DEPENDENT_REPAIR_ADJACENT"]
        guard adjacentRepair == nil || (adjacentRepair == "1" && dependentRepairEnabled) else {
            throw RemoteError.invalid("Adjacent dependent repair requires the guarded repair mode.")
        }
        dependentRepairAdjacentEnabled = adjacentRepair == "1"
        self.onEnd = onEnd; sourceReady = onReady; self.requestKeyframe = requestKeyframe
        self.environment = environment; self.fixture = fixture; output = reportURL; self.decode = decode
        injectLoss = environment["EIGHTREMOTE_MEDIA_INJECT_LOSS"] == "1"
        measuresIDRStages = liveMode && environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
        let creditFlag = environment["EIGHTREMOTE_QUIC_IDR_RECEIVE_CREDIT"]
        let incrementalFlag = environment["EIGHTREMOTE_QUIC_IDR_INCREMENTAL_READ"]
        let priorityFlag = environment["EIGHTREMOTE_QUIC_IDR_PRIORITY"]
        let hedgeFlag = environment["EIGHTREMOTE_QUIC_IDR_HEDGE"]
        let waitsForDecodedACK = environment["EIGHTREMOTE_QUIC_IDR_HEDGE_UNTIL_ACK"]
        let hedgeDelay = environment["EIGHTREMOTE_QUIC_IDR_HEDGE_DELAY_MS"]
        let lateLoss = environment["EIGHTREMOTE_QUIC_IDR_LATE_LOSS"]
        let testDelay = environment["EIGHTREMOTE_QUIC_IDR_TEST_DELAY"]
        guard creditFlag == nil || (measuresIDRStages && creditFlag == "1"),
              incrementalFlag == nil || (measuresIDRStages && incrementalFlag == "1"),
              priorityFlag == nil || (measuresIDRStages && liveSource && priorityFlag == "1"),
              (hedgeFlag == nil || hedgeFlag == "0")
                ? hedgeKeyframe == nil
                : (measuresIDRStages && hedgeFlag == "1" && liveSource == (hedgeKeyframe != nil)),
              testDelay == nil || (measuresIDRStages && liveSource && injectLoss && testDelay == "1"),
              lateLoss == nil || (measuresIDRStages && liveSource && injectLoss && lateLoss == "1") else {
            throw RemoteError.invalid("IDR comparison requires the guarded live-media scroll trial.")
        }
        idrReceiveCredit = creditFlag == "1" ? 4 * 1024 * 1024 : nil
        idrIncrementalRead = incrementalFlag == "1"
        requestsIDRPriority = priorityFlag == "1"
        idrHedgeEnabled = hedgeFlag == "1"
        guard waitsForDecodedACK == nil || (waitsForDecodedACK == "1" && hedgeFlag == "1"
                && liveSource && decodedFlag == "1" && measuresIDRStages) else {
            throw RemoteError.invalid("Decoded-ACK keyframe fallback requires the guarded decoded-credit sender.")
        }
        idrHedgeWaitsForDecodedACK = waitsForDecodedACK == "1"
        guard hedgeDelay == nil || (hedgeDelay == "80" && idrHedgeWaitsForDecodedACK) else {
            throw RemoteError.invalid("Early keyframe fallback requires the guarded decoded-ACK trial.")
        }
        idrHedgeDelayMilliseconds = hedgeDelay == "80" ? 80 : 120
        self.hedgeKeyframe = hedgeKeyframe
        delaysTestIDR = testDelay == "1"
        liveLossOrdinal = lateLoss == "1" ? 1_000 : (environment["EIGHTREMOTE_TYPING_BENCHMARK_RUN"] == nil ? 120 : 360)
        sealer = try .init(secret: config.secret, runID: config.runID, direction: (fixture != nil || liveSource) ? .hostToViewer : .viewerToHost)
        opener = try .init(secret: config.secret, runID: config.runID, direction: (fixture != nil || liveSource) ? .viewerToHost : .hostToViewer, permitsParity: xorParityEnabled)
        recovery = DebugMediaRecovery(generation: generation, maximumCompletedObjects: capacity,
                                      reorderBurst: reorderEnabled, acceptsArrivedPredecessor: acceptsArrivedPredecessor)
        if liveMode {
            let mode = dependentRepairEnabled ? "8Remote/live-media/repair/v1"
                : (decodedCreditsEnabled ? "8Remote/live-media/credits/v1" : "8Remote/live-media/v1")
            digest = Data(mode.utf8); digest.append(Data(repeating: 0, count: 32 - digest.count)); frameCount = 1800
        }
        if let fixture {
            guard [600, 1800].contains(fixture.packets.count), fixture.packets.dropFirst().allSatisfy({ !$0.isKeyframe && $0.parameterSets.isEmpty }) else {
                throw RemoteError.invalid("Media pilot requires a single bounded GOP fixture.")
            }
            digest = fixture.digest; frameCount = fixture.packets.count
        }
    }

    /// Install before start. Feedback is delivered on the endpoint queue after authenticated decode acknowledgement.
    func installLiveDecodedFeedback(_ callback: @escaping (UInt64) -> Void) {
        queue.async { self.liveDecodedFeedback = callback }
    }

    var isStopped: Bool { queue.sync { stopped } }
    func stop(reason: EndReason = .callerStopped) { queue.async { self.end(false, reason: reason) } }
    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    func start() throws {
        let parameters = try !isSender
            ? QuicReplayTransport.clientParameters(environment: environment, receiveCredit: idrReceiveCredit)
            : QuicReplayTransport.serverParameters(environment: environment, receiveCredit: idrReceiveCredit)
        if requestsIDRPriority {
            parameters.serviceClass = .interactiveVideo
        }
        let datagramParameters = try !isSender ? QuicReplayTransport.clientParameters(environment: environment) :
            QuicReplayTransport.serverParameters(environment: environment)
        guard let options = datagramParameters.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options else {
            throw RemoteError.invalid("QUIC options unavailable.")
        }
        options.isDatagram = true; options.maxDatagramFrameSize = 1200
        let datagramPort = NWEndpoint.Port(rawValue: config.port.rawValue + 1)!
        if isSender {
            parameters.requiredLocalEndpoint = .hostPort(host: .init(config.host), port: config.port)
            datagramParameters.requiredLocalEndpoint = .hostPort(host: .init(config.host), port: datagramPort)
            if config.host != "127.0.0.1" {
                parameters.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
                datagramParameters.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
            }
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionGroupHandler = { [weak self] group in self?.attachGroup(group) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.end(false, reason: .transportFailure) }
            }
            listener.start(queue: queue)
            let datagramListener = try NWListener(using: datagramParameters)
            self.datagramListener = datagramListener
            datagramListener.newConnectionHandler = { [weak self] peer in self?.attachChild(peer, isDatagram: true) }
            datagramListener.stateUpdateHandler = { [weak self] state in if case .failed = state { self?.end(false, reason: .transportFailure) } }
            datagramListener.start(queue: queue)
        } else {
            let stream = NWConnection(host: .init(config.host), port: config.port, using: parameters)
            let datagram = NWConnection(host: .init(config.host), port: datagramPort, using: datagramParameters)
            queue.async { self.attachChild(stream, isDatagram: false); self.attachChild(datagram, isDatagram: true) }
        }
        queue.async {
            self.started = self.now
            self.writeReport(false)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer; timer.resume()
        }
    }

    private func attachGroup(_ candidate: NWConnectionGroup) {
        guard group == nil, !stopped else { candidate.cancel(); return }
        group = candidate
        candidate.newConnectionHandler = { [weak self] peer in self?.attachChild(peer, isDatagram: false) }
        candidate.stateUpdateHandler = { [weak self] state in if case .failed = state { self?.end(false, reason: .transportFailure) } }
        candidate.start(queue: queue)
    }

    private func attachChild(_ peer: NWConnection, isDatagram: Bool) {
        guard !stopped else { peer.cancel(); return }
        if isDatagram {
            guard datagram == nil else { peer.cancel(); return }
            datagram = peer
            peer.stateUpdateHandler = { [weak self, weak peer] state in
                guard let self, let peer, !self.stopped else { return }
                switch state {
                case .ready:
                    guard let metadata = peer.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                          metadata.usableDatagramFrameSize >= 1188 else { self.end(false); return }
                    self.datagramReady = true; self.receiveDatagram(peer); self.tryHello()
                case .failed: self.end(false, reason: .transportFailure)
                default: break
                }
            }
            peer.start(queue: queue)
        } else {
            guard channel == nil else { peer.cancel(); return }
            idrPriorityApplied = peer.parameters.serviceClass == .interactiveVideo
            // The live session's control connection owns the channel trace file.
            let channel = SecureChannel(connection: peer, role: !isSender ? .viewer : .host,
                                        secret: config.secret, traceDiagnostics: !liveMode,
                                        incrementalLargeReads: idrIncrementalRead && !isSender)
            self.channel = channel
            if measuresIDRStages, !isSender {
                channel.onVideoReceiveTiming = { [weak self] timing in
                    self?.queue.async { self?.pendingIDRReceiveTiming = timing }
                }
            }
            channel.onReady = { [weak self] in self?.queue.async { self?.channelReady = true; self?.tryHello() } }
            channel.onMessage = { [weak self] message in self?.queue.async { self?.message(message) } }
            channel.onVideo = { [weak self] bytes, resume in
                guard let self else { resume(false); return }
                self.queue.async { self.receiveKeyframe(bytes, resume: resume) }
            }
            channel.onClose = { [weak self] _ in self?.queue.async {
                guard let self else { return }
                if !self.stopped { self.end(!self.isSender && self.doneSent, reason: .transportFailure) }
            } }
            channel.start()
        }
    }

    private func tryHello() {
        guard !isSender, channelReady, datagramAuthenticated, !helloSent else { return }
        helloSent = true; sendControl(.hello, epoch: 0, ordinal: 0, counter: UInt64(config.seconds))
    }

    private func sendControl(_ kind: DebugQuicMediaControl.Kind, epoch: UInt64, ordinal: UInt64, counter: UInt64 = 0,
                             completion: (() -> Void)? = nil) {
        do {
            let data = try DebugQuicMediaControl(kind: kind, runID: config.runID, digest: (kind == .hello ? Data(repeating: 0, count: 32) : digest),
                                               epoch: epoch, ordinal: ordinal, counter: counter).encode()
            channel?.send(.status(data)) { [weak self] success in self?.queue.async {
                guard let self, !self.stopped else { return }
                if !success { self.sendFailures += 1; self.end(false, reason: .sendFailure) } else { completion?() }
            } }
        } catch { end(false) }
    }

    private func message(_ message: ChannelMessage) {
        guard !stopped else { return }
        do {
            switch message {
            case .status(let data):
                if DebugQuicDependentRepair.matches(data) {
                    try receiveDependentRepair(data)
                    return
                }
                let value = try DebugQuicMediaControl.decode(data)
                guard value.runID == config.runID else { throw RemoteError.invalid("Wrong diagnostic run.") }
                if isSender, value.kind == .hello {
                    guard !authenticated, datagramAuthenticated, value.digest == Data(repeating: 0, count: 32), value.epoch == 0,
                          value.ordinal == 0, value.counter == UInt64(config.seconds) else { throw RemoteError.invalid("Invalid hello.") }
                    authenticated = true
                    sendControl(.begin, epoch: 0, ordinal: UInt64(frameCount - 1), counter: UInt64(config.seconds))
                    if liveSource { sourceReady?(); requestKeyframe?() } else { sendKeyframe() }
                } else if !isSender, value.kind == .begin {
                    guard !beginReceived, value.epoch == 0, [599, 1799].contains(value.ordinal),
                          value.counter == UInt64(config.seconds), value.digest != Data(repeating: 0, count: 32),
                          !liveMode || value.digest == digest else {
                        throw RemoteError.invalid("Invalid begin.")
                    }
                    beginReceived = true; authenticated = true; digest = value.digest; frameCount = Int(value.ordinal + 1)
                    keySentAt = now
                } else {
                    guard authenticated, value.digest == digest else { throw RemoteError.invalid("Unauthenticated media control.") }
                    try control(value)
                }
            case .pong: break
            default: throw RemoteError.invalid("Unexpected media pilot message.")
            }
        } catch { end(false, reason: .protocolFailure) }
    }

    func receiveHedgedKeyframe(_ bytes: Data, resume: @escaping (Bool) -> Void) {
        queue.async {
            guard self.idrHedgeEnabled, !self.isSender else { resume(false); return }
            self.receiveKeyframe(bytes, viaHedge: true, resume: resume)
        }
    }

    private func receiveKeyframe(_ bytes: Data, viaHedge: Bool = false, resume: @escaping (Bool) -> Void) {
        guard !stopped, fixture == nil, beginReceived else { resume(false); end(false); return }
        let timing = viaHedge ? nil : pendingIDRReceiveTiming
        if !viaHedge { pendingIDRReceiveTiming = nil }
        do {
            let object = try DebugQuicMediaObject.decodeKeyframe(bytes)
            if idrHedgeEnabled {
                let fingerprint = SHA256.hash(data: bytes)
                if let accepted = idrFingerprints[object.epoch] {
                    guard accepted == fingerprint else { throw RemoteError.invalid("Conflicting reliable keyframe.") }
                    idrHedgeDuplicates += 1
                    if !viaHedge, let timing {
                        idrStages[object.epoch]?["latePrimaryBodyCompletedUptimeNs"] = timing.bodyCompletedUptimeNs
                    }
                    resume(true)
                    return
                }
                if idrFingerprints.count >= 16, let oldest = idrFingerprints.keys.min() {
                    idrFingerprints.removeValue(forKey: oldest)
                }
                idrFingerprints[object.epoch] = fingerprint
            }
            guard pendingReliableResume == nil, !doneSent, object.epoch > recovery.epoch else {
                throw RemoteError.invalid("Repeated reliable keyframe.")
            }
            guard !viaHedge || recoveryStarted != nil else { throw RemoteError.invalid("Unexpected hedged keyframe.") }
            if viaHedge { idrHedgeAccepted += 1 }
            if measuresIDRStages, idrStages.count < 64 {
                idrStages[object.epoch] = [
                    "epoch": object.epoch, "timestampUs": object.packet.timestampUs,
                    "receivedUptimeNs": now, "receivedViaHedge": viaHedge ? 1 : 0
                ]
                if let timing {
                    idrStages[object.epoch]?["headerCompletedUptimeNs"] = timing.headerCompletedUptimeNs
                    idrStages[object.epoch]?["bodyCompletedUptimeNs"] = timing.bodyCompletedUptimeNs
                    idrStages[object.epoch]?["decryptNanoseconds"] = timing.decryptNanoseconds
                }
            }
            let actions = recovery.installKeyframe(generation: generation, epoch: object.epoch,
                                                   bytes: try object.packet.encode(), at: now)
            guard actions.contains(where: { if case .decodeKeyframe = $0 { return true }; return false }) else {
                throw RemoteError.invalid("Unrequested keyframe epoch.")
            }
            previousExpired += assembly.expiredFrameCount; assembly = .init()
            finishReceived = false; finishReceivedAt = nil
            pendingReliableResume = resume
            apply(actions)
        } catch { resume(false); end(false) }
    }

    private func control(_ value: DebugQuicMediaControl) throws {
        switch value.kind {
        case .keyAck where isSender:
            guard waitingKeyACK, value.epoch == epoch, value.ordinal == 0, value.counter == 0 else {
                throw RemoteError.invalid("Unexpected decoded keyframe acknowledgement.")
            }
            keyACKs += 1; waitingKeyACK = false; keySentAt = nil
            pendingIDRHedge = nil
            idrStages[value.epoch]?["ackReceivedUptimeNs"] = now
            let completed = liveKeyCompletion; liveKeyCompletion = nil; completed?(liveKeyBytes)
            if measurementStarted == nil { measurementStarted = now; if !liveSource { startPacer() } }
        case .decoded where isSender && decodedCreditsEnabled:
            guard value.epoch > 0, value.epoch <= epoch, value.counter == 0, value.ordinal > 0 else {
                throw RemoteError.invalid("Invalid decoded credit.")
            }
            guard value.epoch == epoch else { return }
            guard value.ordinal <= ordinal else { throw RemoteError.invalid("Decoded credit exceeds submitted ordinal.") }
            guard value.ordinal > lastLiveDecodedOrdinal, !needsLiveKeyframe, !waitingKeyACK else { return }
            guard let dependent = liveUnacknowledgedDependents[value.ordinal] else {
                throw RemoteError.invalid("Decoded credit has no submitted picture.")
            }
            lastLiveDecodedOrdinal = value.ordinal
            liveUnacknowledgedDependents = liveUnacknowledgedDependents.filter { $0.key > value.ordinal }
            if fragmentPacingOnPressure { updateFragmentPacingPressure(at: now) }
            decodedCreditsReceived += 1
            liveDecodedFeedback?(dependent.timestampUs)
        case .recover where isSender:
            guard value.epoch > 0, value.epoch <= epoch, value.ordinal == 0, value.counter == 0 else {
                throw RemoteError.invalid("Invalid recovery request.")
            }
            guard value.epoch > lastRequestedEpoch else { return }
            lastRequestedEpoch = value.epoch; requestsReceived += 1
            if value.epoch == epoch {
                liveUnacknowledgedDependents.removeAll()
                if fragmentPacingOnPressure { updateFragmentPacingPressure(at: now) }
            }
            // A natural new GOP can already be in transit when the old epoch's
            // missing-tail request arrives. That keyframe satisfies the request.
            if value.epoch != epoch || waitingKeyACK { return }
            if liveSource {
                recoveryReceivedUptimeNs = measuresIDRStages ? now : nil
                needsLiveKeyframe = true; waitingKeyACK = true; keySentAt = now; requestKeyframe?()
            } else { sendKeyframe() }
        case .repairDependent where isSender && dependentRepairEnabled:
            guard value.epoch > 0, value.epoch <= epoch, value.ordinal > 0, value.counter == 0,
                  value.epoch < epoch || value.ordinal <= ordinal else {
                throw RemoteError.invalid("Invalid dependent repair request.")
            }
            guard value.epoch == epoch, !waitingKeyACK, !needsLiveKeyframe, !dependentRepairSendInFlight,
                  let channel, let bytes = liveUnacknowledgedDependents[value.ordinal]?.repairBytes,
                  lastDependentRepairServed.map({ $0.epoch != epoch || $0.ordinal < value.ordinal }) ?? true else { return }
            let response = try DebugQuicDependentRepair.encode(epoch: epoch, ordinal: value.ordinal, bytes: bytes)
            lastDependentRepairServed = (epoch, value.ordinal)
            dependentRepairSendInFlight = true
            dependentRepairResponsesSent += 1
            channel.send(.status(response)) { [weak self] _ in
                self?.queue.async { [weak self] in self?.dependentRepairSendInFlight = false }
            }
        case .watermark where !isSender:
            guard value.counter == 0, value.ordinal < UInt64(frameCount) else { throw RemoteError.invalid("Invalid watermark.") }
            apply(recovery.observeWatermark(generation: generation, epoch: value.epoch, lastOrdinal: value.ordinal, at: now))
        case .finish where !isSender:
            guard !finishReceived, value.counter == 0, value.epoch == recovery.epoch,
                  value.ordinal < UInt64(frameCount),
                  value.ordinal >= recovery.highestObservedOrdinal else { throw RemoteError.invalid("Invalid finish.") }
            finishReceived = true; finishReceivedAt = now
            apply(recovery.observeWatermark(generation: generation, epoch: value.epoch, lastOrdinal: value.ordinal, at: now))
        case .done where isSender:
            guard finishSent, value.epoch == epoch, value.ordinal == 0, value.counter == 0 else { throw RemoteError.invalid("Invalid terminal acknowledgement.") }
            end(true)
        default: throw RemoteError.invalid("Unexpected media control.")
        }
    }

    private func receiveDependentRepair(_ data: Data) throws {
        guard dependentRepairEnabled, authenticated, !isSender else {
            throw RemoteError.invalid("Unexpected dependent repair response.")
        }
        let repair = try DebugQuicDependentRepair.decode(data)
        let time = now
        guard let request = lastDependentRepairRequested, repair.epoch == request.epoch,
              repair.ordinal == request.ordinal, repair.epoch == recovery.epoch,
              repair.ordinal == recovery.nextExpectedOrdinal else { return }
        let actions = recovery.receive(generation: generation, epoch: repair.epoch, ordinal: repair.ordinal,
                                       bytes: repair.bytes, at: time)
        if actions.contains(where: { if case .decodeDependent = $0 { return true }; return false }) {
            lastDependentRepairAdmittedNs = request.time
            dependentRepairAdmitted += 1
            dependentCompleted += 1
            if let last = dependentRepairRecords.indices.last,
               dependentRepairRecords[last]["requestUptimeNs"] == request.time {
                dependentRepairRecords[last]["admittedUptimeNs"] = time
                dependentRepairRecords[last]["bytes"] = UInt64(repair.bytes.count)
            }
        }
        apply(actions)
    }

    private func requestDependentRepairIfMissing(at time: UInt64) {
        guard let ordinal = recovery.dependentRepairCandidate(at: time) else { return }
        let epoch = recovery.epoch
        var adjacent = false
        if let last = lastDependentRepairRequested {
            guard last.epoch != epoch || last.ordinal < ordinal else { return }
            if time - last.time < 50_000_000 {
                guard dependentRepairAdjacentEnabled, !last.adjacent, last.epoch == epoch,
                      last.ordinal + 1 == ordinal, lastDependentRepairAdmittedNs == last.time else { return }
                adjacent = true
            }
        }
        lastDependentRepairRequested = (epoch, ordinal, time, adjacent)
        dependentRepairRequestsSent += 1
        if adjacent { dependentRepairAdjacentRequestsSent += 1 }
        if dependentRepairRecords.count < 64 {
            dependentRepairRecords.append(["epoch": epoch, "ordinal": ordinal, "requestUptimeNs": time,
                                           "adjacent": adjacent ? 1 : 0])
        }
        sendControl(.repairDependent, epoch: epoch, ordinal: ordinal)
    }

    /// nil means failure; zero means intentional suppression; positive bytes mean admission.
    /// A keyframe holds the capture gate until its authenticated decoded acknowledgement.
    /// Neither completion establishes display presentation.
    func submitLive(_ packet: VideoPacket, completion: @escaping (Int?) -> Void) {
        queue.async {
            guard self.liveSource, self.authenticated, !self.stopped else { completion(nil); return }
            do {
                if packet.isKeyframe {
                    guard self.epoch < 20_000, self.liveKeyCompletion == nil else { completion(nil); return }
                    let next = self.epoch + 1
                    let bytes = try DebugQuicMediaObject.encodeKeyframe(epoch: next, packet: packet)
                    self.epoch = next; self.ordinal = 0; self.waitingKeyACK = true
                    self.liveUnacknowledgedDependents.removeAll(); self.lastLiveDecodedOrdinal = 0
                    if self.fragmentPacingOnPressure { self.updateFragmentPacingPressure(at: self.now) }
                    self.needsLiveKeyframe = false; self.keySentAt = self.now
                    self.epochsSent += 1; self.keyframesSent += 1
                    self.liveKeyBytes = bytes.count - 13
                    self.liveKeyCompletion = completion
                    if self.idrHedgeEnabled, self.recoveryReceivedUptimeNs != nil {
                        self.pendingIDRHedge = PendingIDRHedge(epoch: next,
                            deadline: self.now + self.idrHedgeDelayMilliseconds * 1_000_000, bytes: bytes)
                    }
                    if self.measuresIDRStages, self.idrStages.count < 64 {
                        self.idrStages[next] = [
                            "epoch": next, "timestampUs": packet.timestampUs,
                            "bytes": UInt64(self.liveKeyBytes), "sendSubmittedUptimeNs": self.now,
                            "recoveryReceivedUptimeNs": self.recoveryReceivedUptimeNs ?? 0
                        ]
                    }
                    let delay = self.delaysTestIDR && self.injected == 1 && next - 1 == self.injectedEpoch
                        && self.recoveryReceivedUptimeNs != nil
                    self.recoveryReceivedUptimeNs = nil
                    if delay {
                        self.idrStages[next]?["testDelayNanoseconds"] = 350_000_000
                        self.queue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                            self?.sendLiveKeyframe(bytes, epoch: next)
                        }
                    } else {
                        self.sendLiveKeyframe(bytes, epoch: next)
                    }
                } else {
                    guard !self.needsLiveKeyframe, !self.waitingKeyACK, self.inFlight < 3,
                          self.ordinal < 1799 else {
                        // An omitted dependent picture invalidates the rest of this GOP.
                        if !self.needsLiveKeyframe {
                            self.needsLiveKeyframe = true; self.waitingKeyACK = true
                            self.keySentAt = self.now; self.requestKeyframe?()
                        }
                        self.liveLocalSuppressions += 1; completion(0); return
                    }
                    guard !self.decodedCreditsEnabled || self.liveUnacknowledgedDependents.count < 4 else {
                        throw RemoteError.invalid("Dependent submission exceeded decoded credits.")
                    }
                    let bytes = try packet.encode()
                    _ = try DebugQuicMediaObject.decodeDependent(bytes)
                    self.ordinal += 1
                    var chunks = try self.sealer.seal(frameID: DebugQuicMediaObject.frameID(epoch: self.epoch, ordinal: self.ordinal), payload: bytes, addParity: self.xorParityEnabled)
                    let hasParity = self.xorParityEnabled && bytes.count > DebugDatagramCodec.payloadBytes
                    if self.decodedCreditsEnabled {
                        let submitted = self.fragmentPacingOnPressure ? self.now : 0
                        let repair = self.dependentRepairEnabled && bytes.count <= DebugQuicDependentRepair.maximumBodyBytes
                            ? bytes : nil
                        self.liveUnacknowledgedDependents[self.ordinal] = UnacknowledgedDependent(
                            timestampUs: packet.timestampUs, submittedNs: submitted, repairBytes: repair)
                        self.peakLiveUnacknowledgedDependents = max(self.peakLiveUnacknowledgedDependents,
                                                                  self.liveUnacknowledgedDependents.count)
                        if self.fragmentPacingOnPressure { self.updateFragmentPacingPressure(at: submitted) }
                    }
                    self.liveDependentOffered += 1
                    if self.injectLoss, self.injected == 0, self.liveDependentOffered == self.liveLossOrdinal {
                        self.injected = 1
                        self.injectedEpoch = self.epoch; self.injectedOrdinal = self.ordinal
                        self.injectionHostUptimeNs = self.now
                        if self.environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1" {
                            if hasParity { chunks.remove(at: chunks.count - 2) } else { chunks.removeLast() }
                            self.injectedDatagrams = 1
                        } else {
                            completion(0); return
                        }
                    }
                    self.inFlight += 1
                    if self.pacesLiveDatagrams {
                        // Propagate local datagram pressure to the capture gate.
                        // The capture pipeline can then replace its newest raw
                        // candidate before encoding another dependent picture.
                        let byteCount = bytes.count
                        if self.xorNonblockingEnabled, hasParity {
                            let parity = chunks.removeLast()
                            let sendEpoch = self.epoch
                            let dispatchOrigin = self.measuresIDRStages && chunks.count >= 8 ? self.now : nil
                            let underPressure = self.fragmentPacingPressureStartedNs != nil
                            let paceFrame = dispatchOrigin != nil && self.fragmentPacingWindowUs > 0
                                && (!self.fragmentPacingOnPressure || underPressure)
                            if paceFrame { self.fragmentPacedFrames += 1 }
                            if paceFrame, underPressure { self.fragmentPacingEligibleFramesUnderPressure += 1 }
                            self.send(chunks, epoch: sendEpoch, dispatchOrigin: dispatchOrigin, paceFrame: paceFrame) { [weak self] sent in
                                guard let self, sent else { completion(nil); return }
                                self.dependentSent += 1
                                completion(byteCount)
                                self.sendOptionalParity(parity, epoch: sendEpoch)
                            }
                        } else {
                            self.send(chunks, epoch: self.epoch, hasParity: hasParity) { [weak self] sent in
                                guard let self, sent else { completion(nil); return }
                                self.dependentSent += 1
                                completion(byteCount)
                            }
                        }
                    } else {
                        self.dependentSent += 1
                        self.send(chunks, epoch: self.epoch, hasParity: hasParity)
                        completion(bytes.count)
                    }
                }
            } catch { self.liveSubmissionFailures += 1; completion(nil); self.end(false, reason: .protocolFailure) }
        }
    }

    private func sendLiveKeyframe(_ bytes: Data, epoch: UInt64) {
        guard !stopped else { return }
        idrStages[epoch]?["primarySendStartedUptimeNs"] = now
        channel?.send(.video(bytes)) { [weak self] success in
            guard let self else { return }
            let processed = self.now
            self.queue.async {
                if self.pendingIDRHedge?.epoch == epoch {
                    if self.idrHedgeWaitsForDecodedACK {
                        self.pendingIDRHedge?.primaryProcessed = true
                    } else {
                        self.pendingIDRHedge = nil
                    }
                }
                self.idrStages[epoch]?["sendProcessedUptimeNs"] = processed
                if !success { self.sendFailures += 1; self.end(false, reason: .sendFailure) }
            }
        }
    }

    private func sendKeyframe() {
        guard let fixture, !stopped, epoch < 20_000 else { end(false); return }
        epoch += 1; ordinal = 0; waitingKeyACK = true; keySentAt = now
        finishSent = false
        epochsSent += 1; keyframesSent += 1
        var packet = fixture.packets[0]; timestamp += 16_667; packet.timestampUs = timestamp
        do {
            let bytes = try DebugQuicMediaObject.encodeKeyframe(epoch: epoch, packet: packet)
            channel?.send(.video(bytes)) { [weak self] success in self?.queue.async {
                if !success { self?.sendFailures += 1; self?.end(false, reason: .sendFailure) }
            } }
        } catch { end(false) }
    }

    private func receiveDatagram(_ peer: NWConnection) {
        peer.receiveMessage { [weak self, weak peer] data, _, complete, error in
            guard let self, let peer, !self.stopped else { return }
            guard error == nil, complete, let data else { self.end(false, reason: .transportFailure); return }
            let received = self.scrollShadowRun == nil ? 0 : self.now
            do {
                let fragment = try self.opener.open(data)
                if fragment.frameID == Self.scrollShadowFrameID {
                    try self.recordScrollShadow(fragment, received: received)
                    self.receiveDatagram(peer); return
                }
                self.fragmentsReceived += 1
                if fragment.frameID == 1 {
                    let expected = Data((!self.isSender ? "8RMA" : "8RMH").utf8) + self.config.runID
                    guard fragment.count == 1, fragment.payload == expected else { throw RemoteError.invalid("Invalid datagram association.") }
                    self.datagramAuthenticated = true
                    if self.isSender { self.sendAssociation() } else { self.tryHello() }
                    self.receiveDatagram(peer); return
                }
                guard !self.isSender, self.authenticated, self.datagramAuthenticated else { self.discarded += 1; self.receiveDatagram(peer); return }
                let id = try DebugQuicMediaObject.parseFrameID(fragment.frameID)
                guard id.ordinal < UInt64(self.frameCount) else { throw RemoteError.invalid("Ordinal outside negotiated fixture.") }
                guard id.epoch == self.recovery.epoch else { self.discarded += 1; self.receiveDatagram(peer); return }
                if let bytes = try self.assembly.assemble(fragment, at: self.now) {
                    _ = try DebugQuicMediaObject.decodeDependent(bytes)
                    if self.assembly.lastParityRecoveryFrameID == fragment.frameID {
                        self.parityRecoveredObjects += 1
                        if self.parityRecoveryRecords.count < 64 {
                            self.parityRecoveryRecords.append(["epoch": id.epoch, "ordinal": id.ordinal])
                        } else { self.omittedParityRecoveryRecords += 1 }
                    }
                    self.dependentCompleted += 1
                    self.apply(self.recovery.receive(generation: self.generation, epoch: id.epoch, ordinal: id.ordinal, bytes: bytes, at: self.now))
                }
            } catch { self.discarded += 1 }
            self.receiveDatagram(peer)
        }
    }

    /// Mirrors the exact authenticated channel payload, without owning or delaying that send.
    func sendScrollShadow(_ payload: Data, sequence: UInt64) {
        guard scrollShadowRun != nil, !isSender, sequence > 0, (1...512).contains(payload.count) else { return }
        let enqueued = now
        guard scrollShadowSlots.wait(timeout: .now()) == .success else {
            scrollShadowAdmissionLock.withLock { scrollShadowAdmissionSkipped += 1 }
            return
        }
        queue.async { [self] in
            guard scrollShadowRecords.count < Self.scrollShadowRecordLimit else {
                scrollShadowOmitted += 1; scrollShadowSlots.signal(); return
            }
            var record = ["sequence": sequence, "enqueuedNs": enqueued, "sentNs": UInt64(0)]
            guard !stopped, authenticated, datagramAuthenticated, let datagram,
                  now - enqueued <= 50_000_000,
                  let packet = try? sealer.seal(frameID: Self.scrollShadowFrameID, payload: payload).first else {
                scrollShadowRecords.append(record)
                scrollShadowSkipped += 1; scrollShadowSlots.signal(); return
            }
            let context = NWConnection.ContentContext(identifier: "scroll-shadow", expiration: 50)
            record["sentNs"] = now
            scrollShadowRecords.append(record)
            datagram.send(content: packet, contentContext: context, isComplete: true,
                          completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil { self.scrollShadowSendFailures += 1 }
                self.scrollShadowSlots.signal()
            })
        }
    }

    private func recordScrollShadow(_ fragment: DebugDatagramCodec.Fragment, received: UInt64) throws {
        guard scrollShadowRun != nil, liveSource, authenticated, datagramAuthenticated, received > 0,
              fragment.count == 1, fragment.index == 0, (1...512).contains(fragment.payload.count) else {
            throw RemoteError.invalid("Invalid scroll shadow datagram.")
        }
        let input = try JSONDecoder().decode(InputMessage.self, from: fragment.payload)
        try input.validate()
        guard input.kind == "scroll", input.x == 0.30, input.y == 0.36, input.dx == 0,
              let dy = input.dy, dy > 0, dy.truncatingRemainder(dividingBy: 3) == 0 else {
            throw RemoteError.invalid("Scroll shadow requires the guarded fixture coordinates.")
        }
        let validated = now
        guard !scrollShadowSequences.contains(input.seq) else { scrollShadowDuplicates += 1; return }
        guard scrollShadowRecords.count < Self.scrollShadowRecordLimit else { scrollShadowOmitted += 1; return }
        scrollShadowSequences.insert(input.seq)
        scrollShadowRecords.append(["sequence": input.seq, "receivedNs": received, "validatedNs": validated])
    }

    private func sendAssociation() {
        guard let datagram, datagramReady else { return }
        do {
            let payload = Data((!isSender ? "8RMH" : "8RMA").utf8) + config.runID
            let bytes = try sealer.seal(frameID: 1, payload: payload)[0]
            fragmentsSent += 1
            datagram.send(content: bytes, completion: .contentProcessed { [weak self] error in
                if error != nil { self?.sendFailures += 1; self?.end(false, reason: .sendFailure) }
            })
        } catch { end(false) }
    }

    private func apply(_ actions: [DebugMediaRecovery.Action]) {
        for action in actions {
            guard !stopped else { return }
            switch action {
            case .decodeKeyframe(let epoch, let bytes): submitDecode(bytes, epoch: epoch, ordinal: 0, key: true)
            case .decodeDependent(let epoch, let ordinal, let bytes): submitDecode(bytes, epoch: epoch, ordinal: ordinal, key: false)
            case .acknowledgeKeyframe(let epoch): keySentAt = nil; sendControl(.keyAck, epoch: epoch, ordinal: 0)
            case .requestRecovery(let epoch):
                requestsSent += 1; recoveryStarted = now
                if liveMode {
                    if recoveryRecords.count < 64 {
                        recoveryRecords.append(["requestEpoch": epoch,
                            "missingOrdinal": recovery.nextExpectedOrdinal, "requestUptimeNs": now,
                            "replacementEpoch": 0, "replacementDecodedUptimeNs": 0,
                            "reason": recovery.lastRecoveryReason,
                            "completedObjects": UInt64(recovery.lastRecoveryCompletedObjects),
                            "triggeringOrdinal": (recovery.lastRecoveryContext?.triggeringOrdinal ?? 0),
                            "decodingOrdinal": (recovery.lastRecoveryContext?.decodingOrdinal ?? 0),
                            "decodeAgeNs": (recovery.lastRecoveryContext?.decodeAgeNs ?? 0),
                            "lowestPendingOrdinal": (recovery.lastRecoveryContext?.lowestPendingOrdinal ?? 0),
                            "highestPendingOrdinal": (recovery.lastRecoveryContext?.highestPendingOrdinal ?? 0),
                            "missingAgeNs": (recovery.lastRecoveryContext?.missingAgeNs ?? 0)])
                    } else { omittedRecoveryRecords += 1 }
                }
                sendControl(.recover, epoch: epoch, ordinal: 0)
            case .close: end(false, reason: .recoveryClosed)
            }
        }
    }

    private func submitDecode(_ bytes: Data, epoch: UInt64, ordinal: UInt64, key: Bool) {
        guard let decode else { end(false); return }
        do {
            let packet = try VideoPacket.decode(bytes)
            decode(packet, key) { [weak self] success, milliseconds in self?.queue.async {
                guard let self, !self.stopped else { return }
                guard epoch == self.recovery.epoch else { self.discarded += 1; return }
                let time = self.now
                if success {
                    self.decodeTotal += milliseconds; self.decodeMaximum = max(self.decodeMaximum, milliseconds)
                    if let last = self.lastDecoded {
                        let gap = Double(time - last) / 1e6
                        self.gapMaximum = max(self.gapMaximum, gap); if gap > 25 { self.decodeGaps += 1 }
                    }
                    self.firstDecoded = self.firstDecoded ?? time; self.lastDecoded = time
                    if key {
                        self.keyframesDecoded += 1
                        self.idrStages[epoch]?["decodedUptimeNs"] = time
                        if epoch == 1 { self.initialKeyframeMs = milliseconds }
                        for index in self.recoveryRecords.indices {
                            if self.recoveryRecords[index]["replacementEpoch"] == 0,
                               let requestedEpoch = self.recoveryRecords[index]["requestEpoch"], requestedEpoch < epoch {
                                self.recoveryRecords[index]["replacementEpoch"] = epoch
                                self.recoveryRecords[index]["replacementDecodedUptimeNs"] = time
                            }
                        }
                        if let start = self.recoveryStarted {
                            self.recoveryMaximumMs = max(self.recoveryMaximumMs, Double(time - start) / 1e6)
                            self.recoveredEpoch = epoch
                            self.recoveryStarted = nil
                        }
                    } else {
                        self.dependentDecoded += 1
                        if self.recoveredEpoch > 0, epoch >= self.recoveredEpoch { self.afterRecovery += 1 }
                    }
                } else { self.decodeErrors += 1 }
                let actions = key ? self.recovery.keyframeDecoded(generation: self.generation, epoch: epoch, success: success, at: time) :
                    self.recovery.dependentDecoded(generation: self.generation, epoch: epoch, ordinal: ordinal, success: success, at: time)
                if self.decodedCreditsEnabled, !key, success,
                   self.recovery.nextExpectedOrdinal == ordinal + 1 {
                    self.decodedCreditsSent += 1
                    self.sendControl(.decoded, epoch: epoch, ordinal: ordinal)
                }
                if key { let resume = self.pendingReliableResume; self.pendingReliableResume = nil; resume?(success) }
                self.apply(actions)
            } }
        } catch { end(false) }
    }

    private func startPacer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.offer() }
        timer.schedule(deadline: .now(), leeway: .microseconds(100))
        pacer = timer; timer.resume()
    }

    private func offer() {
        guard let fixture, let start = measurementStarted, !stopped, finishingAt == nil else { return }
        let limit = config.seconds * 60
        let slot = DebugDatagramPacer.slot(elapsedNanoseconds: now - start, limit: limit)
        if slot >= limit {
            skipped += limit - offered; skippedSchedule += limit - offered
            offered = limit; finishingAt = now; pacer?.cancel(); pacer = nil; return
        }
        if slot >= offered {
            skipped += slot - offered; skippedSchedule += slot - offered; offered = slot + 1
            if waitingKeyACK || !datagramReady { skipped += 1; skippedKey += 1 }
            else if inFlight >= 3 { skipped += 1; skippedAdmission += 1 }
            else if ordinal == UInt64(frameCount - 1) { skipped += 1; skippedBoundary += 1; sendKeyframe() }
            else {
                ordinal += 1; timestamp += 16_667
                var packet = fixture.packets[Int(ordinal)]; packet.timestampUs = timestamp
                dependentSent += 1
                if injectLoss, injected == 0, ordinal == 120 { injected = 1 }
                else {
                    do {
                        let chunks = try sealer.seal(frameID: DebugQuicMediaObject.frameID(epoch: epoch, ordinal: ordinal), payload: packet.encode())
                        inFlight += 1; send(chunks, epoch: epoch)
                    } catch { end(false); return }
                }
            }
        }
        pacer?.schedule(deadline: DispatchTime(uptimeNanoseconds: start + DebugDatagramPacer.deadlineOffset(nextSlot: offered)), leeway: .microseconds(100))
    }

    /// The four decoded credits bound media in flight. Age filters out ordinary short bursts.
    private func updateFragmentPacingPressure(at time: UInt64) {
        let pending = liveUnacknowledgedDependents.count
        let oldest = liveUnacknowledgedDependents.values.lazy.map(\.submittedNs).min() ?? time
        let age = time - oldest
        if let began = fragmentPacingPressureStartedNs {
            guard stopped || waitingKeyACK || pending <= 1 || age < 12_500_000 else { return }
            fragmentPacingPressureStartedNs = nil
            fragmentPacingPressureNanosecondsTotal += time - began
            fragmentPacingPressureExited += 1
        } else if !stopped, !waitingKeyACK, pending >= 3, age >= 25_000_000 {
            fragmentPacingPressureStartedNs = time
            fragmentPacingPressureEntered += 1
        }
    }

    private func send(_ chunks: [Data], epoch: UInt64, index: Int = 0, hasParity: Bool = false,
                      dispatchOrigin: UInt64? = nil, paceFrame: Bool = false,
                      completion: ((Bool) -> Void)? = nil) {
        guard !stopped, let datagram else { completion?(false); return }
        guard epoch == self.epoch else { inFlight -= 1; completion?(false); return }
        guard index < chunks.count else { inFlight -= 1; completion?(true); return }
        fragmentsSent += 1
        if hasParity && index == chunks.count - 1 { parityDatagramsSent += 1 }
        if let dispatchOrigin, index == chunks.count - 1 {
            fragmentDispatchSpans += 1
            fragmentDispatchSpanNanosecondsTotal += now - dispatchOrigin
        }
        let context = NWConnection.ContentContext(identifier: "media", expiration: 50)
        datagram.send(content: chunks[index], contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, !self.stopped else { completion?(false); return }
            if error != nil {
                self.sendFailures += 1
                completion?(false)
                self.end(false, reason: .sendFailure)
                return
            }
            let next = index + 1
            if paceFrame, let dispatchOrigin, next < chunks.count {
                // Four groups share a fixed frame-local window. Natural backpressure can consume the wait.
                let group = next * 4 / chunks.count
                if group != index * 4 / chunks.count {
                    let deadline = dispatchOrigin + self.fragmentPacingWindowUs * 1_000 * UInt64(group) / 3
                    let observed = self.now
                    if observed < deadline {
                        let delay = deadline - observed
                        self.fragmentPacingSleeps += 1
                        self.fragmentPacingDelayNanosecondsTotal += delay
                        self.fragmentPacingMaximumDelayNanoseconds = max(self.fragmentPacingMaximumDelayNanoseconds, delay)
                        self.queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadline)) { [weak self] in
                            guard let self else { completion?(false); return }
                            let actual = self.now
                            self.fragmentPacingMaximumLatenessNanoseconds = max(self.fragmentPacingMaximumLatenessNanoseconds,
                                actual - min(actual, deadline))
                            self.send(chunks, epoch: epoch, index: next, hasParity: hasParity,
                                      dispatchOrigin: dispatchOrigin, paceFrame: paceFrame, completion: completion)
                        }
                        return
                    }
                }
            }
            self.send(chunks, epoch: epoch, index: next, hasParity: hasParity,
                      dispatchOrigin: dispatchOrigin, paceFrame: paceFrame, completion: completion)
        })
    }

    /// Optional redundancy never holds the capture gate or queues behind another parity shard.
    private func sendOptionalParity(_ bytes: Data, epoch: UInt64) {
        guard !stopped, epoch == self.epoch, !needsLiveKeyframe, !waitingKeyACK,
              !parityDatagramInFlight, let datagram else {
            parityDatagramsSuppressed += 1; return
        }
        parityDatagramInFlight = true
        parityDatagramsSent += 1; fragmentsSent += 1
        let context = NWConnection.ContentContext(identifier: "media-parity", expiration: 50)
        datagram.send(content: bytes, contentContext: context, isComplete: true,
                      completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.parityDatagramInFlight = false
            if error != nil { self.parityDatagramSendFailures += 1 }
        })
    }

    private func tick() {
        guard !stopped else { return }
        let time = now
        if fragmentPacingOnPressure { updateFragmentPacingPressure(at: time) }
        if !idrHedgeInFlight, let pending = pendingIDRHedge, pending.epoch == epoch, waitingKeyACK, time >= pending.deadline,
           let hedgeKeyframe {
            pendingIDRHedge = nil
            idrHedgeInFlight = true
            idrHedgesSent += 1
            if pending.primaryProcessed {
                idrHedgesAfterPrimaryProcessed += 1
                idrStages[pending.epoch]?["hedgeAfterPrimaryProcessed"] = 1
            }
            idrStages[pending.epoch]?["hedgeSubmittedUptimeNs"] = time
            hedgeKeyframe(pending.bytes) { [weak self] success in
                guard let self else { return }
                let processed = self.now
                self.queue.async {
                    self.idrHedgeInFlight = false
                    self.idrStages[pending.epoch]?["hedgeProcessedUptimeNs"] = processed
                    if !success { self.idrHedgeFailures += 1 }
                }
            }
        }
        if liveMode, time - lastReport >= 1_000_000_000 { lastReport = time; writeReport(false) }
        if time - started > UInt64(config.seconds + 20) * 1_000_000_000 { end(false, reason: .overallTimeout); return }
        if !authenticated && time - started >= 8_000_000_000 { end(false, reason: .startupTimeout); return }
        if !isSender, channelReady, datagramReady, !datagramAuthenticated, time - lastDatagramHello >= 100_000_000 {
            lastDatagramHello = time; sendAssociation()
        }
        if let keySentAt, time - keySentAt >= 3_000_000_000 { end(false, reason: .keyframeTimeout); return }
        if !isSender {
            do { try assembly.expire(at: time) } catch { end(false); return }
            if dependentRepairEnabled { requestDependentRepairIfMissing(at: time) }
            apply(recovery.tick(generation: generation, at: time))
            if let finishReceivedAt, time - finishReceivedAt >= 250_000_000, recoveryStarted == nil, recovery.isSettled {
                doneSent = true
                sendControl(.done, epoch: recovery.epoch, ordinal: 0) { [weak self] in
                    self?.queue.asyncAfter(deadline: .now() + .milliseconds(300)) { self?.end(true) }
                }
                self.finishReceivedAt = nil
            }
        } else if authenticated, !waitingKeyACK {
            if time - lastWatermark >= 100_000_000 {
                lastWatermark = time; sendControl(.watermark, epoch: epoch, ordinal: ordinal)
            }
            if !liveSource, let finishingAt, time - finishingAt >= 500_000_000, inFlight == 0, !finishSent {
                finishSent = true; sendControl(.finish, epoch: epoch, ordinal: ordinal)
            }
        }
    }

    private func end(_ complete: Bool, reason: EndReason = .unspecifiedFailure) {
        guard !stopped else { return }
        stopped = true; timer?.cancel(); pacer?.cancel(); listener?.cancel(); datagramListener?.cancel()
        if fragmentPacingOnPressure { updateFragmentPacingPressure(at: now) }
        endReason = complete ? .complete : (reason == .complete ? .unspecifiedFailure : reason)
        pendingReliableResume?(false); pendingReliableResume = nil
        liveKeyCompletion?(nil); liveKeyCompletion = nil
        pendingIDRHedge = nil
        channel?.close(); datagram?.cancel(); group?.cancel()
        writeReport(complete)
        onEnd?(endReason)
    }

    private func writeReport(_ complete: Bool) {
        let elapsed = started == 0 ? 0 : Double(now - started) / 1e9
        let activePressureNs = fragmentPacingPressureStartedNs.map { now - $0 } ?? 0
        let span = firstDecoded.flatMap { first in lastDecoded.map { Double($0 - first) / 1e9 } } ?? 0
        let sessionID = config.runID.map { String(format: "%02x", $0) }.joined()
        var report: [String: Any] = [
            "injectedEpoch": injectedEpoch, "injectedOrdinal": injectedOrdinal,
            "injectionHostUptimeNs": injectionHostUptimeNs, "injectedDatagrams": injectedDatagrams,
            "idrReceiveCreditBytes": idrReceiveCredit ?? 0,
            "idrIncrementalRead": idrIncrementalRead,
            "idrPriorityApplied": idrPriorityApplied,
            "idrHedgeEnabled": idrHedgeEnabled, "idrHedgesSent": idrHedgesSent,
            "idrHedgeWaitsForDecodedACK": idrHedgeWaitsForDecodedACK,
            "idrHedgeDelayMilliseconds": idrHedgeDelayMilliseconds,
            "idrHedgesAfterPrimaryProcessed": idrHedgesAfterPrimaryProcessed,
            "idrHedgeAccepted": idrHedgeAccepted, "idrHedgeDuplicates": idrHedgeDuplicates,
            "idrHedgeFailures": idrHedgeFailures,
            "idrStages": idrStages.keys.sorted().compactMap { idrStages[$0] },
            "recoveryRecords": recoveryRecords, "omittedRecoveryRecords": omittedRecoveryRecords,
            "liveLocalSuppressions": liveLocalSuppressions, "liveDependentOffered": liveDependentOffered,
            "liveSubmissionFailures": liveSubmissionFailures,
            "dependentRepairEnabled": dependentRepairEnabled, "dependentRepairRequestsSent": dependentRepairRequestsSent,
            "dependentRepairResponsesSent": dependentRepairResponsesSent, "dependentRepairAdmitted": dependentRepairAdmitted,
            "dependentRepairAdjacentEnabled": dependentRepairAdjacentEnabled,
            "dependentRepairAdjacentRequestsSent": dependentRepairAdjacentRequestsSent,
            "dependentRepairRecords": dependentRepairRecords,
            "decodedCreditsEnabled": decodedCreditsEnabled,
            "acceptsArrivedPredecessor": acceptsArrivedPredecessor,
            "latePredecessorAdmissions": recovery.latePredecessorAdmissions,
            "decodedCreditsSent": decodedCreditsSent, "decodedCreditsReceived": decodedCreditsReceived,
            "peakLiveUnacknowledgedDependents": peakLiveUnacknowledgedDependents,
            "xorNonblockingEnabled": xorNonblockingEnabled,
            "parityDatagramsSuppressed": parityDatagramsSuppressed,
            "parityDatagramSendFailures": parityDatagramSendFailures,
            "xorParityEnabled": xorParityEnabled, "parityDatagramsSent": parityDatagramsSent,
            "parityRecoveredObjects": parityRecoveredObjects, "parityRecoveryRecords": parityRecoveryRecords,
            "omittedParityRecoveryRecords": omittedParityRecoveryRecords,
            "pacesLiveDatagrams": pacesLiveDatagrams,
            "fragmentPacingWindowUs": fragmentPacingWindowUs,
            "fragmentPacingOnPressure": fragmentPacingOnPressure,
            "fragmentPacingPressureEntered": fragmentPacingPressureEntered,
            "fragmentPacingPressureExited": fragmentPacingPressureExited,
            "fragmentPacingPressureNanosecondsTotal": fragmentPacingPressureNanosecondsTotal + activePressureNs,
            "fragmentPacingEligibleFramesUnderPressure": fragmentPacingEligibleFramesUnderPressure,
            "fragmentPacedFrames": fragmentPacedFrames, "fragmentPacingSleeps": fragmentPacingSleeps,
            "fragmentPacingDelayNanosecondsTotal": fragmentPacingDelayNanosecondsTotal,
            "fragmentPacingMaximumDelayNanoseconds": fragmentPacingMaximumDelayNanoseconds,
            "fragmentPacingMaximumLatenessNanoseconds": fragmentPacingMaximumLatenessNanoseconds,
            "fragmentDispatchSpans": fragmentDispatchSpans,
            "fragmentDispatchSpanNanosecondsTotal": fragmentDispatchSpanNanosecondsTotal,
            "liveSource": liveSource, "liveMode": liveMode,
            "version": 4, "quicConnections": 2, "runID": sessionID,
            "endReason": endReason.rawValue,
            "maximumCompletedObjects": completedCapacity,
            "reorderBurstEnabled": reorderBurst, "peakCompletedObjects": recovery.peakCompletedObjects,
            "reservedSlotDiscards": recovery.reservedSlotDiscards,
            "fixtureFrameCount": frameCount,
            "fixtureSHA256": digest.map { String(format: "%02x", $0) }.joined(), "seconds": config.seconds,
            "injectLoss": injectLoss, "complete": complete, "active": !stopped, "authenticated": authenticated,
            "finishReceived": finishReceived, "elapsedSeconds": elapsed,
            "epochsSent": epochsSent, "keyframesSent": keyframesSent, "keyframesDecoded": keyframesDecoded,
            "keyframeACKs": keyACKs, "recoveryRequestsSent": requestsSent, "recoveryRequestsReceived": requestsReceived,
            "injectedLosses": injected, "dependentSent": dependentSent, "dependentCompleted": dependentCompleted,
            "dependentDecoded": dependentDecoded, "dependentAfterRecovery": afterRecovery,
            "discardedObjects": discarded + recovery.ignoredObjects, "expiredPartials": previousExpired + assembly.expiredFrameCount,
            "gapRecoveries": recovery.gapRecoveries, "capacityRecoveries": recovery.capacityRecoveries,
            "decodeFailureRecoveries": recovery.decodeFailureRecoveries,
            "receivedFragments": fragmentsReceived, "sentFragments": fragmentsSent,
            "decodeErrors": decodeErrors, "localSendFailures": sendFailures,
            "decodedFrames": keyframesDecoded + dependentDecoded, "decodeMillisecondsTotal": decodeTotal,
            "decodeMillisecondsMaximum": decodeMaximum, "decodedSpanSeconds": span,
            "maximumDecodeGapMs": gapMaximum, "decodeGapsOver25Ms": decodeGaps,
            "initialKeyframeDecodeMs": initialKeyframeMs, "maximumRecoveryMs": recoveryMaximumMs,
            "offeredSlots": offered, "skippedSlots": skipped,
            "skippedWaitingKeyframe": skippedKey, "skippedAdmission": skippedAdmission,
            "skippedSchedule": skippedSchedule, "skippedGOPBoundary": skippedBoundary
        ]
        if let run = scrollShadowRun, stopped || elapsed >= 46 {
            report["scrollShadow"] = ["version": 1, "runID": run, "sessionID": sessionID,
                "records": scrollShadowRecords, "duplicates": scrollShadowDuplicates, "omitted": scrollShadowOmitted,
                "skipped": scrollShadowSkipped + scrollShadowAdmissionLock.withLock { scrollShadowAdmissionSkipped },
                "sendFailures": scrollShadowSendFailures] as [String: Any]
        }
        let snapshot = report
        io.async {
            do {
                let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
                try FileManager.default.createDirectory(at: self.output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: self.output, options: .atomic)
            } catch { /* The collector fails closed on absent terminal reports. */ }
        }
    }
}
#endif

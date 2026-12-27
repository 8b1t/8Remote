import AudioToolbox
import AVFAudio
import Combine
import Foundation
import GameController
import Network
#if DEBUG
import OSLog
#if os(iOS)
import UIKit
import CoreVideo
#endif
#endif

@MainActor
final class LocalCursorModel: ObservableObject {
    @Published var hostHidesCursor = false
    @Published var hostCursorVisible = true
    @Published var point: CGPoint?
    @Published var kind: LocalCursorKind = .arrow
    @Published var visible = true

    func reset() {
        hostHidesCursor = false
        hostCursorVisible = true
        point = nil
        kind = .arrow
        visible = true
    }
}

@MainActor
final class ViewerSession: ObservableObject {
    @Published private(set) var state = "Disconnected"
    @Published private(set) var error: String?
    @Published private(set) var connected = false
    @Published private(set) var hasSession = false
    @Published private(set) var videoDimensions: CGSize?
    @Published private(set) var rates = VideoRenderer.Rates()
    @Published private(set) var maximumDisplayFPS: Int?
    @Published private(set) var pingMs: Double?
    @Published private(set) var routeBadge: String?
    @Published private(set) var activeCodec: VideoCodec?
    @Published private(set) var hostSupportsRelativeMouse = false
    @Published private(set) var hostSupportsUDP = false
    @Published private(set) var hostSupportsUDPInput = false
    @Published private(set) var udpVideoActive = false
    @Published private(set) var udpV2Active = false
    @Published private(set) var udpVideoRequested = (UserDefaults.standard.object(forKey: "viewerUDPVideoEnabled") as? Bool) ?? true
    @Published private(set) var hostAudioActive = false
    @Published private(set) var audioMuted = false
    @Published private(set) var gamepadBackendReady = false
    @Published private(set) var connectedGamepadCount = 0
    @Published private(set) var udpFECRecoveredCount = 0
    @Published private(set) var udpRTXRecoveredCount = 0
    @Published private(set) var udpNackSentCount = 0
    @Published private(set) var udpRPISentCount = 0
    @Published private(set) var udpRPIRecoveredCount = 0
    @Published private(set) var udpDroppedFrames = 0
    @Published private(set) var udpDropExpired = 0
    @Published private(set) var udpDropReorder = 0
    @Published private(set) var udpDropUnrec = 0
    @Published private(set) var udpDropOOO = 0
    @Published private(set) var udpDropDecode = 0
    @Published private(set) var udpKeyframeReqCount = 0
    @Published private(set) var tcpKeyframeCount = 0
    @Published private(set) var hostTelemetry: HostTelemetrySample?
    @Published private(set) var scrollDiag: String = ""
    private var mouseEventsThisWindow = 0
    private var keyEventsThisWindow = 0
    private var lastPipelineCounters = PipelineCounters()
    private let pipelineRecorder = LivePipelineRecorder()
    private var pipelineStartUptime: TimeInterval = 0
    let cursorModel = LocalCursorModel()
    var tracksLocalCursor = false
    @Published private(set) var viewportRevision: UInt64 = 0
    private var lastLocalPointerAt: TimeInterval = 0
    #if os(iOS)
    @Published private(set) var zoom = 1.0
    #endif
    let renderer = VideoRenderer()
    #if DEBUG
    @Published private(set) var directLANTrialActive = false
    static let quicLiveRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_QUIC_LIVE"] == "1"
    static let transportReplayRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_TRANSPORT_PROBE"] == "1"
    private var transportReplay: ViewerTransportReplay?
    private var liveMedia: DebugQuicMediaEndpoint?
    nonisolated static let liveMediaRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_LIVE_MEDIA"] == "1"
    static let managedConnectionTestRequested = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_MANAGED_CONNECTION"] == "1"
        && ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
    static let managedConnectionConfigurationRequested =
        ProcessInfo.processInfo.environment["EIGHTREMOTE_CONFIGURE_RECONNECT"] == "1"
    private var managedProgress = ViewerManagedConnectionProgress()
    private let performanceReport = ViewerPerformanceReport.shared
    #if os(iOS)
    static let scrollBenchmarkEnabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK"] == "1"
    private static var extendedScrollBenchmarkAllowed: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
            && environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
            && environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1"
            && scrollBenchmarkEnabled && QuicReplayTransport.requested && quicLiveRequested && liveMediaRequested
            && !transportReplayRequested && directLANTrialAddress != nil
            && environment["EIGHTREMOTE_TEST_LAN_PORT"] != nil
    }
    private static var consumedScrollBenchmark = false
    private var scrollBenchmarkTask: Task<Void, Never>?
    private var activeScrollResponse: ScrollResponseTracker?
    private var backspaceMeasurement: BackspaceMeasurement?
    private var typingMeasurement: TypingMeasurement?
    private var typingBenchmarkTask: Task<Void, Never>?
    private var admittingSyntheticScroll = false
    private var admittingTypingBenchmarkKey = false
    #endif
    private var renderConfiguration: (viewID: ObjectIdentifier, settings: ViewerRenderConfiguration)?
    #endif

    private var channel: SecureChannel?
    private var udpReceiver: UDPMediaReceiver?
    private nonisolated let udpReceiverBox = UDPMediaReceiverBox()
    private var lastUDPRTTAt: TimeInterval = 0
    private var udpRecoveryTimer: DispatchSourceTimer?
    private var udpRecoveryAttempt = 0
    private var audioPlayer: ViewerAudioPlayer?
    private nonisolated let audioBox = AudioPlayerBox()
    private var gamepadBridge: ViewerGamepadBridge?
    private var authenticatedInvite: ConnectionInvite?
    private var terminating = false
    private var inputInFlight = false
    private(set) var inputReleaseGeneration: UInt64 = 0
    #if os(iOS)
    // The matching authenticated pong proves the Host read the preceding repeat.
    // Local send completion alone can occur while Wi-Fi holds a backlog.
    private var pendingBackspaceReceipt: Data?
    nonisolated private static let backspaceReceiptPrefix = Data([0x38, 0x52, 0x4b, 0x52])
    #endif
    private var pendingInput: [InputMessage] = []
    private var deferredMove: InputMessage?
    private var lastMoveDispatchedAt: TimeInterval = 0
    private var moveFlushWorkItem: DispatchWorkItem?
    private let minimumMoveInterval: TimeInterval = 0.008
    private var effectiveMoveInterval: TimeInterval { (maximumDisplayFPS ?? 60) > 60 ? minimumMoveInterval : 0.012 }
    private var sequence: UInt64 = 1
    private var udpInputSeq: UInt64 = 1
    private var generation = UUID()
    private var statisticsSample: (time: TimeInterval, counters: VideoRenderer.Statistics)?

    private struct SavedConnectionIntent {
        let id = UUID()
        let host: SavedHost
        let preferLocal: Bool
        var autoReconnect: Bool
        var cachedRoutes: [LocalRouteCandidate]
        var cachedRoutesExpiresAt: Date?
        var remainingRoutes: [LocalRouteCandidate] = []
        var vpnPending = true
        var triedMigration = false
        var rejectedLocalRoutes: Set<LocalRouteCandidate> = []
        var attemptedLocalRoutes: Set<LocalRouteCandidate> = []
        var retryIndex = 0
        var retryDeadline: TimeInterval?
        var connectedAt: TimeInterval?
    }

    @Published private(set) var reconnectPending = false
    private var savedIntent: SavedConnectionIntent?
    private var sceneActive = true
    private var reconnectTask: Task<Void, Never>?
    private var attemptTimeout: Task<Void, Never>?
    private var timedOutGeneration: UUID?
    private var resumeSavedCycle = false
    private var routeWrites = SavedRouteWriteMailbox()
    private var hevcDisabledHosts: Set<String> = []
    private var pendingHEVCFallbackRetry: (() -> Void)?
    private var onUDPToggle: ((Bool) -> Void)?

    func connectSavedHost(_ host: SavedHost, preferLocal: Bool, autoReconnect: Bool) {
        guard channel == nil, sceneActive else { return }
        guard let invite = try? ConnectionInvite.parse(host.invite), !invite.relay, invite.persistentID == host.id else {
            connect(host)
            return
        }
        cancelSavedIntent()
        #if DEBUG
        managedProgress = ViewerManagedConnectionProgress()
        #endif
        savedIntent = SavedConnectionIntent(host: host, preferLocal: preferLocal, autoReconnect: autoReconnect,
                                            cachedRoutes: preferLocal ? Self.orderedRoutes(host.usableLocalRoutes()) : [],
                                            cachedRoutesExpiresAt: host.localRoutesUpdatedAt?.addingTimeInterval(86_400))
        startSavedCycle()
    }

    func setAutoReconnect(_ enabled: Bool) {
        savedIntent?.autoReconnect = enabled
        if !enabled, channel == nil, savedIntent != nil {
            cancelSavedIntent()
            state = "Disconnected"
        }
    }

    func forgetSavedHost(_ id: UUID) {
        if savedIntent?.host.id == id { disconnect() }
    }

    func setSceneActive(_ active: Bool) {
        guard sceneActive != active else { return }
        sceneActive = active
        if active {
            if savedIntent != nil, channel == nil { startSavedCycle() }
        } else {
            pendingHEVCFallbackRetry = nil
            if savedIntent?.autoReconnect != true { cancelSavedIntent() }
            reconnectTask?.cancel()
            reconnectTask = nil
            attemptTimeout?.cancel()
            attemptTimeout = nil
            reconnectPending = false
            resumeSavedCycle = savedIntent != nil
            #if DEBUG
            managedProgress.establishedRoute = 0
            reportManagedProgress()
            #endif
            gamepadBridge?.releaseAll()
            closeCurrentTransport()
        }
    }

    private static func currentViewerDisplayProfile() -> (width: UInt16, height: UInt16, refreshHz: UInt16)? {
        #if os(iOS)
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let screen = scene?.screen ?? UIScreen.main
        let scale = screen.nativeScale > 0 ? screen.nativeScale : screen.scale
        let rawW = Int((screen.bounds.width * scale).rounded()) & ~1
        let rawH = Int((screen.bounds.height * scale).rounded()) & ~1
        // Report landscape full-screen pixel dimensions so the PC performs all scaling to match 1:1.
        let w = max(rawW, rawH)
        let h = min(rawW, rawH)
        let hz = screen.maximumFramesPerSecond
        #elseif os(macOS)
        guard let screen = NSApplication.shared.keyWindow?.screen ?? NSScreen.main else { return nil }
        let scale = screen.backingScaleFactor > 0 ? screen.backingScaleFactor : 1
        let w = Int((screen.frame.width * scale).rounded()) & ~1
        let h = Int((screen.frame.height * scale).rounded()) & ~1
        let hz = screen.maximumFramesPerSecond
        #else
        return nil
        #endif
        guard (320...8192).contains(w), (240...8192).contains(h) else { return nil }
        let clampedHz = UInt16(min(240, max(24, hz > 0 ? hz : 60)))
        return (UInt16(w), UInt16(h), clampedHz)
    }

    private func cancelSavedIntent() {
        savedIntent = nil
        pendingHEVCFallbackRetry = nil
        routeWrites.discardPending()
        resumeSavedCycle = false
        reconnectTask?.cancel()
        reconnectTask = nil
        attemptTimeout?.cancel()
        attemptTimeout = nil
        reconnectPending = false
        #if DEBUG
        reportManagedProgress()
        #endif
    }

    private static func orderedRoutes(_ routes: [LocalRouteCandidate]) -> [LocalRouteCandidate] {
        let (v6, v4) = (routes.filter { $0.address.contains(":") }, routes.filter { !$0.address.contains(":") })
        return Array((v6 + v4).prefix(4))
    }

    private func startSavedCycle() {
        guard sceneActive, channel == nil, let intent = savedIntent else { return }
        resumeSavedCycle = false
        let usableRoutes = intent.cachedRoutesExpiresAt.map { $0 > Date() } == true ? intent.cachedRoutes : []
        savedIntent?.cachedRoutes = usableRoutes
        savedIntent?.remainingRoutes = usableRoutes
        savedIntent?.attemptedLocalRoutes.removeAll()
        savedIntent?.vpnPending = true
        tryNextSavedRoute()
    }

    private func tryNextSavedRoute() {
        guard sceneActive, channel == nil, let intent = savedIntent else { return }
        if let deadline = intent.retryDeadline, ProcessInfo.processInfo.systemUptime >= deadline {
            stopSavedRetry()
            return
        }
        let route: LocalRouteCandidate?
        if let next = intent.remainingRoutes.first {
            savedIntent?.remainingRoutes.removeFirst()
            savedIntent?.attemptedLocalRoutes.insert(next)
            route = next
        } else if intent.vpnPending {
            savedIntent?.vpnPending = false
            route = nil
        } else {
            scheduleSavedRetry()
            return
        }
        reconnectPending = false
        #if DEBUG
        managedProgress.attempts += 1
        managedProgress.attemptedRoute = route == nil ? 2 : 1
        reportManagedProgress()
        #endif
        connect(intent.host.invite, saved: true, managedSaved: true, managedRoute: route)
        guard let channel else {
            cancelSavedIntent()
            return
        }
        let id = generation
        let timeout = SavedRoutePolicy.timeout(usingLocal: route != nil)
        let budget = intent.retryDeadline.map { max(0, $0 - ProcessInfo.processInfo.systemUptime) } ?? timeout
        attemptTimeout = Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(min(timeout, budget)))
            guard !Task.isCancelled, let self, self.generation == id, !self.connected, !self.terminating else { return }
            self.timedOutGeneration = id
            channel?.close()
        }
    }

    private func scheduleSavedRetry() {
        guard sceneActive, let intent = savedIntent, intent.autoReconnect else { stopSavedRetry(); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let retry = SavedRoutePolicy.retry(at: now, index: intent.retryIndex, deadline: intent.retryDeadline) else {
            stopSavedRetry()
            return
        }
        let (delay, deadline) = retry
        savedIntent?.retryDeadline = deadline
        savedIntent?.retryIndex += 1
        reconnectPending = true
        #if DEBUG
        reportManagedProgress()
        #endif
        error = nil
        state = "Retrying saved host in \(delay) s…"
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.savedIntent?.id == intent.id else { return }
            self.reconnectTask = nil
            self.reconnectPending = false
            self.startSavedCycle()
        }
    }

    private func stopSavedRetry() {
        if error == nil { error = "The saved host could not be reached. Select Connect to try again." }
        cancelSavedIntent()
        state = "Disconnected"
    }

    private func acceptLocalRoutes(_ routes: [LocalRouteCandidate], generation: UUID, usingLocal: Bool) {
        guard self.generation == generation, connected, !terminating,
              let intent = savedIntent, intent.preferLocal else { return }
        let ordered = Self.orderedRoutes(routes.filter { !intent.rejectedLocalRoutes.contains($0) })
        savedIntent?.cachedRoutes = ordered
        let updatedAt = Date()
        savedIntent?.cachedRoutesExpiresAt = updatedAt.addingTimeInterval(86_400)
        persistRoutes(ordered, updatedAt: updatedAt, intent: intent)
        let fresh = SavedRoutePolicy.migrationCandidates(ordered, attempted: intent.attemptedLocalRoutes,
                                                         usingLocal: usingLocal, alreadyMigrated: intent.triedMigration)
        guard !fresh.isEmpty else { return }
        savedIntent?.triedMigration = true
        savedIntent?.remainingRoutes = fresh
        savedIntent?.vpnPending = true
        closeCurrentTransport()
    }

    private func persistRoutes(_ routes: [LocalRouteCandidate], updatedAt: Date, intent: SavedConnectionIntent) {
        let request = SavedRouteWriteMailbox.Request(intentID: intent.id, generation: generation, pairing: intent.host,
                                                     routes: routes, updatedAt: updatedAt)
        guard routeWrites.offer(request) else { return }
        Task { [weak self] in
            while let self, let update = self.routeWrites.next(intentID: self.savedIntent?.id,
                                                              generation: self.generation) {
                await ViewerRoutePersistence.update(pairing: update.pairing, routes: update.routes, updatedAt: update.updatedAt)
                self.routeWrites.finishedWrite()
            }
        }
    }

    var saveableHost: (id: UUID, address: String)? {
        guard connected, let invite = authenticatedInvite, let id = invite.persistentID else { return nil }
        return (id, invite.host)
    }

    func savedHost(id: UUID, name: String) -> SavedHost? {
        guard saveableHost?.id == id, let invite = authenticatedInvite else { return nil }
        return SavedHost(id: id, name: name, invite: invite.url)
    }

    func connect(_ value: String) {
        if channel == nil { cancelSavedIntent() }
        connect(value, saved: false)
    }

    func connect(_ host: SavedHost) {
        if channel == nil { cancelSavedIntent() }
        connect(host.invite, saved: true)
    }

    #if DEBUG
    static let directLANTrialAddress = ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_LAN_CONNECT"]

    func connectForDirectLANTrial(_ host: SavedHost, originalAddress: String, originalPort: UInt16) {
        guard channel == nil else { return }
        guard let alternate = Self.directLANTrialAddress,
              let original = Self.canonicalIPv4(originalAddress),
              (original & 0xffc0_0000) == 0x6440_0000,
              let destination = DirectLANTestAddress.normalized(alternate),
              let invite = try? ConnectionInvite.parse(host.invite),
              invite.persistentID == host.id, !invite.relay,
              invite.host == originalAddress, invite.port == originalPort else {
            error = "Direct LAN test requires an exact saved Tailscale address and port and a private LAN IP address."
            return
        }
        let environment = ProcessInfo.processInfo.environment
        var testPort: UInt16?
        if let configured = environment["EIGHTREMOTE_TEST_LAN_PORT"] {
            let guardedMedia = environment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
            guard environment["EIGHTREMOTE_DIAGNOSTICS"] == "1",
                  environment["EIGHTREMOTE_SCROLL_BENCHMARK"] == "1",
                  environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1",
                  !Self.transportReplayRequested,
                  let port = UInt16(configured), port >= 49_152, String(port) == configured,
                  guardedMedia
                      ? (QuicReplayTransport.requested && Self.quicLiveRequested && Self.liveMediaRequested && port <= 65_533)
                      : !QuicReplayTransport.requested else {
                error = "An alternate private port requires the guarded scroll test."
                return
            }
            testPort = port
        }
        connect(host.invite, saved: true, transportHost: destination, allowTransportReplay: true,
                transportPort: testPort)
    }

    func connectForTransportReplay(_ host: SavedHost, originalAddress: String, originalPort: UInt16) {
        guard channel == nil else { return }
        guard let original = Self.canonicalIPv4(originalAddress),
              (original & 0xffc0_0000) == 0x6440_0000,
              let invite = try? ConnectionInvite.parse(host.invite),
              invite.persistentID == host.id, !invite.relay,
              invite.host == originalAddress, invite.port == originalPort else {
            error = "Transport testing requires an exact saved Tailscale address and port."
            return
        }
        connect(host.invite, saved: true, allowTransportReplay: true)
    }

    #endif

    static func isCanonicalTailscaleAddress(_ address: String) -> Bool {
        canonicalIPv4(address).map { ($0 & 0xffc0_0000) == 0x6440_0000 } == true
    }

    private static func canonicalIPv4(_ literal: String) -> UInt32? {
        let fields = literal.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4 else { return nil }
        var address: UInt32 = 0
        for field in fields {
            guard let octet = UInt8(field), String(octet) == field else { return nil }
            address = (address << 8) | UInt32(octet)
        }
        return address
    }

    private func connect(_ value: String, saved: Bool, transportHost: String? = nil,
                         allowTransportReplay: Bool = false, managedSaved: Bool = false,
                         managedRoute: LocalRouteCandidate? = nil, transportPort: UInt16? = nil) {
        guard channel == nil else { return }
        error = nil
        #if DEBUG
        let mediaFlag = ProcessInfo.processInfo.environment["EIGHTREMOTE_LIVE_MEDIA"]
        guard [nil, "0", "1"].contains(mediaFlag), !Self.liveMediaRequested || Self.quicLiveRequested else {
            error = "Live media testing requires the explicit QUIC live route."
            return
        }
        let hedgeEnvironment = ProcessInfo.processInfo.environment
        let hedgeFlag = hedgeEnvironment["EIGHTREMOTE_QUIC_IDR_HEDGE"]
        guard [nil, "0", "1"].contains(hedgeFlag), hedgeFlag != "1" || (
            Self.liveMediaRequested
                && hedgeEnvironment["EIGHTREMOTE_GUARDED_SCROLL_QUIC_MEDIA"] == "1"
                && hedgeEnvironment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
                && hedgeEnvironment["EIGHTREMOTE_SCROLL_BENCHMARK"] == "1"
                && hedgeEnvironment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1"
        ) else {
            error = "Keyframe hedge testing requires the guarded live media scroll trial."
            return
        }
        do {
            _ = try QuicReplayTransport.mode(environment: ProcessInfo.processInfo.environment,
                                             replayRequested: Self.transportReplayRequested)
        } catch {
            self.error = "The QUIC test mode configuration is invalid."
            return
        }
        if Self.quicLiveRequested {
            guard QuicReplayTransport.requested, !Self.transportReplayRequested,
                  allowTransportReplay, transportHost != nil, saved else {
                error = "QUIC video testing requires an exact saved host and private LAN endpoint, without transport replay."
                return
            }
        } else if QuicReplayTransport.requested && (!Self.transportReplayRequested || !allowTransportReplay || transportHost == nil) {
            error = "QUIC testing requires the transport replay and an explicit private LAN test endpoint."
            return
        }
        #endif
        let invite: ConnectionInvite
        do {
            invite = try ConnectionInvite.parse(value.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            self.error = saved ? "The saved pairing is invalid. Use a new pairing invite." :
                "Enter a valid 8Remote connection invite."
            return
        }
        #if DEBUG
        if Self.quicLiveRequested, invite.relay || invite.persistentID == nil {
            error = "QUIC video testing requires a saved direct pairing."
            return
        }
        #endif
        guard let port = NWEndpoint.Port(rawValue: managedRoute?.port ?? transportPort ?? invite.port) else { return }
        let destination = managedRoute?.address ?? transportHost ?? invite.host
        #if DEBUG
        if Self.transportReplayRequested {
            guard allowTransportReplay, saved, !invite.relay, invite.persistentID != nil,
                  ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1" else {
                error = "Transport testing requires diagnostics and an exact saved host address and port."
                return
            }
            startTransportReplay(invite: invite, host: destination, port: port,
                                 directLAN: transportHost != nil)
            return
        }
        #endif
        guard let renderer else {
            error = "Metal video rendering is unavailable on this device."
            return
        }
        #if DEBUG && os(iOS)
        let response: ScrollResponseTracker?
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK_SECONDS"] == "45",
           !(Self.extendedScrollBenchmarkAllowed && saved && !managedSaved && allowTransportReplay
                && transportHost != nil && transportPort != nil) {
            error = "A 45-second scroll requires the guarded private live-media diagnostic route."
            return
        }
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1" {
            let configured = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_COMMAND_RUN"] ?? ""
            guard let id = UInt64(configured), id > 0, String(id) == configured else {
                error = "Scroll command tracing requires a canonical positive command run ID."
                return
            }
        }
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] != nil,
           (ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] != "1" ||
            ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_RESPONSE_RUN"] == nil ||
            !Self.scrollBenchmarkEnabled || ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] != "1") {
            error = "Scroll command tracing requires the guarded synthetic response benchmark and diagnostics."
            return
        }
        if let configured = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_RESPONSE_RUN"] {
            guard Self.scrollBenchmarkEnabled, ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1",
                  let runID = UInt16(configured), runID > 0, String(runID) == configured else {
                error = "Scroll response testing requires diagnostics, the scroll benchmark, and a nonzero decimal run ID."
                return
            }
            response = ScrollResponseTracker(runID: runID, sessionStartUptime: ProcessInfo.processInfo.systemUptime,
                                             maximumIntents: Self.extendedScrollBenchmarkAllowed
                                                && ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK_SECONDS"] == "45" ? 2800 : 2000)
        } else {
            response = nil
        }
        #endif
        var prelude: String?
        if invite.relay, let room = invite.room, let ticket = invite.ticket {
            prelude = "8REMOTE1 viewer \(room) \(ticket)\n"
        }
        let parameters: NWParameters
        #if DEBUG
        do {
            parameters = Self.quicLiveRequested ? try QuicReplayTransport.clientParameters() : SecureChannel.tcpParameters()
        } catch {
            self.error = "The QUIC video test certificate configuration is invalid."
            return
        }
        #else
        parameters = SecureChannel.tcpParameters()
        #endif
        if managedRoute != nil {
            parameters.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(destination), port: port, using: parameters
        )
        let channel = SecureChannel(connection: connection, role: .viewer, secret: invite.key, relayPrelude: prelude)
        #if DEBUG
        channel.debugVideoPrefetch = ProcessInfo.processInfo.environment["EIGHTREMOTE_TCP_VIDEO_PREFETCH"] == "1"
            && saved && invite.persistentID != nil && !invite.relay && !managedSaved
            && transportHost.flatMap(LocalRouteAddress.normalized) != nil
            && !QuicReplayTransport.requested && !Self.transportReplayRequested && !Self.liveMediaRequested
        #endif
        let generation = UUID()
        self.generation = generation
        hostSupportsUDPInput = false
        udpInputSeq = 1
        hostTelemetry = nil
        mouseEventsThisWindow = 0
        keyEventsThisWindow = 0
        lastPipelineCounters = PipelineCounters()
        let pipelineStartUptime = ProcessInfo.processInfo.systemUptime
        self.pipelineStartUptime = pipelineStartUptime
        pipelineRecorder.beginSession(generation: generation, startedAt: pipelineStartUptime)
        let viewerDisplayProfile = Self.currentViewerDisplayProfile()
        scrollDiag = ""
        cancelUDPRecovery(resetAttempts: true)
        #if DEBUG && os(iOS)
        let backspaceProbe = BackspaceMeasurement.make(sessionID: generation)
        backspaceMeasurement = backspaceProbe
        let tcpRecoveryEligible = saved && !invite.relay && !Self.quicLiveRequested
            && transportHost != nil && DirectLANTestAddress.normalized(destination) != nil
        let typingProbe = TypingMeasurement.make(sessionID: generation, tcpRecoveryEligible: tcpRecoveryEligible)
        typingMeasurement = typingProbe
        #endif
        #if DEBUG
        #if os(iOS)
        let sessionStartUptime = response?.sessionStartUptime ?? ProcessInfo.processInfo.systemUptime
        #else
        let sessionStartUptime = ProcessInfo.processInfo.systemUptime
        #endif
        directLANTrialActive = !managedSaved && transportHost != nil
        let decodeGapTrace = ViewerDecodeGapTrace(sessionStartUptime: sessionStartUptime)
        performanceReport.beginSession(generation, at: sessionStartUptime, directLANTrial: directLANTrialActive, transportKind: Self.quicLiveRequested ? 1 : 0,
                                       videoPrefetchEnabled: channel.debugVideoPrefetch, decodeGapTrace: decodeGapTrace)
        #endif
        renderer.reset(to: generation) { [weak self] in
            guard let self, self.generation == generation, !self.terminating else { return }
            #if os(iOS)
            if VideoRenderer.usesAVRenderer {
                self.failSession("The viewer could not display the remote video or verify its input mapping.")
                return
            }
            #endif
            self.failSession("Metal could not render the remote video.")
        }
        resetStatistics()
        sequence = 1
        self.channel = channel
        hasSession = true
        let savedRouteLabel = managedRoute != nil ? "local network" :
            (Self.isCanonicalTailscaleAddress(invite.host) ? "Tailscale" : "saved address")
        state = managedSaved ? "Connecting over \(savedRouteLabel)…" : "Connecting…"
        #if DEBUG
        if Self.quicLiveRequested { state = "Connecting for QUIC video test…" }
        #endif
        let decoderQueue = DispatchQueue(label: "8Remote.viewer.decode", qos: .userInteractive)
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let collectsDiagnostics = environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
        let preferNV12 = renderer.supportsNV12 && environment["EIGHTREMOTE_NV12_DECODE"] != "0"
        let formatObserver: (@Sendable (VideoDecoder.FormatMetadata) -> Void)?
        if collectsDiagnostics {
            formatObserver = { [weak renderer] metadata in
                renderer?.recordDecoderFormat(metadata, generation: generation)
            }
        } else {
            formatObserver = nil
        }
        #else
        let preferNV12 = renderer.supportsNV12
        let formatObserver: (@Sendable (VideoDecoder.FormatMetadata) -> Void)? = nil
        #endif
        let decoder = VideoDecoder(preferNV12: preferNV12, formatObserver: formatObserver) { [weak renderer] frame, _ in
            try renderer?.submit(frame, generation: generation)
        }
        #if DEBUG
        let sendFeedback: (VideoFeedback) -> Void = { [weak channel, weak renderer] feedback in
            guard let channel else { return }
            let message = ChannelMessage.status(feedback.encode())
            if collectsDiagnostics, case .decoded = feedback {
                let started = DispatchTime.now().uptimeNanoseconds
                channel.send(message) { [weak renderer] sent in
                    guard sent else { return }
                    renderer?.recordDecodedACKLocalSend(DispatchTime.now().uptimeNanoseconds - started,
                                                        generation: generation)
                }
            } else {
                channel.send(message)
            }
        }
        // Both callbacks are serialized by SecureChannel. Consume the timing
        // before dispatching decode so it cannot be reused for another packet.
        var receiveTiming = ViewerDecodeGapTrace.PendingTiming()
        if collectsDiagnostics && !Self.liveMediaRequested {
            channel.onVideoReceiveTiming = { [weak renderer] timing in
                receiveTiming.set(.init(header: timing.headerNanoseconds, body: timing.bodyNanoseconds,
                                        decrypt: timing.decryptNanoseconds))
                renderer?.recordVideoReceiveTiming(timing, generation: generation)
            }
        }
        #else
        let sendFeedback: (VideoFeedback) -> Void = { [weak channel] feedback in
            channel?.send(.status(feedback.encode()))
        }
        #endif
        let acknowledgesVideo = AtomicBoolBox(false)
        let hevcHostKey = invite.persistentID?.uuidString ?? destination
        let allowHEVCForHost = !hevcDisabledHosts.contains(hevcHostKey)
        let routeOffers = SavedRouteOfferMailbox()
        let requestsLocalRoutes = managedSaved && savedIntent?.preferLocal == true
        let usingLocalRoute = managedRoute != nil
        #if os(iOS)
        let wantsLocalCursor = (UserDefaults.standard.object(forKey: "viewerLocalCursor") as? Bool) ?? true
        #else
        let wantsLocalCursor = false
        #endif
        let routeBadgeName = managedRoute != nil ? "LAN" :
            (invite.relay ? "Relay" :
                (Self.isCanonicalTailscaleAddress(destination) ? "Tailscale" :
                    (LocalRouteAddress.normalized(destination) != nil ? "LAN" : "Direct")))
        channel.onRTT = { [weak self] rtt in
            DispatchQueue.main.async {
                guard let self, self.generation == generation, self.connected else { return }
                if self.udpVideoActive && ProcessInfo.processInfo.systemUptime - self.lastUDPRTTAt < 5.0 {
                    return
                }
                self.pingMs = rtt
            }
        }
        channel.onReady = { [weak self, weak channel] in
            #if DEBUG
            if !Self.liveMediaRequested { sendFeedback(.request) }
            #else
            sendFeedback(.request)
            #endif
            if requestsLocalRoutes, let request = try? LocalRouteControl.request.encode() {
                channel?.send(.ping(request))
            }
            if wantsLocalCursor, let cursorRequest = try? LocalCursorControl.request.encode() {
                channel?.send(.ping(cursorRequest))
            }
            channel?.send(.ping(RelativeMouseControl.request.encode()))
            #if DEBUG
            let allowsHEVC = !Self.liveMediaRequested
            let allowsV18 = !Self.liveMediaRequested && !QuicReplayTransport.requested
            #else
            let allowsHEVC = true
            let allowsV18 = true
            #endif
            if let viewerDisplayProfile,
               let dpReq = try? DisplayProfileControl.profile(
                   width: viewerDisplayProfile.width,
                   height: viewerDisplayProfile.height,
                   refreshHz: viewerDisplayProfile.refreshHz,
                   flags: 1
               ).encode() {
                channel?.send(.ping(dpReq))
            }
            if allowsHEVC, allowHEVCForHost, VideoDecoder.supportsHardwareHEVC {
                channel?.send(.ping(VideoCodecControl.requestHEVC.encode()))
            }
            if allowsV18 {
                if !invite.relay {
                    channel?.send(.ping(UDPMediaV2Control.request(caps: UDPMediaV2Control.capAll).encode()))
                }
                if !invite.relay, let req = try? UDPMediaControl.request.encode() {
                    channel?.send(.ping(req))
                }
                if !invite.relay {
                    channel?.send(.ping(UDPInputControl.request.encode()))
                }
                if let audReq = try? AudioControl.request.encode() {
                    channel?.send(.ping(audReq))
                }
                if let gpReq = try? GamepadControl.request.encode() {
                    channel?.send(.ping(gpReq))
                }
            }
            if let teleReq = try? HostTelemetryControl.request.encode() {
                channel?.send(.ping(teleReq))
            }
            DispatchQueue.main.async {
                guard let self, self.generation == generation, !self.terminating,
                      self.timedOutGeneration != generation else { return }
                if invite.persistentID != nil { self.authenticatedInvite = invite }
                self.connected = true
                self.routeBadge = routeBadgeName
                self.statisticsSample = (ProcessInfo.processInfo.systemUptime, renderer.snapshot(resetWindowMaximums: true))
                self.state = managedSaved ? "Connected over \(savedRouteLabel)" : "Connected"
                #if DEBUG
                if Self.quicLiveRequested { self.state = "QUIC video test connected" }
                #endif
                if managedSaved {
                    self.attemptTimeout?.cancel()
                    self.attemptTimeout = nil
                    self.savedIntent?.connectedAt = ProcessInfo.processInfo.systemUptime
                    #if DEBUG
                    self.managedProgress.authenticatedAttempts += 1
                    self.managedProgress.establishedRoute = usingLocalRoute ? 1 : 2
                    self.reportManagedProgress()
                    #endif
                }
                #if DEBUG && os(iOS)
                self.startTypingBenchmark(generation: generation)
                if Self.scrollDisplayTraceEnabled, !VideoRenderer.usesAVRenderer, let response {
                    renderer.setScrollPresentationObserver(generation: generation) { [weak response] pixels, time in
                        response?.observeDisplay(pixels, at: time)
                    }
                }
                self.startScrollBenchmark(generation: generation, sessionStartUptime: sessionStartUptime, response: response)
                #endif
            }
        }
        var startLiveMedia: (() throws -> Void)?
        #if DEBUG
        // Accessed only on the authenticated main channel's serial queue.
        var receiveHedgedKeyframe: ((Data, @escaping (Bool) -> Void) -> Void)?
        let hedgesLiveKeyframes = ProcessInfo.processInfo.environment["EIGHTREMOTE_QUIC_IDR_HEDGE"] == "1"
        #endif
        var hybridUDP = HybridUDPDecodeState()
        let cancelUDPTimers: () -> Void = {
            hybridUDP.keyframeRetryWork?.cancel()
            hybridUDP.keyframeRetryWork = nil
            hybridUDP.reorderTimerWork?.cancel()
            hybridUDP.reorderTimerWork = nil
            hybridUDP.partialExpiryWork?.cancel()
            hybridUDP.partialExpiryWork = nil
            hybridUDP.rpiFallbackWork?.cancel()
            hybridUDP.rpiFallbackWork = nil
            for (_, w) in hybridUDP.nackTimers { w.cancel() }
            hybridUDP.nackTimers.removeAll()
            for (_, w) in hybridUDP.tailNackTimers { w.cancel() }
            hybridUDP.tailNackTimers.removeAll()
        }
        self.onUDPToggle = { enabled in
            decoderQueue.async {
                cancelUDPTimers()
                if let old = hybridUDP.activeGopID {
                    hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, old)
                    hybridUDP.activeGopID = nil
                }
                hybridUDP.awaitingRPI = false
                hybridUDP.rpiRecoveryWindowFrames = 0
                if enabled {
                    hybridUDP.downgradedToTCP = false
                    hybridUDP.keyframeRequests = UDPKeyframeRequests()
                    hybridUDP.decodedUDPFrames = 0
                    hybridUDP.pendingOrderedPackets.removeAll()
                    hybridUDP.pendingFutureGops.removeAll()
                    hybridUDP.reassembler.reset()
                } else {
                    hybridUDP.downgradedToTCP = true
                    hybridUDP.awaitingKeyframe = true
                    hybridUDP.pendingOrderedPackets.removeAll()
                    hybridUDP.pendingFutureGops.removeAll()
                    hybridUDP.reassembler.reset()
                }
            }
        }
        let downgradeUDPToTCP: () -> Void = { [weak self, weak channel] in
            cancelUDPTimers()
            guard !hybridUDP.downgradedToTCP else { return }
            if let old = hybridUDP.activeGopID {
                hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, old)
                hybridUDP.activeGopID = nil
            }
            hybridUDP.downgradedToTCP = true
            hybridUDP.awaitingKeyframe = true
            hybridUDP.awaitingRPI = false
            hybridUDP.rpiRecoveryWindowFrames = 0
            hybridUDP.pendingOrderedPackets.removeAll()
            hybridUDP.pendingFutureGops.removeAll()
            hybridUDP.reassembler.reset()
            if let dis = try? UDPMediaControl.disable.encode() {
                channel?.send(.status(dis))
            }
            DispatchQueue.main.async { [weak self, weak channel] in
                guard let self, self.generation == generation, !self.terminating else { return }
                self.udpReceiver?.stop()
                self.udpReceiver = nil
                self.udpReceiverBox.setReceiver(nil)
                self.udpVideoActive = false
                self.lastUDPRTTAt = 0
                if !invite.relay, let channel {
                    self.scheduleUDPRecovery(generation: generation, channel: channel)
                }
            }
        }
        var requestUDPKeyframe: (() -> Void)?
        requestUDPKeyframe = { [weak self, weak channel] in
            guard !hybridUDP.downgradedToTCP else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if hybridUDP.lastKeyframeReqNs > 0 && nowNs >= hybridUDP.lastKeyframeReqNs
                && nowNs - hybridUDP.lastKeyframeReqNs < 60_000_000 {
                if hybridUDP.keyframeRetryWork == nil {
                    let delayNs = (60_000_000 - (nowNs - hybridUDP.lastKeyframeReqNs)) + 2_000_000
                    let work = DispatchWorkItem { [weak channel] in
                        hybridUDP.keyframeRetryWork = nil
                        guard channel != nil, !hybridUDP.downgradedToTCP, hybridUDP.awaitingKeyframe else { return }
                        requestUDPKeyframe?()
                    }
                    hybridUDP.keyframeRetryWork = work
                    decoderQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs)), execute: work)
                }
                return
            }
            hybridUDP.keyframeRetryWork?.cancel()
            hybridUDP.keyframeRetryWork = nil
            hybridUDP.lastKeyframeReqNs = nowNs
            switch hybridUDP.keyframeRequests.next() {
            case .giveUp:
                downgradeUDPToTCP()
                return
            case .wait:
                break
            case .send:
                if let req = try? UDPMediaControl.keyframeRequest.encode() {
                    channel?.send(.status(req))
                    channel?.send(.ping(UDPKeyframeRequests.ping))
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpKeyframeReqCount += 1
                    }
                }
            }
            let safety = DispatchWorkItem { [weak channel] in
                hybridUDP.keyframeRetryWork = nil
                guard channel != nil, !hybridUDP.downgradedToTCP, hybridUDP.awaitingKeyframe else { return }
                requestUDPKeyframe?()
            }
            hybridUDP.keyframeRetryWork = safety
            decoderQueue.asyncAfter(deadline: .now() + .milliseconds(110), execute: safety)
        }
        let enterAwaitingKeyframe: (UInt32?, Bool) -> Void = { retiringGopID, resetDecoder in
            hybridUDP.reorderTimerWork?.cancel()
            hybridUDP.reorderTimerWork = nil
            hybridUDP.rpiFallbackWork?.cancel()
            hybridUDP.rpiFallbackWork = nil
            hybridUDP.awaitingRPI = false
            hybridUDP.rpiRecoveryWindowFrames = 0
            if let old = hybridUDP.activeGopID {
                hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, old)
                hybridUDP.activeGopID = nil
            }
            if let retiringGopID {
                hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, retiringGopID)
            }
            hybridUDP.pendingOrderedPackets.removeAll()
            hybridUDP.awaitingKeyframe = true
            if resetDecoder {
                hybridUDP.needsDecoderReset = true
            }
            hybridUDP.reassembler.prune(retiredGopID: hybridUDP.retiredGopID)
            requestUDPKeyframe?()
        }
        let triggerRPIOrKeyframe: (UInt32, UInt32) -> Void = { [weak self, weak channel] gopID, lostPIndex in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let canSendRPI = (hybridUDP.v2Caps & UDPMediaV2Control.capRPI) != 0
                && !hybridUDP.rpiDisabledForSession
                && !hybridUDP.awaitingRPI
                && !hybridUDP.awaitingKeyframe
                && !hybridUDP.needsDecoderReset
                && hybridUDP.lastDecodedTs > 0
                && hybridUDP.activeGopID == gopID
                && (hybridUDP.lastRPISentNs == 0 || (nowNs >= hybridUDP.lastRPISentNs && nowNs - hybridUDP.lastRPISentNs >= 30_000_000))
            guard canSendRPI else {
                enterAwaitingKeyframe(gopID, false)
                return
            }
            hybridUDP.reorderTimerWork?.cancel()
            hybridUDP.reorderTimerWork = nil
            hybridUDP.pendingOrderedPackets.removeAll()
            hybridUDP.awaitingRPI = true
            hybridUDP.lastRPISentNs = nowNs
            let lostFrameID = UDPMediaCodec.makeFrameID(gopID: gopID, pIndex: lostPIndex)
            let cleanTs = hybridUDP.lastDecodedTs
            self?.udpReceiverBox.sendRPI(lastCleanTsUs: cleanTs, lostFrameID: lostFrameID)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, !self.terminating else { return }
                self.udpRPISentCount += 1
            }
            let fallback = DispatchWorkItem { [weak channel] in
                hybridUDP.rpiFallbackWork = nil
                guard channel != nil, !hybridUDP.downgradedToTCP,
                      hybridUDP.awaitingRPI, hybridUDP.activeGopID == gopID else { return }
                hybridUDP.awaitingRPI = false
                enterAwaitingKeyframe(gopID, false)
            }
            hybridUDP.rpiFallbackWork = fallback
            decoderQueue.asyncAfter(deadline: .now() + .milliseconds(45), execute: fallback)
        }
        let scheduleReorderTimer: (UInt32, UInt32) -> Void = { [weak self, weak channel] gopID, missingPIndex in
            guard hybridUDP.reorderTimerWork == nil else { return }
            let missingFrameID = UDPMediaCodec.makeFrameID(gopID: gopID, pIndex: missingPIndex)
            let unrecoverable = hybridUDP.reassembler.isParityUnrecoverable(frameID: missingFrameID)
            let hasPartial = hybridUDP.reassembler.hasPartial(frameID: missingFrameID)
            let delayMs = unrecoverable ? 6 : (hasPartial ? 32 : 16)
            let work = DispatchWorkItem { [weak self, weak channel] in
                hybridUDP.reorderTimerWork = nil
                guard channel != nil, !hybridUDP.downgradedToTCP, !hybridUDP.awaitingKeyframe,
                      hybridUDP.activeGopID == gopID, hybridUDP.expectedPIndex == missingPIndex else { return }
                triggerRPIOrKeyframe(gopID, missingPIndex)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.udpDroppedFrames += 1
                    self.udpDropReorder += 1
                }
            }
            hybridUDP.reorderTimerWork = work
            decoderQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
        var schedulePartialExpiryTimer: (() -> Void)?
        schedulePartialExpiryTimer = { [weak self, weak channel] in
            guard hybridUDP.partialExpiryWork == nil, !hybridUDP.downgradedToTCP,
                  hybridUDP.reassembler.partialFrameCount > 0 else { return }
            let work = DispatchWorkItem { [weak self, weak channel] in
                hybridUDP.partialExpiryWork = nil
                guard channel != nil, !hybridUDP.downgradedToTCP else { return }
                let prevExpired = hybridUDP.reassembler.expiredFrameCount
                try? hybridUDP.reassembler.expire(at: DispatchTime.now().uptimeNanoseconds)
                if hybridUDP.reassembler.expiredFrameCount > prevExpired {
                    let delta = hybridUDP.reassembler.expiredFrameCount - prevExpired
                    if let activeGop = hybridUDP.activeGopID {
                        triggerRPIOrKeyframe(activeGop, hybridUDP.expectedPIndex)
                    } else if !hybridUDP.awaitingKeyframe {
                        enterAwaitingKeyframe(nil, false)
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpDroppedFrames += delta
                        self.udpDropExpired += delta
                    }
                }
                if hybridUDP.reassembler.partialFrameCount > 0 {
                    schedulePartialExpiryTimer?()
                }
            }
            hybridUDP.partialExpiryWork = work
            decoderQueue.asyncAfter(deadline: .now() + .milliseconds(48), execute: work)
        }
        let maybeSendVSyncHint: () -> Void = { [weak self, weak renderer] in
            guard let renderer, let sample = renderer.currentArrivalToVsyncUs() else { return }
            renderer.recordVsyncPhase(arrivalToVsyncUs: sample.arrivalToVsyncUs, generation: generation)
            guard !hybridUDP.downgradedToTCP,
                  (hybridUDP.v2Caps & UDPMediaV2Control.capVSyncLock) != 0 else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            guard hybridUDP.lastVsyncHintNs == 0
                || (nowNs >= hybridUDP.lastVsyncHintNs && nowNs - hybridUDP.lastVsyncHintNs >= 80_000_000) else { return }
            hybridUDP.lastVsyncHintNs = nowNs
            self?.udpReceiverBox.sendVSync(arrivalToVsyncUs: sample.arrivalToVsyncUs, periodUs: sample.periodUs)
        }
        let decodeOrderedUDPChain: (VideoPacket, Int) -> Void = { [weak self, weak renderer] firstPacket, firstByteCount in
            guard let renderer else { return }
            var nextToDecode: (packet: VideoPacket, byteCount: Int)? = (firstPacket, firstByteCount)
            while let current = nextToDecode {
                hybridUDP.expectedPIndex &+= 1
                if current.packet.timestampUs <= hybridUDP.lastDecodedTs {
                    nextToDecode = hybridUDP.pendingOrderedPackets.removeValue(forKey: hybridUDP.expectedPIndex)
                    if hybridUDP.pendingOrderedPackets.isEmpty {
                        hybridUDP.reorderTimerWork?.cancel()
                        hybridUDP.reorderTimerWork = nil
                    } else if nextToDecode == nil, let activeGop = hybridUDP.activeGopID {
                        hybridUDP.reorderTimerWork?.cancel()
                        hybridUDP.reorderTimerWork = nil
                        scheduleReorderTimer(activeGop, hybridUDP.expectedPIndex)
                    }
                    continue
                }
                let started = DispatchTime.now().uptimeNanoseconds
                guard renderer.recordEncodedBytes(current.byteCount, generation: generation) else { return }
                do {
                    try decoder.decode(current.packet)
                    hybridUDP.lastDecodedTs = current.packet.timestampUs
                    if hybridUDP.rpiRecoveryWindowFrames > 0 {
                        hybridUDP.rpiRecoveryWindowFrames -= 1
                    }
                    let completed = DispatchTime.now().uptimeNanoseconds
                    _ = renderer.recordDecodeDuration(startedAt: started, completedAt: completed, packetTimestampUs: current.packet.timestampUs,
                                                      dueSince: hybridUDP.pictureDue(), generation: generation)
                    maybeSendVSyncHint()
                    hybridUDP.keyframeRequests.pictureDecoded()
                    hybridUDP.decodedUDPFrames += 1
                    if hybridUDP.decodedUDPFrames == 60 {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            self.cancelUDPRecovery(resetAttempts: true)
                        }
                    }
                    if acknowledgesVideo.value {
                        self?.udpReceiverBox.sendAck(current.packet.timestampUs)
                        if hybridUDP.decodedUDPFrames % 10 == 0 {
                            sendFeedback(.decoded(timestampUs: current.packet.timestampUs))
                        }
                    }
                    nextToDecode = hybridUDP.pendingOrderedPackets.removeValue(forKey: hybridUDP.expectedPIndex)
                    if hybridUDP.pendingOrderedPackets.isEmpty {
                        hybridUDP.reorderTimerWork?.cancel()
                        hybridUDP.reorderTimerWork = nil
                    } else if nextToDecode == nil, let activeGop = hybridUDP.activeGopID {
                        hybridUDP.reorderTimerWork?.cancel()
                        hybridUDP.reorderTimerWork = nil
                        scheduleReorderTimer(activeGop, hybridUDP.expectedPIndex)
                    }
                } catch {
                    if hybridUDP.rpiRecoveryWindowFrames > 0 {
                        hybridUDP.rpiDisabledForSession = true
                        hybridUDP.rpiRecoveryWindowFrames = 0
                    }
                    enterAwaitingKeyframe(hybridUDP.activeGopID, true)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpDroppedFrames += 1
                        self.udpDropDecode += 1
                    }
                    break
                }
            }
        }
        var sendNACKForFrame: ((UInt64, Bool, UInt64) -> Void)?
        let scheduleTailNACK: (UInt64, Int) -> Void = { [weak channel] frameID, delayMs in
            guard hybridUDP.tailNackTimers[frameID] == nil else { return }
            let work = DispatchWorkItem { [weak channel] in
                hybridUDP.tailNackTimers.removeValue(forKey: frameID)
                guard channel != nil, !hybridUDP.downgradedToTCP else { return }
                sendNACKForFrame?(frameID, true, 8_000_000)
            }
            hybridUDP.tailNackTimers[frameID] = work
            decoderQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
        sendNACKForFrame = { [weak self, weak channel] frameID, includeTail, minIntervalNs in
            guard channel != nil, !hybridUDP.downgradedToTCP,
                  (hybridUDP.v2Caps & UDPMediaV2Control.capNACKRTX) != 0,
                  hybridUDP.reassembler.hasPartial(frameID: frameID) else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            // While a picture of several blocks keeps coming, only the gaps in it are asked for, and its end later.
            let stillArriving = hybridUDP.reassembler.isStillArriving(frameID: frameID, at: nowNs)
            if includeTail && stillArriving { scheduleTailNACK(frameID, 6) }
            let wholeFrame = includeTail && !stillArriving
            guard hybridUDP.reassembler.canSendNACK(
                frameID: frameID, at: nowNs, minIntervalNs: minIntervalNs,
                maxAttempts: 2 * hybridUDP.reassembler.blockCount(frameID: frameID)
            ) else { return }
            let missing = hybridUDP.reassembler.missingDataIndicesForNACK(
                frameID: frameID, includeTail: wholeFrame, minReorderGap: wholeFrame ? 1 : 2
            )
            guard !missing.isEmpty else { return }
            hybridUDP.reassembler.recordNACKSent(frameID: frameID, at: nowNs)
            self?.udpReceiverBox.sendNACK(frameID: frameID, missing: missing)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, !self.terminating else { return }
                self.udpNackSentCount += 1
            }
            if hybridUDP.nackTimers[frameID] == nil {
                let retry = DispatchWorkItem { [weak channel] in
                    hybridUDP.nackTimers.removeValue(forKey: frameID)
                    guard channel != nil, !hybridUDP.downgradedToTCP,
                          hybridUDP.reassembler.hasPartial(frameID: frameID) else { return }
                    sendNACKForFrame?(frameID, true, 10_000_000)
                }
                hybridUDP.nackTimers[frameID] = retry
                decoderQueue.asyncAfter(deadline: .now() + .milliseconds(12), execute: retry)
            }
        }
        let scheduleNACKTimers: (UInt64, Bool) -> Void = { [weak channel] frameID, isActiveOrKF in
            guard (hybridUDP.v2Caps & UDPMediaV2Control.capNACKRTX) != 0,
                  hybridUDP.reassembler.hasPartial(frameID: frameID) else { return }
            if hybridUDP.nackTimers[frameID] == nil,
               !hybridUDP.reassembler.missingDataIndicesForNACK(frameID: frameID, includeTail: false, minReorderGap: 2).isEmpty {
                let work = DispatchWorkItem { [weak channel] in
                    hybridUDP.nackTimers.removeValue(forKey: frameID)
                    guard channel != nil, !hybridUDP.downgradedToTCP else { return }
                    sendNACKForFrame?(frameID, false, 3_000_000)
                }
                hybridUDP.nackTimers[frameID] = work
                decoderQueue.asyncAfter(deadline: .now() + .milliseconds(3), execute: work)
            }
            if isActiveOrKF, hybridUDP.tailNackTimers[frameID] == nil {
                let shardCount = hybridUDP.reassembler.partialDataCount(frameID: frameID) ?? 16
                scheduleTailNACK(frameID, min(18, max(9, 6 + shardCount / 8)))
            }
        }
        let handleUDPFragment: (UDPMediaCodec.Fragment) -> Void = { [weak self, weak renderer] fragment in
            guard renderer != nil, !hybridUDP.downgradedToTCP,
                  fragment.version != 2 || fragment.totalBytes <= UDPMediaCodec.v2LargestPicture(caps: hybridUDP.v2Caps)
            else { return }
            hybridUDP.hasReceivedUDP = true
            let (fragGopID, fragPIndex) = UDPMediaCodec.splitFrameID(fragment.frameID)
            let isUDPKeyframe = (fragPIndex == 0 && (fragment.flags & UDPMediaCodec.flagKeyframe) != 0
                                 && (hybridUDP.v2Caps & UDPMediaV2Control.capUDPKeyframe) != 0)
            if (!isUDPKeyframe && fragPIndex == 0) || fragGopID <= hybridUDP.retiredGopID
                || (!isUDPKeyframe && hybridUDP.tcpKeyframeOrdinal > 0 && fragGopID < hybridUDP.tcpKeyframeOrdinal)
                || (isUDPKeyframe && hybridUDP.tcpKeyframeOrdinal > 0 && fragGopID <= hybridUDP.tcpKeyframeOrdinal) {
                return
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            // What still comes of a picture already shown does not announce the next one.
            if hybridUDP.dueSinceNs == 0, fragGopID != hybridUDP.activeGopID || fragPIndex >= hybridUDP.expectedPIndex {
                hybridUDP.dueSinceNs = nowNs
            }
            let prevExpired = hybridUDP.reassembler.expiredFrameCount
            let assembled: Data?
            do {
                assembled = try hybridUDP.reassembler.assemble(fragment, at: nowNs)
            } catch UDPMediaCodec.Failure.replay {
                return
            } catch {
                enterAwaitingKeyframe(hybridUDP.activeGopID ?? fragGopID, false)
                return
            }
            if hybridUDP.reassembler.lastParityRecoveryFrameID != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.udpFECRecoveredCount += 1
                }
            }
            if hybridUDP.reassembler.lastRTXRecoveryFrameID != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.udpRTXRecoveredCount += 1
                }
            }
            if hybridUDP.reassembler.expiredFrameCount > prevExpired {
                let delta = hybridUDP.reassembler.expiredFrameCount - prevExpired
                if let activeGop = hybridUDP.activeGopID {
                    triggerRPIOrKeyframe(activeGop, hybridUDP.expectedPIndex)
                } else if !hybridUDP.awaitingKeyframe {
                    enterAwaitingKeyframe(nil, false)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.udpDroppedFrames += delta
                    self.udpDropExpired += delta
                }
            }
            if hybridUDP.reassembler.partialFrameCount == 0 {
                hybridUDP.partialExpiryWork?.cancel()
                hybridUDP.partialExpiryWork = nil
            } else {
                schedulePartialExpiryTimer?()
            }
            guard let payload = assembled else {
                if fragment.version == 2 {
                    let isActiveTarget = isUDPKeyframe || (hybridUDP.activeGopID == fragGopID && fragPIndex == hybridUDP.expectedPIndex)
                    scheduleNACKTimers(fragment.frameID, isActiveTarget)
                } else if fragment.index >= fragment.count,
                          hybridUDP.reassembler.isParityUnrecoverable(frameID: fragment.frameID),
                          hybridUDP.activeGopID == fragGopID,
                          fragPIndex == hybridUDP.expectedPIndex,
                          !hybridUDP.awaitingKeyframe {
                    hybridUDP.reorderTimerWork?.cancel()
                    hybridUDP.reorderTimerWork = nil
                    let work = DispatchWorkItem { [weak self, weak channel] in
                        hybridUDP.reorderTimerWork = nil
                        guard channel != nil, !hybridUDP.downgradedToTCP, !hybridUDP.awaitingKeyframe,
                              hybridUDP.activeGopID == fragGopID, hybridUDP.expectedPIndex == fragPIndex else { return }
                        enterAwaitingKeyframe(fragGopID, false)
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            self.udpDroppedFrames += 1
                            self.udpDropUnrec += 1
                        }
                    }
                    hybridUDP.reorderTimerWork = work
                    decoderQueue.asyncAfter(deadline: .now() + .milliseconds(6), execute: work)
                }
                return
            }
            hybridUDP.nackTimers.removeValue(forKey: fragment.frameID)?.cancel()
            hybridUDP.tailNackTimers.removeValue(forKey: fragment.frameID)?.cancel()
            if isUDPKeyframe {
                guard let packet = try? VideoPacket.decode(payload), packet.isKeyframe else { return }
                guard let renderer else { return }
                cancelUDPTimers()
                if fragGopID > 1 {
                    hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, fragGopID - 1)
                }
                if let old = hybridUDP.activeGopID {
                    hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, old)
                }
                hybridUDP.tcpKeyframeOrdinal = fragGopID
                hybridUDP.lastTCPKeyframeTs = packet.timestampUs
                hybridUDP.activeGopID = fragGopID
                hybridUDP.expectedPIndex = 1
                hybridUDP.awaitingKeyframe = false
                hybridUDP.awaitingRPI = false
                hybridUDP.rpiRecoveryWindowFrames = 0
                hybridUDP.pendingOrderedPackets.removeAll()
                if hybridUDP.needsDecoderReset
                    || (hybridUDP.lastDecodedTs > 0 && packet.timestampUs <= hybridUDP.lastDecodedTs) {
                    decoder.resetForRecovery()
                    hybridUDP.lastDecodedTs = 0
                    hybridUDP.needsDecoderReset = false
                }
                hybridUDP.reassembler.prune(retiredGopID: hybridUDP.retiredGopID)
                let started = DispatchTime.now().uptimeNanoseconds
                guard renderer.recordEncodedBytes(payload.count, generation: generation) else { return }
                do {
                    try decoder.decode(packet)
                    hybridUDP.lastDecodedTs = packet.timestampUs
                    hybridUDP.keyframeRequests.pictureDecoded()
                    hybridUDP.decodedUDPFrames += 1
                    let completed = DispatchTime.now().uptimeNanoseconds
                    _ = renderer.recordDecodeDuration(startedAt: started, completedAt: completed, packetTimestampUs: packet.timestampUs,
                                                      dueSince: hybridUDP.pictureDue(), generation: generation)
                    maybeSendVSyncHint()
                    let observedCodec = packet.codec
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        if self.activeCodec != observedCodec { self.activeCodec = observedCodec }
                        self.tcpKeyframeCount += 1
                    }
                    if acknowledgesVideo.value {
                        self?.udpReceiverBox.sendAck(packet.timestampUs)
                        sendFeedback(.decoded(timestampUs: packet.timestampUs))
                    }
                    for key in hybridUDP.pendingFutureGops.keys where key <= hybridUDP.retiredGopID || key < fragGopID {
                        hybridUDP.pendingFutureGops.removeValue(forKey: key)
                    }
                    if let queued = hybridUDP.pendingFutureGops.removeValue(forKey: fragGopID) {
                        var valid = queued.filter {
                            $0.value.packet.timestampUs > hybridUDP.lastTCPKeyframeTs
                                && $0.value.packet.timestampUs > hybridUDP.lastDecodedTs
                        }
                        if let first = valid.removeValue(forKey: 1) {
                            for (idx, entry) in valid where idx >= 2 && idx <= 6 {
                                hybridUDP.pendingOrderedPackets[idx] = entry
                            }
                            decodeOrderedUDPChain(first.packet, first.byteCount)
                        } else if !valid.isEmpty {
                            let ordered = valid.sorted(by: { $0.key < $1.key })
                            for (idx, entry) in ordered.prefix(4) where idx <= 6 {
                                hybridUDP.pendingOrderedPackets[idx] = entry
                            }
                            scheduleReorderTimer(fragGopID, 1)
                        }
                    }
                } catch {
                    enterAwaitingKeyframe(fragGopID, true)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpDroppedFrames += 1
                        self.udpDropDecode += 1
                    }
                }
                return
            }
            guard let packet = try? VideoPacket.decode(payload), !packet.isKeyframe else { return }
            if hybridUDP.tcpKeyframeOrdinal == 0 || fragGopID > hybridUDP.tcpKeyframeOrdinal || hybridUDP.awaitingKeyframe {
                if hybridUDP.awaitingKeyframe && fragGopID <= hybridUDP.retiredGopID { return }
                guard fragPIndex <= 6 else { return }
                for key in hybridUDP.pendingFutureGops.keys where key <= hybridUDP.retiredGopID || (hybridUDP.tcpKeyframeOrdinal > 0 && key < hybridUDP.tcpKeyframeOrdinal) {
                    hybridUDP.pendingFutureGops.removeValue(forKey: key)
                }
                if hybridUDP.pendingFutureGops[fragGopID] == nil && hybridUDP.pendingFutureGops.count >= 2 {
                    if let smallest = hybridUDP.pendingFutureGops.keys.min() {
                        if fragGopID < smallest { return }
                        hybridUDP.pendingFutureGops.removeValue(forKey: smallest)
                    }
                }
                var bucket = hybridUDP.pendingFutureGops[fragGopID] ?? [:]
                if bucket.count < 6 || bucket[fragPIndex] != nil {
                    bucket[fragPIndex] = (packet, payload.count)
                    hybridUDP.pendingFutureGops[fragGopID] = bucket
                }
                return
            }
            guard hybridUDP.lastTCPKeyframeTs > 0, !hybridUDP.awaitingKeyframe,
                  fragGopID == hybridUDP.tcpKeyframeOrdinal,
                  fragGopID > hybridUDP.retiredGopID,
                  packet.timestampUs > hybridUDP.lastTCPKeyframeTs,
                  packet.timestampUs > hybridUDP.lastDecodedTs else { return }
            let v2RTX = (hybridUDP.v2Caps & UDPMediaV2Control.capNACKRTX) != 0
            if let active = hybridUDP.activeGopID {
                guard fragGopID == active else { return }
            } else {
                let maxPending = v2RTX ? 6 : 4
                let directLimit: UInt32 = v2RTX ? 4 : 3
                let partialLimit: UInt32 = v2RTX ? 6 : 5
                if fragPIndex == 1 {
                    hybridUDP.activeGopID = fragGopID
                } else if hybridUDP.pendingOrderedPackets.count < maxPending &&
                          (fragPIndex <= directLimit ||
                           (fragPIndex <= partialLimit &&
                            hybridUDP.reassembler.hasPartial(frameID: UDPMediaCodec.makeFrameID(gopID: fragGopID, pIndex: 1)))) {
                    hybridUDP.activeGopID = fragGopID
                    hybridUDP.pendingOrderedPackets[fragPIndex] = (packet, payload.count)
                    scheduleReorderTimer(fragGopID, 1)
                    return
                } else {
                    enterAwaitingKeyframe(fragGopID, false)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpDroppedFrames += 1
                        self.udpDropOOO += 1
                    }
                    return
                }
            }
            if hybridUDP.awaitingRPI {
                if (fragment.flags & UDPMediaCodec.flagRPI) != 0 {
                    hybridUDP.rpiFallbackWork?.cancel()
                    hybridUDP.rpiFallbackWork = nil
                    hybridUDP.awaitingRPI = false
                    hybridUDP.expectedPIndex = fragPIndex
                    hybridUDP.rpiRecoveryWindowFrames = 3
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpRPIRecoveredCount += 1
                    }
                    decodeOrderedUDPChain(packet, payload.count)
                }
                return
            }
            if fragPIndex < hybridUDP.expectedPIndex { return }
            if fragPIndex > hybridUDP.expectedPIndex {
                let expectedFrameID = UDPMediaCodec.makeFrameID(gopID: fragGopID, pIndex: hybridUDP.expectedPIndex)
                let maxPending = v2RTX ? 6 : 4
                let directDelta: UInt32 = v2RTX ? 4 : 2
                let partialDelta: UInt32 = v2RTX ? 5 : 4
                if hybridUDP.pendingOrderedPackets.count < maxPending &&
                   (fragPIndex - hybridUDP.expectedPIndex <= directDelta ||
                    (fragPIndex - hybridUDP.expectedPIndex <= partialDelta &&
                     hybridUDP.reassembler.hasPartial(frameID: expectedFrameID))) {
                    hybridUDP.pendingOrderedPackets[fragPIndex] = (packet, payload.count)
                    if v2RTX {
                        sendNACKForFrame?(expectedFrameID, true, 8_000_000)
                    }
                    scheduleReorderTimer(fragGopID, hybridUDP.expectedPIndex)
                    return
                }
                enterAwaitingKeyframe(fragGopID, false)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.udpDroppedFrames += 1
                    self.udpDropOOO += 1
                }
                return
            }
            decodeOrderedUDPChain(packet, payload.count)
        }
        channel.onMessage = { [weak self, weak channel] message in
            #if DEBUG
            if case .status(let data) = message, data == Data("8RMEDIA1".utf8) {
                do {
                    guard Self.liveMediaRequested, Self.quicLiveRequested, let startLiveMedia else {
                        throw RemoteError.invalid("Unexpected live media offer.")
                    }
                    try startLiveMedia()
                } catch {
                    channel?.close()
                }
                return
            }
            #endif
            if case .pong(UDPKeyframeRequests.ping) = message {
                decoderQueue.async { hybridUDP.keyframeRequests.hostHasIt() }
                return
            }
            #if os(iOS)
            if case .pong(let token) = message, token.count == 12,
               token.starts(with: Self.backspaceReceiptPrefix) {
                DispatchQueue.main.async {
                    guard let self, self.generation == generation,
                          self.pendingBackspaceReceipt == token else { return }
                    self.pendingBackspaceReceipt = nil
                }
                return
            }
            #endif
            #if DEBUG && os(iOS)
            if case .status(let data) = message, typingProbe?.authorize(data) == true { return }
            #endif
            if requestsLocalRoutes, case .status(let data) = message, LocalRouteControl.matches(data) {
                if case .offer(let routes)? = try? LocalRouteControl.decode(data) {
                    if routeOffers.stage(routes) {
                        DispatchQueue.main.async { [weak self] in
                            guard let latest = routeOffers.take() else { return }
                            self?.acceptLocalRoutes(latest, generation: generation, usingLocal: usingLocalRoute)
                        }
                    }
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.failSession("The host sent an invalid local-route offer.")
                }
                channel?.close()
                return
            }
            guard case .status(let data) = message else { return }
            if LocalCursorControl.matches(data) {
                if wantsLocalCursor, let cursorMessage = try? LocalCursorControl.decode(data) {
                    switch cursorMessage {
                    case .accepted:
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            self.cursorModel.hostHidesCursor = true
                        }
                    case .state(let x, let y, let kind, let visible):
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            if !self.cursorModel.hostHidesCursor { self.cursorModel.hostHidesCursor = true }
                            if self.cursorModel.kind != kind { self.cursorModel.kind = kind }
                            if self.cursorModel.hostCursorVisible != visible { self.cursorModel.hostCursorVisible = visible }
                            if self.cursorModel.visible != visible { self.cursorModel.visible = visible }
                            let now = ProcessInfo.processInfo.systemUptime
                            if self.cursorModel.point == nil || now - self.lastLocalPointerAt > 0.12 {
                                let nextPoint = CGPoint(x: Double(x), y: Double(y))
                                if self.cursorModel.point != nextPoint {
                                    self.cursorModel.point = nextPoint
                                }
                            }
                        }
                    case .request:
                        break
                    }
                }
                return
            }
            if RelativeMouseControl.matches(data) {
                if case .accepted? = try? RelativeMouseControl.decode(data) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.hostSupportsRelativeMouse = true
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.failSession("The host sent an invalid relative-mouse message.")
                }
                channel?.close()
                return
            }
            if VideoCodecControl.matches(data) {
                if case .acceptedHEVC? = try? VideoCodecControl.decode(data) {
                    return
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.failSession("The host sent an invalid video codec message.")
                }
                channel?.close()
                return
            }
            if UDPInputControl.matches(data) {
                if case .accepted? = try? UDPInputControl.decode(data) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.hostSupportsUDPInput = true
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == generation, !self.terminating else { return }
                    self.failSession("The host sent an invalid UDP input message.")
                }
                channel?.close()
                return
            }
            if UDPMediaV2Control.matches(data) {
                if let msg = try? UDPMediaV2Control.decode(data), case .accepted(let caps) = msg {
                    let accepted = caps & UDPMediaV2Control.capAll
                    decoderQueue.async {
                        hybridUDP.v2Caps = accepted
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpV2Active = accepted != 0
                    }
                }
                return
            }
            if UDPMediaControl.matches(data) {
                guard let ctrl = try? UDPMediaControl.decode(data) else {
                    DispatchQueue.main.async {
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.failSession("The host sent an invalid UDP media message.")
                    }
                    channel?.close()
                    return
                }
                switch ctrl {
                case .offer(let udpPort, let sessionID):
                    guard !invite.relay else { return }
                    DispatchQueue.main.async { [weak self, weak channel] in
                        guard let self, self.generation == generation, !self.terminating, let channel else { return }
                        self.hostSupportsUDP = true
                        guard self.udpVideoRequested else {
                            self.cancelUDPRecovery(resetAttempts: true)
                            if let dis = try? UDPMediaControl.disable.encode() {
                                channel.send(.status(dis))
                            }
                            return
                        }
                        self.cancelUDPRecovery(resetAttempts: false)
                        self.udpReceiver?.stop()
                        guard let receiver = try? UDPMediaReceiver(
                            host: destination, port: udpPort, secret: invite.key, sessionID: sessionID,
                            prohibitOtherInterfaces: usingLocalRoute,
                            onFragment: { frag in
                                decoderQueue.async {
                                    handleUDPFragment(frag)
                                }
                            },
                            onRTT: { [weak self] rtt in
                                DispatchQueue.main.async {
                                    guard let self, self.generation == generation, self.connected, !self.terminating else { return }
                                    self.lastUDPRTTAt = ProcessInfo.processInfo.systemUptime
                                    self.pingMs = rtt
                                }
                            },
                            onAudio: { [weak self] block in
                                if let (_, pcm) = try? StereoIMAADPCM.decode(block) {
                                    self?.audioBox.enqueue(pcm)
                                }
                            }
                        ) else { return }
                        self.udpReceiver = receiver
                        self.udpReceiverBox.setReceiver(receiver)
                        receiver.start()
                    }
                case .active:
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpVideoActive = true
                    }
                case .disable:
                    decoderQueue.async {
                        cancelUDPTimers()
                        if let old = hybridUDP.activeGopID {
                            hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, old)
                            hybridUDP.activeGopID = nil
                        }
                        hybridUDP.downgradedToTCP = true
                        hybridUDP.awaitingKeyframe = true
                        hybridUDP.awaitingRPI = false
                        hybridUDP.rpiRecoveryWindowFrames = 0
                        hybridUDP.pendingOrderedPackets.removeAll()
                        hybridUDP.pendingFutureGops.removeAll()
                        hybridUDP.reassembler.reset()
                    }
                    DispatchQueue.main.async { [weak self, weak channel] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.udpReceiver?.stop()
                        self.udpReceiver = nil
                        self.udpReceiverBox.setReceiver(nil)
                        self.udpVideoActive = false
                        self.lastUDPRTTAt = 0
                        if !invite.relay, let channel {
                            self.scheduleUDPRecovery(generation: generation, channel: channel)
                        }
                    }
                case .request, .keyframeRequest:
                    break
                }
                return
            }
            if AudioControl.matches(data) {
                guard let aud = try? AudioControl.decode(data) else { return }
                switch aud {
                case .accepted(let rate, let channels, let bits):
                    DispatchQueue.main.async { [weak self, weak channel] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.audioBox.setPlayer(nil)
                        self.audioPlayer?.stop()
                        let player = ViewerAudioPlayer(sampleRate: Double(rate), channels: UInt32(channels), bitsPerSample: UInt32(bits))
                        if player.start() {
                            player.setMuted(self.audioMuted)
                            self.audioPlayer = player
                            self.audioBox.setMuted(self.audioMuted)
                            self.audioBox.setPlayer(player)
                            self.hostAudioActive = true
                            if self.audioMuted, let m = try? AudioControl.mute(true).encode() {
                                channel?.send(.status(m))
                            }
                        }
                    }
                case .pcm(_, let pcm):
                    self?.audioBox.enqueue(pcm)
                case .adpcm(let block):
                    if let (_, pcm) = try? StereoIMAADPCM.decode(block) {
                        self?.audioBox.enqueue(pcm)
                    }
                case .request, .mute:
                    break
                }
                return
            }
            if GamepadControl.matches(data) {
                guard let gp = try? GamepadControl.decode(data) else { return }
                if case .accepted(let ready) = gp {
                    DispatchQueue.main.async { [weak self, weak channel] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.gamepadBackendReady = ready
                        self.gamepadBridge?.stop()
                        self.gamepadBridge = nil
                        self.connectedGamepadCount = 0
                        guard ready, let channel else { return }
                        let bridge = ViewerGamepadBridge(
                            send: { [weak self, weak channel] message in
                                guard let encoded = try? message.encode() else { return }
                                if case .state = message,
                                   let self, self.hostSupportsUDPInput, self.udpVideoActive,
                                   let receiver = self.udpReceiver {
                                    receiver.sendGamepad(encoded)
                                    return
                                }
                                channel?.send(.status(encoded))
                            },
                            onCountChanged: { [weak self] count in
                                DispatchQueue.main.async {
                                    guard let self, self.generation == generation, !self.terminating else { return }
                                    self.connectedGamepadCount = count
                                }
                            }
                        )
                        self.gamepadBridge = bridge
                        bridge.start()
                    }
                }
                return
            }
            if DisplayProfileControl.matches(data) {
                if let msg = try? DisplayProfileControl.decode(data), case .accepted = msg {
                    return
                }
                return
            }
            if HostTelemetryControl.matches(data) {
                if let msg = try? HostTelemetryControl.decode(data), case .sample(let sample) = msg {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.hostTelemetry = sample
                    }
                }
                return
            }
            if !acknowledgesVideo.value, case .accepted? = try? VideoFeedback.decode(data) {
                #if DEBUG
                guard !Self.liveMediaRequested else { channel?.close(); return }
                #endif
                acknowledgesVideo.value = true
                return
            }
            DispatchQueue.main.async {
                guard let self, self.generation == generation, !self.terminating else { return }
                self.failSession("The host sent invalid or unexpected video feedback.")
            }
            channel?.close()
        }
        var reportedCodec: VideoCodec?
        let decodeVideo: (Data, Bool, @escaping (Bool) -> Void) -> Void = { [weak self, weak renderer, weak channel] data, reset, complete in
            let shouldAcknowledge = acknowledgesVideo.value
            #if DEBUG
            let frameTiming = receiveTiming.consume()
            #endif
            let started = DispatchTime.now().uptimeNanoseconds
            // SecureChannel waits for completion before the next delivery. Debug lookahead may read one message.
            decoderQueue.async { [weak self, weak renderer, weak channel] in
                guard let renderer, renderer.recordEncodedBytes(data.count, generation: generation) else {
                    complete(false)
                    return
                }
                var decodedPacketCodec: VideoCodec?
                var decodedPacketIsKeyframe = false
                var decodedPacketTimestampUs: UInt64 = 0
                do {
                    let packet = try VideoPacket.decode(data)
                    decodedPacketCodec = packet.codec
                    decodedPacketIsKeyframe = packet.isKeyframe
                    decodedPacketTimestampUs = packet.timestampUs
                    if packet.isKeyframe {
                        cancelUDPTimers()
                        let prevOrdinal = hybridUDP.tcpKeyframeOrdinal
                        hybridUDP.tcpKeyframeOrdinal = prevOrdinal == UInt32.max ? 1 : prevOrdinal &+ 1
                        if prevOrdinal > 0 {
                            hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, prevOrdinal)
                        }
                        if let old = hybridUDP.activeGopID {
                            hybridUDP.retiredGopID = max(hybridUDP.retiredGopID, old)
                        }
                        hybridUDP.lastTCPKeyframeTs = packet.timestampUs
                        hybridUDP.activeGopID = nil
                        hybridUDP.expectedPIndex = 1
                        hybridUDP.awaitingKeyframe = false
                        hybridUDP.awaitingRPI = false
                        hybridUDP.rpiRecoveryWindowFrames = 0
                        hybridUDP.pendingOrderedPackets.removeAll()
                        if hybridUDP.needsDecoderReset
                            || (hybridUDP.hasReceivedUDP && hybridUDP.lastDecodedTs > 0 && packet.timestampUs <= hybridUDP.lastDecodedTs) {
                            decoder.resetForRecovery()
                            hybridUDP.lastDecodedTs = 0
                            hybridUDP.needsDecoderReset = false
                            hybridUDP.reassembler.reset()
                        } else {
                            hybridUDP.reassembler.prune(retiredGopID: hybridUDP.retiredGopID)
                        }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            self.tcpKeyframeCount += 1
                        }
                    } else if hybridUDP.awaitingKeyframe || hybridUDP.needsDecoderReset {
                        // Drop orphan TCP P-frames until a clean recovery IDR keyframe arrives.
                        if shouldAcknowledge {
                            sendFeedback(.decoded(timestampUs: packet.timestampUs))
                        }
                        let nowNs = DispatchTime.now().uptimeNanoseconds
                        if hybridUDP.lastKeyframeReqNs == 0 || (nowNs >= hybridUDP.lastKeyframeReqNs && nowNs - hybridUDP.lastKeyframeReqNs >= 80_000_000) {
                            hybridUDP.lastKeyframeReqNs = nowNs
                            if let req = try? UDPMediaControl.keyframeRequest.encode() {
                                channel?.send(.status(req))
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, self.generation == generation, !self.terminating else { return }
                                    self.udpKeyframeReqCount += 1
                                }
                            }
                        }
                        complete(true)
                        return
                    }
                    if reportedCodec != packet.codec {
                        reportedCodec = packet.codec
                        let observedCodec = packet.codec
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            self.activeCodec = observedCodec
                        }
                    }
                    if reset {
                        decoder.resetForRecovery()
                        hybridUDP.lastDecodedTs = 0
                    }
                    #if DEBUG && os(iOS)
                    let decodeStarted = DispatchTime.now().uptimeNanoseconds
                    let pixels = try decoder.decode(packet)
                    #else
                    try decoder.decode(packet)
                    #endif
                    hybridUDP.lastDecodedTs = packet.timestampUs
                    hybridUDP.consecutiveTCPDecodeErrors = 0
                    let completed = DispatchTime.now().uptimeNanoseconds
                    guard renderer.recordDecodeDuration(startedAt: started, completedAt: completed, packetTimestampUs: packet.timestampUs,
                                                        dueSince: hybridUDP.pictureDue(), generation: generation) else {
                        complete(false)
                        return
                    }
                    #if DEBUG
                    if collectsDiagnostics {
                        decodeGapTrace.record(completedAt: completed, decodeNanoseconds: completed - started,
                                              receiveTiming: frameTiming, payloadTimestampUs: packet.timestampUs,
                                              payloadBytes: data.count, keyframe: packet.isKeyframe)
                    }
                    #endif
                    if shouldAcknowledge {
                        if !hybridUDP.downgradedToTCP && hybridUDP.hasReceivedUDP {
                            self?.udpReceiverBox.sendAck(packet.timestampUs)
                        }
                        sendFeedback(.decoded(timestampUs: packet.timestampUs))
                    }
                    complete(true)
                    if packet.isKeyframe, !hybridUDP.downgradedToTCP {
                        for key in hybridUDP.pendingFutureGops.keys where key <= hybridUDP.retiredGopID || key < hybridUDP.tcpKeyframeOrdinal {
                            hybridUDP.pendingFutureGops.removeValue(forKey: key)
                        }
                        if let queued = hybridUDP.pendingFutureGops.removeValue(forKey: hybridUDP.tcpKeyframeOrdinal) {
                            let nextGop = hybridUDP.tcpKeyframeOrdinal
                            var valid = queued.filter {
                                $0.value.packet.timestampUs > hybridUDP.lastTCPKeyframeTs
                                    && $0.value.packet.timestampUs > hybridUDP.lastDecodedTs
                            }
                            if let first = valid.removeValue(forKey: 1) {
                                hybridUDP.activeGopID = nextGop
                                hybridUDP.expectedPIndex = 1
                                for (idx, entry) in valid where idx >= 2 && idx <= 6 {
                                    hybridUDP.pendingOrderedPackets[idx] = entry
                                }
                                decodeOrderedUDPChain(first.packet, first.byteCount)
                            } else if !valid.isEmpty {
                                let ordered = valid.sorted(by: { $0.key < $1.key })
                                if ordered[0].key <= 3
                                    || (ordered[0].key <= 5 && hybridUDP.reassembler.hasPartial(frameID: UDPMediaCodec.makeFrameID(gopID: nextGop, pIndex: 1))) {
                                    hybridUDP.activeGopID = nextGop
                                    hybridUDP.expectedPIndex = 1
                                    for (idx, entry) in ordered.prefix(4) where idx <= 5 {
                                        hybridUDP.pendingOrderedPackets[idx] = entry
                                    }
                                    scheduleReorderTimer(nextGop, 1)
                                }
                            }
                        }
                    }
                    #if DEBUG && os(iOS)
                    response?.observe(pixels, completedAt: completed, decodeStartedAt: decodeStarted, packetTimestampUs: packet.timestampUs)
                    backspaceProbe?.observe(pixels, at: completed)
                    typingProbe?.observe(pixels, at: completed, packetTimestampUs: packet.timestampUs)
                    #endif
                } catch {
                    #if DEBUG
                    if Self.liveMediaRequested { complete(false); return }
                    #endif
                    let isTimestampError: Bool
                    if case VideoDecoder.Failure.invalidTimestamp = error {
                        isTimestampError = true
                    } else {
                        isTimestampError = false
                    }
                    if !decodedPacketIsKeyframe, decodedPacketTimestampUs > 0,
                       hybridUDP.consecutiveTCPDecodeErrors < 3,
                       (!isTimestampError || hybridUDP.hasReceivedUDP) {
                        hybridUDP.consecutiveTCPDecodeErrors += 1
                        hybridUDP.awaitingKeyframe = true
                        hybridUDP.needsDecoderReset = true
                        let nowNs = DispatchTime.now().uptimeNanoseconds
                        if hybridUDP.lastKeyframeReqNs == 0 || (nowNs >= hybridUDP.lastKeyframeReqNs && nowNs - hybridUDP.lastKeyframeReqNs >= 80_000_000) {
                            hybridUDP.lastKeyframeReqNs = nowNs
                            if let req = try? UDPMediaControl.keyframeRequest.encode() {
                                channel?.send(.status(req))
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, self.generation == generation, !self.terminating else { return }
                                    self.udpKeyframeReqCount += 1
                                }
                            }
                        }
                        if shouldAcknowledge {
                            sendFeedback(.decoded(timestampUs: decodedPacketTimestampUs))
                        }
                        complete(true)
                        return
                    }
                    if !isTimestampError && decodedPacketCodec == .hevc && allowHEVCForHost {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == generation, !self.terminating else { return }
                            self.hevcDisabledHosts.insert(hevcHostKey)
                            self.state = "Switching to H.264…"
                            if managedSaved && self.savedIntent != nil {
                                self.resumeSavedCycle = true
                                self.closeCurrentTransport()
                            } else {
                                self.pendingHEVCFallbackRetry = { [weak self] in
                                    self?.connect(value, saved: saved, transportHost: transportHost,
                                                  allowTransportReplay: allowTransportReplay,
                                                  managedSaved: false, managedRoute: nil,
                                                  transportPort: transportPort)
                                }
                                self.closeCurrentTransport()
                            }
                        }
                        complete(false)
                        return
                    }
                    let detail = error.localizedDescription
                    DispatchQueue.main.async {
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.failSession(detail)
                    }
                    complete(false)
                }
            }
        }
        channel.onVideo = { data, complete in
            #if DEBUG
            if Self.liveMediaRequested {
                guard hedgesLiveKeyframes, let receiveHedgedKeyframe else { complete(false); return }
                receiveHedgedKeyframe(data, complete)
                return
            }
            #endif
            #if DEBUG && os(iOS)
            decodeVideo(data, false) { success in
                guard success, let probe = typingProbe,
                      let ordinal = probe.beginTCPRecoveryPause() else { complete(success); return }
                // Withholding completion pauses only the next VIDEO read. Never sleep
                // on the channel/main queue: authenticated input sends remain live.
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(180)) {
                    probe.endTCPRecoveryPause(ordinal: ordinal)
                    complete(true)
                }
            }
            #else
            decodeVideo(data, false, complete)
            #endif
        }
        #if DEBUG
        var offeredLiveMedia = false
        startLiveMedia = { [weak self, weak channel] in
            guard !offeredLiveMedia, let channel else { throw RemoteError.invalid("Repeated live media offer.") }
            offeredLiveMedia = true
            let mediaEnvironment = try channel.liveMediaEnvironment(address: destination, basePort: port.rawValue)
            let output = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("8Remote/live-media.json")
            let endpoint = try DebugQuicMediaEndpoint(environment: mediaEnvironment, fixture: nil,
                reportURL: output, decode: { packet, reset, completion in
                    let started = DispatchTime.now().uptimeNanoseconds
                    guard let bytes = try? packet.encode() else { completion(false, 0); return }
                    decodeVideo(bytes, reset) { success in
                        completion(success, Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
                    }
                }, liveMode: true, onEnd: { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self, self.generation == generation, !self.terminating else { return }
                        self.failSession("The live media transport stopped.")
                    }
                })
            try endpoint.start()
            if hedgesLiveKeyframes {
                receiveHedgedKeyframe = { [weak endpoint] data, resume in
                    guard let endpoint else { resume(false); return }
                    endpoint.receiveHedgedKeyframe(data, resume: resume)
                }
            }
            DispatchQueue.main.async {
                guard let self, self.generation == generation, !self.terminating else { endpoint.stop(); return }
                self.liveMedia = endpoint
            }
        }
        #endif
        channel.onCloseClassified = { [weak self] kind, reason in
            decoderQueue.async {
                hybridUDP.downgradedToTCP = true
                cancelUDPTimers()
                requestUDPKeyframe = nil
                schedulePartialExpiryTimer = nil
            }
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                if managedSaved, self.savedIntent != nil {
                    self.finishSavedAttempt(kind: kind, reason: reason, generation: generation,
                                            localRoute: managedRoute)
                    return
                }
                if !self.terminating {
                    let detail = reason.isEmpty ? "The connection closed." : reason
                    if saved && !self.connected {
                        self.error = "\(detail) Check that the host is reachable. Use a new pairing invite if the host reset pairing."
                    } else {
                        self.error = detail
                    }
                }
                self.finish()
            }
        }
        #if DEBUG
        if Self.liveMediaRequested { channel.exportsLiveMedia = true }
        #endif
        channel.start()
    }

    private func finishSavedAttempt(kind: SecureChannel.CloseKind, reason: String, generation: UUID,
                                    localRoute: LocalRouteCandidate?) {
        attemptTimeout?.cancel()
        attemptTimeout = nil
        let timedOut = timedOutGeneration == generation
        timedOutGeneration = nil
        let deliberate = terminating
        let wasConnected = connected
        let stable = savedIntent?.connectedAt.map { ProcessInfo.processInfo.systemUptime - $0 >= 15 } ?? false
        savedIntent?.connectedAt = nil
        #if DEBUG
        managedProgress.establishedRoute = 0
        reportManagedProgress()
        #endif
        finish()
        guard sceneActive, savedIntent != nil else { return }
        if deliberate {
            if resumeSavedCycle { startSavedCycle() }
            else { tryNextSavedRoute() }
            return
        }
        error = reason.isEmpty ? "The connection closed." : reason
        switch SavedRoutePolicy.afterClose(kind: kind, usingLocal: localRoute != nil,
                                           authenticated: wasConnected, timedOut: timedOut) {
        case .stop:
            cancelSavedIntent()
        case .nextCandidate:
            tryNextSavedRoute()
        case .rejectLocalHint:
            guard let localRoute, let intent = savedIntent else { cancelSavedIntent(); return }
            savedIntent?.rejectedLocalRoutes.insert(localRoute)
            savedIntent?.remainingRoutes.removeAll()
            let remaining = intent.cachedRoutes.filter { $0 != localRoute }
            savedIntent?.cachedRoutes = remaining
            if let expiry = intent.cachedRoutesExpiresAt {
                let stamp = expiry.addingTimeInterval(-86_400)
                persistRoutes(remaining, updatedAt: stamp, intent: intent)
            }
            tryNextSavedRoute()
        case .retry:
            guard savedIntent?.autoReconnect == true else { cancelSavedIntent(); return }
            if stable {
                savedIntent?.retryIndex = 0
                savedIntent?.retryDeadline = nil
            }
            scheduleSavedRetry()
        }
    }

    #if DEBUG
    private func reportManagedProgress() {
        guard Self.managedConnectionTestRequested || Self.managedConnectionConfigurationRequested else { return }
        managedProgress.retainsIntent = savedIntent == nil ? 0 : 1
        managedProgress.reconnectPending = reconnectPending ? 1 : 0
        performanceReport.recordManagedConnectionProgress(managedProgress)
    }

    private func startTransportReplay(invite: ConnectionInvite, host: String, port: NWEndpoint.Port, directLAN: Bool) {
        let parameters: NWParameters
        do {
            parameters = try QuicReplayTransport.requested ? QuicReplayTransport.clientParameters() : SecureChannel.tcpParameters()
        } catch {
            self.error = "The QUIC test certificate configuration is invalid."
            return
        }
        let generation = UUID()
        let replay = ViewerTransportReplay(directLAN: directLAN, transportKind: QuicReplayTransport.requested ? 1 : 0) {
            try ViewerPerformanceReport.reportDirectory().appendingPathComponent("transport-viewer.json")
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let channel = SecureChannel(connection: connection, role: .viewer, secret: invite.key)
        self.generation = generation
        self.channel = channel
        transportReplay = replay
        directLANTrialActive = directLAN
        hasSession = true
        state = QuicReplayTransport.requested ? "Connecting for QUIC stream transport test…" : "Connecting for transport test…"
        replay.writeInitialReport()

        // SecureChannel serializes receive timing, status and video callbacks.
        var pendingTiming = ViewerDecodeGapTrace.PendingTiming()
        channel.onVideoReceiveTiming = { timing in
            pendingTiming.set(.init(header: timing.headerNanoseconds, body: timing.bodyNanoseconds,
                                    decrypt: timing.decryptNanoseconds))
        }
        channel.onReady = { [weak self, weak channel] in
            channel?.send(.status(TransportReplayControl.request.encode()))
            DispatchQueue.main.async {
                guard let self, self.generation == generation, !self.terminating else { return }
                self.connected = true
                self.state = QuicReplayTransport.requested ? "Authenticated QUIC stream transport test" : "Authenticated transport test"
            }
        }
        channel.onMessage = { [weak channel] message in
            if case .pong = message { return }
            guard case .status(let data) = message,
                  let control = try? TransportReplayControl.decode(data) else {
                replay.abort(reason: 2)
                channel?.close()
                return
            }
            switch control {
            case .begin(let runID, let frameLimit, let framesPerSecond, let digest):
                if replay.begin(runID: runID, limit: frameLimit, fps: framesPerSecond, digest: digest) {
                    channel?.send(.status(TransportReplayControl.ready.encode()))
                    return
                }
            case .finish(let count):
                if replay.finish(count: count) {
                    channel?.close()
                    return
                }
            default:
                break
            }
            replay.abort(reason: 2)
            channel?.close()
        }
        channel.onVideo = { [weak channel] data, complete in
            let receivedAt = DispatchTime.now().uptimeNanoseconds
            let timing = pendingTiming.consume()
            guard let packet = try? VideoPacket.decode(data),
                  replay.record(packet: packet, bytes: data.count, timing: timing, receivedAt: receivedAt,
                                parseNanoseconds: DispatchTime.now().uptimeNanoseconds - receivedAt) else {
                replay.abort(reason: 3)
                complete(false)
                return
            }
            channel?.send(.status(TransportReplayControl.ack(packet.timestampUs).encode()))
            complete(true)
        }
        channel.onClose = { [weak self] _ in
            replay.abort(reason: 4)
            let outcome = replay.outcome
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.finish()
                if outcome == 0 {
                    self.state = "Transport test complete"
                } else {
                    self.error = "The synthetic transport test ended before a valid finish."
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 65) { [weak channel, weak replay] in
            if replay?.abort(reason: 5) == true { channel?.close() }
        }
        channel.start()
    }
    #endif

    #if os(iOS)
    func setZoom(_ value: Double, anchor: CGPoint = CGPoint(x: 0.5, y: 0.5)) {
        guard value.isFinite, let renderer else { return }
        let current = renderer.setZoom(value, anchor: anchor)
        if current != zoom { zoom = current }
        viewportRevision &+= 1
    }

    func notifyViewportChanged() {
        viewportRevision &+= 1
    }
    #endif

    #if DEBUG
    func recordRenderConfiguration(_ configuration: ViewerRenderConfiguration, for viewID: ObjectIdentifier) {
        renderConfiguration = (viewID, configuration)
    }

    func clearRenderConfiguration(for viewID: ObjectIdentifier) {
        if renderConfiguration?.viewID == viewID { renderConfiguration = nil }
    }
    #endif

    func updateDisplayRefreshRate(_ maximum: Int) {
        guard connected, maximumDisplayFPS != maximum else { return }
        maximumDisplayFPS = maximum
    }

    func updateStatistics() {
        #if DEBUG
        if connected, let liveMedia, liveMedia.isStopped {
            failSession("The live media transport stopped.")
            return
        }
        #endif
        guard connected, let renderer, let previous = statisticsSample else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - previous.time
        let current = renderer.snapshot(resetWindowMaximums: elapsed >= 1)
        if current.width > 0 && current.height > 0 {
            let dimensions = CGSize(width: current.width, height: current.height)
            if dimensions != videoDimensions { videoDimensions = dimensions }
        }
        guard elapsed >= 1 else { return }
        let updatedRates = current.rates(since: previous.counters, elapsed: elapsed)
        if updatedRates != rates { rates = updatedRates }
        statisticsSample = (now, current)
        let currentCounters = PipelineCounters(
            idr: tcpKeyframeCount,
            kfReq: udpKeyframeReqCount,
            fec: udpFECRecoveredCount,
            rtxRec: udpRTXRecoveredCount,
            nack: udpNackSentCount,
            rpiReq: udpRPISentCount,
            rpiRec: udpRPIRecoveredCount,
            drop: udpDroppedFrames,
            exp: udpDropExpired,
            reo: udpDropReorder,
            unr: udpDropUnrec,
            ooo: udpDropOOO,
            decDrop: udpDropDecode
        )
        let mouseCount = mouseEventsThisWindow
        mouseEventsThisWindow = 0
        let keyCount = keyEventsThisWindow
        keyEventsThisWindow = 0
        let codecLabel: String = {
            switch activeCodec {
            case .hevc: return "HEVC"
            case .h264: return "H264"
            case nil: return ""
            }
        }()
        let safeRoute: String = {
            guard let badge = routeBadge else { return "unknown" }
            switch badge {
            case "LAN", "Direct", "Relay", "VPN", "Tailscale", "Local":
                return badge
            default:
                return "other"
            }
        }()
        pipelineRecorder.record(
            generation: generation,
            elapsedSeconds: max(0, now - pipelineStartUptime),
            rates: updatedRates,
            pingMs: pingMs ?? 0,
            udp: udpVideoActive,
            route: safeRoute,
            codec: codecLabel,
            width: current.width,
            height: current.height,
            deltas: currentCounters.delta(since: lastPipelineCounters),
            mouseEvents: mouseCount,
            keyEvents: keyCount,
            gameLock: scrollDiag.hasSuffix("lock 1"),
            host: hostTelemetry
        )
        lastPipelineCounters = currentCounters
        #if DEBUG
        performanceReport.append(
            generation: generation, time: now, statistics: current, previous: previous.counters, rates: updatedRates,
            screenHz: maximumDisplayFPS, renderConfiguration: renderConfiguration?.settings
        )
        #endif
    }

    private func resetStatistics() {
        statisticsSample = nil
        videoDimensions = nil
        rates = VideoRenderer.Rates()
        maximumDisplayFPS = nil
        udpKeyframeReqCount = 0
        tcpKeyframeCount = 0
    }

    func toggleAudioMute() {
        audioMuted.toggle()
        audioBox.setMuted(audioMuted)
        if let encoded = try? AudioControl.mute(audioMuted).encode() {
            channel?.send(.status(encoded))
        }
    }

    private func cancelUDPRecovery(resetAttempts: Bool) {
        udpRecoveryTimer?.cancel()
        udpRecoveryTimer = nil
        if resetAttempts {
            udpRecoveryAttempt = 0
        }
    }

    private func scheduleUDPRecovery(generation: UUID, channel: SecureChannel) {
        guard self.generation == generation, connected, !terminating,
              udpVideoRequested, !udpVideoActive, hostSupportsUDP,
              udpRecoveryTimer == nil else { return }
        let delays = [15, 30, 60, 120]
        guard udpRecoveryAttempt < delays.count else { return }
        let delay = delays[udpRecoveryAttempt]
        udpRecoveryAttempt += 1
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(delay))
        timer.setEventHandler { [weak self, weak channel] in
            guard let self else { return }
            self.udpRecoveryTimer = nil
            guard let channel, self.generation == generation, self.connected, !self.terminating,
                  self.udpVideoRequested, !self.udpVideoActive, self.hostSupportsUDP else { return }
            self.onUDPToggle?(true)
            if let req = try? UDPMediaControl.request.encode() {
                channel.send(.ping(req))
            }
        }
        udpRecoveryTimer = timer
        timer.resume()
    }

    func toggleUDPVideo() {
        let next = !udpVideoRequested
        udpVideoRequested = next
        UserDefaults.standard.set(next, forKey: "viewerUDPVideoEnabled")
        cancelUDPRecovery(resetAttempts: true)
        guard let channel, connected, hostSupportsUDP else { return }
        onUDPToggle?(next)
        if next {
            if let req = try? UDPMediaControl.request.encode() {
                channel.send(.ping(req))
            }
        } else {
            udpReceiver?.stop()
            udpReceiver = nil
            udpReceiverBox.setReceiver(nil)
            udpVideoActive = false
            lastUDPRTTAt = 0
            if let dis = try? UDPMediaControl.disable.encode() {
                channel.send(.status(dis))
            }
        }
    }

    func releaseAll() {
        inputReleaseGeneration &+= 1
        gamepadBridge?.releaseAll()
        enqueue(InputMessage(kind: "releaseAll", seq: 1))
    }

    func disconnect() {
        pendingHEVCFallbackRetry = nil
        cancelUDPRecovery(resetAttempts: true)
        let wasWaiting = reconnectPending
        cancelSavedIntent()
        if wasWaiting { state = "Disconnected" }
        #if DEBUG
        managedProgress.establishedRoute = 0
        reportManagedProgress()
        #endif
        closeCurrentTransport()
    }

    private func closeCurrentTransport() {
        cancelUDPRecovery(resetAttempts: true)
        #if DEBUG
        liveMedia?.stop(); liveMedia = nil
        #endif
        #if DEBUG && os(iOS)
        scrollBenchmarkTask?.cancel()
        #endif
        guard let channel, !terminating else { return }
        #if DEBUG
        if let transportReplay {
            transportReplay.abort(reason: 4)
            terminating = true
            channel.close()
            return
        }
        #endif
        if connected { releaseAll() }
        onUDPToggle = nil
        udpReceiver?.stop(); udpReceiver = nil
        udpReceiverBox.setReceiver(nil)
        audioBox.setPlayer(nil)
        audioPlayer?.stop(); audioPlayer = nil
        gamepadBridge?.releaseAll(); gamepadBridge?.stop(); gamepadBridge = nil
        terminating = true
        authenticatedInvite = nil
        connected = false
        pingMs = nil
        lastUDPRTTAt = 0
        routeBadge = nil
        activeCodec = nil
        hostSupportsRelativeMouse = false
        hostSupportsUDP = false
        hostSupportsUDPInput = false
        udpInputSeq = 1
        udpVideoActive = false
        udpV2Active = false
        hostAudioActive = false
        gamepadBackendReady = false
        connectedGamepadCount = 0
        udpFECRecoveredCount = 0
        udpRTXRecoveredCount = 0
        udpNackSentCount = 0
        udpRPISentCount = 0
        udpRPIRecoveredCount = 0
        udpDroppedFrames = 0
        udpDropExpired = 0
        udpDropReorder = 0
        udpDropUnrec = 0
        udpDropOOO = 0
        udpDropDecode = 0
        udpKeyframeReqCount = 0
        tcpKeyframeCount = 0
        hostTelemetry = nil
        mouseEventsThisWindow = 0
        keyEventsThisWindow = 0
        lastPipelineCounters = PipelineCounters()
        scrollDiag = ""
        cursorModel.reset()
        lastLocalPointerAt = 0
        cancelDeferredMove()
        state = "Disconnecting…"
        renderer?.reset(to: UUID())
        pipelineRecorder.endSession(generation: generation)
        #if DEBUG
        performanceReport.endSession(generation)
        #endif
        resetStatistics()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            channel.close()
        }
        if !inputInFlight && pendingInput.isEmpty {
            channel.close()
        }
    }

    func pointer(_ kind: String, at point: CGPoint, button: Int? = nil, modifiers: UInt64? = nil) {
        if (kind == "move" || kind == "down" || kind == "up"),
           cursorModel.hostHidesCursor || tracksLocalCursor {
            if cursorModel.point != point { cursorModel.point = point }
            if !cursorModel.hostHidesCursor && !cursorModel.visible { cursorModel.visible = true }
            lastLocalPointerAt = ProcessInfo.processInfo.systemUptime
        }
        enqueue(InputMessage(kind: kind, seq: 1, x: Double(point.x), y: Double(point.y),
                             button: button, modifiers: modifiers))
    }

    func relativeMove(dx: Double, dy: Double, modifiers: UInt64? = nil) {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return }
        enqueue(InputMessage(kind: "relativeMove", seq: 1,
                             dx: min(1000, max(-1000, dx)), dy: min(1000, max(-1000, dy)),
                             modifiers: modifiers))
    }

    func relativeButton(_ kind: String, button: Int, modifiers: UInt64? = nil) {
        guard kind == "down" || kind == "up", (0...2).contains(button) else { return }
        enqueue(InputMessage(kind: kind, seq: 1, button: button, modifiers: modifiers))
    }

    @discardableResult
    func relativeScroll(dx: Double, dy: Double, modifiers: UInt64? = nil) -> Bool {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return false }
        return enqueue(InputMessage(kind: "scroll", seq: 1,
                                    dx: min(1000, max(-1000, dx)), dy: min(1000, max(-1000, dy)),
                                    modifiers: modifiers))
    }

    func recordScrollDiagnostic(_ summary: String) {
        if scrollDiag != summary {
            scrollDiag = summary
        }
    }

    @discardableResult
    func scroll(dx: Double, dy: Double, at point: CGPoint, modifiers: UInt64? = nil) -> Bool {
        guard dx.isFinite, dy.isFinite else { return false }
        mouseEventsThisWindow += 1
        if cursorModel.hostHidesCursor || tracksLocalCursor {
            if cursorModel.point != point { cursorModel.point = point }
            lastLocalPointerAt = ProcessInfo.processInfo.systemUptime
        }
        return enqueue(InputMessage(kind: "scroll", seq: 1, x: Double(point.x), y: Double(point.y),
                             dx: min(1000, max(-1000, dx)), dy: min(1000, max(-1000, dy)),
                             modifiers: modifiers))
    }

    #if DEBUG && os(iOS)
    private static let scrollBenchmarkReportQueue = DispatchQueue(label: "com.eightremote.scroll-benchmark-report", qos: .utility)

    private struct ScrollBenchmarkReport: Encodable, Sendable {
        let version = 1
        let sessionStartUptime: TimeInterval
        let requestedSeconds: Int
        var active = true
        var startUptime = 0.0
        var endUptime = 0.0
        // 0 complete, 1 readiness timeout, 2 left active session, 3 lost input readiness,
        // 4 rejected input, 5 cancelled, 6 response timestamp reservation failed.
        var terminalReason = 0
        var attempts = 0
        var queued = 0
        var elapsedSeconds = 0.0
        var attemptsPerSecond = 0.0
        var gapsOver25Milliseconds = 0
        var maximumGapMilliseconds = 0.0
        var completed = false
    }

    private func startScrollBenchmark(generation: UUID, sessionStartUptime: TimeInterval, response: ScrollResponseTracker?) {
        guard Self.scrollBenchmarkEnabled, !Self.consumedScrollBenchmark else { return }
        Self.consumedScrollBenchmark = true
        activeScrollResponse = response
        scrollBenchmarkTask = Task { [weak self] in
            defer { self?.scrollBenchmarkTask = nil }
            let readyDeadline = ProcessInfo.processInfo.systemUptime + 10
            var readySince: TimeInterval?
            var started: TimeInterval?
            var previousAttempt: TimeInterval?
            // Longer input remains confined to the guarded private live-media diagnostic route.
            let configuredSeconds = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK_SECONDS"]
            let requestedSeconds = configuredSeconds == "10" ? 10
                : (configuredSeconds == "45" && Self.extendedScrollBenchmarkAllowed ? 45 : 30)
            var report = ScrollBenchmarkReport(sessionStartUptime: sessionStartUptime,
                                               requestedSeconds: requestedSeconds)
            Self.writeScrollBenchmarkReport(report)
            if let response {
                Self.writeScrollResponseReport(response.arm())
                if let trace = response.commandReport(completed: false) {
                    Self.writeScrollCommandReport(trace)
                }
            }
            // 57 intents per second sweep every phase of a 60 Hz panel within one run;
            // the ordinary 60 per second cadence keeps one arbitrary phase for the whole run.
            let cadence = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_BENCHMARK_HZ"] == "57" ? 57.0 : 60.0
            let interval = 1.0 / cadence
            var nextTick = ProcessInfo.processInfo.systemUptime
            var nextDisplayReport = nextTick

            // Schedule synthetic scroll intents without replaying missed ticks.
            while !Task.isCancelled, let self, self.generation == generation, self.connected,
                  !self.terminating, UIApplication.shared.applicationState == .active {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= nextDisplayReport {
                    self.writeScrollDisplayTrace(generation: generation, stopped: false)
                    nextDisplayReport = now + 1
                }
                if let started {
                    report.elapsedSeconds = now - started
                    if report.elapsedSeconds >= Double(requestedSeconds) {
                        report.completed = true
                        break
                    }
                    guard self.renderer?.isScrollBenchmarkInputReady == true else {
                        report.terminalReason = 3
                        break
                    }
                    if let previousAttempt {
                        let gap = (now - previousAttempt) * 1_000
                        report.maximumGapMilliseconds = max(report.maximumGapMilliseconds, gap)
                        if gap > 25 { report.gapsOver25Milliseconds += 1 }
                    }
                    previousAttempt = now
                    report.attempts += 1
                    let intentTime = DispatchTime.now().uptimeNanoseconds
                    if let response, !response.reserveIntent(at: intentTime) {
                        report.terminalReason = 6
                        break
                    }
                    self.admittingSyntheticScroll = true
                    let queued = self.scroll(dx: 0, dy: 3, at: ScrollResponseTracker.inputPoint)
                    self.admittingSyntheticScroll = false
                    guard queued else {
                        response?.undoLastIntent()
                        report.terminalReason = 4
                        break
                    }
                    report.queued += 1
                } else {
                    guard now < readyDeadline else {
                        report.terminalReason = 1
                        break
                    }
                    if self.renderer?.isScrollBenchmarkInputReady == true, response?.hasBaseline != false {
                        let since = readySince ?? now
                        readySince = since
                        if now - since >= 1 {
                            started = now
                            report.startUptime = now
                        }
                    } else {
                        readySince = nil
                    }
                }
                nextTick += interval
                let afterWork = ProcessInfo.processInfo.systemUptime
                if nextTick <= afterWork {
                    nextTick += (floor((afterWork - nextTick) / interval) + 1) * interval
                }
                try? await Task.sleep(for: .seconds(max(0, nextTick - afterWork)))
            }

            report.active = false
            report.endUptime = ProcessInfo.processInfo.systemUptime
            if !report.completed && report.terminalReason == 0 {
                report.terminalReason = Task.isCancelled ? 5 : 2
            }
            if let started {
                report.elapsedSeconds = report.endUptime - started
                if report.elapsedSeconds > 0 {
                    report.attemptsPerSecond = Double(report.attempts) / report.elapsedSeconds
                }
            }
            Self.writeScrollBenchmarkReport(report)
            if let response {
                if report.completed, !Task.isCancelled {
                    // Keep matching the final marker after synthetic input stops.
                    // A native trial can finish its gesture during a recovery.
                    try? await Task.sleep(for: .seconds(requestedSeconds == 45 ? 3 : 1))
                }
                let result = response.finish(driverCompleted: report.completed && !Task.isCancelled,
                                             terminalReason: report.terminalReason)
                Self.writeScrollResponseReport(result)
                if let trace = response.commandReport(completed: result.completed) {
                    Self.writeScrollCommandReport(trace)
                }
            }
            if let self, self.generation == generation {
                self.writeScrollDisplayTrace(generation: generation, stopped: true)
                self.channel?.writeDebugChannelTraceSnapshot()
            }
        }
    }

    private static func writeScrollBenchmarkReport(_ report: ScrollBenchmarkReport) {
        scrollBenchmarkReportQueue.async {
            do {
                let directory = try ViewerPerformanceReport.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(
                    to: directory.appendingPathComponent("scroll-benchmark.json"), options: .atomic)
            } catch {
                Logger(subsystem: "com.eightremote.viewer", category: "scroll-benchmark")
                    .error("Could not write the scroll benchmark report.")
            }
        }
    }
    static let scrollDisplayTraceEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        guard environment["EIGHTREMOTE_SCROLL_DISPLAY_TRACE"] == "1",
              environment["EIGHTREMOTE_DIAGNOSTICS"] == "1",
              environment["EIGHTREMOTE_SCROLL_BENCHMARK"] == "1",
              environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1",
              let text = environment["EIGHTREMOTE_SCROLL_RESPONSE_RUN"],
              let run = UInt16(text), run > 0, String(run) == text,
              environment["EIGHTREMOTE_SCROLL_COMMAND_RUN"] == text else { return false }
        return true
    }()

    static let typingDisplayTraceEnabled: Bool = {
        guard let text = ProcessInfo.processInfo.environment["EIGHTREMOTE_TYPING_BENCHMARK_RUN"],
              let run = UInt16(text), run > 0, String(run) == text else { return false }
        return true
    }()

    func observeScrollDisplay(_ pixels: CVPixelBuffer, at time: UInt64, generation: UUID) {
        guard self.generation == generation, connected, !terminating else { return }
        if Self.scrollDisplayTraceEnabled { activeScrollResponse?.observeDisplay(pixels, at: time) }
        if Self.typingDisplayTraceEnabled { typingMeasurement?.observeDisplay(pixels, at: time) }
    }

    func writeScrollDisplayTrace(generation: UUID, stopped: Bool) {
        guard Self.scrollDisplayTraceEnabled, self.generation == generation,
              let response = activeScrollResponse else { return }
        let report = response.displayReport(sessionID: generation, stopped: stopped)
        Self.scrollBenchmarkReportQueue.async {
            guard response.shouldWriteDisplayReport(report) else { return }
            do {
                let directory = try ViewerPerformanceReport.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("scroll-display-trace.json"),
                                                      options: .atomic)
                response.didWriteDisplayReport(report)
            } catch {
                // Optional numeric evidence; missing reports cannot count as success.
            }
        }
    }

    private static func writeScrollCommandReport(_ report: ScrollResponseTracker.CommandReport) {
        scrollBenchmarkReportQueue.async {
            do {
                let directory = try ViewerPerformanceReport.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("scroll-command-trace.json"), options: .atomic)
            } catch {
                Logger(subsystem: "com.eightremote.viewer", category: "scroll-command-trace")
                    .error("Could not write the command trace.")
            }
        }
    }

    private static func writeScrollResponseReport(_ report: ScrollResponseTracker.Report) {
        scrollBenchmarkReportQueue.async {
            do {
                let directory = try ViewerPerformanceReport.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(
                    to: directory.appendingPathComponent("scroll-response.json"), options: .atomic)
            } catch {
                Logger(subsystem: "com.eightremote.viewer", category: "scroll-response")
                    .error("Could not write the scroll response report.")
            }
        }
    }

    #endif

    #if DEBUG && os(iOS)
    private func startTypingBenchmark(generation: UUID) {
        guard let probe = typingMeasurement else { return }
        typingBenchmarkTask?.cancel()
        typingBenchmarkTask = Task { [weak self] in
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            var readySince: TimeInterval?
            while true {
                guard !Task.isCancelled, let self, self.generation == generation, self.connected,
                      ProcessInfo.processInfo.systemUptime < deadline else { probe.finish(); return }
                let now = ProcessInfo.processInfo.systemUptime
                if probe.ready && (!VideoRenderer.usesAVRenderer || self.renderer?.isAVInputReady == true) {
                    readySince = readySince ?? now
                    if let readySince, now - readySince >= 2 { break }
                } else {
                    readySince = nil
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            for _ in 0..<96 {
                guard !Task.isCancelled, let self, self.generation == generation, self.connected else { probe.finish(); return }
                let started = DispatchTime.now().uptimeNanoseconds
                guard self.admitTypingBenchmarkKey(down: true) else { probe.finish(); return }
                probe.admit(repeated: false, at: started)
                // Preserve a separate physical-style release in both timing modes.
                try? await Task.sleep(nanoseconds: 35_000_000)
                guard !Task.isCancelled, self.generation == generation, self.connected else { probe.finish(); return }
                guard self.admitTypingBenchmarkKey(down: false) else { probe.finish(); return }
                probe.admitUp()
                try? await Task.sleep(nanoseconds: probe.typingRestNanoseconds)
            }
            let finishDeadline = ProcessInfo.processInfo.systemUptime + 10
            while !probe.complete && ProcessInfo.processInfo.systemUptime < finishDeadline && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            probe.finish()
        }
    }
    // Synchronous, MainActor-local admission scope: never retained across an await.
    private func admitTypingBenchmarkKey(down: Bool) -> Bool {
        admittingTypingBenchmarkKey = true
        defer { admittingTypingBenchmarkKey = false }
        return key(0, down: down)
    }
    /// Call only after admitting a plain physical Backspace, including its admitted repeats.
    func measurePhysicalBackspace(repeated: Bool, at time: UInt64) {
        backspaceMeasurement?.admit(repeated: repeated, at: time)
    }
    func invalidateBackspaceMeasurement() {
        backspaceMeasurement?.finish()
    }
    #endif

    @discardableResult
    func key(_ code: UInt16, down: Bool, modifiers: UInt64? = nil, physicalBackspace: Bool = false) -> Bool {
        guard code <= 127 else { return false }
        #if DEBUG && os(iOS)
        if down && !(physicalBackspace && code == 51 && modifiers ?? 0 == 0) {
            invalidateBackspaceMeasurement()
        }
        let started = physicalBackspace && down ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        let admitted = enqueue(InputMessage(kind: down ? "keyDown" : "keyUp", seq: 1, keyCode: code, modifiers: modifiers))
        if admitted { keyEventsThisWindow += 1 }
        #if DEBUG && os(iOS)
        if admitted, started != 0, code == 51, modifiers ?? 0 == 0 {
            measurePhysicalBackspace(repeated: false, at: started)
        }
        #endif
        return admitted
    }

    #if os(iOS)
    @discardableResult
    func repeatKey(_ code: UInt16, modifiers: UInt64?) -> Bool {
        guard code == 51, modifiers ?? 0 == 0, pendingBackspaceReceipt == nil,
              !inputInFlight, pendingInput.isEmpty, let channel else { return false }
        var receipt = Self.backspaceReceiptPrefix
        receipt.appendBE(sequence)
        #if DEBUG
        let started = DispatchTime.now().uptimeNanoseconds
        #endif
        guard enqueue(InputMessage(kind: "keyDown", seq: 1, keyCode: code, modifiers: modifiers)) else { return false }
        pendingBackspaceReceipt = receipt
        channel.send(.ping(receipt))
        #if DEBUG
        measurePhysicalBackspace(repeated: true, at: started)
        #endif
        return true
    }
    #endif

    func press(_ code: UInt16) {
        key(code, down: true)
        key(code, down: false)
    }

    func press(_ code: UInt16, modifiers: UInt64) {
        guard modifiers != 0 else {
            press(code)
            return
        }
        let active: [(mask: UInt64, keyCode: UInt16)] = [
            (0x100000, 55),
            (0x040000, 59),
            (0x080000, 58),
            (0x020000, 56),
        ].filter { modifiers & $0.mask != 0 }
        var held: UInt64 = 0
        for item in active {
            held |= item.mask
            key(item.keyCode, down: true, modifiers: held)
        }
        key(code, down: true, modifiers: modifiers)
        key(code, down: false, modifiers: modifiers)
        for item in active.reversed() {
            held &= ~item.mask
            key(item.keyCode, down: false, modifiers: held)
        }
    }

    @discardableResult
    func sendText(_ text: String) -> Bool {
        guard connected, !text.isEmpty else { return false }
        #if DEBUG && os(iOS)
        invalidateBackspaceMeasurement()
        #endif
        guard text.utf8.count <= 256 else {
            error = "Send up to 256 UTF-8 bytes at a time."
            return false
        }
        error = nil
        let admitted = enqueue(InputMessage(kind: "text", seq: 1, text: text))
        if admitted { keyEventsThisWindow += 1 }
        return admitted
    }

    @discardableResult
    func sendClipboardText(_ text: String) -> Bool {
        guard connected, !text.isEmpty else { return false }
        guard text.utf8.count <= 4096 else {
            error = "Clipboard paste is limited to 4096 UTF-8 bytes."
            return false
        }
        var current = ""
        var currentBytes = 0
        func flush() -> Bool {
            guard !current.isEmpty else { return true }
            let chunk = current
            current = ""
            currentBytes = 0
            return sendText(chunk)
        }
        for character in text {
            let bytes = character.utf8.count
            if bytes <= 256 {
                if currentBytes + bytes > 256, !flush() { return false }
                current.append(character)
                currentBytes += bytes
            } else {
                if !flush() { return false }
                for scalar in character.unicodeScalars {
                    let scalarBytes = scalar.utf8.count
                    guard scalarBytes <= 256 else { return false }
                    if currentBytes + scalarBytes > 256, !flush() { return false }
                    current.unicodeScalars.append(scalar)
                    currentBytes += scalarBytes
                }
            }
        }
        return flush()
    }

    private func cancelDeferredMove() {
        moveFlushWorkItem?.cancel()
        moveFlushWorkItem = nil
        deferredMove = nil
    }

    private func dispatchMoveOrRelativeMove(_ input: InputMessage) -> Bool {
        mouseEventsThisWindow += 1
        if hostSupportsUDPInput, udpVideoActive, let udpReceiver {
            guard udpInputSeq < UInt64.max else {
                failSession("The UDP input sequence reached its limit.")
                return false
            }
            var udpInput = input
            udpInput.seq = udpInputSeq
            udpInputSeq += 1
            if let data = try? JSONEncoder().encode(udpInput), data.count <= UDPMediaCodec.payloadBytes {
                udpReceiver.sendInput(data)
                return true
            }
        }
        if input.kind == "move", pendingInput.last?.kind == "move" {
            pendingInput[pendingInput.count - 1] = input
            sendNext()
            return true
        }
        if input.kind == "relativeMove", let last = pendingInput.last,
           let merged = last.coalescedRelativeMove(with: input) {
            pendingInput[pendingInput.count - 1] = merged
            sendNext()
            return true
        }
        guard pendingInput.count < 64 else {
            return true
        }
        pendingInput.append(input)
        sendNext()
        return true
    }

    private func flushDeferredMove() -> Bool {
        moveFlushWorkItem?.cancel()
        moveFlushWorkItem = nil
        guard let pending = deferredMove else { return true }
        deferredMove = nil
        lastMoveDispatchedAt = ProcessInfo.processInfo.systemUptime
        return dispatchMoveOrRelativeMove(pending)
    }

    private func scheduleDeferredMoveFlush(after delay: TimeInterval) {
        guard moveFlushWorkItem == nil else { return }
        let generation = self.generation
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation, self.connected, !self.terminating else { return }
                self.moveFlushWorkItem = nil
                guard self.flushDeferredMove() else { return }
                self.sendNext()
            }
        }
        moveFlushWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.001, delay), execute: item)
    }

    @discardableResult
    private func enqueue(_ input: InputMessage) -> Bool {
        #if DEBUG
        guard !Self.transportReplayRequested else { return false }
        #endif
        #if os(iOS)
        #if DEBUG
        if input.kind != "releaseAll", typingMeasurement?.isolatesDiagnosticInput == true {
            guard admittingTypingBenchmarkKey, input.keyCode == 0,
                  input.kind == "keyDown" || input.kind == "keyUp" else { return false }
        }
        if !admittingSyntheticScroll { activeScrollResponse?.interruptCommandTrace() }
        #endif
        if VideoRenderer.usesAVRenderer, input.kind != "releaseAll" {
            #if DEBUG
            guard !VideoRenderer.runsAVCheck else { return false }
            #endif
            guard renderer?.isAVInputReady == true else { return false }
        }
        #endif
        guard connected, !terminating else { return false }
        if input.kind == "releaseAll" {
            cancelDeferredMove()
            pendingInput.removeAll()
        } else if input.kind == "move" || input.kind == "relativeMove" {
            let now = ProcessInfo.processInfo.systemUptime
            let usesUDP = hostSupportsUDPInput && udpVideoActive && udpReceiver != nil
            if deferredMove == nil && (usesUDP || (!inputInFlight && pendingInput.isEmpty)) &&
                now - lastMoveDispatchedAt >= effectiveMoveInterval {
                lastMoveDispatchedAt = now
                return dispatchMoveOrRelativeMove(input)
            }
            if input.kind == "move", deferredMove?.kind == "move" {
                deferredMove = input
            } else if input.kind == "relativeMove", let existing = deferredMove,
                      let merged = existing.coalescedRelativeMove(with: input) {
                deferredMove = merged
            } else if deferredMove != nil {
                guard flushDeferredMove() else { return false }
                deferredMove = input
            } else {
                deferredMove = input
            }
            scheduleDeferredMoveFlush(after: (lastMoveDispatchedAt + effectiveMoveInterval) - now)
            return true
        } else {
            guard flushDeferredMove() else { return false }
            if let last = pendingInput.last, let merged = last.coalescedScroll(with: input) {
                pendingInput[pendingInput.count - 1] = merged
                return true
            }
        }
        guard pendingInput.count < 64 else {
            if input.kind == "scroll" { return true }
            failSession("The connection could not keep up with remote input.")
            return false
        }
        pendingInput.append(input)
        sendNext()
        return true
    }

    private func sendNext() {
        guard !inputInFlight, let channel else { return }
        guard !pendingInput.isEmpty else {
            if terminating { channel.send(.disconnect) { _ in channel.close() } }
            return
        }
        guard sequence < UInt64.max else {
            failSession("The input sequence reached its limit.")
            return
        }
        var input = pendingInput.removeFirst()
        input.seq = sequence
        let data: Data
        do {
            try input.validate()
            data = try JSONEncoder().encode(input)
        } catch {
            failSession("The viewer could not encode a remote input event.")
            return
        }
        sequence += 1
        inputInFlight = true
        let generation = self.generation
        #if DEBUG && os(iOS)
        let mirrorScroll = input.kind == "scroll" && (activeScrollResponse?.wireStarted(
            sequence: input.seq, dx: input.dx ?? 0, dy: input.dy ?? 0, x: input.x ?? -1, y: input.y ?? -1,
            at: DispatchTime.now().uptimeNanoseconds) ?? false)
        #endif
        channel.send(.input(data)) { [weak self] sent in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.inputInFlight = false
                if sent {
                    self.sendNext()
                } else if !self.terminating {
                    self.failSession("The viewer could not send remote input.")
                } else {
                    self.channel?.close()
                }
            }
        }
        #if DEBUG && os(iOS)
        if mirrorScroll { liveMedia?.sendScrollShadow(data, sequence: input.seq) }
        #endif
    }

    private func failSession(_ detail: String) {
        pendingHEVCFallbackRetry = nil
        cancelUDPRecovery(resetAttempts: true)
        cancelSavedIntent()
        #if DEBUG && os(iOS)
        scrollBenchmarkTask?.cancel()
        #endif
        error = detail
        onUDPToggle = nil
        udpReceiver?.stop(); udpReceiver = nil
        udpReceiverBox.setReceiver(nil)
        audioBox.setPlayer(nil)
        audioPlayer?.stop(); audioPlayer = nil
        gamepadBridge?.releaseAll(); gamepadBridge?.stop(); gamepadBridge = nil
        terminating = true
        authenticatedInvite = nil
        connected = false
        pingMs = nil
        lastUDPRTTAt = 0
        routeBadge = nil
        activeCodec = nil
        hostSupportsRelativeMouse = false
        hostSupportsUDP = false
        hostSupportsUDPInput = false
        udpInputSeq = 1
        udpVideoActive = false
        udpV2Active = false
        hostAudioActive = false
        gamepadBackendReady = false
        connectedGamepadCount = 0
        udpFECRecoveredCount = 0
        udpRTXRecoveredCount = 0
        udpNackSentCount = 0
        udpRPISentCount = 0
        udpRPIRecoveredCount = 0
        udpDroppedFrames = 0
        udpDropExpired = 0
        udpDropReorder = 0
        udpDropUnrec = 0
        udpDropOOO = 0
        udpDropDecode = 0
        udpKeyframeReqCount = 0
        tcpKeyframeCount = 0
        hostTelemetry = nil
        mouseEventsThisWindow = 0
        keyEventsThisWindow = 0
        lastPipelineCounters = PipelineCounters()
        scrollDiag = ""
        cursorModel.reset()
        lastLocalPointerAt = 0
        cancelDeferredMove()
        state = "Disconnecting…"
        pendingInput.removeAll()
        renderer?.reset(to: UUID())
        pipelineRecorder.endSession(generation: generation)
        #if DEBUG
        performanceReport.endSession(generation)
        #endif
        resetStatistics()
        channel?.close()
    }

    private func finish() {
        cancelUDPRecovery(resetAttempts: true)
        #if DEBUG
        liveMedia?.stop(); liveMedia = nil
        #endif
        inputReleaseGeneration &+= 1
        #if os(iOS)
        pendingBackspaceReceipt = nil
        #endif
        #if DEBUG && os(iOS)
        scrollBenchmarkTask?.cancel()
        #endif
        channel = nil
        onUDPToggle = nil
        udpReceiver?.stop(); udpReceiver = nil
        udpReceiverBox.setReceiver(nil)
        hostSupportsUDPInput = false
        udpInputSeq = 1
        scrollDiag = ""
        audioBox.setPlayer(nil)
        audioPlayer?.stop(); audioPlayer = nil
        gamepadBridge?.stop(); gamepadBridge = nil
        #if DEBUG && os(iOS)
        backspaceMeasurement?.finish()
        backspaceMeasurement = nil
        typingBenchmarkTask?.cancel()
        typingBenchmarkTask = nil
        typingMeasurement?.finish()
        typingMeasurement = nil
        activeScrollResponse = nil
        #endif
        timedOutGeneration = nil
        #if DEBUG
        directLANTrialActive = false
        transportReplay = nil
        #endif
        authenticatedInvite = nil
        #if DEBUG
        performanceReport.endSession(generation)
        #endif
        generation = UUID()
        renderer?.reset(to: generation)
        resetStatistics()
        inputInFlight = false
        cancelDeferredMove()
        pendingInput.removeAll()
        terminating = false
        connected = false
        hasSession = false
        pingMs = nil
        lastUDPRTTAt = 0
        routeBadge = nil
        activeCodec = nil
        hostSupportsRelativeMouse = false
        hostSupportsUDP = false
        udpVideoActive = false
        udpV2Active = false
        hostAudioActive = false
        gamepadBackendReady = false
        connectedGamepadCount = 0
        udpFECRecoveredCount = 0
        udpRTXRecoveredCount = 0
        udpNackSentCount = 0
        udpRPISentCount = 0
        udpRPIRecoveredCount = 0
        udpDroppedFrames = 0
        udpDropExpired = 0
        udpDropReorder = 0
        udpDropUnrec = 0
        udpDropOOO = 0
        udpDropDecode = 0
        udpKeyframeReqCount = 0
        tcpKeyframeCount = 0
        hostTelemetry = nil
        mouseEventsThisWindow = 0
        keyEventsThisWindow = 0
        lastPipelineCounters = PipelineCounters()
        pipelineRecorder.endSession(generation: generation)
        scrollDiag = ""
        cursorModel.reset()
        lastLocalPointerAt = 0
        state = "Disconnected"
        #if os(iOS)
        zoom = 1
        #endif
        if let retry = pendingHEVCFallbackRetry {
            pendingHEVCFallbackRetry = nil
            DispatchQueue.main.async { retry() }
        }
    }
}

// BEGIN SavedRoutePolicy
enum SavedRoutePolicy {
    enum CloseAction: Equatable { case stop, nextCandidate, rejectLocalHint, retry }

    static func timeout(usingLocal: Bool) -> Double { usingLocal ? 1.5 : 8 }

    static func retry(at now: TimeInterval, index: Int, deadline: TimeInterval?) -> (Int, TimeInterval)? {
        let delays = [1, 2, 4, 8, 15]
        guard delays.indices.contains(index) else { return nil }
        let limit = deadline ?? now + 60
        let delay = delays[index]
        guard now + Double(delay) < limit else { return nil }
        return (delay, limit)
    }

    static func migrationCandidates(_ offered: [LocalRouteCandidate], attempted: Set<LocalRouteCandidate>,
                                    usingLocal: Bool, alreadyMigrated: Bool) -> [LocalRouteCandidate] {
        guard !usingLocal, !alreadyMigrated else { return [] }
        // A cached endpoint may have timed out while Wi-Fi or the host's
        // listener was becoming ready. A fresh authenticated VPN offer confirms
        // the current endpoint, so give it one more bounded local attempt. Try
        // previously unseen endpoints first; alreadyMigrated prevents a loop
        // when the fallback VPN session advertises the same list again.
        return offered.filter { !attempted.contains($0) } + offered.filter { attempted.contains($0) }
    }

    static func afterClose(kind: SecureChannel.CloseKind, usingLocal: Bool,
                           authenticated: Bool, timedOut: Bool) -> CloseAction {
        switch kind {
        case .peerStopped:
            return .stop
        case .protocolViolation:
            return usingLocal && !authenticated ? .rejectLocalHint : .stop
        case .local:
            return timedOut && !authenticated ? .nextCandidate : .stop
        case .transport:
            return authenticated ? .retry : .nextCandidate
        }
    }
}
/// Serial channel callbacks submit the latest valid offer. At most one main
/// actor delivery is pending, even while an offer changes repeatedly.
final class SavedRouteOfferMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var lastOffer: [LocalRouteCandidate]?
    private var pending: [LocalRouteCandidate]?

    /// Returns true only when the caller must schedule a delivery.
    func stage(_ routes: [LocalRouteCandidate]) -> Bool {
        lock.withLock {
            guard lastOffer != routes else { return false }
            lastOffer = routes
            let needsDelivery = pending == nil
            pending = routes
            return needsDelivery
        }
    }

    func take() -> [LocalRouteCandidate]? {
        lock.withLock {
            defer { pending = nil }
            return pending
        }
    }
}
/// Main-actor-owned persistence backlog. An already-started write may finish
/// after disconnect; the Keychain update still checks the exact credential.
struct SavedRouteWriteMailbox {
    struct Request {
        let intentID: UUID
        let generation: UUID
        let pairing: SavedHost
        let routes: [LocalRouteCandidate]
        let updatedAt: Date

        func representsSameRoutes(as other: Self?) -> Bool {
            guard let other else { return false }
            return intentID == other.intentID && generation == other.generation &&
                pairing.id == other.pairing.id && pairing.invite == other.pairing.invite && routes == other.routes
        }
    }

    private var writing = false
    private var inFlight: Request?
    private var pending: Request?

    /// Returns true only when the caller must start the serial drain task.
    mutating func offer(_ request: Request) -> Bool {
        if request.representsSameRoutes(as: pending) { return false }
        if request.representsSameRoutes(as: inFlight) {
            pending = nil
            return false
        }
        pending = request
        guard !writing else { return false }
        writing = true
        return true
    }

    mutating func next(intentID: UUID?, generation: UUID) -> Request? {
        defer { pending = nil }
        guard let pending, pending.intentID == intentID, pending.generation == generation else {
            writing = false
            return nil
        }
        inFlight = pending
        return pending
    }

    mutating func finishedWrite() { inFlight = nil }

    mutating func discardPending() { pending = nil }
}
// END SavedRoutePolicy

#if DEBUG && os(iOS)
// BEGIN ScrollResponseTracker
/// Each instance is confined to one authenticated viewer generation.
final class ScrollResponseTracker: @unchecked Sendable {
    static let inputPoint: CGPoint = {
        let env = ProcessInfo.processInfo.environment
        if env["EIGHTREMOTE_SCROLL_FLOATING_FIXTURE"] == "1", env["EIGHTREMOTE_SCROLL_BENCHMARK_SECONDS"] == "45" {
            return CGPoint(x: 0.30, y: 0.36)
        }
        return CGPoint(x: 0.5, y: 0.5)
    }()

    struct Command: Encodable, Sendable {
        let ordinal: Int
        let enqueueNs: UInt64
        var wireSequence: UInt64?
        var wireStartNs: UInt64?
        var confirmedOrdinal: Int?
        var packetTimestampUs: UInt64?
        var decodeStartNs: UInt64?
        var decodeCompletionNs: UInt64?
    }

    struct CommandReport: Encodable, Sendable {
        let version = 1
        let runID: UInt64
        let markerRunID: UInt16
        let sessionStartUptime: TimeInterval
        let completed: Bool
        let invalidCorrelations: Int
        let commands: [Command]
    }

    private let tracesCommands = ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_COMMAND_TRACE"] == "1"
    private let commandRunID = UInt64(ProcessInfo.processInfo.environment["EIGHTREMOTE_SCROLL_COMMAND_RUN"] ?? "") ?? 0
    private var commands: [Command] = []
    private var sentOrdinal = 0
    private var invalidCorrelations = 0

    func interruptCommandTrace() {
        guard tracesCommands else { return }
        lock.withLock {
            if active, !commands.isEmpty { invalidCorrelations += 1 }
        }
    }

    @discardableResult
    func wireStarted(sequence: UInt64, dx: Double, dy: Double, x: Double, y: Double, at now: UInt64) -> Bool {
        guard tracesCommands else { return false }
        return lock.withLock {
            guard active, dx == 0, x == Self.inputPoint.x, y == Self.inputPoint.y, dy > 0, dy <= 1000,
                  dy.truncatingRemainder(dividingBy: 3) == 0 else {
                invalidCorrelations += 1
                return false
            }
            let end = sentOrdinal + Int(dy / 3)
            guard end <= commands.count, commands[sentOrdinal..<end].allSatisfy({ $0.enqueueNs <= now }) else {
                invalidCorrelations += 1
                return false
            }
            for index in sentOrdinal..<end {
                commands[index].wireSequence = sequence
                commands[index].wireStartNs = now
            }
            sentOrdinal = end
            return true
        }
    }

    func commandReport(completed: Bool) -> CommandReport? {
        guard tracesCommands else { return nil }
        return lock.withLock {
            CommandReport(runID: commandRunID, markerRunID: runID, sessionStartUptime: sessionStartUptime,
                          completed: completed && invalidCorrelations == 0 && sentOrdinal == commands.count
                            && commands.allSatisfy { $0.decodeCompletionNs != nil },
                          invalidCorrelations: invalidCorrelations, commands: commands)
        }
    }

    struct CumulativeCompletion: Encodable, Sendable {
        let confirmedIntents: Int
        let minLatencyMs: Double?
        let meanLatencyMs: Double?
        let p50LatencyMs: Double?
        let p95LatencyMs: Double?
        let maxLatencyMs: Double?

        fileprivate init(latencies: [UInt64]) {
            let sorted = latencies.sorted()
            func percentile(_ fraction: Double) -> Double? {
                guard !sorted.isEmpty else { return nil }
                let index = Int(ceil(fraction * Double(sorted.count))) - 1
                return Double(sorted[max(0, index)]) / 1_000_000
            }
            confirmedIntents = sorted.count
            minLatencyMs = sorted.first.map { Double($0) / 1_000_000 }
            meanLatencyMs = sorted.isEmpty ? nil : sorted.reduce(0.0) { $0 + Double($1) } / Double(sorted.count) / 1_000_000
            p50LatencyMs = percentile(0.50)
            p95LatencyMs = percentile(0.95)
            maxLatencyMs = percentile(1)
        }
    }

    struct Report: Encodable, Sendable {
        let version = 2
        let runID: UInt16
        let sessionStartUptime: TimeInterval
        let active: Bool
        let completed: Bool
        let terminalReason: Int
        let baselineObserved: Bool
        let queuedIntents: Int
        let observedResponses: Int
        let unobservedIntents: Int
        let lastVerticalPixels: Int
        let coverage: Double
        let scans: Int
        let invalidMarkerScans: Int
        let unsupportedScans: Int
        let rejectedResponses: Int
        let meanScanMs: Double
        let maximumScanMs: Double
        let minLatencyMs: Double?
        let meanLatencyMs: Double?
        let p50LatencyMs: Double?
        let p95LatencyMs: Double?
        let maxLatencyMs: Double?
        let cumulativeCompletion: CumulativeCompletion
    }

    struct DisplayObservation: Encodable, Sendable, Equatable {
        let markerOrdinal: Int
        let observedNs: UInt64
    }

    struct DisplayReport: Encodable, Sendable, Equatable {
        let version = 1
        let runID: UInt64
        let markerRunID: UInt16
        let sessionId: UUID
        let sessionStartUptime: TimeInterval
        let active: Bool
        let driverCompleted: Bool
        let completed: Bool
        let queuedIntents: Int
        let observedThroughOrdinal: Int
        let omittedObservations: Int
        let rejectedObservations: Int
        let invalidMarkerObservations: Int
        let observations: [DisplayObservation]
    }

    private var displayObservations: [DisplayObservation] = []
    private var displayLastOrdinal = 0
    private var displayOmitted = 0
    private var displayRejected = 0
    private var displayInvalidMarkers = 0
    private var displayDriverCompleted = false
    private var persistedDisplayReport: DisplayReport?

    func shouldWriteDisplayReport(_ report: DisplayReport) -> Bool {
        lock.withLock { persistedDisplayReport != report }
    }

    func didWriteDisplayReport(_ report: DisplayReport) {
        lock.withLock { persistedDisplayReport = report }
    }

    func observeDisplay(_ pixels: CVPixelBuffer, at now: UInt64) {
        // This entry point is installed only for an opted-in authenticated run.
        // Continue after decoder finish so a final displayed surface can complete coverage.
        guard lock.withLock({
            (active || displayDriverCompleted)
                && (displayObservations.isEmpty || displayLastOrdinal < intents.count)
        }) else { return }
        let value = Self.sampleLuma(pixels).flatMap { ScrollResponseMarker.decode(luma: $0, runID: runID) }
        lock.withLock {
            guard let value else { displayInvalidMarkers = min(90000, displayInvalidMarkers + 1); return }
            let ordinal = Int(value) / 3
            guard value % 3 == 0, ordinal >= displayLastOrdinal, ordinal <= intents.count,
                  now >= (displayObservations.last?.observedNs ?? 0) else {
                displayRejected = min(90000, displayRejected + 1); return
            }
            if ordinal == 0 {
                guard intents.isEmpty, displayObservations.isEmpty else { return }
            } else {
                guard ordinal > displayLastOrdinal else { return }
                guard baseline, ordinal <= sentOrdinal,
                      intents[displayLastOrdinal..<ordinal].allSatisfy({ $0 <= now }) else {
                    displayRejected = min(90000, displayRejected + 1); return
                }
            }
            guard displayObservations.count < maximumIntents + 1 else { displayOmitted += 1; return }
            displayObservations.append(DisplayObservation(markerOrdinal: ordinal, observedNs: now))
            displayLastOrdinal = ordinal
        }
    }

    func displayReport(sessionID: UUID, stopped: Bool) -> DisplayReport {
        lock.withLock {
            let complete = displayDriverCompleted && !intents.isEmpty && displayLastOrdinal == intents.count
                && displayObservations.first?.markerOrdinal == 0
                && (displayObservations.first?.observedNs ?? UInt64.max) <= (intents.first ?? 0)
                && displayOmitted == 0 && displayRejected == 0 && invalidCorrelations == 0
            return DisplayReport(runID: commandRunID, markerRunID: runID, sessionId: sessionID,
                                 sessionStartUptime: sessionStartUptime,
                                 active: !stopped && (active || (displayDriverCompleted && !complete)),
                                 driverCompleted: displayDriverCompleted, completed: complete,
                                 queuedIntents: intents.count, observedThroughOrdinal: displayLastOrdinal,
                                 omittedObservations: displayOmitted, rejectedObservations: displayRejected,
                                 invalidMarkerObservations: displayInvalidMarkers, observations: displayObservations)
        }
    }

    private let runID: UInt16
    private let maximumIntents: Int
    let sessionStartUptime: TimeInterval
    private let lock = NSLock()
    private var active = false
    private var baseline = false
    private var intents: [UInt64] = []
    private var latencies: [UInt64] = []
    private var cumulativeLatencies: [UInt64] = []
    private var lastOrdinal = 0
    private var scans = 0
    private var invalidMarkerScans = 0
    private var unsupportedScans = 0
    private var rejectedResponses = 0
    private var totalScanNanoseconds: UInt64 = 0
    private var maximumScanNanoseconds: UInt64 = 0

    init(runID: UInt16, sessionStartUptime: TimeInterval, maximumIntents: Int = 2000) {
        self.runID = runID
        self.sessionStartUptime = sessionStartUptime
        self.maximumIntents = min(2800, max(1, maximumIntents))
    }

    func arm() -> Report {
        lock.withLock {
            active = true
            return report(completed: false, terminalReason: 0)
        }
    }

    var hasBaseline: Bool { lock.withLock { baseline } }

    func reserveIntent(at time: UInt64) -> Bool {
        lock.withLock {
            guard active, baseline, intents.count < maximumIntents,
                  time >= (intents.last ?? 0) else { return false }
            intents.append(time)
            if tracesCommands { commands.append(Command(ordinal: intents.count, enqueueNs: time)) }
            return true
        }
    }

    func undoLastIntent() {
        lock.withLock {
            if intents.count > lastOrdinal {
                intents.removeLast()
                if tracesCommands, commands.count > sentOrdinal { commands.removeLast() }
            }
        }
    }

    func observe(_ pixels: CVPixelBuffer, completedAt: UInt64,
                 decodeStartedAt: UInt64 = 0, packetTimestampUs: UInt64 = 0) {
        guard lock.withLock({ active }) else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        let samples = Self.sampleLuma(pixels)
        let value = samples.flatMap { ScrollResponseMarker.decode(luma: $0, runID: runID) }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        record(value, supported: samples != nil, scanNanoseconds: elapsed, completedAt: completedAt,
               decodeStartedAt: decodeStartedAt, packetTimestampUs: packetTimestampUs)
    }

    func record(_ value: UInt16?, supported: Bool, scanNanoseconds: UInt64, completedAt: UInt64,
                decodeStartedAt: UInt64 = 0, packetTimestampUs: UInt64 = 0) {
        lock.withLock {
            guard active else { return }
            scans += 1
            totalScanNanoseconds += scanNanoseconds
            maximumScanNanoseconds = max(maximumScanNanoseconds, scanNanoseconds)
            guard supported else { unsupportedScans += 1; return }
            guard let value else { invalidMarkerScans += 1; return }
            if value == 0, intents.isEmpty { baseline = true; return }
            let ordinal = Int(value) / 3
            guard baseline, value % 3 == 0, ordinal >= lastOrdinal, ordinal <= intents.count else {
                rejectedResponses += 1
                return
            }
            guard ordinal > lastOrdinal else { return }
            let newlyConfirmed = intents[lastOrdinal..<ordinal]
            guard newlyConfirmed.allSatisfy({ completedAt >= $0 }) else {
                rejectedResponses += 1
                return
            }
            if tracesCommands {
                guard ordinal <= sentOrdinal, packetTimestampUs > 0, decodeStartedAt > 0,
                      decodeStartedAt <= completedAt,
                      commands[lastOrdinal..<ordinal].allSatisfy({ ($0.wireStartNs ?? UInt64.max) <= completedAt }) else {
                    invalidCorrelations += 1
                    return
                }
                for index in lastOrdinal..<ordinal {
                    commands[index].confirmedOrdinal = ordinal
                    commands[index].packetTimestampUs = packetTimestampUs
                    commands[index].decodeStartNs = decodeStartedAt
                    commands[index].decodeCompletionNs = completedAt
                }
            }
            // A marker confirms cumulative effects by this decoded frame. It
            // gives an upper bound for inclusion, without proving intermediate visibility.
            for enqueuedAt in newlyConfirmed {
                cumulativeLatencies.append(completedAt - enqueuedAt)
            }
            lastOrdinal = ordinal
            latencies.append(completedAt - intents[ordinal - 1])
        }
    }

    func finish(driverCompleted: Bool, terminalReason: Int) -> Report {
        lock.withLock {
            active = false
            let agrees = driverCompleted && baseline && !intents.isEmpty && lastOrdinal == intents.count
                && cumulativeLatencies.count == intents.count && rejectedResponses == 0
            guard agrees else {
                return report(completed: false, terminalReason: terminalReason == 0 ? 7 : terminalReason)
            }
            guard latencies.count >= 256, latencies.count * 2 >= intents.count else {
                return report(completed: false, terminalReason: 8)
            }
            displayDriverCompleted = true
            return report(completed: true, terminalReason: 0)
        }
    }

    private func report(completed: Bool, terminalReason: Int) -> Report {
        let observed = CumulativeCompletion(latencies: latencies)
        return Report(runID: runID, sessionStartUptime: sessionStartUptime,
                      active: active, completed: completed, terminalReason: terminalReason,
                      baselineObserved: baseline, queuedIntents: intents.count,
                      observedResponses: latencies.count, unobservedIntents: intents.count - latencies.count,
                      lastVerticalPixels: lastOrdinal * 3,
                      coverage: intents.isEmpty ? 0 : Double(latencies.count) / Double(intents.count),
                      scans: scans, invalidMarkerScans: invalidMarkerScans,
                      unsupportedScans: unsupportedScans, rejectedResponses: rejectedResponses,
                      meanScanMs: scans == 0 ? 0 : Double(totalScanNanoseconds) / Double(scans) / 1_000_000,
                      maximumScanMs: Double(maximumScanNanoseconds) / 1_000_000,
                      minLatencyMs: observed.minLatencyMs, meanLatencyMs: observed.meanLatencyMs,
                      p50LatencyMs: observed.p50LatencyMs, p95LatencyMs: observed.p95LatencyMs,
                      maxLatencyMs: observed.maxLatencyMs,
                      cumulativeCompletion: CumulativeCompletion(latencies: cumulativeLatencies))
    }

    fileprivate static func sampleLuma(_ pixels: CVPixelBuffer) -> [UInt8]? {
        let format = CVPixelBufferGetPixelFormatType(pixels)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(pixels) == 2 else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let rect = ScrollResponseMarker.normalizedRect
        let cellWidth = rect.width * Double(width) / Double(ScrollResponseMarker.columns)
        let cellHeight = rect.height * Double(height) / Double(ScrollResponseMarker.rows)
        guard cellWidth >= 8, cellHeight >= 8, stride >= width,
              stride > 0, height <= Int.max / stride,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var values: [UInt8] = []
        values.reserveCapacity(ScrollResponseMarker.columns * ScrollResponseMarker.rows)
        for row in 0..<ScrollResponseMarker.rows {
            let y = Int(rect.minY * Double(height) + (Double(row) + 0.5) * cellHeight)
            for column in 0..<ScrollResponseMarker.columns {
                let x = Int(rect.minX * Double(width) + (Double(column) + 0.5) * cellWidth)
                guard (1..<(width - 1)).contains(x), (1..<(height - 1)).contains(y) else { return nil }
                let center = y * stride + x
                let cross = [base[center], base[center - 1], base[center + 1],
                             base[center - stride], base[center + stride]]
                values.append(cross.sorted()[2])
            }
        }
        return values
    }
}
// END ScrollResponseTracker
#endif

#if DEBUG
struct ViewerRenderConfiguration {
    let presentsWithTransaction: Int
    let framebufferOnly: Int
    let maximumDrawableCount: Int
    let viewOpaque: Int
    let layerOpaque: Int
}

// BEGIN ViewerTransportReplay
/// One authenticated synthetic session. Callback state is locked only to
/// synchronize with cancellation by the main actor. File I/O uses one serial writer.
private final class ViewerTransportReplay: @unchecked Sendable {
    private struct Frame: Encodable, Sendable {
        let ordinal: Int
        let payloadTimestampUs: UInt64
        let payloadBytes: Int
        let keyframe: Int
        let receiptElapsedMs: Double
        let headerReadMs: Double
        let bodyReadMs: Double
        let decryptMs: Double
        let parseMs: Double
    }

    private struct Report: Encodable, Sendable {
        let version = 1
        let runID: UInt64
        let sessionStartUptime: Double
        let elapsedSeconds: Double
        let complete: Bool
        let terminalReason: Int
        let directLANTrial: Int
        let transportKind: Int
        let frameLimit: UInt32
        let framesPerSecond: UInt16
        let fixtureSHA256: String
        let receivedCount: Int
        let maximumReceiptGapMs: Double
        let receiptGapsOver25Ms: Int
        let frames: [Frame]
    }

    private static let writer = DispatchQueue(label: "8Remote.viewer.transport-report", qos: .utility)
    private let lock = NSLock()
    private let directLAN: Bool
    private let transportKind: Int
    private let reportURL: @Sendable () throws -> URL
    private var runID: UInt64 = 0
    private let sessionStartUptime = ProcessInfo.processInfo.systemUptime
    private var frameLimit: UInt32 = 0
    private var fps: UInt16 = 0
    private var digest = ""
    private var firstReceipt: UInt64?
    private var lastReceipt: UInt64?
    private var maximumGap: UInt64 = 0
    private var gaps = 0
    private var frames: [Frame] = []
    // 0 completed, 1 waiting, 2 invalid control, 3 invalid packet,
    // 4 disconnected, 5 deadline expired.
    private var terminalReason: Int?

    init(directLAN: Bool, transportKind: Int = 0, reportURL: @escaping @Sendable () throws -> URL) {
        self.directLAN = directLAN
        self.transportKind = transportKind
        self.reportURL = reportURL
    }

    static func waitForReports() { writer.sync {} }

    var outcome: Int { lock.withLock { terminalReason ?? 1 } }

    func writeInitialReport() {
        lock.withLock { writeReport(reason: 1) }
    }

    func begin(runID: UInt64, limit: UInt32, fps: UInt16, digest: Data) -> Bool {
        lock.withLock {
            guard terminalReason == nil, self.runID == 0, runID > 0,
                  (600...2700).contains(limit), fps == 60, digest.count == 32 else { return false }
            self.runID = runID
            frameLimit = limit
            self.fps = fps
            self.digest = digest.map { String(format: "%02x", $0) }.joined()
            frames.reserveCapacity(Int(limit))
            return true
        }
    }

    func record(packet: VideoPacket, bytes: Int, timing: ViewerDecodeGapTrace.ReceiveTiming?,
                receivedAt: UInt64, parseNanoseconds: UInt64) -> Bool {
        lock.withLock {
            guard terminalReason == nil, frameLimit > 0, frames.count < Int(frameLimit),
                  let timing, packet.timestampUs > 0, packet.timestampUs <= UInt64(Int64.max),
                  frames.last.map({ packet.timestampUs > $0.payloadTimestampUs }) ?? packet.isKeyframe,
                  lastReceipt.map({ receivedAt >= $0 }) ?? true else { return false }
            if let lastReceipt {
                let gap = receivedAt - lastReceipt
                maximumGap = max(maximumGap, gap)
                if gap > 25_000_000 { gaps += 1 }
            }
            let origin = firstReceipt ?? receivedAt
            firstReceipt = origin
            lastReceipt = receivedAt
            frames.append(Frame(ordinal: frames.count + 1, payloadTimestampUs: packet.timestampUs,
                                payloadBytes: bytes, keyframe: packet.isKeyframe ? 1 : 0,
                                receiptElapsedMs: Double(receivedAt - origin) / 1_000_000,
                                headerReadMs: Double(timing.header) / 1_000_000,
                                bodyReadMs: Double(timing.body) / 1_000_000,
                                decryptMs: Double(timing.decrypt) / 1_000_000,
                                parseMs: Double(parseNanoseconds) / 1_000_000))
            return true
        }
    }

    func finish(count: UInt32) -> Bool {
        lock.withLock {
            guard terminalReason == nil, count > 0, count <= frameLimit,
                  frames.count == Int(count) else { return false }
            terminalReason = 0
            writeReport(reason: 0)
            return true
        }
    }

    @discardableResult
    func abort(reason: Int) -> Bool {
        lock.withLock {
            guard terminalReason == nil else { return false }
            terminalReason = reason
            writeReport(reason: reason)
            return true
        }
    }

    private func writeReport(reason: Int) {
        let report = Report(runID: runID, sessionStartUptime: sessionStartUptime,
                            elapsedSeconds: ProcessInfo.processInfo.systemUptime - sessionStartUptime,
                            complete: reason == 0, terminalReason: reason, directLANTrial: directLAN ? 1 : 0,
                            transportKind: transportKind, frameLimit: frameLimit, framesPerSecond: fps, fixtureSHA256: digest,
                            receivedCount: frames.count, maximumReceiptGapMs: Double(maximumGap) / 1_000_000,
                            receiptGapsOver25Ms: gaps, frames: frames)
        Self.writer.async { [reportURL] in
            do {
                let path = try reportURL()
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: path, options: .atomic)
            } catch {
                Logger(subsystem: "com.eightremote.viewer", category: "transport-replay")
                    .error("Could not write the transport test report.")
            }
        }
    }
}

// END ViewerTransportReplay

// BEGIN ViewerDecodeGapTrace
final class ViewerDecodeGapTrace: @unchecked Sendable {
    struct ReceiveTiming {
        let header: UInt64
        let body: UInt64
        let decrypt: UInt64
    }

    struct PendingTiming {
        private var timing: ReceiveTiming?
        private var duplicate = false

        mutating func set(_ timing: ReceiveTiming) {
            if self.timing != nil { duplicate = true }
            self.timing = timing
        }

        mutating func consume() -> ReceiveTiming? {
            defer {
                timing = nil
                duplicate = false
            }
            return duplicate ? nil : timing
        }
    }

    struct Frame: Encodable, Sendable {
        let completedElapsedSeconds: Double
        let gapMs: Double
        let headerReadMs: Double?
        let bodyReadMs: Double?
        let decryptMs: Double?
        let decodeMs: Double
        let payloadTimestampUs: UInt64
        let previousPayloadTimestampUs: UInt64
        let payloadBytes: Int
        let keyframe: Int
    }

    struct Report: Encodable, Sendable {
        let version = 1
        let sessionStartUptime: Double
        let elapsedSeconds: Double
        let completedFrames: Int
        let totalGaps: Int
        let omittedGaps: Int
        let frames: [Frame]
    }

    private let lock = NSLock()
    private let sessionStartUptime: Double
    private let maximumRetainedGaps: Int
    private var active = true
    private var previousCompletion: UInt64?
    private var previousPayloadTimestampUs: UInt64?
    private var completedFrames = 0
    private var totalGaps = 0
    private var frames: [Frame] = []

    init(sessionStartUptime: Double) {
        self.sessionStartUptime = sessionStartUptime
        let environment = ProcessInfo.processInfo.environment
        maximumRetainedGaps = environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
            && environment["EIGHTREMOTE_EXTENDED_DECODE_GAP_TRACE"] == "1" ? 2048 : 128
    }

    func record(completedAt: UInt64, decodeNanoseconds: UInt64, receiveTiming: ReceiveTiming?,
                payloadTimestampUs: UInt64, payloadBytes: Int, keyframe: Bool) {
        lock.withLock {
            guard active, completedAt >= (previousCompletion ?? 0) else { return }
            completedFrames += 1
            defer {
                previousCompletion = completedAt
                previousPayloadTimestampUs = payloadTimestampUs
            }
            guard let previousCompletion, let previousPayloadTimestampUs,
                  completedAt - previousCompletion > 25_000_000 else { return }
            totalGaps += 1
            guard frames.count < maximumRetainedGaps else { return }
            frames.append(Frame(completedElapsedSeconds: elapsed(at: completedAt),
                                gapMs: Double(completedAt - previousCompletion) / 1_000_000,
                                headerReadMs: receiveTiming.map { Double($0.header) / 1_000_000 },
                                bodyReadMs: receiveTiming.map { Double($0.body) / 1_000_000 },
                                decryptMs: receiveTiming.map { Double($0.decrypt) / 1_000_000 },
                                decodeMs: Double(decodeNanoseconds) / 1_000_000,
                                payloadTimestampUs: payloadTimestampUs,
                                previousPayloadTimestampUs: previousPayloadTimestampUs, payloadBytes: payloadBytes,
                                keyframe: keyframe ? 1 : 0))
        }
    }

    func snapshot(at time: Double) -> Report {
        lock.withLock {
            Report(sessionStartUptime: sessionStartUptime,
                   elapsedSeconds: max(time - sessionStartUptime, previousCompletion.map(elapsed(at:)) ?? 0),
                   completedFrames: completedFrames, totalGaps: totalGaps,
                   omittedGaps: totalGaps - frames.count, frames: frames)
        }
    }

    func close() { lock.withLock { active = false } }

    private func elapsed(at uptime: UInt64) -> Double {
        max(0, Double(uptime) / 1_000_000_000 - sessionStartUptime)
    }
}
// END ViewerDecodeGapTrace

struct ViewerManagedConnectionProgress: Encodable {
    let version = 1
    var attempts = 0
    var authenticatedAttempts = 0
    var attemptedRoute = 0
    var establishedRoute = 0
    var retainsIntent = 0
    var reconnectPending = 0
}

struct ViewerConnectionProgress: Encodable {
    var visible = false
    var active = false
    var connecting = false
    var connected = false
    var attempted = false
    var savedCount: Int?
    var exactMatchCount: Int?
    var errorCode = 0 // 1: Keychain, 2: target configuration, 3: match, 4: inactive, 5: session.
}

final class ViewerPerformanceReport: @unchecked Sendable {
    private struct Sample: Encodable {
        let elapsedSeconds: Double
        let sessionStartUptime: Double
        let width: Int
        let height: Int
        let screenHz: Int?
        let presentsWithTransaction: Int?
        let framebufferOnly: Int?
        let maximumDrawableCount: Int?
        let viewOpaque: Int?
        let layerOpaque: Int?
        let shownFPS: Double
        let decodedFPS: Double
        let nv12DecodedFPS: Double
        let videoMbps: Double
        let meanDecodeMs: Double
        let maximumDecodeMs: Double
        let maximumDecodedACKLocalSendMs: Double
        let maximumHeaderReadMs: Double
        let maximumBodyReadMs: Double
        let maximumDecryptMs: Double
        let videoPrefetchEnabled: Int
        let tcpAckStretchingDisabled: Int
        let interactiveVideoRequested: Int
        let directLANTrial: Int
        let transportKind: Int
        let meanPresentationMs: Double
        let maximumPresentationMs: Double
        let presentationGaps: UInt64
        let mtkDrawCallsPerSecond: Double
        let metalDisplayLinkDrawCallsPerSecond: Double
        let arrivalDrawCallsPerSecond: Double
        let backgroundDrawCallsPerSecond: Double
        let gpuBusySkips: UInt64
        let gpuInflightLimit: Int
        let peakGPUCommandsInFlight: Int
        let outOfOrderPresentationCallbacks: UInt64
        let identicalPresentedSkips: UInt64
        let duplicatePendingSubmissions: UInt64
        let pendingRedrawSkips: UInt64
        let decodedCompletionFrames: UInt64
        let decodedCompletionGaps: UInt64
        let maximumDecodedCompletionGapMs: Double
        let decodedTextureGaps: UInt64
        let maximumDecodedTextureGapMs: Double
        let meanDrawableAcquisitionMs: Double
        let maximumDrawableAcquisitionMs: Double
        let meanFrameSelectionAgeMs: Double
        let meanPresentRequestToDisplayMs: Double
        let maximumPresentRequestToDisplayMs: Double
        let metalDirectMainArrival: Int
        let metalGPUTimingSamples: UInt64
        let meanPresentRequestToGPUStartMs: Double
        let meanGPUExecutionMs: Double
        let meanGPUEndToDisplayMs: Double
        let metalRefreshTargets: VideoRenderer.RefreshTargetSample?
        let metalLateLatch: Int
        let metalDeadlineFill: Int
        let metalDeadlineFillSubmissions: UInt64
        let thermalState: Int
        let lowPowerMode: Int
        let pixelFormat: OSType?
        let chromaLocation: Int?
        let chromaLocationSource: Int?
        let colorPrimaries: Int32?
        let transferFunction: Int32?
        let matrix: Int32?
        let formatColorPrimaries: Int32?
        let formatTransferFunction: Int32?
        let formatMatrix: Int32?
    }

    static let shared = ViewerPerformanceReport()

    private let enabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
    private let logger = Logger(subsystem: "com.eightremote.viewer", category: "performance-report")
    private let queue = DispatchQueue(label: "8Remote.viewer.performance-report", qos: .utility)
    private let lock = NSLock()
    private var session: (generation: UUID, start: TimeInterval, directLANTrial: Bool, transportKind: Int, videoPrefetchEnabled: Bool, decodeGapTrace: ViewerDecodeGapTrace)?
    private var decodeGapReport: ViewerDecodeGapTrace.Report?
    private var samples: [Sample] = []
    private var connectionProgress = ViewerConnectionProgress()
    private var managedConnectionProgress: ViewerManagedConnectionProgress?
    private var writing = false
    private var dirty = false

    private init() {
        if enabled {
            lock.withLock { scheduleWriteLocked() }
        } else {
            queue.async { self.removePreviousReport() }
        }
    }

    func beginSession(_ generation: UUID, at time: TimeInterval, directLANTrial: Bool, transportKind: Int,
                      videoPrefetchEnabled: Bool, decodeGapTrace: ViewerDecodeGapTrace) {
        guard enabled else { return }
        lock.withLock {
            session = (generation, time, directLANTrial, transportKind, videoPrefetchEnabled, decodeGapTrace)
            decodeGapReport = decodeGapTrace.snapshot(at: time)
            samples.removeAll(keepingCapacity: true)
            scheduleWriteLocked()
        }
    }

    func endSession(_ generation: UUID) {
        guard enabled else { return }
        lock.withLock {
            if let session, session.generation == generation {
                session.decodeGapTrace.close()
                self.session = nil
            }
        }
    }

    func append(generation: UUID, time: TimeInterval, statistics: VideoRenderer.Statistics,
                previous: VideoRenderer.Statistics, rates: VideoRenderer.Rates, screenHz: Int?, renderConfiguration: ViewerRenderConfiguration?) {
        guard enabled else { return }
        lock.withLock {
            guard let session, session.generation == generation else { return }
            decodeGapReport = session.decodeGapTrace.snapshot(at: time)
            if samples.count == 60 { samples.removeFirst() }
            samples.append(Sample(
                elapsedSeconds: time - session.start, sessionStartUptime: session.start,
                width: statistics.width, height: statistics.height,
                screenHz: screenHz,
                presentsWithTransaction: renderConfiguration?.presentsWithTransaction,
                framebufferOnly: renderConfiguration?.framebufferOnly,
                maximumDrawableCount: renderConfiguration?.maximumDrawableCount,
                viewOpaque: renderConfiguration?.viewOpaque,
                layerOpaque: renderConfiguration?.layerOpaque,
                shownFPS: rates.displayedFPS, decodedFPS: rates.decodedFPS,
                nv12DecodedFPS: rates.nv12DecodedFPS, videoMbps: rates.videoMbps, meanDecodeMs: rates.meanDecodeMs,
                maximumDecodeMs: Double(statistics.timingMaxima.decodeNanoseconds) / 1_000_000,
                maximumDecodedACKLocalSendMs: Double(statistics.timingMaxima.decodedACKLocalSendNanoseconds) / 1_000_000,
                maximumHeaderReadMs: Double(statistics.timingMaxima.headerReadNanoseconds) / 1_000_000,
                maximumBodyReadMs: Double(statistics.timingMaxima.bodyReadNanoseconds) / 1_000_000,
                maximumDecryptMs: Double(statistics.timingMaxima.decryptNanoseconds) / 1_000_000,
                videoPrefetchEnabled: session.videoPrefetchEnabled ? 1 : 0,
                tcpAckStretchingDisabled: SecureChannel.tcpAckStretchingDisabled ? 1 : 0,
                interactiveVideoRequested: SecureChannel.interactiveVideoRequested ? 1 : 0,
                directLANTrial: session.directLANTrial ? 1 : 0,
                transportKind: session.transportKind,
                meanPresentationMs: rates.meanPresentationMs, maximumPresentationMs: rates.maximumPresentationMs,
                presentationGaps: rates.presentationGaps,
                mtkDrawCallsPerSecond: rates.mtkDrawCallsPerSecond,
                metalDisplayLinkDrawCallsPerSecond: rates.metalDisplayLinkDrawCallsPerSecond,
                arrivalDrawCallsPerSecond: rates.arrivalDrawCallsPerSecond,
                backgroundDrawCallsPerSecond: rates.backgroundDrawCallsPerSecond,
                gpuBusySkips: rates.gpuBusySkips, gpuInflightLimit: statistics.gpuInflightLimit,
                peakGPUCommandsInFlight: statistics.peakGPUCommandsInFlight,
                outOfOrderPresentationCallbacks: rates.outOfOrderPresentationCallbacks,
                identicalPresentedSkips: rates.identicalPresentedSkips,
                duplicatePendingSubmissions: rates.duplicatePendingSubmissions, pendingRedrawSkips: rates.pendingRedrawSkips,
                decodedCompletionFrames: statistics.timedDecodeCount - previous.timedDecodeCount,
                decodedCompletionGaps: statistics.decodedCompletionGaps - previous.decodedCompletionGaps,
                maximumDecodedCompletionGapMs: Double(statistics.maximumDecodedCompletionGapNanoseconds) / 1_000_000,
                decodedTextureGaps: rates.decodedTextureGaps, maximumDecodedTextureGapMs: rates.maximumDecodedTextureGapMs,
                meanDrawableAcquisitionMs: rates.meanDrawableAcquisitionMs,
                maximumDrawableAcquisitionMs: rates.maximumDrawableAcquisitionMs,
                meanFrameSelectionAgeMs: rates.meanFrameSelectionAgeMs,
                meanPresentRequestToDisplayMs: rates.meanPresentRequestToDisplayMs,
                maximumPresentRequestToDisplayMs: rates.maximumPresentRequestToDisplayMs,
                metalDirectMainArrival: {
                    #if os(iOS)
                    return VideoRenderer.usesDirectMainArrival ? 1 : 0
                    #else
                    return 0
                    #endif
                }(),
                metalGPUTimingSamples: rates.metalGPUTimingSamples,
                meanPresentRequestToGPUStartMs: rates.meanPresentRequestToGPUStartMs,
                meanGPUExecutionMs: rates.meanGPUExecutionMs,
                meanGPUEndToDisplayMs: rates.meanGPUEndToDisplayMs,
                metalRefreshTargets: rates.refreshTargets,
                metalLateLatch: {
                    #if os(iOS)
                    return VideoRenderer.usesLateMetalLatch ? 1 : 0
                    #else
                    return 0
                    #endif
                }(),
                metalDeadlineFill: VideoRenderer.usesMetalDeadlineFill ? 1 : 0,
                metalDeadlineFillSubmissions: rates.metalDeadlineFillSubmissions,
                thermalState: ProcessInfo.processInfo.thermalState.rawValue,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0,
                pixelFormat: statistics.decoderFormat?.pixelFormat,
                chromaLocation: statistics.decoderFormat?.chromaLocation,
                chromaLocationSource: statistics.decoderFormat?.chromaLocationSource,
                colorPrimaries: statistics.decoderFormat?.colorPrimaries,
                transferFunction: statistics.decoderFormat?.transferFunction,
                matrix: statistics.decoderFormat?.matrix,
                formatColorPrimaries: statistics.decoderFormat?.formatColorPrimaries,
                formatTransferFunction: statistics.decoderFormat?.formatTransferFunction,
                formatMatrix: statistics.decoderFormat?.formatMatrix
            ))
            scheduleWriteLocked()
        }
    }

    func recordConnectionProgress(_ progress: ViewerConnectionProgress) {
        guard enabled else { return }
        lock.withLock {
            connectionProgress = progress
            scheduleWriteLocked()
        }
    }

    func recordManagedConnectionProgress(_ progress: ViewerManagedConnectionProgress) {
        guard enabled else { return }
        lock.withLock {
            managedConnectionProgress = progress
            scheduleWriteLocked()
        }
    }

    private func scheduleWriteLocked() {
        dirty = true
        guard !writing else { return }
        writing = true
        queue.async { self.writePendingReports() }
    }

    private func writePendingReports() {
        // Each write takes the latest snapshot. Slow I/O cannot accumulate jobs.
        while true {
            let pending: ([Sample], ViewerConnectionProgress, ViewerDecodeGapTrace.Report?, ViewerManagedConnectionProgress?)? = lock.withLock {
                guard dirty else {
                    writing = false
                    return nil
                }
                dirty = false
                return (samples, connectionProgress, decodeGapReport, managedConnectionProgress)
            }
            guard let (samples, progress, gapReport, managed) = pending else { return }
            do {
                let directory = try Self.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(samples).write(to: directory.appendingPathComponent("performance.json"), options: .atomic)
                try JSONEncoder().encode(progress).write(to: directory.appendingPathComponent("connection.json"), options: .atomic)
                let gapPath = directory.appendingPathComponent("decode-gaps.json")
                if let gapReport {
                    try JSONEncoder().encode(gapReport).write(to: gapPath, options: .atomic)
                } else if FileManager.default.fileExists(atPath: gapPath.path) {
                    try FileManager.default.removeItem(at: gapPath)
                }
                let managedPath = directory.appendingPathComponent("managed-connection.json")
                if let managed {
                    try JSONEncoder().encode(managed).write(to: managedPath, options: .atomic)
                } else if FileManager.default.fileExists(atPath: managedPath.path) {
                    try FileManager.default.removeItem(at: managedPath)
                }
            } catch {
                logger.error("Could not write the viewer performance report.")
            }
        }
    }

    private func removePreviousReport() {
        do {
            let directory = try Self.reportDirectory()
            for name in ["performance.json", "connection.json", "decode-gaps.json", "transport-viewer.json", "managed-connection.json"] {
                let report = directory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: report.path) {
                    try FileManager.default.removeItem(at: report)
                }
            }
        } catch {
            logger.error("Could not remove the previous viewer performance report.")
        }
    }

    fileprivate static func reportDirectory() throws -> URL {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return caches.appendingPathComponent("8Remote", isDirectory: true)
    }
}
#endif

#if DEBUG && os(iOS)
/// Opt-in physical Backspace enqueue-to-first-decoded-marker measurement.
/// No keyboard contents or per-event trace is persisted.
private final class BackspaceMeasurement: @unchecked Sendable {
    private struct Intent { let time: UInt64; let repeated: Bool }
    private struct Summary: Encodable {
        let count: Int
        let meanMs: Double
        let p50Ms: Double
        let p95Ms: Double
        let maximumMs: Double
        init(_ values: [Double]) {
            let sorted = values.sorted()
            count = sorted.count
            meanMs = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
            p50Ms = sorted.isEmpty ? 0 : sorted[(sorted.count - 1) / 2]
            p95Ms = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)]
            maximumMs = sorted.last ?? 0
        }
    }
    private struct Report: Encodable {
        let version = 1
        let endpoint = "physical-input-enqueue-to-first-decoded-optical-deletion"
        let excludes = "physical key acquisition and panel presentation; cumulative marker coverage is an upper bound when frames skip deletions"
        let runID: UInt16
        let sessionID: UUID
        let baselineObserved: Bool
        let active: Bool
        let admitted: Int
        let observed: Int
        let pending: Int
        let rejected: Int
        let firstPress: Summary
        let admittedRepeats: Summary
    }
    private static let writer = DispatchQueue(label: "com.eightremote.backspace-report")
    private let lock = NSLock()
    private let runID: UInt16
    private let sessionID: UUID
    private var active = true
    private var baseline = false
    private var intents: [Intent] = []
    private var observed = 0
    private var rejected = 0
    private var initial: [Double] = []
    private var repeats: [Double] = []

    static func make(sessionID: UUID) -> BackspaceMeasurement? {
        guard let text = ProcessInfo.processInfo.environment["EIGHTREMOTE_BACKSPACE_MEASUREMENT_RUN"],
              let run = UInt16(text), run > 0, String(run) == text else { return nil }
        return BackspaceMeasurement(runID: run, sessionID: sessionID)
    }
    private init(runID: UInt16, sessionID: UUID) {
        self.runID = runID
        self.sessionID = sessionID
        persist()
    }
    func admit(repeated: Bool, at time: UInt64) {
        lock.withLock {
            guard active, baseline, intents.count < 96,
                  time >= (intents.last?.time ?? 0) else {
                rejected = min(65535, rejected + 1)
                return
            }
            intents.append(Intent(time: time, repeated: repeated))
        }
    }
    func observe(_ pixels: CVPixelBuffer, at time: UInt64) {
        guard lock.withLock({ active && (!baseline || observed < intents.count) }) else { return }
        guard let luma = ScrollResponseTracker.sampleLuma(pixels),
              let value = ScrollResponseMarker.decode(luma: luma, runID: runID) else { return }
        let changed = lock.withLock { () -> Bool in
            guard active else { return false }
            if !baseline {
                guard value == 0, intents.isEmpty else { return false }
                baseline = true
                return true
            }
            let ordinal = Int(value) / 3
            guard value % 3 == 0, ordinal >= observed, ordinal <= intents.count else {
                active = false
                rejected = min(65535, rejected + 1)
                return true
            }
            guard ordinal > observed else { return false }
            guard intents[observed..<ordinal].allSatisfy({ $0.time <= time }) else { return false }
            for intent in intents[observed..<ordinal] {
                let ms = Double(time - intent.time) / 1_000_000
                if intent.repeated { repeats.append(ms) } else { initial.append(ms) }
            }
            observed = ordinal
            return true
        }
        if changed { persist() }
    }
    func finish() {
        let wasActive = lock.withLock {
            guard active else { return false }
            active = false
            return true
        }
        if wasActive { persist() }
    }
    private func persist() {
        let report = lock.withLock {
            Report(runID: runID, sessionID: sessionID, baselineObserved: baseline,
                   active: active, admitted: intents.count, observed: observed,
                   pending: intents.count - observed, rejected: rejected,
                   firstPress: Summary(initial), admittedRepeats: Summary(repeats))
        }
        Self.writer.async {
            do {
                let directory = try ViewerPerformanceReport.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("backspace-measurement.json"), options: .atomic)
            } catch { /* Missing evidence cannot count as a successful measurement. */ }
        }
    }
}
private final class TypingMeasurement: @unchecked Sendable {
    private struct Intent { let time: UInt64; let repeated: Bool }
    private struct Enqueue: Encodable { let ordinal: Int; let enqueueNs: UInt64 }
    private struct Edge: Encodable { let ordinal: Int; let enqueueNs: UInt64; let observedNs: UInt64; let coveringOrdinal: Int; let packetTimestampUs: UInt64 }
    private struct DisplayEdge: Encodable { let ordinal: Int; let enqueueNs: UInt64; let observedNs: UInt64; let coveringOrdinal: Int }
    private struct Observation: Encodable { let ordinal: Int; let observedNs: UInt64; let packetTimestampUs: UInt64 }
    private struct Summary: Encodable {
        let count: Int
        let meanMs: Double
        let p50Ms: Double
        let p95Ms: Double
        let p99Ms: Double
        let maximumMs: Double
        init(_ values: [Double]) {
            let sorted = values.sorted()
            count = sorted.count
            meanMs = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
            p50Ms = sorted.isEmpty ? 0 : sorted[(sorted.count - 1) / 2]
            p95Ms = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)]
            p99Ms = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.99)) - 1)]
            maximumMs = sorted.last ?? 0
        }
    }
    private struct TCPRecoveryPause: Encodable {
        let ordinal: Int
        let startNs: UInt64
        var endNs: UInt64?
        let kind = "receiver-hold"
        var complete: Bool { endNs != nil }
        enum CodingKeys: String, CodingKey { case ordinal, startNs, endNs, kind, complete }
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(ordinal, forKey: .ordinal)
            try values.encode(startNs, forKey: .startNs)
            try values.encodeIfPresent(endNs, forKey: .endNs)
            try values.encode(kind, forKey: .kind)
            try values.encode(complete, forKey: .complete)
        }
    }
    private struct Report: Encodable {
        let version = 1
        let tcpRecoveryTrial: Bool
        let tcpRecoveryNatural: Bool
        let typingPeriodMs: Int
        let tcpRecoveryPauses: [TCPRecoveryPause]
        let endpoint = "automated-key-enqueue-to-first-decoded-optical-text-change"
        let excludes = "excludes physical acquisition and panel presentation; cumulative decoded marker coverage"
        let runID: UInt16
        let sessionID: UUID
        let baselineObserved: Bool
        let active: Bool
        let hostAuthorized: Bool
        let admittedKeyUpCount: Int
        let expectedKeyPairs = 96
        let admitted: Int
        let observed: Int
        let pending: Int
        let rejected: Int
        let enqueues: [Enqueue]
        let edges: [Edge]
        let observations: [Observation]
        let sampledFrames: Int
        let undecodableMarkers: Int
        let distinctMarkerCount: Int
        let displayEndpoint = "automated-key-enqueue-to-first-observed-AV-displayed-buffer"
        let displayLimits = "distinct displayed-buffer polls may miss intermediate images; excludes hardware acquisition and panel scanout; missing or obscured marker coverage is unknown"
        let displayBaselineObserved: Bool
        let displayCoverageComplete: Bool
        let displayed: Int
        let displayPending: Int
        let displayUnknownObservations: Int
        let displayInvalidObservations: Int
        let displayEdges: [DisplayEdge]
        let displayedBuffer: Summary
        let firstPress: Summary
        let admittedRepeats: Summary
    }
    private static let writer = DispatchQueue(label: "com.eightremote.typing-report")
    private let lock = NSLock()
    private let runID: UInt16
    private let sessionID: UUID
    private var authorized = false
    private let tcpRecoveryTrial: Bool
    private let tcpRecoveryNatural: Bool
    var typingRestNanoseconds: UInt64 { tcpRecoveryNatural ? 285_000_000 : 65_000_000 }
    private var pendingTCPRecoveryOrdinal: Int?
    private var tcpRecoveryPauses: [TCPRecoveryPause] = []
    private var ups = 0
    // Keep ambient input out for the entire authorized diagnostic session,
    // including readiness and final display collection; releaseAll stays exempt.
    var isolatesDiagnosticInput: Bool { lock.withLock { authorized && (tcpRecoveryTrial || tcpRecoveryNatural) } }
    var ready: Bool { lock.withLock { active && baseline && authorized } }
    var complete: Bool { lock.withLock { observed == 96 && ups == 96 && displayObserved == 96 } }
    func admitUp() { lock.withLock { ups += 1 } }
    func authorize(_ data: Data) -> Bool {
        guard data == Data("8RTYPE1:\(runID)".utf8) else { return false }
        lock.withLock { authorized = true }
        persist()
        return true
    }
    private var active = true
    private var baseline = false
    private var intents: [Intent] = []
    private var observed = 0
    private var rejected = 0
    private var edges: [Edge] = []
    private var observations: [Observation] = []
    private var sampledFrames = 0
    private var undecodableMarkers = 0
    private var initial: [Double] = []
    private var repeats: [Double] = []
    private var displayBaseline = false
    private var displayObserved = 0
    private var displayUnknown = 0
    private var displayInvalid = 0
    private var displayEdges: [DisplayEdge] = []
    private var displayLatencies: [Double] = []

    static func make(sessionID: UUID, tcpRecoveryEligible: Bool) -> TypingMeasurement? {
        guard let text = ProcessInfo.processInfo.environment["EIGHTREMOTE_TYPING_BENCHMARK_RUN"],
              let run = UInt16(text), run > 0, String(run) == text else { return nil }
        let environment = ProcessInfo.processInfo.environment
        let natural = tcpRecoveryEligible && environment["EIGHTREMOTE_TCP_RECOVERY_NATURAL"] == "1"
        return TypingMeasurement(runID: run, sessionID: sessionID,
            tcpRecoveryTrial: tcpRecoveryEligible && !natural && environment["EIGHTREMOTE_TCP_RECOVERY_TRIAL"] == "1",
            tcpRecoveryNatural: natural)
    }
    private init(runID: UInt16, sessionID: UUID, tcpRecoveryTrial: Bool, tcpRecoveryNatural: Bool) {
        self.runID = runID
        self.sessionID = sessionID
        self.tcpRecoveryTrial = tcpRecoveryTrial
        self.tcpRecoveryNatural = tcpRecoveryNatural
        persist()
    }
    func admit(repeated: Bool, at time: UInt64) {
        lock.withLock {
            guard active, baseline, intents.count < 96,
                  time >= (intents.last?.time ?? 0) else {
                rejected = min(65535, rejected + 1)
                return
            }
            intents.append(Intent(time: time, repeated: repeated))
            if tcpRecoveryTrial && authorized && [16, 32, 48, 64, 80].contains(intents.count) {
                pendingTCPRecoveryOrdinal = intents.count
            }
        }
    }
    func beginTCPRecoveryPause() -> Int? {
        let ordinal: Int? = lock.withLock {
            guard tcpRecoveryTrial, active, baseline, authorized,
                  let ordinal = pendingTCPRecoveryOrdinal else { return nil }
            pendingTCPRecoveryOrdinal = nil
            tcpRecoveryPauses.append(TCPRecoveryPause(ordinal: ordinal,
                startNs: DispatchTime.now().uptimeNanoseconds, endNs: nil))
            return ordinal
        }
        if ordinal != nil { persist() }
        return ordinal
    }
    func endTCPRecoveryPause(ordinal: Int) {
        lock.withLock {
            guard let index = tcpRecoveryPauses.firstIndex(where: { $0.ordinal == ordinal && $0.endNs == nil }) else { return }
            tcpRecoveryPauses[index].endNs = DispatchTime.now().uptimeNanoseconds
        }
        persist()
    }
    func observe(_ pixels: CVPixelBuffer, at time: UInt64, packetTimestampUs: UInt64) {
        guard lock.withLock({ active && (!baseline || observed < intents.count) }) else { return }
        lock.withLock { sampledFrames += 1 }
        guard let luma = ScrollResponseTracker.sampleLuma(pixels),
              let value = ScrollResponseMarker.decode(luma: luma, runID: runID) else {
            lock.withLock { undecodableMarkers += 1 }
            return
        }
        let changed = lock.withLock { () -> Bool in
            guard active else { return false }
            if !baseline {
                guard value == 0, intents.isEmpty else { return false }
                baseline = true
                observations.append(Observation(ordinal: 0, observedNs: time, packetTimestampUs: packetTimestampUs))
                return true
            }
            let ordinal = Int(value) / 3
            guard value % 3 == 0, ordinal >= observed, ordinal <= intents.count else {
                active = false
                rejected = min(65535, rejected + 1)
                return true
            }
            guard ordinal > observed else { return false }
            guard intents[observed..<ordinal].allSatisfy({ $0.time <= time }) else { return false }
            for index in observed..<ordinal {
                let intent = intents[index]
                edges.append(Edge(ordinal: index + 1, enqueueNs: intent.time, observedNs: time, coveringOrdinal: ordinal, packetTimestampUs: packetTimestampUs))
                let ms = Double(time - intent.time) / 1_000_000
                if intent.repeated { repeats.append(ms) } else { initial.append(ms) }
            }
            observations.append(Observation(ordinal: ordinal, observedNs: time, packetTimestampUs: packetTimestampUs))
            observed = ordinal
            return true
        }
        if changed { persist() }
    }
    /// Called on the main thread only for a distinct AV displayed IOSurface in
    /// this session. Poll time and input enqueue time share the iPad clock.
    func observeDisplay(_ pixels: CVPixelBuffer, at time: UInt64) {
        guard lock.withLock({ active && displayObserved < 96 }) else { return }
        guard let luma = ScrollResponseTracker.sampleLuma(pixels),
              let value = ScrollResponseMarker.decode(luma: luma, runID: runID) else {
            lock.withLock { displayUnknown += 1 }
            return
        }
        let changed = lock.withLock { () -> Bool in
            guard active else { return false }
            if !displayBaseline {
                guard value == 0, intents.isEmpty else { displayUnknown += 1; return false }
                displayBaseline = true
                return true
            }
            let ordinal = Int(value) / 3
            guard value % 3 == 0, ordinal >= displayObserved, ordinal <= intents.count,
                  intents[displayObserved..<ordinal].allSatisfy({ $0.time <= time }) else {
                displayInvalid += 1
                return false
            }
            guard ordinal > displayObserved else { return false }
            for index in displayObserved..<ordinal {
                let enqueue = intents[index].time
                displayEdges.append(DisplayEdge(ordinal: index + 1, enqueueNs: enqueue,
                                                observedNs: time, coveringOrdinal: ordinal))
                displayLatencies.append(Double(time - enqueue) / 1_000_000)
            }
            displayObserved = ordinal
            return true
        }
        if changed { persist() }
    }

    func finish() {
        let wasActive = lock.withLock {
            guard active else { return false }
            active = false
            return true
        }
        if wasActive { persist() }
    }
    private func persist() {
        let report = lock.withLock {
            Report(tcpRecoveryTrial: tcpRecoveryTrial, tcpRecoveryNatural: tcpRecoveryNatural,
                   typingPeriodMs: tcpRecoveryNatural ? 320 : 100, tcpRecoveryPauses: tcpRecoveryPauses,
                   runID: runID, sessionID: sessionID, baselineObserved: baseline,
                   active: active, hostAuthorized: authorized, admittedKeyUpCount: ups, admitted: intents.count, observed: observed,
                   pending: intents.count - observed, rejected: rejected,
                   enqueues: intents.enumerated().map { Enqueue(ordinal: $0.offset + 1, enqueueNs: $0.element.time) },
                   edges: edges, observations: observations, sampledFrames: sampledFrames,
                   undecodableMarkers: undecodableMarkers, distinctMarkerCount: observations.count,
                   displayBaselineObserved: displayBaseline,
                   displayCoverageComplete: displayBaseline && displayObserved == 96 && displayInvalid == 0,
                   displayed: displayObserved, displayPending: intents.count - displayObserved,
                   displayUnknownObservations: displayUnknown, displayInvalidObservations: displayInvalid,
                   displayEdges: displayEdges, displayedBuffer: Summary(displayLatencies),
                   firstPress: Summary(initial), admittedRepeats: Summary(repeats))
        }
        Self.writer.async {
            do {
                let directory = try ViewerPerformanceReport.reportDirectory()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("typing-benchmark.json"), options: .atomic)
            } catch { /* Missing evidence cannot count as a successful measurement. */ }
        }
    }
}
#endif

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(_ value: Bool) { storage = value }
    var value: Bool {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class AudioPlayerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var player: ViewerAudioPlayer?
    private var muted = false

    func setPlayer(_ player: ViewerAudioPlayer?) {
        lock.lock()
        self.player = player
        let isMuted = muted
        lock.unlock()
        player?.setMuted(isMuted)
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        self.muted = muted
        let current = player
        lock.unlock()
        current?.setMuted(muted)
    }

    func enqueue(_ pcm: Data) {
        lock.lock()
        let isMuted = muted
        let current = player
        lock.unlock()
        guard !isMuted else { return }
        current?.enqueue(pcm)
    }
}

private final class UDPMediaReceiverBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var receiver: UDPMediaReceiver?

    func setReceiver(_ receiver: UDPMediaReceiver?) {
        lock.lock()
        self.receiver = receiver
        lock.unlock()
    }

    func sendAck(_ timestampUs: UInt64) {
        lock.lock()
        let current = receiver
        lock.unlock()
        current?.sendAck(timestampUs)
    }

    func sendNACK(frameID: UInt64, missing: [UInt16]) {
        lock.lock()
        let current = receiver
        lock.unlock()
        current?.sendNACK(frameID: frameID, missing: missing)
    }

    func sendRPI(lastCleanTsUs: UInt64, lostFrameID: UInt64) {
        lock.lock()
        let current = receiver
        lock.unlock()
        current?.sendRPI(lastCleanTsUs: lastCleanTsUs, lostFrameID: lostFrameID)
    }

    func sendVSync(arrivalToVsyncUs: UInt32, periodUs: UInt32) {
        lock.lock()
        let current = receiver
        lock.unlock()
        current?.sendVSync(arrivalToVsyncUs: arrivalToVsyncUs, periodUs: periodUs)
    }
}

private struct HybridUDPDecodeState {
    var reassembler = UDPMediaCodec.Reassembler()
    var v2Caps: UInt16 = 0
    var lastTCPKeyframeTs: UInt64 = 0
    var activeGopID: UInt32?
    var retiredGopID: UInt32 = 0
    var expectedPIndex: UInt32 = 1
    var awaitingKeyframe = false
    var awaitingRPI = false
    var rpiDisabledForSession = false
    var rpiRecoveryWindowFrames = 0
    var needsDecoderReset = false
    var lastKeyframeReqNs: UInt64 = 0
    var lastRPISentNs: UInt64 = 0
    var lastVsyncHintNs: UInt64 = 0
    var keyframeRequests = UDPKeyframeRequests()
    /// When the first sign of a picture not yet shown came.
    var dueSinceNs: UInt64 = 0
    var consecutiveTCPDecodeErrors = 0
    var pendingOrderedPackets: [UInt32: (packet: VideoPacket, byteCount: Int)] = [:]
    var pendingFutureGops: [UInt32: [UInt32: (packet: VideoPacket, byteCount: Int)]] = [:]
    var decodedUDPFrames = 0
    var downgradedToTCP = false
    var tcpKeyframeOrdinal: UInt32 = 0
    var lastDecodedTs: UInt64 = 0
    var hasReceivedUDP = false
    var keyframeRetryWork: DispatchWorkItem?
    var reorderTimerWork: DispatchWorkItem?
    var partialExpiryWork: DispatchWorkItem?
    var rpiFallbackWork: DispatchWorkItem?
    var nackTimers: [UInt64: DispatchWorkItem] = [:]
    var tailNackTimers: [UInt64: DispatchWorkItem] = [:]

    mutating func pictureDue() -> UInt64 {
        defer { dueSinceNs = 0 }
        return dueSinceNs
    }
}

/// Decides when UDP is given up because no keyframe comes. Every request is followed by a ping on the same ordered
/// connection, and only its pong proves that the Host has the request. While the radio is away no pong comes:
/// nothing is counted against UDP, and no second request is queued behind the first.
private struct UDPKeyframeRequests {
    enum Step { case send, wait, giveUp }
    static let ping = Data("8RKF".utf8)
    private var unanswered = 0
    private var onTheWay = false

    mutating func next() -> Step {
        if onTheWay { return .wait }
        if unanswered == 7 { return .giveUp }
        unanswered += 1
        onTheWay = true
        return .send
    }

    mutating func hostHasIt() { onTheWay = false }
    mutating func pictureDecoded() { unanswered = 0 }
}

private final class ViewerAudioPlayer {
    private let lock = NSLock()
    private var queue: AudioQueueRef?
    private var freeBuffers: [AudioQueueBufferRef] = []
    private var pendingPCM: [Data] = []
    private var muted = false
    private var running = false
    private let format: AudioStreamBasicDescription
    private let maxQueuedChunks = 4

    init(sampleRate: Double = 48_000, channels: UInt32 = 2, bitsPerSample: UInt32 = 16) {
        let bytesPerFrame = channels * (bitsPerSample / 8)
        format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: bitsPerSample,
            mReserved: 0
        )
    }

    deinit {
        stop()
    }

    func start() -> Bool {
        lock.lock()
        guard !running else { lock.unlock(); return true }
        lock.unlock()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setActive(true)
        #endif
        var aq: AudioQueueRef?
        var fmt = format
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioQueueNewOutput(&fmt, { userData, _, buffer in
            guard let userData else { return }
            let player = Unmanaged<ViewerAudioPlayer>.fromOpaque(userData).takeUnretainedValue()
            player.handleBufferDone(buffer)
        }, selfPtr, nil, nil, 0, &aq)
        guard status == noErr, let aq else { return false }

        var allocated: [AudioQueueBufferRef] = []
        for _ in 0..<4 {
            var buf: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(aq, 8192, &buf) == noErr, let buf {
                allocated.append(buf)
            }
        }
        guard !allocated.isEmpty else {
            AudioQueueDispose(aq, true)
            return false
        }
        lock.lock()
        queue = aq
        freeBuffers = allocated
        pendingPCM.removeAll()
        running = true
        lock.unlock()
        return AudioQueueStart(aq, nil) == noErr
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        self.muted = muted
        if muted { pendingPCM.removeAll() }
        let aq = queue
        lock.unlock()
        if let aq {
            AudioQueueSetParameter(aq, kAudioQueueParam_Volume, muted ? 0 : 1)
        }
    }

    func enqueue(_ pcm: Data) {
        guard !pcm.isEmpty, pcm.count <= 8192 else { return }
        lock.lock()
        guard running, !muted, let aq = queue else { lock.unlock(); return }
        if let buffer = freeBuffers.popLast() {
            lock.unlock()
            submit(pcm, to: aq, buffer: buffer)
        } else {
            if pendingPCM.count >= maxQueuedChunks {
                pendingPCM.removeFirst()
            }
            pendingPCM.append(pcm)
            lock.unlock()
        }
    }

    private func handleBufferDone(_ buffer: AudioQueueBufferRef) {
        lock.lock()
        guard running, let aq = queue else {
            freeBuffers.append(buffer)
            lock.unlock()
            return
        }
        if !muted, !pendingPCM.isEmpty {
            let next = pendingPCM.removeFirst()
            lock.unlock()
            submit(next, to: aq, buffer: buffer)
        } else {
            freeBuffers.append(buffer)
            lock.unlock()
        }
    }

    private func submit(_ pcm: Data, to aq: AudioQueueRef, buffer: AudioQueueBufferRef) {
        let count = min(pcm.count, Int(buffer.pointee.mAudioDataBytesCapacity))
        pcm.copyBytes(to: buffer.pointee.mAudioData.assumingMemoryBound(to: UInt8.self), count: count)
        buffer.pointee.mAudioDataByteSize = UInt32(count)
        let status = AudioQueueEnqueueBuffer(aq, buffer, 0, nil)
        if status != noErr {
            lock.lock()
            freeBuffers.append(buffer)
            lock.unlock()
        }
    }

    func stop() {
        lock.lock()
        guard running || queue != nil else { lock.unlock(); return }
        running = false
        let aq = queue
        queue = nil
        pendingPCM.removeAll()
        freeBuffers.removeAll()
        lock.unlock()
        if let aq {
            AudioQueueStop(aq, true)
            AudioQueueDispose(aq, true)
        }
    }
}

private final class UDPMediaReceiver {
    private let receiveQueue = DispatchQueue(label: "8Remote.viewer.udp.recv", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "8Remote.viewer.udp.send", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "8Remote.viewer.audio", qos: .userInitiated)
    private let connection: NWConnection
    private let sessionID: Data
    private var sealer: UDPMediaCodec.Sealer
    private var opener: UDPMediaCodec.Opener
    private let onFragment: (UDPMediaCodec.Fragment) -> Void
    private let onRTT: ((Double) -> Void)?
    private let onAudio: ((Data) -> Void)?
    private var pingTimer: DispatchSourceTimer?
    private var awakeTimer: DispatchSourceTimer?
    private var lastAck: UInt64 = 0
    private let stoppedBox = AtomicBoolBox(false)

    init(host: String, port: UInt16, secret: Data, sessionID: Data,
         prohibitOtherInterfaces: Bool = false,
         onFragment: @escaping (UDPMediaCodec.Fragment) -> Void,
         onRTT: ((Double) -> Void)? = nil,
         onAudio: ((Data) -> Void)? = nil) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RemoteError.invalid("Invalid UDP port.")
        }
        self.sessionID = sessionID
        self.onFragment = onFragment
        self.onRTT = onRTT
        self.onAudio = onAudio
        sealer = try UDPMediaCodec.Sealer(secret: secret, sessionID: sessionID, direction: .viewerToHost)
        opener = try UDPMediaCodec.Opener(secret: secret, sessionID: sessionID, direction: .hostToViewer, permitsParity: true)
        let params = NWParameters.udp
        if prohibitOtherInterfaces {
            params.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
    }

    func start() {
        receiveQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.stoppedBox.value else { return }
                if case .ready = state {
                    self.receiveLoop()
                    self.sendQueue.async { [weak self] in
                        guard let self, !self.stoppedBox.value else { return }
                        self.sendProbes(remaining: 5)
                        self.startPingLoop()
                        self.keepRadioAwake()
                    }
                }
            }
            self.connection.start(queue: self.receiveQueue)
        }
    }

    private func sendProbes(remaining: Int) {
        guard !stoppedBox.value, remaining > 0 else { return }
        if let datagrams = try? sealer.seal(frameID: UDPMediaCodec.probeFrameID, payload: sessionID, addParity: false),
           let probe = datagrams.first {
            connection.send(content: probe, completion: .contentProcessed { _ in })
        }
        if remaining > 1 {
            sendQueue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                self?.sendProbes(remaining: remaining - 1)
            }
        }
    }

    private func startPingLoop() {
        guard pingTimer == nil, onRTT != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now() + .milliseconds(400), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.sendPing()
        }
        pingTimer = timer
        timer.resume()
    }

    private func sendPing(_ nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard !stoppedBox.value else { return }
        var payload = Data(count: 8)
        for i in 0..<8 {
            payload[i] = UInt8((nowNs >> UInt64((7 - i) * 8)) & 0xff)
        }
        if let datagrams = try? sealer.seal(frameID: UDPMediaCodec.pingFrameID, payload: payload, addParity: false),
           let ping = datagrams.first {
            connection.send(content: ping, completion: .contentProcessed { _ in })
        }
    }

    private func receiveLoop() {
        guard !stoppedBox.value else { return }
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.stoppedBox.value else { return }
            if error == nil && !self.stoppedBox.value {
                self.receiveLoop()
            }
            if let data, !data.isEmpty, let fragment = try? self.opener.open(data) {
                if fragment.frameID == UDPMediaCodec.pingFrameID {
                    if fragment.count == 1 && fragment.payload.count == 8 {
                        var sentNs: UInt64 = 0
                        for byte in fragment.payload {
                            sentNs = (sentNs << 8) | UInt64(byte)
                        }
                        let nowNs = DispatchTime.now().uptimeNanoseconds
                        if nowNs >= sentNs {
                            let rttMs = Double(nowNs - sentNs) / 1_000_000.0
                            if rttMs < 10_000 {
                                self.onRTT?(rttMs)
                            }
                        }
                    }
                } else if fragment.frameID == UDPMediaCodec.audioFrameID {
                    if fragment.count == 1 {
                        let payload = fragment.payload
                        self.audioQueue.async { [weak self] in
                            self?.onAudio?(payload)
                        }
                    }
                } else {
                    self.onFragment(fragment)
                }
            }
        }
    }

    func sendInput(_ payload: Data) {
        guard !payload.isEmpty, payload.count <= UDPMediaCodec.payloadBytes else { return }
        sendQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            if let datagrams = try? self.sealer.seal(frameID: UDPMediaCodec.inputFrameID, payload: payload, addParity: false),
               let wire = datagrams.first {
                self.connection.send(content: wire, completion: .contentProcessed { _ in })
            }
        }
    }

    func sendGamepad(_ payload: Data) {
        guard !payload.isEmpty, payload.count <= UDPMediaCodec.payloadBytes else { return }
        sendQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            if let datagrams = try? self.sealer.seal(frameID: UDPMediaCodec.gamepadFrameID, payload: payload, addParity: false),
               let wire = datagrams.first {
                self.connection.send(content: wire, completion: .contentProcessed { _ in })
            }
        }
    }

    func sendAck(_ timestampUs: UInt64) {
        guard timestampUs > 0 else { return }
        sendQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            self.lastAck = timestampUs
            self.awakeTimer?.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(80), leeway: .milliseconds(10))
            self.sendLastAck()
        }
    }

    private func sendLastAck() {
        guard !stoppedBox.value, lastAck > 0 else { return }
        var payload = Data(count: 8)
        for i in 0..<8 {
            payload[i] = UInt8((lastAck >> UInt64((7 - i) * 8)) & 0xff)
        }
        if let datagrams = try? sealer.seal(frameID: UDPMediaCodec.ackFrameID, payload: payload, addParity: false),
           let wire = datagrams.first {
            connection.send(content: wire, completion: .contentProcessed { _ in })
        }
    }

    /// A Wi-Fi radio dozes 0.2 s after its last packet, and the next picture then waits for it up to 0.1 s. While
    /// the screen stands still a ping, which the Host answers, keeps the radio awake; 0 is no time, so the answer is
    /// not taken for a round trip. The last acknowledgement goes with it: the first one may have been lost, and it
    /// tells the Host that this device is there.
    private func keepRadioAwake() {
        guard awakeTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(80), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.sendLastAck()
            self?.sendPing(0)
        }
        awakeTimer = timer
        timer.resume()
    }

    func sendNACK(frameID: UInt64, missing: [UInt16]) {
        guard frameID > 0, !missing.isEmpty else { return }
        guard let payload = try? UDPMediaCodec.encodeNACK(frameID: frameID, missingIndices: missing) else { return }
        sendQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            if let datagrams = try? self.sealer.seal(frameID: UDPMediaCodec.nackFrameID, payload: payload, addParity: false),
               let wire = datagrams.first {
                self.connection.send(content: wire, completion: .contentProcessed { _ in })
            }
        }
    }

    func sendRPI(lastCleanTsUs: UInt64, lostFrameID: UInt64) {
        guard lastCleanTsUs > 0, lostFrameID > 0 else { return }
        guard let payload = try? UDPMediaCodec.encodeRPI(lastCleanTsUs: lastCleanTsUs, lostFrameID: lostFrameID) else { return }
        sendQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            if let datagrams = try? self.sealer.seal(frameID: UDPMediaCodec.rpiFrameID, payload: payload, addParity: false),
               let wire = datagrams.first {
                self.connection.send(content: wire, completion: .contentProcessed { _ in })
            }
        }
    }

    func sendVSync(arrivalToVsyncUs: UInt32, periodUs: UInt32) {
        guard let payload = try? UDPMediaCodec.encodeVSync(arrivalToVsyncUs: arrivalToVsyncUs, periodUs: periodUs) else { return }
        sendQueue.async { [weak self] in
            guard let self, !self.stoppedBox.value else { return }
            if let datagrams = try? self.sealer.seal(frameID: UDPMediaCodec.vsyncFrameID, payload: payload, addParity: false),
               let wire = datagrams.first {
                self.connection.send(content: wire, completion: .contentProcessed { _ in })
            }
        }
    }

    func stop() {
        stoppedBox.value = true
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.awakeTimer?.cancel()
            self.awakeTimer = nil
        }
        receiveQueue.async { [weak self] in
            self?.connection.cancel()
        }
    }
}

private final class ViewerGamepadBridge {
    private let send: (GamepadControl) -> Void
    private let onCountChanged: (Int) -> Void
    private var slots: [ObjectIdentifier: UInt8] = [:]
    private var observers: [NSObjectProtocol] = []
    private var lastSentAt: [UInt8: TimeInterval] = [:]
    private var active = false

    init(send: @escaping (GamepadControl) -> Void, onCountChanged: @escaping (Int) -> Void) {
        self.send = send
        self.onCountChanged = onCountChanged
    }

    func start() {
        guard !active else { return }
        active = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.syncControllers()
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.syncControllers()
        })
        syncControllers()
    }

    private func syncControllers() {
        guard active else { return }
        let controllers = GCController.controllers().filter { $0.extendedGamepad != nil }
        let aliveIDs = Set(controllers.map { ObjectIdentifier($0) })
        for (id, slot) in slots where !aliveIDs.contains(id) {
            slots.removeValue(forKey: id)
            send(.state(slot: slot, buttons: 0, leftTrigger: 0, rightTrigger: 0, lx: 0, ly: 0, rx: 0, ry: 0))
        }
        for controller in controllers {
            let id = ObjectIdentifier(controller)
            if slots[id] == nil {
                guard let free = (0..<UInt8(4)).first(where: { !slots.values.contains($0) }) else { continue }
                slots[id] = free
            }
            guard let slot = slots[id], let pad = controller.extendedGamepad else { continue }
            pad.valueChangedHandler = { [weak self] gamepad, _ in
                self?.emitState(slot: slot, pad: gamepad)
            }
        }
        onCountChanged(slots.count)
    }

    private func emitState(slot: UInt8, pad: GCExtendedGamepad) {
        guard active else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastSentAt[slot], now - last < 0.008 {
            return
        }
        lastSentAt[slot] = now
        var buttons: UInt16 = 0
        if pad.dpad.up.isPressed { buttons |= 0x0001 }
        if pad.dpad.down.isPressed { buttons |= 0x0002 }
        if pad.dpad.left.isPressed { buttons |= 0x0004 }
        if pad.dpad.right.isPressed { buttons |= 0x0008 }
        if pad.buttonMenu.isPressed { buttons |= 0x0010 }
        if pad.buttonOptions?.isPressed == true { buttons |= 0x0020 }
        if pad.leftThumbstickButton?.isPressed == true { buttons |= 0x0040 }
        if pad.rightThumbstickButton?.isPressed == true { buttons |= 0x0080 }
        if pad.leftShoulder.isPressed { buttons |= 0x0100 }
        if pad.rightShoulder.isPressed { buttons |= 0x0200 }
        if pad.buttonA.isPressed { buttons |= 0x1000 }
        if pad.buttonB.isPressed { buttons |= 0x2000 }
        if pad.buttonX.isPressed { buttons |= 0x4000 }
        if pad.buttonY.isPressed { buttons |= 0x8000 }

        func trig(_ v: Float) -> UInt8 { UInt8((max(0, min(1, v)) * 255).rounded()) }
        func axis(_ v: Float) -> Int16 { Int16(max(-32768, min(32767, Int((v * 32767).rounded())))) }

        send(.state(
            slot: slot,
            buttons: buttons,
            leftTrigger: trig(pad.leftTrigger.value),
            rightTrigger: trig(pad.rightTrigger.value),
            lx: axis(pad.leftThumbstick.xAxis.value),
            ly: axis(pad.leftThumbstick.yAxis.value),
            rx: axis(pad.rightThumbstick.xAxis.value),
            ry: axis(pad.rightThumbstick.yAxis.value)
        ))
    }

    func releaseAll() {
        guard active else { return }
        send(.releaseAll)
    }

    func stop() {
        guard active else { return }
        active = false
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
        for controller in GCController.controllers() {
            controller.extendedGamepad?.valueChangedHandler = nil
        }
        slots.removeAll()
        lastSentAt.removeAll()
    }
}

private struct PipelineCounters {
    var idr = 0
    var kfReq = 0
    var fec = 0
    var rtxRec = 0
    var nack = 0
    var rpiReq = 0
    var rpiRec = 0
    var drop = 0
    var exp = 0
    var reo = 0
    var unr = 0
    var ooo = 0
    var decDrop = 0

    func delta(since previous: Self) -> Self {
        Self(
            idr: max(0, idr - previous.idr),
            kfReq: max(0, kfReq - previous.kfReq),
            fec: max(0, fec - previous.fec),
            rtxRec: max(0, rtxRec - previous.rtxRec),
            nack: max(0, nack - previous.nack),
            rpiReq: max(0, rpiReq - previous.rpiReq),
            rpiRec: max(0, rpiRec - previous.rpiRec),
            drop: max(0, drop - previous.drop),
            exp: max(0, exp - previous.exp),
            reo: max(0, reo - previous.reo),
            unr: max(0, unr - previous.unr),
            ooo: max(0, ooo - previous.ooo),
            decDrop: max(0, decDrop - previous.decDrop)
        )
    }
}

/// Always-on (Release + Debug) bounded 300-entry ring buffer capturing 1 Hz 3-hop telemetry
/// (PC capture/encode/send + Wi-Fi/UDP transport + iPad decode/display) with zero secrets,
/// zero IP addresses, and zero input coordinates.
private final class LivePipelineRecorder: @unchecked Sendable {
    private static let maximumEntries = 300
    private static let writeIntervalSeconds: TimeInterval = 2

    private struct Entry: Codable, Sendable {
        let t: Double
        let fps: Double
        let dispFps: Double
        let mbps: Double
        let decAvgMs: Double
        let decMaxMs: Double
        let gapMaxMs: Double
        let srcGapMaxMs: Double
        let transitMaxMs: Double
        let g40: UInt64
        let lateMaxMs: Double
        let late40: UInt64
        let pingMs: Double
        let udp: Bool
        let route: String
        let codec: String
        let w: Int
        let h: Int
        let idrD: Int
        let kfReqD: Int
        let fecD: Int
        let rtxRecD: Int?
        let nackD: Int?
        let rpiReqD: Int?
        let rpiRecD: Int?
        let dropD: Int
        let expD: Int
        let reoD: Int
        let unrD: Int
        let oooD: Int
        let decDropD: Int
        let mouseEvents: Int
        let keyEvents: Int
        let gameLock: Bool
        let vsyncMs: Double?
        let pc: HostTelemetrySample?
    }

    private struct Snapshot: Codable, Sendable {
        let version: Int
        let platform: String
        let active: Bool
        let startedAtISO: String
        let updatedAtISO: String
        let sessionElapsedS: Double
        let entryCount: Int
        let entries: [Entry]
    }

    private let queue = DispatchQueue(label: "com.eightremote.pipeline-telemetry", qos: .utility)
    private var activeGeneration: UUID?
    private var active = false
    private var startedAtUptime: TimeInterval = 0
    private var startedAtISO = ""
    private var lastWriteUptime: TimeInterval = 0
    private var entries: [Entry] = []

    private static func round1(_ value: Double) -> Double {
        guard value.isFinite, value >= 0 else { return 0 }
        return (value * 10).rounded() / 10
    }

    private static func platformName() -> String {
        #if os(iOS)
        return "iPadOS/iOS"
        #elseif os(macOS)
        return "macOS"
        #else
        return "Apple"
        #endif
    }

    private static func isoString(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func fileURL() throws -> URL {
        let caches = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = caches.appendingPathComponent("8Remote", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("live-pipeline-telemetry.json")
    }

    func beginSession(generation: UUID, startedAt: TimeInterval) {
        let iso = Self.isoString()
        queue.async { [weak self] in
            guard let self else { return }
            self.activeGeneration = generation
            self.active = true
            self.startedAtUptime = startedAt
            self.startedAtISO = iso
            self.lastWriteUptime = 0
            self.entries.removeAll(keepingCapacity: true)
            self.flushLocked(elapsedSeconds: 0, force: true)
        }
    }

    func record(
        generation: UUID,
        elapsedSeconds: TimeInterval,
        rates: VideoRenderer.Rates,
        pingMs: Double,
        udp: Bool,
        route: String,
        codec: String,
        width: Int,
        height: Int,
        deltas: PipelineCounters,
        mouseEvents: Int,
        keyEvents: Int,
        gameLock: Bool,
        host: HostTelemetrySample?
    ) {
        let entry = Entry(
            t: Self.round1(elapsedSeconds),
            fps: Self.round1(rates.decodedFPS),
            dispFps: Self.round1(rates.displayedFPS),
            mbps: Self.round1(rates.videoMbps),
            decAvgMs: Self.round1(rates.meanDecodeMs),
            decMaxMs: Self.round1(rates.maximumDecodeMs),
            gapMaxMs: Self.round1(rates.maximumDecodeGapMs),
            srcGapMaxMs: Self.round1(rates.maximumSourceGapMs),
            transitMaxMs: Self.round1(rates.maximumTransitDeltaMs),
            g40: rates.decodeGapsOver40Ms,
            lateMaxMs: Self.round1(rates.maximumLateMs),
            late40: rates.latePicturesOver40Ms,
            pingMs: Self.round1(pingMs),
            udp: udp,
            route: route,
            codec: codec,
            w: width,
            h: height,
            idrD: deltas.idr,
            kfReqD: deltas.kfReq,
            fecD: deltas.fec,
            rtxRecD: deltas.rtxRec,
            nackD: deltas.nack,
            rpiReqD: deltas.rpiReq,
            rpiRecD: deltas.rpiRec,
            dropD: deltas.drop,
            expD: deltas.exp,
            reoD: deltas.reo,
            unrD: deltas.unr,
            oooD: deltas.ooo,
            decDropD: deltas.decDrop,
            mouseEvents: mouseEvents,
            keyEvents: keyEvents,
            gameLock: gameLock,
            vsyncMs: rates.meanVsyncPhaseMs.map { Self.round1($0) },
            pc: host
        )
        queue.async { [weak self] in
            guard let self, self.activeGeneration == generation, self.active else { return }
            self.entries.append(entry)
            if self.entries.count > Self.maximumEntries {
                self.entries.removeFirst(self.entries.count - Self.maximumEntries)
            }
            self.flushLocked(elapsedSeconds: elapsedSeconds, force: false)
        }
    }

    func endSession(generation: UUID) {
        let endedAt = ProcessInfo.processInfo.systemUptime
        queue.async { [weak self] in
            guard let self, self.activeGeneration == generation, self.active else { return }
            self.active = false
            let elapsed = max(0, endedAt - self.startedAtUptime)
            self.flushLocked(elapsedSeconds: elapsed, force: true)
        }
    }

    private func flushLocked(elapsedSeconds: TimeInterval, force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force, self.lastWriteUptime > 0, now - self.lastWriteUptime < Self.writeIntervalSeconds {
            return
        }
        self.lastWriteUptime = now
        let snapshot = Snapshot(
            version: 1,
            platform: Self.platformName(),
            active: self.active,
            startedAtISO: self.startedAtISO,
            updatedAtISO: Self.isoString(),
            sessionElapsedS: Self.round1(elapsedSeconds),
            entryCount: self.entries.count,
            entries: self.entries
        )
        do {
            let url = try Self.fileURL()
            let encoder = JSONEncoder()
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Never disrupt an active remote session if telemetry storage is unavailable.
        }
    }
}

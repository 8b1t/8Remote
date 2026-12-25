import SwiftUI
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import AVFoundation
import UIKit
#endif

#if os(iOS)
enum ViewerRendererPreference: String, CaseIterable, Identifiable {
    case av
    case metal
    case metalFluid

    var id: Self { self }

    var label: String {
        switch self {
        case .av: return "Immediate (AV)"
        case .metal: return "Sharp + Low Latency (Metal)"
        case .metalFluid: return "Sharp + Smooth FPS (Metal)"
        }
    }

    static let storageKey = "viewerRenderer"

    static var current: ViewerRendererPreference {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .av
    }

    // Missing or unknown preferences preserve the renderer used by existing installs.
    static let selected: ViewerRendererPreference = {
        let defaults = UserDefaults.standard
        #if DEBUG
        // Explicit device preference changes are separate from temporary A/B overrides.
        if let value = ProcessInfo.processInfo.environment["EIGHTREMOTE_SAVE_RENDERER"],
           let preference = ViewerRendererPreference(rawValue: value) {
            defaults.set(preference.rawValue, forKey: storageKey)
        }
        #endif
        return current
    }()
}
#endif

#if !EIGHTREMOTE_UNIFIED_MAC
@main
struct EightRemoteViewerApp: App {
    init() {
        #if os(iOS)
        _ = ViewerRendererPreference.selected
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.environment["EIGHTREMOTE_QUIC_MEDIA_PROBE"] != nil {
                DebugQuicMediaProbeWindow()
            } else if ProcessInfo.processInfo.environment["EIGHTREMOTE_DATAGRAM_PROBE"] != nil {
                DebugDatagramProbeWindow()
            } else if ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_HOST_ADDRESS"] != nil
                        || ProcessInfo.processInfo.environment["EIGHTREMOTE_TEST_SAVED_HOST"] != nil {
                ViewerWindow()
            } else {
                workspace
            }
            #else
            workspace
            #endif
        }
    }

    @ViewBuilder private var workspace: some View {
        #if os(iOS)
        MobileWorkspace()
        #else
        ViewerWindow()
        #endif
    }
}
#endif

#if EIGHTREMOTE_UNIFIED_MAC
enum EightRemoteRole: String, CaseIterable, Identifiable {
    case client = "Client"
    case host = "Host"

    var id: Self { self }

    /// The saved raw values stay as they are; people see what each mode does.
    var label: String {
        switch self {
        case .client: return "Connect"
        case .host: return "Share"
        }
    }
}

struct EightRemoteRolePicker: View {
    @Binding var role: EightRemoteRole
    /// Set while sharing or while a viewer session is active, when switching mode would end it.
    var lockReason: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 4) {
            Picker("Mode", selection: $role) {
                ForEach(EightRemoteRole.allCases) { item in
                    Text(item.label).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)
            .disabled(lockReason != nil)
            .accessibilityLabel("8Remote mode")
            .accessibilityHint(lockReason ?? "")
            if let lockReason {
                Text(lockReason).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(EightRemoteStyle.pageCanvas(for: colorScheme))
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
    }
}
#endif

#if os(iOS) && !EIGHTREMOTE_UNIFIED_MAC
struct IncomingInvite: Equatable, Identifiable {
    let id = UUID()
    let raw: String
    let endpoint: String
}

/// The iPad and iPhone app: viewer-only workspace with deep-link invitation handling.
private struct MobileWorkspace: View {
    @State private var viewerSessionActive = false
    @State private var pendingDeepLinkInvite: IncomingInvite?
    @State private var incomingInviteError: String?

    var body: some View {
        ViewerWindow(sessionActive: $viewerSessionActive,
                     incomingInvite: $pendingDeepLinkInvite)
        .onOpenURL(perform: handleIncomingURL)
        .alert("8Remote Invite", isPresented: Binding(
            get: { incomingInviteError != nil },
            set: { presented in if !presented { incomingInviteError = nil } }
        )) {
            Button("OK", role: .cancel) { incomingInviteError = nil }
        } message: {
            Text(incomingInviteError ?? "")
        }
    }

    private func handleIncomingURL(_ url: URL) {
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 4096, let parsed = try? ConnectionInvite.parse(raw) else {
            incomingInviteError = "That link is not a valid 8Remote invitation."
            return
        }
        if viewerSessionActive {
            incomingInviteError = "Disconnect the active session before opening a new 8Remote invite."
            return
        }
        pendingDeepLinkInvite = IncomingInvite(raw: raw, endpoint: parsed.displayEndpoint)
    }
}
#endif

private struct SavedHostRow: Identifiable {
    let id: UUID
    let name: String
    let address: String
    let routeLabel: String
    let endpoint: String

    init(_ host: SavedHost) throws {
        let invite = try ConnectionInvite.parse(host.invite)
        let formatted = invite.host.contains(":") && !invite.host.hasPrefix("[") ? "[\(invite.host)]" : invite.host
        id = host.id
        name = host.name
        address = formatted
        routeLabel = invite.relay ? "Relay"
            : (Self.isTailscaleIPv4(invite.host) ? "Tailscale" : "Local network")
        endpoint = "\(formatted):\(invite.port)"
    }

    private static func isTailscaleIPv4(_ literal: String) -> Bool {
        let fields = literal.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4 else { return false }
        var address: UInt32 = 0
        for field in fields {
            guard let octet = UInt8(field), String(octet) == field else { return false }
            address = (address << 8) | UInt32(octet)
        }
        return (address & 0xffc0_0000) == 0x6440_0000
    }
}

private actor ViewerSavedHosts {
    enum Change {
        case save(SavedHost)
        case rename(UUID, String)
        case forget(UUID)
    }

    static let shared = ViewerSavedHosts()

    #if DEBUG
    private var attemptedTestConnection = false

    func takeTestHost(matching target: ViewerTestTarget) throws -> (host: SavedHost?, savedCount: Int, matchCount: Int)? {
        guard !attemptedTestConnection else { return nil }
        attemptedTestConnection = true
        let hosts = try SecurePersistence.savedHosts()
        let matches = hosts.filter { target.matches($0) }
        return (matches.count == 1 ? matches[0] : nil, hosts.count, matches.count)
    }
    #endif

    func load() throws -> [SavedHostRow] {
        try SecurePersistence.savedHosts().map(SavedHostRow.init)
    }

    func host(id: UUID) throws -> SavedHost? {
        try SecurePersistence.savedHosts().first { $0.id == id }
    }

    func updateLocalRoutes(pairing: SavedHost, routes: [LocalRouteCandidate], updatedAt: Date) {
        guard let current = try? host(id: pairing.id), current.invite == pairing.invite,
              current.localRoutesUpdatedAt.map({ $0 <= updatedAt }) ?? true,
              current.localRoutes != routes || current.localRoutesUpdatedAt != updatedAt else { return }
        try? SecurePersistence.updateLocalRoutes(id: pairing.id, expectedInvite: pairing.invite,
                                                routes: routes, updatedAt: updatedAt)
    }

    func update(_ change: Change) throws -> [SavedHostRow] {
        // Keeping the whole read-modify-write on one actor also serializes separate viewer windows.
        var hosts = try SecurePersistence.savedHosts()
        switch change {
        case .save(let host):
            if let index = hosts.firstIndex(where: { $0.id == host.id }) {
                if hosts[index].invite == host.invite {
                    hosts[index].name = host.name
                } else {
                    hosts[index] = host
                }
            } else {
                hosts.append(host)
            }
        case .rename(let id, let name):
            guard let index = hosts.firstIndex(where: { $0.id == id }) else {
                throw RemoteError.invalid("This host is no longer saved.")
            }
            hosts[index].name = name
        case .forget(let id):
            hosts.removeAll { $0.id == id }
        }
        let rows = try hosts.map(SavedHostRow.init)
        try SecurePersistence.saveHosts(hosts)
        return rows
    }
}

// BEGIN ViewerScenePolicy
/// Whether the Viewer keeps its connection in a scene phase. iOS makes the scene inactive while a system
/// alert is up (the first-run Local Network and camera questions), and for Control Center and the app
/// switcher; closing the connection then cancelled the first connection a scanned invite started. On iOS
/// the connection therefore ends only in the background. Pressed keys and buttons are still released as
/// soon as the scene deactivates (RemoteSurface). On the Mac the connection still follows the active scene.
enum ViewerScenePolicy {
    static func keepsConnection(_ phase: ScenePhase, iOS: Bool) -> Bool {
        iOS ? phase != .background : phase == .active
    }
}
// END ViewerScenePolicy

enum ViewerRoutePersistence {
    static func update(pairing: SavedHost, routes: [LocalRouteCandidate], updatedAt: Date) async {
        await ViewerSavedHosts.shared.updateLocalRoutes(pairing: pairing, routes: routes, updatedAt: updatedAt)
    }
}

#if DEBUG
private enum ViewerTestTarget {
    case name(String)
    case address(String, UInt16)

    static func configured() throws -> ViewerTestTarget? {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["EIGHTREMOTE_TEST_SAVED_HOST"]
        let address = environment["EIGHTREMOTE_TEST_HOST_ADDRESS"]
        let port = environment["EIGHTREMOTE_TEST_HOST_PORT"]
        if address != nil || port != nil {
            guard name == nil, let address, !address.isEmpty, let port, let number = UInt16(port), number > 0 else {
                throw RemoteError.invalid("Specify one test host name or one address and port.")
            }
            return .address(address, number)
        }
        return name.map(Self.name)
    }

    func matches(_ host: SavedHost) -> Bool {
        switch self {
        case .name(let name):
            return host.name == name
        case .address(let address, let port):
            guard let invite = try? ConnectionInvite.parse(host.invite) else { return false }
            return invite.host == address && invite.port == port
        }
    }
}
#endif

#if DEBUG && os(iOS)
@MainActor
private enum ViewerDiagnosticsWake {
    private static let enabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
    private static var owners: Set<UUID> = []
    private static var previousIdleTimerDisabled = false

    static func setActive(_ active: Bool, owner: UUID) {
        guard enabled else { return }
        if active {
            if owners.isEmpty {
                previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
            }
            owners.insert(owner)
        } else if owners.remove(owner) != nil, owners.isEmpty {
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
        }
    }
}
#endif

struct ViewerWindow: View {
    @Binding private var sessionActive: Bool
    @StateObject private var session = ViewerSession()
    @AppStorage("viewerPreferLocal") private var preferLocal = true
    @AppStorage("viewerAutoReconnect") private var autoReconnect = false
    @Environment(\.scenePhase) private var phase
    @State private var invite = ""
    @State private var text = ""
    @State private var savedHosts: [SavedHostRow] = []
    @State private var savedHostsError: String?
    @State private var savedHostsBusy = false
    @State private var nameEdit: NameEdit?
    @State private var showingNameEdit = false
    @State private var hostName = ""
    @State private var hostToForget: SavedHostRow?
    @State private var confirmingForget = false
    @FocusState private var textFocused: Bool
    #if DEBUG
    @State private var debugSceneActive = false
    @State private var debugVisible = false
    @State private var debugConnectionProgress = ViewerConnectionProgress()
    #if os(iOS)
    @State private var debugWakeOwner = UUID()
    #endif
    #endif
    private let statisticsClock = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    @State private var panning = false
    @State private var controlsHidden = false
    @State private var keyboardPanelShown = false
    @State private var shortcutsShown = false
    @State private var stickyModifiers: UInt64 = 0
    @State private var hiddenPillOffset: CGSize = .zero
    @GestureState private var hiddenPillDrag: CGSize = .zero
    @State private var sessionViewSize: CGSize = .zero
    #if os(iOS)
    @AppStorage("viewerTrackpadMode") private var trackpadMode = false
    #endif
    /// The saved wish to see the statistics; they show while the Keyboard panel is closed.
    @AppStorage("viewerShowsDetails") private var detailsShown = false
    @State private var connectingSavedHost = false
    @State private var showingInviteSheet = false
    @State private var inviteSheetError: String?
    @State private var optionsExpanded = false
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var pendingLocalFocus = false
    @FocusState private var inviteFocused: Bool
    @State private var installed = false
    #if os(macOS)
    @State private var macZoom = 1.0
    #endif
    #if os(iOS)
    @Binding private var incomingInvite: IncomingInvite?
    @State private var showingQRScanner = false
    @State private var keyboardFocusSequence: UInt64 = 0
    @State private var keyboardFocusRequest: UInt64?
    @State private var keyboardResignRequest: UInt64?
    @State private var hardwareKeyboardActive = false
    @State private var hardwareKeyboardUserDisabled = false
    @State private var relativeMouseMode = false
    @State private var autoGameMouseSuppressed = false
    @State private var hostHidesCursor = false
    @State private var hostCursorVisible = true
    @State private var pointerLockActive = false
    #endif

    private struct NameEdit {
        let id: UUID
        let isRename: Bool
    }

    #if os(iOS)
    init(sessionActive: Binding<Bool> = .constant(false),
         incomingInvite: Binding<IncomingInvite?> = .constant(nil)) {
        _sessionActive = sessionActive
        _incomingInvite = incomingInvite
    }
    #else
    init(sessionActive: Binding<Bool> = .constant(false)) {
        _sessionActive = sessionActive
    }
    #endif

    #if os(iOS)
    private var autoGameMouseActive: Bool {
        session.connected
            && session.hostSupportsRelativeMouse
            && hostHidesCursor
            && !hostCursorVisible
            && !autoGameMouseSuppressed
            && !panning && !showingNameEdit && !keyboardPanelShown
            && !textFocused && !inviteFocused
    }

    private var effectiveRelativeMouseMode: Bool {
        (relativeMouseMode || autoGameMouseActive) && session.hostSupportsRelativeMouse && !panning
    }

    private var gameMouseBinding: Binding<Bool> {
        Binding(
            get: { effectiveRelativeMouseMode },
            set: { enabled in
                if enabled {
                    autoGameMouseSuppressed = false
                    relativeMouseMode = true
                    trackpadMode = false
                    autoRequestHardwareKeyboard()
                } else {
                    relativeMouseMode = false
                    pointerLockActive = false
                    if !hostCursorVisible {
                        autoGameMouseSuppressed = true
                    }
                }
                syncTracksLocalCursor()
            }
        )
    }
    #endif

    private var showControls: Bool { !controlsHidden }

    private var remoteInputEnabled: Bool { !panning }

    private var showsRemoteVideo: Bool {
        #if DEBUG
        if ViewerSession.transportReplayRequested { return false }
        #endif
        return session.connected
    }

    private var isCompactWidth: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    var body: some View {
        withSessionHandlers(withLifecycleHandlers(withSheetsAndAlerts(rootContent)))
    }

    private var rootContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            #if DEBUG
            ViewerDebugBannerLines(directLANTrialActive: session.directLANTrialActive,
                                   showsRemoteVideo: showsRemoteVideo)
            #endif
            if showsRemoteVideo {
                sessionView
            } else {
                connectPage
            }
        }
        .background(showsRemoteVideo ? Color.black : EightRemoteStyle.pageCanvas(for: colorScheme))
        .tint(EightRemoteStyle.accent)
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 340)
        #endif
    }

    private func withSheetsAndAlerts<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $showingInviteSheet, onDismiss: { inviteSheetError = nil }) {
                ViewerAddMacSheet(
                    invite: $invite,
                    inviteSheetError: inviteSheetError,
                    hasActiveOrReconnectingSession: session.hasSession || session.reconnectPending,
                    inviteFocused: $inviteFocused,
                    onCancel: { showingInviteSheet = false },
                    onPaste: pasteInviteFromClipboard,
                    onScanQR: openQRScannerIfiOS,
                    onConnect: connect
                )
            }
            .alert(nameEdit?.isRename == true ? "Rename Host" : "Save Host", isPresented: $showingNameEdit) {
                TextField("Host name", text: $hostName)
                Button("Save", action: submitNameEdit)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter a name for this host.")
            }
            .alert("Forget This Host?", isPresented: $confirmingForget, presenting: hostToForget) { host in
                Button("Forget", role: .destructive) { updateSavedHosts(.forget(host.id)) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the pairing from this viewer. Use Reset Pairing on the host to revoke it on all viewers.")
            }
            #if os(iOS)
            .sheet(isPresented: $showingQRScanner) {
                QRInviteScannerSheet { scannedRaw in
                    showingQRScanner = false
                    connectScannedInvite(scannedRaw)
                }
            }
            .alert("Connect to Host?", isPresented: Binding(
                get: { incomingInvite != nil && !session.hasSession && !session.reconnectPending && !connectingSavedHost },
                set: { presented in if !presented { incomingInvite = nil } }
            ), presenting: incomingInvite) { item in
                Button("Connect") {
                    let raw = item.raw
                    incomingInvite = nil
                    connectScannedInvite(raw)
                }
                Button("Paste Only") {
                    invite = item.raw
                    incomingInvite = nil
                }
                Button("Cancel", role: .cancel) { incomingInvite = nil }
            } message: { item in
                Text("Connect to \(item.endpoint)?")
            }
            #endif
    }

    private func withLifecycleHandlers<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                #if DEBUG
                debugVisible = true
                updateDiagnosticWake()
                updateDebugProgress()
                #endif
                installed = true
                loadSavedHosts()
            }
            .onReceive(statisticsClock) { _ in session.updateStatistics() }
            .onChange(of: phase, initial: true) { _, phase in
                #if DEBUG
                debugSceneActive = phase == .active
                updateDiagnosticWake()
                updateDebugProgress()
                #endif
                #if os(iOS)
                if phase == .background { showingQRScanner = false }
                session.setSceneActive(ViewerScenePolicy.keepsConnection(phase, iOS: true))
                #else
                session.setSceneActive(ViewerScenePolicy.keepsConnection(phase, iOS: false))
                #endif
                if phase == .active { loadSavedHosts() }
                #if os(iOS)
                if phase == .active { autoRequestHardwareKeyboard() }
                #endif
            }
            .onDisappear {
                #if DEBUG
                debugVisible = false
                updateDiagnosticWake()
                updateDebugProgress()
                #endif
                installed = false
                session.disconnect()
            }
            #if os(iOS)
            .onChange(of: incomingInvite) { _, pending in
                if pending != nil { showingQRScanner = false }
            }
            .onChange(of: textFocused) { _, focused in
                if focused && textFocused { keyboardFocusRequest = nil }
            }
            .onChange(of: inviteFocused) { _, focused in
                if focused && inviteFocused { keyboardFocusRequest = nil }
            }
            #endif
    }

    private func withSessionHandlers<Content: View>(_ content: Content) -> some View {
        withConnectionHandlers(withPointerHandlers(content))
    }

    private func withPointerHandlers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: panning) { _, panning in
                if panning {
                    textFocused = false
                    stickyModifiers = 0
                } else {
                    #if os(iOS)
                    autoRequestHardwareKeyboard()
                    #endif
                }
                #if os(iOS)
                syncTracksLocalCursor()
                #endif
            }
            #if os(iOS)
            .onChange(of: trackpadMode) { _, enabled in
                if enabled { relativeMouseMode = false }
                syncTracksLocalCursor()
            }
            .onChange(of: relativeMouseMode) { _, enabled in
                if enabled {
                    trackpadMode = false
                    autoRequestHardwareKeyboard()
                } else {
                    pointerLockActive = false
                }
                syncTracksLocalCursor()
            }
            .onReceive(session.cursorModel.$hostHidesCursor) { hides in
                if hostHidesCursor != hides { hostHidesCursor = hides }
                syncTracksLocalCursor()
            }
            .onReceive(session.cursorModel.$hostCursorVisible) { visible in
                if hostCursorVisible != visible { hostCursorVisible = visible }
                if visible { autoGameMouseSuppressed = false }
                syncTracksLocalCursor()
            }
            .onChange(of: effectiveRelativeMouseMode) { _, enabled in
                if enabled {
                    autoRequestHardwareKeyboard()
                } else {
                    pointerLockActive = false
                }
                syncTracksLocalCursor()
            }
            .onChange(of: session.hostSupportsRelativeMouse) { _, supported in
                if !supported {
                    relativeMouseMode = false
                    autoGameMouseSuppressed = false
                    pointerLockActive = false
                }
            }
            .onChange(of: controlsHidden) { _, _ in autoRequestHardwareKeyboard() }
            .onChange(of: showingNameEdit) { _, showing in
                if !showing { autoRequestHardwareKeyboard() }
            }
            #endif
    }

    private func withConnectionHandlers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: session.connected) { _, connected in
                #if DEBUG
                updateDiagnosticWake()
                #endif
                if connected {
                    #if os(iOS)
                    hardwareKeyboardUserDisabled = false
                    syncTracksLocalCursor()
                    autoRequestHardwareKeyboard()
                    #endif
                } else {
                    #if os(iOS)
                    keyboardFocusRequest = nil
                    hardwareKeyboardActive = false
                    hardwareKeyboardUserDisabled = false
                    keyboardResignRequest = nil
                    relativeMouseMode = false
                    autoGameMouseSuppressed = false
                    hostHidesCursor = false
                    hostCursorVisible = true
                    pointerLockActive = false
                    #endif
                    panning = false
                    controlsHidden = false
                    keyboardPanelShown = false
                    shortcutsShown = false
                    stickyModifiers = 0
                    hiddenPillOffset = .zero
                    #if os(macOS)
                    macZoom = 1
                    #endif
                }
            }
            #if DEBUG
            .onChange(of: session.connected) { _, _ in updateDebugProgress() }
            .onChange(of: session.hasSession) { _, _ in updateDebugProgress() }
            .onChange(of: session.error) { _, _ in updateDebugProgress() }
            #endif
            .onChange(of: autoReconnect) { _, enabled in session.setAutoReconnect(enabled) }
            .onChange(of: invite) { _, _ in inviteSheetError = nil }
            .onChange(of: keyboardPanelShown) { _, shown in
                if !shown {
                    textFocused = false
                    stickyModifiers = 0
                    #if os(iOS)
                    autoRequestHardwareKeyboard()
                    #endif
                }
            }
            .onChange(of: reportsSessionActive, initial: true) { _, active in
                sessionActive = active
                if active { showingInviteSheet = false }
                #if os(iOS)
                if active {
                    showingQRScanner = false
                    incomingInvite = nil
                }
                #endif
            }
    }


    private var viewerTone: EightRemoteStatusTone {
        ViewerStatusTone.of(connected: session.connected, hasSession: session.hasSession,
                            reconnectPending: session.reconnectPending, hasError: session.error != nil)
    }

    /// What locks the mode bar: a session, a pending reconnect, or a saved-Mac lookup about to start one.
    private var reportsSessionActive: Bool {
        session.hasSession || session.reconnectPending || connectingSavedHost
    }

    /// One panel at a time, so open panels never run off a short screen. Closing the Keyboard panel
    /// brings the statistics back if they were on.
    private var detailsVisible: Binding<Bool> {
        Binding(get: { detailsShown && !keyboardPanelShown },
                set: { shown in
                    detailsShown = shown
                    if shown { keyboardPanelShown = false }
                })
    }

    private var connectPage: some View {
        ViewerConnectPage(
            session: session,
            viewerTone: viewerTone,
            savedHosts: savedHosts,
            savedHostsError: savedHostsError,
            savedHostsBusy: savedHostsBusy,
            connectingSavedHost: connectingSavedHost,
            invite: $invite,
            preferLocal: $preferLocal,
            autoReconnect: $autoReconnect,
            optionsExpanded: $optionsExpanded,
            inviteFocused: $inviteFocused,
            onAddMac: {
                inviteSheetError = nil
                showingInviteSheet = true
            },
            onConnectSavedHost: { id in connectSavedHost(id: id) },
            onRenameHost: { host in startNameEdit(id: host.id, name: host.name, isRename: true) },
            onForgetHost: { host in
                hostToForget = host
                confirmingForget = true
            },
            onSaveCurrentMac: saveCurrentMac,
            onReloadSavedHosts: loadSavedHosts,
            onPasteInvite: pasteInviteFromClipboard,
            onScanQR: openQRScannerIfiOS,
            onConnectInvite: connect
        )
    }

    private var sessionView: some View {
        #if os(iOS)
        let platform = ViewerSessionPlatform(
            trackpadMode: $trackpadMode,
            relativeMouseMode: gameMouseBinding,
            pointerLockActive: $pointerLockActive,
            keyboardFocusRequest: keyboardFocusRequest,
            keyboardResignRequest: keyboardResignRequest,
            hardwareKeyboardActive: $hardwareKeyboardActive,
            hardwareKeyboardUserDisabled: $hardwareKeyboardUserDisabled,
            inviteFocused: inviteFocused,
            onRequestHardwareKeyboard: requestHardwareKeyboard,
            onResignHardwareKeyboard: resignHardwareKeyboard
        )
        #else
        let platform = ViewerSessionPlatform(
            macZoom: macZoom,
            onChangeMacZoom: changeMacZoom,
            onToggleMacFullScreen: toggleMacFullScreen
        )
        #endif
        return ViewerSessionView(
            session: session,
            viewerTone: viewerTone,
            isCompactWidth: isCompactWidth,
            savedHostsBusy: savedHostsBusy,
            savedHostsError: savedHostsError,
            showingNameEdit: showingNameEdit,
            panning: $panning,
            controlsHidden: $controlsHidden,
            keyboardPanelShown: $keyboardPanelShown,
            shortcutsShown: $shortcutsShown,
            stickyModifiers: $stickyModifiers,
            hiddenPillOffset: $hiddenPillOffset,
            detailsExpanded: detailsVisible,
            text: $text,
            textFocused: $textFocused,
            pendingLocalFocus: $pendingLocalFocus,
            platform: platform,
            onSaveCurrentMac: saveCurrentMac,
            onReloadSavedHosts: loadSavedHosts,
            onPasteClipboardToMac: pasteClipboardToMac,
            onSendText: sendText
        )
    }

    private func loadSavedHosts() {
        guard !savedHostsBusy else { return }
        savedHostsBusy = true
        Task {
            defer { savedHostsBusy = false }
            do {
                savedHosts = try await ViewerSavedHosts.shared.load()
                savedHostsError = nil
                #if DEBUG
                debugConnectionProgress.savedCount = savedHosts.count
                updateDebugProgress()
                await tryTestConnection()
                #endif
            } catch {
                savedHostsError = "Could not read saved hosts from Keychain."
                #if DEBUG
                debugConnectionProgress.errorCode = 1
                updateDebugProgress()
                #endif
            }
        }
    }

    #if DEBUG
    private func updateDiagnosticWake() {
        #if os(iOS)
        ViewerDiagnosticsWake.setActive(debugVisible && debugSceneActive && session.connected, owner: debugWakeOwner)
        #endif
    }

    private func updateDebugProgress() {
        debugConnectionProgress.visible = debugVisible
        debugConnectionProgress.active = debugSceneActive
        debugConnectionProgress.connecting = session.hasSession && !session.connected
        debugConnectionProgress.connected = session.connected
        if debugConnectionProgress.attempted, session.error != nil {
            debugConnectionProgress.errorCode = 5
        }
        ViewerPerformanceReport.shared.recordConnectionProgress(debugConnectionProgress)
    }

    private static var isOrdinarySavedLaunch: Bool {
        let environment = ProcessInfo.processInfo.environment
        let explicitTests = ["EIGHTREMOTE_DIAGNOSTICS", "EIGHTREMOTE_SCROLL_BENCHMARK",
                             "EIGHTREMOTE_AV_SCHEDULED", "EIGHTREMOTE_AV_CHECK", "EIGHTREMOTE_AV_FOCUS_CHECK"]
        return !explicitTests.contains { environment[$0] == "1" }
    }

    private func tryTestConnection() async {
        guard debugVisible, debugSceneActive, !session.hasSession else { return }
        let target: ViewerTestTarget
        do {
            guard let configured = try ViewerTestTarget.configured() else {
                if ViewerSession.directLANTrialAddress != nil || ViewerSession.transportReplayRequested
                    || ViewerSession.managedConnectionTestRequested || ViewerSession.managedConnectionConfigurationRequested {
                    throw RemoteError.invalid("This test requires an exact saved address and port.")
                }
                return
            }
            if (ViewerSession.directLANTrialAddress != nil || ViewerSession.transportReplayRequested
                    || ViewerSession.managedConnectionTestRequested || ViewerSession.managedConnectionConfigurationRequested),
               case .name = configured {
                throw RemoteError.invalid("This test requires an exact saved address and port.")
            }
            target = configured
        } catch {
            savedHostsError = (error as? RemoteError)?.localizedDescription ?? "The test target is invalid."
            debugConnectionProgress.errorCode = 2
            updateDebugProgress()
            return
        }
        do {
            guard let result = try await ViewerSavedHosts.shared.takeTestHost(matching: target) else { return }
            debugConnectionProgress.attempted = true
            debugConnectionProgress.savedCount = result.savedCount
            debugConnectionProgress.exactMatchCount = result.matchCount
            guard let host = result.host else {
                savedHostsError = "The test target must match exactly one saved host."
                debugConnectionProgress.errorCode = 3
                updateDebugProgress()
                return
            }
            guard debugVisible, debugSceneActive, !session.hasSession else {
                debugConnectionProgress.errorCode = 4
                updateDebugProgress()
                return
            }
            debugConnectionProgress.errorCode = 0
            if ViewerSession.directLANTrialAddress != nil,
               case .address(let address, let port) = target {
                session.connectForDirectLANTrial(host, originalAddress: address, originalPort: port)
            } else if ViewerSession.transportReplayRequested, case .address(let address, let port) = target {
                session.connectForTransportReplay(host, originalAddress: address, originalPort: port)
            } else if ViewerSession.managedConnectionConfigurationRequested {
                guard case .address(let address, _) = target, ViewerSession.isCanonicalTailscaleAddress(address) else {
                    savedHostsError = "Reconnect configuration requires an exact saved Tailscale address and port."
                    debugConnectionProgress.errorCode = 2
                    updateDebugProgress()
                    return
                }
                preferLocal = true
                autoReconnect = true
                session.connectSavedHost(host, preferLocal: true, autoReconnect: true)
            } else if ViewerSession.managedConnectionTestRequested {
                session.connectSavedHost(host, preferLocal: true, autoReconnect: true)
            } else if case .address = target, Self.isOrdinarySavedLaunch {
                session.connectSavedHost(host, preferLocal: preferLocal, autoReconnect: autoReconnect)
            } else {
                session.connect(host)
            }
            updateDebugProgress()
        } catch {
            savedHostsError = "Could not read the test pairing from Keychain."
            debugConnectionProgress.errorCode = 1
            updateDebugProgress()
        }
    }
    #endif

    private func connectSavedHost(id: UUID) {
        guard !savedHostsBusy else { return }
        savedHostsBusy = true
        connectingSavedHost = true
        Task {
            defer {
                savedHostsBusy = false
                connectingSavedHost = false
            }
            do {
                guard let host = try await ViewerSavedHosts.shared.host(id: id) else {
                    savedHosts.removeAll { $0.id == id }
                    savedHostsError = "This host is no longer saved."
                    return
                }
                savedHostsError = nil
                guard installed, phase == .active, !session.hasSession else { return }
                session.connectSavedHost(host, preferLocal: preferLocal, autoReconnect: autoReconnect)
                if session.hasSession { invite = "" }
            } catch {
                savedHostsError = "Could not read the saved pairing from Keychain."
            }
        }
    }

    private func startNameEdit(id: UUID, name: String, isRename: Bool) {
        nameEdit = NameEdit(id: id, isRename: isRename)
        hostName = name
        #if os(iOS)
        keyboardFocusRequest = nil
        #endif
        showingNameEdit = true
    }

    private func submitNameEdit() {
        guard let nameEdit else { return }
        let name = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(name.count) else {
            savedHostsError = "Enter a name between 1 and 64 characters."
            return
        }
        if nameEdit.isRename {
            updateSavedHosts(.rename(nameEdit.id, name))
        } else if let host = session.savedHost(id: nameEdit.id, name: name) {
            updateSavedHosts(.save(host))
        } else {
            savedHostsError = "Reconnect to this host before saving it."
        }
    }

    private func updateSavedHosts(_ change: ViewerSavedHosts.Change) {
        guard !savedHostsBusy else { return }
        savedHostsBusy = true
        Task {
            defer { savedHostsBusy = false }
            do {
                savedHosts = try await ViewerSavedHosts.shared.update(change)
                if case .forget(let id) = change { session.forgetSavedHost(id) }
                savedHostsError = nil
            } catch let error as RemoteError {
                savedHostsError = error.localizedDescription
            } catch {
                savedHostsError = "Could not update saved hosts in Keychain."
            }
        }
    }

    #if os(macOS)
    private func changeMacZoom(_ value: Double) {
        session.releaseAll()
        if let renderer = session.renderer {
            macZoom = renderer.setZoom(value, anchor: CGPoint(x: 0.5, y: 0.5))
        }
    }

    private func toggleMacFullScreen() {
        let window = NSApplication.shared.keyWindow
            ?? NSApplication.shared.mainWindow
            ?? NSApplication.shared.windows.first { $0.isVisible && $0.canBecomeMain }
        window?.toggleFullScreen(nil)
    }
    #endif

    #if os(iOS)
    private func syncTracksLocalCursor() {
        session.tracksLocalCursor = trackpadMode && !panning && !effectiveRelativeMouseMode
    }

    private func autoRequestHardwareKeyboard() {
        guard session.connected, !hardwareKeyboardUserDisabled, !panning,
              !showingNameEdit, !showingInviteSheet, !textFocused, !inviteFocused else { return }
        requestHardwareKeyboard()
    }

    private func requestHardwareKeyboard() {
        hardwareKeyboardUserDisabled = false
        textFocused = false
        keyboardFocusSequence &+= 1
        keyboardFocusRequest = keyboardFocusSequence
    }

    private func resignHardwareKeyboard() {
        hardwareKeyboardUserDisabled = true
        keyboardFocusRequest = nil
        keyboardFocusSequence &+= 1
        keyboardResignRequest = keyboardFocusSequence
    }

    private func openQRScannerFromUI() {
        inviteFocused = false
        if showingInviteSheet {
            showingInviteSheet = false
            Task {
                try? await Task.sleep(for: .milliseconds(160))
                if !session.hasSession && !session.reconnectPending {
                    showingQRScanner = true
                }
            }
        } else {
            showingQRScanner = true
        }
    }
    #endif

    private func openQRScannerIfiOS() {
        #if os(iOS)
        openQRScannerFromUI()
        #endif
    }

    private func saveCurrentMac() {
        guard let host = session.saveableHost else { return }
        let name = savedHosts.first { $0.id == host.id }?.name ?? host.address
        startNameEdit(id: host.id, name: name, isRename: false)
    }

    private func pasteInviteFromClipboard() {
        if let pasted = readClipboardString()?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
            invite = pasted
        }
    }

    private func pasteClipboardToMac() {
        if let pasted = readClipboardString(), !pasted.isEmpty {
            _ = session.sendClipboardText(pasted)
        }
    }

    private func readClipboardString() -> String? {
        #if os(iOS)
        return UIPasteboard.general.string
        #else
        return NSPasteboard.general.string(forType: .string)
        #endif
    }

    private func connect() {
        inviteSheetError = nil
        session.connect(invite)
        if session.hasSession {
            invite = ""
            showingInviteSheet = false
        } else if showingInviteSheet {
            inviteSheetError = session.error
        }
    }

    #if os(iOS)
    private func connectScannedInvite(_ raw: String) {
        guard !session.hasSession, !session.reconnectPending, !connectingSavedHost else { return }
        invite = ""
        showingInviteSheet = false
        session.connect(raw)
    }
    #endif

    private func sendText() {
        if remoteInputEnabled, session.sendText(text) {
            text = ""
            textFocused = false
        }
    }
}

// MARK: Extracted Nominal Viewer Subviews

private func viewerUsesAVRenderer() -> Bool {
    #if os(iOS)
    return VideoRenderer.usesAVRenderer
    #else
    return false
    #endif
}

@MainActor
private func viewerLiveStatusDotColor(session: ViewerSession) -> Color? {
    if session.connected, let ping = session.pingMs, ping > 120 { return .orange }
    return nil
}

private func viewerClampedPillOffset(_ offset: CGSize, in size: CGSize) -> CGSize {
    guard size.width > 0, size.height > 0 else { return offset }
    let maxX = max(0, size.width / 2 - 80)
    let maxY = max(0, size.height - 64)
    return CGSize(width: max(-maxX, min(maxX, offset.width)),
                  height: max(0, min(maxY, offset.height)))
}

#if DEBUG
private struct ViewerDebugBannerLines: View {
    let directLANTrialActive: Bool
    let showsRemoteVideo: Bool

    var body: some View {
        Group {
            if ViewerSession.transportReplayRequested {
                Text("Synthetic transport test — no screen or input")
                    .accessibilityIdentifier("transport-replay-test")
            }
            if directLANTrialActive {
                Text("Direct LAN test · saved pairing")
                    .accessibilityIdentifier("direct-lan-test")
            }
            #if os(iOS)
            if ViewerSession.scrollBenchmarkEnabled && !ViewerSession.transportReplayRequested {
                Text("Synthetic scroll test · 30 seconds · test window only")
                    .accessibilityIdentifier("synthetic-scroll-test")
            }
            #endif
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .padding(.horizontal, showsRemoteVideo ? 0 : 20)
    }
}
#endif

private struct ViewerProblemCard<Actions: View>: View {
    let title: String
    let message: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                actions()
            }
        }
        .eightRemoteCard()
    }
}

private struct ViewerSaveHostButton: View {
    @ObservedObject var session: ViewerSession
    let disabled: Bool
    let onSave: () -> Void

    var body: some View {
        if session.saveableHost != nil {
            Button(action: onSave) {
                Label("Save Host", systemImage: "bookmark")
            }
            .disabled(disabled)
        }
    }
}

private struct ViewerSessionStatusCard: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let savedHostsBusy: Bool
    let onSaveCurrentMac: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                EightRemoteStatusDot(tone: viewerTone, size: 20)
                Text(session.state)
                    .font(.headline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if session.hasSession || session.reconnectPending {
                HStack(spacing: 10) {
                    Button(session.reconnectPending ? "Cancel Reconnect" : "Disconnect", action: session.disconnect)
                        .buttonStyle(.bordered)
                    ViewerSaveHostButton(session: session, disabled: savedHostsBusy, onSave: onSaveCurrentMac)
                        .buttonStyle(.bordered)
                }
            }
        }
        .eightRemoteCard(radius: 18, padding: 18)
    }
}

private struct ViewerSavedHostCard: View {
    let host: SavedHostRow
    let busy: Bool
    let onConnect: () -> Void
    let onRename: () -> Void
    let onForget: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(EightRemoteStyle.accent.opacity(colorScheme == .dark ? 0.16 : 0.12))
                    Image(systemName: "desktopcomputer")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(EightRemoteStyle.activeTint(for: colorScheme))
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(host.name)
                        .font(.headline.weight(.semibold))
                        .lineLimit(1)
                    Text("\(host.address) · \(host.routeLabel)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Menu {
                    Button("Rename", action: onRename)
                    Button("Forget", role: .destructive, action: onForget)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
                .accessibilityLabel("Manage \(host.name)")
            }

            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    EightRemoteStatusDot(tone: .idle, size: 16)
                    Text("Saved pairing")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(action: onConnect) {
                    Text("Connect")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(EightRemoteStyle.accent, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .accessibilityLabel("Connect to \(host.name)")
            }
        }
        .eightRemoteCard(radius: 20, padding: 18)
        .disabled(busy)
    }
}

private struct ViewerInviteCard: View {
    @Binding var invite: String
    let savedHostsEmpty: Bool
    let hasSession: Bool
    let reconnectPending: Bool
    var inviteFocused: FocusState<Bool>.Binding
    let onPaste: () -> Void
    let onScanQR: () -> Void
    let onConnect: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(savedHostsEmpty ? "Connect with an invite" : "New Host")
                .font(.headline.weight(.semibold))
            HStack(spacing: 10) {
                SecureField("Paste an 8Remote invite", text: $invite)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(EightRemoteStyle.wellSurface(for: colorScheme),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
                    .accessibilityLabel("8Remote connection invite")
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .focused(inviteFocused)
                    .onSubmit(onConnect)
                Button(action: onPaste) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.body.weight(.medium))
                        .frame(width: 36, height: 36)
                        .background(EightRemoteStyle.insetSurface(for: colorScheme),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .accessibilityLabel("Paste invite")
                .help("Paste invite")
                #if os(iOS)
                Button(action: onScanQR) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.body.weight(.medium))
                        .frame(width: 36, height: 36)
                        .background(EightRemoteStyle.insetSurface(for: colorScheme),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .accessibilityLabel("Scan QR code")
                .help("Scan QR code")
                .disabled(hasSession || reconnectPending)
                #endif
            }
            if !reconnectPending {
                Button(action: onConnect) {
                    Text("Connect")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(EightRemoteStyle.accent, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .disabled(invite.isEmpty)
                .opacity(invite.isEmpty ? 0.5 : 1)
            }
            #if os(iOS)
            Text("On the host (Mac or Windows), open 8Remote, start sharing and scan the QR code or copy the invite.")
                .font(.caption)
                .foregroundStyle(.secondary)
            #else
            Text("On the host (Mac or Windows), open 8Remote, start sharing and copy the invite.")
                .font(.caption)
                .foregroundStyle(.secondary)
            #endif
        }
        .eightRemoteCard(radius: 20, padding: 18)
    }
}

private struct ViewerAddMacSheet: View {
    @Binding var invite: String
    let inviteSheetError: String?
    let hasActiveOrReconnectingSession: Bool
    var inviteFocused: FocusState<Bool>.Binding
    let onCancel: () -> Void
    let onPaste: () -> Void
    let onScanQR: () -> Void
    let onConnect: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let inviteSheetError {
                        ViewerProblemCard(title: "Connection problem", message: inviteSheetError) { EmptyView() }
                    }
                    ViewerInviteCard(
                        invite: $invite,
                        savedHostsEmpty: false,
                        hasSession: hasActiveOrReconnectingSession,
                        reconnectPending: hasActiveOrReconnectingSession,
                        inviteFocused: inviteFocused,
                        onPaste: onPaste,
                        onScanQR: onScanQR,
                        onConnect: onConnect
                    )
                }
                .padding(20)
            }
            .background(EightRemoteStyle.pageCanvas(for: colorScheme))
            .navigationTitle("Add Host")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
        .tint(EightRemoteStyle.accent)
    }
}

private struct ViewerSettingsCard: View {
    let savedHostsEmpty: Bool
    let sessionActive: Bool
    let reconnectPending: Bool
    @Binding var preferLocal: Bool
    @Binding var autoReconnect: Bool
    @Binding var optionsExpanded: Bool
    #if os(iOS)
    @AppStorage(ViewerRendererPreference.storageKey) private var rendererPreference: ViewerRendererPreference = .av
    @AppStorage("viewerLocalCursor") private var localCursorEnabled = true
    #endif
    @Environment(\.colorScheme) private var colorScheme

    private var optionsSummary: String {
        #if os(iOS)
        let rendererLabel: String
        switch rendererPreference {
        case .av: rendererLabel = "Immediate (AV)"
        case .metal: rendererLabel = "Metal"
        case .metalFluid: rendererLabel = "Metal (Smooth)"
        }
        let cursorLabel = localCursorEnabled ? "Local cursor" : "Host cursor"
        return "\(rendererLabel) · \(cursorLabel)"
        #else
        return preferLocal ? "Prefer local" : "Saved route"
        #endif
    }

    var body: some View {
        let expanded = savedHostsEmpty || optionsExpanded
        VStack(alignment: .leading, spacing: 0) {
            if !savedHostsEmpty {
                Button {
                    optionsExpanded.toggle()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: optionsExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        Text("Settings")
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        Text(optionsSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if expanded {
                if !savedHostsEmpty { Divider().opacity(0.6).padding(.horizontal, 18) }
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Prefer local network", isOn: $preferLocal)
                        .disabled(reconnectPending)
                    Toggle("Reconnect saved hosts automatically", isOn: $autoReconnect)
                    #if os(iOS)
                    Divider().opacity(0.6)
                    Picker("Display renderer", selection: $rendererPreference) {
                        ForEach(ViewerRendererPreference.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .disabled(sessionActive || reconnectPending)
                    Text("Metal sharpens text. Choose Low Latency for quick input or Smooth FPS for scrolling.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Local cursor", isOn: $localCursorEnabled)
                        .disabled(sessionActive || reconnectPending)
                    #endif
                }
                #if os(macOS)
                .toggleStyle(.switch)
                #endif
                .padding(18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EightRemoteStyle.cardSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
        .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.045), radius: 10, y: 3)
    }
}

private struct ViewerConnectPage: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let savedHosts: [SavedHostRow]
    let savedHostsError: String?
    let savedHostsBusy: Bool
    let connectingSavedHost: Bool
    @Binding var invite: String
    @Binding var preferLocal: Bool
    @Binding var autoReconnect: Bool
    @Binding var optionsExpanded: Bool
    var inviteFocused: FocusState<Bool>.Binding
    let onAddMac: () -> Void
    let onConnectSavedHost: (UUID) -> Void
    let onRenameHost: (SavedHostRow) -> Void
    let onForgetHost: (SavedHostRow) -> Void
    let onSaveCurrentMac: () -> Void
    let onReloadSavedHosts: () -> Void
    let onPasteInvite: () -> Void
    let onScanQR: () -> Void
    let onConnectInvite: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("8Remote")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("Hosts")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 8)
                    Button(action: onAddMac) {
                        Image(systemName: "plus")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(width: 40, height: 40)
                            .background(EightRemoteStyle.cardSurface(for: colorScheme), in: Circle())
                            .overlay(Circle().strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
                            .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.05), radius: 6, y: 2)
                            .contentShape(Circle())
                    }
                    .buttonStyle(EightRemotePressButtonStyle())
                    .accessibilityLabel("Add Host or scan invite")
                    .help("Add Host")
                    .disabled(session.hasSession || session.reconnectPending || connectingSavedHost)
                }
                .padding(.bottom, 2)

                if session.hasSession || session.reconnectPending || session.state != "Disconnected" {
                    ViewerSessionStatusCard(session: session, viewerTone: viewerTone,
                                            savedHostsBusy: savedHostsBusy, onSaveCurrentMac: onSaveCurrentMac)
                }

                if let savedHostsError {
                    ViewerProblemCard(title: "Saved Hosts", message: savedHostsError) {
                        Button("Reload Saved Hosts", action: onReloadSavedHosts)
                            .disabled(savedHostsBusy)
                    }
                }
                if let error = session.error {
                    ViewerProblemCard(title: "Connection problem", message: error) { EmptyView() }
                }

                if !session.hasSession {
                    if !savedHosts.isEmpty {
                        VStack(spacing: 14) {
                            ForEach(savedHosts) { host in
                                ViewerSavedHostCard(
                                    host: host,
                                    busy: savedHostsBusy,
                                    onConnect: { onConnectSavedHost(host.id) },
                                    onRename: { onRenameHost(host) },
                                    onForget: { onForgetHost(host) }
                                )
                            }
                        }
                    } else {
                        ViewerInviteCard(
                            invite: $invite,
                            savedHostsEmpty: true,
                            hasSession: session.hasSession,
                            reconnectPending: session.reconnectPending,
                            inviteFocused: inviteFocused,
                            onPaste: onPasteInvite,
                            onScanQR: onScanQR,
                            onConnect: onConnectInvite
                        )
                    }

                    ViewerSettingsCard(
                        savedHostsEmpty: savedHosts.isEmpty,
                        sessionActive: session.hasSession,
                        reconnectPending: session.reconnectPending,
                        preferLocal: $preferLocal,
                        autoReconnect: $autoReconnect,
                        optionsExpanded: $optionsExpanded
                    )
                    EightRemoteHelpLinks()
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
    }
}

private enum ViewerToolLabelMode {
    case all, core, iconsOnly
}

private struct ViewerHUDActionButton: View {
    let title: String
    let systemImage: String
    let showLabel: Bool
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.medium))
                if showLabel {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, showLabel ? 8 : 7)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : Color.primary)
        .disabled(disabled)
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct ViewerHUDToggleButton: View {
    let title: String
    let systemImage: String
    let showLabel: Bool
    var trailingChevron: Bool = false
    var disabled: Bool = false
    @Binding var isOn: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let active = isOn
        let activeColor = EightRemoteStyle.activeTint(for: colorScheme)
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.medium))
                if showLabel {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if trailingChevron {
                    Image(systemName: active ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
            }
            .padding(.horizontal, showLabel ? 9 : 7)
            .padding(.vertical, 6)
            .background(
                active ? EightRemoteStyle.accent.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(active ? activeColor.opacity(0.5) : .clear, lineWidth: 1)
            )
            .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : (active ? activeColor : Color.primary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(title)
    }
}

private struct ViewerSessionPlatform {
    #if os(iOS)
    @Binding var trackpadMode: Bool
    @Binding var relativeMouseMode: Bool
    @Binding var pointerLockActive: Bool
    let keyboardFocusRequest: UInt64?
    let keyboardResignRequest: UInt64?
    @Binding var hardwareKeyboardActive: Bool
    @Binding var hardwareKeyboardUserDisabled: Bool
    let inviteFocused: Bool
    let onRequestHardwareKeyboard: () -> Void
    let onResignHardwareKeyboard: () -> Void
    #else
    let macZoom: Double
    let onChangeMacZoom: (Double) -> Void
    let onToggleMacFullScreen: () -> Void
    #endif
}

private struct ViewerSessionToolButtons: View {
    @ObservedObject var session: ViewerSession
    let labelMode: ViewerToolLabelMode
    let isCompactWidth: Bool
    @Binding var panning: Bool
    @Binding var keyboardPanelShown: Bool
    let platform: ViewerSessionPlatform

    var body: some View {
        let showCoreLabels = labelMode != .iconsOnly && !isCompactWidth
        let showAllLabels = labelMode == .all && !isCompactWidth
        HStack(spacing: labelMode == .iconsOnly ? 1 : 2) {
            #if os(iOS)
            ViewerHUDActionButton(title: "Zoom out", systemImage: "minus.magnifyingglass",
                                  showLabel: false, disabled: session.zoom <= 1) {
                session.setZoom(session.zoom / 1.25)
            }
            ViewerHUDActionButton(title: "Zoom in", systemImage: "plus.magnifyingglass",
                                  showLabel: false, disabled: session.zoom >= VideoViewport.maximumZoom) {
                session.setZoom(session.zoom * 1.25)
            }
            ViewerHUDActionButton(title: "Fit", systemImage: "viewfinder", showLabel: showCoreLabels) {
                session.setZoom(1)
                panning = false
            }
            #else
            ViewerHUDActionButton(title: "Zoom out", systemImage: "minus.magnifyingglass",
                                  showLabel: false, disabled: platform.macZoom <= 1) {
                platform.onChangeMacZoom(platform.macZoom / 1.25)
            }
            ViewerHUDActionButton(title: "Zoom in", systemImage: "plus.magnifyingglass",
                                  showLabel: false, disabled: platform.macZoom >= VideoViewport.maximumZoom) {
                platform.onChangeMacZoom(platform.macZoom * 1.25)
            }
            ViewerHUDActionButton(title: "Fit", systemImage: "viewfinder", showLabel: showCoreLabels) {
                platform.onChangeMacZoom(1)
                panning = false
            }
            #endif
            ViewerHUDToggleButton(title: "Pan", systemImage: "arrow.up.and.down.and.arrow.left.and.right",
                                  showLabel: showCoreLabels, isOn: $panning)
            #if os(iOS)
            ViewerHUDToggleButton(title: "Trackpad", systemImage: "rectangle.and.hand.point.up.left",
                                  showLabel: showAllLabels, disabled: panning, isOn: platform.$trackpadMode)
            if session.hostSupportsRelativeMouse {
                ViewerHUDToggleButton(title: "Game Mouse", systemImage: "dot.scope",
                                      showLabel: showAllLabels, disabled: panning, isOn: platform.$relativeMouseMode)
            }
            #else
            ViewerHUDActionButton(title: "Full screen", systemImage: "arrow.up.left.and.arrow.down.right",
                                  showLabel: showCoreLabels, action: platform.onToggleMacFullScreen)
            #endif
            ViewerHUDToggleButton(title: "Keyboard", systemImage: "keyboard",
                                  showLabel: showCoreLabels, trailingChevron: showCoreLabels, isOn: $keyboardPanelShown)
            if session.hostAudioActive {
                ViewerHUDActionButton(
                    title: session.audioMuted ? "Unmute" : "Audio",
                    systemImage: session.audioMuted ? "speaker.slash" : "speaker.wave.2",
                    showLabel: false
                ) {
                    session.toggleAudioMute()
                }
            }
            if session.hostSupportsUDP {
                ViewerHUDToggleButton(
                    title: "UDP",
                    systemImage: "bolt.horizontal",
                    showLabel: false,
                    isOn: Binding(get: { session.udpVideoRequested }, set: { _ in session.toggleUDPVideo() })
                )
            }
        }
    }
}

private struct ViewerSessionToolMenu: View {
    @ObservedObject var session: ViewerSession
    @Binding var panning: Bool
    @Binding var keyboardPanelShown: Bool
    @Binding var detailsExpanded: Bool
    let platform: ViewerSessionPlatform
    let onHideControls: () -> Void

    var body: some View {
        #if os(iOS)
        Button("Zoom In", systemImage: "plus.magnifyingglass") { session.setZoom(session.zoom * 1.25) }
            .disabled(session.zoom >= VideoViewport.maximumZoom)
        Button("Zoom Out", systemImage: "minus.magnifyingglass") { session.setZoom(session.zoom / 1.25) }
            .disabled(session.zoom <= 1)
        Button("Fit", systemImage: "viewfinder") {
            session.setZoom(1)
            panning = false
        }
        #else
        Button("Zoom In", systemImage: "plus.magnifyingglass") { platform.onChangeMacZoom(platform.macZoom * 1.25) }
            .disabled(platform.macZoom >= VideoViewport.maximumZoom)
        Button("Zoom Out", systemImage: "minus.magnifyingglass") { platform.onChangeMacZoom(platform.macZoom / 1.25) }
            .disabled(platform.macZoom <= 1)
        Button("Fit", systemImage: "viewfinder") {
            platform.onChangeMacZoom(1)
            panning = false
        }
        Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right", action: platform.onToggleMacFullScreen)
        #endif
        Toggle(isOn: $panning) { Label("Pan", systemImage: "arrow.up.and.down.and.arrow.left.and.right") }
        #if os(iOS)
        Toggle(isOn: platform.$trackpadMode) { Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left") }
            .disabled(panning)
        if session.hostSupportsRelativeMouse {
            Toggle(isOn: platform.$relativeMouseMode) { Label("Game Mouse", systemImage: "dot.scope") }
                .disabled(panning)
        }
        #endif
        Toggle(isOn: $keyboardPanelShown) { Label("Keyboard", systemImage: "keyboard") }
        if session.hostAudioActive {
            Button(session.audioMuted ? "Unmute Audio" : "Mute Audio",
                   systemImage: session.audioMuted ? "speaker.wave.2" : "speaker.slash") {
                session.toggleAudioMute()
            }
        }
        if session.hostSupportsUDP {
            Toggle(isOn: Binding(get: { session.udpVideoRequested }, set: { _ in session.toggleUDPVideo() })) {
                Label("UDP Video (Low-Loss)", systemImage: "bolt.horizontal")
            }
        }
        Toggle(isOn: $detailsExpanded) { Label("Video Diagnostics", systemImage: "info.circle") }
        Button("Hide Controls", systemImage: "eye.slash", action: onHideControls)
    }
}

private struct ViewerSessionBarRow: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let compact: Bool
    let labelMode: ViewerToolLabelMode
    var showsState: Bool = true
    let isCompactWidth: Bool
    let savedHostsBusy: Bool
    @Binding var panning: Bool
    @Binding var keyboardPanelShown: Bool
    @Binding var detailsExpanded: Bool
    let platform: ViewerSessionPlatform
    let onSaveCurrentMac: () -> Void
    let onHideControls: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let liveStatusText = session.connected ? "Connected" : session.state
        let tight = compact || labelMode == .iconsOnly
        let activeColor = EightRemoteStyle.activeTint(for: colorScheme)
        HStack(spacing: tight ? 6 : 8) {
            HStack(spacing: 7) {
                EightRemoteStatusDot(tone: viewerTone, overrideColor: viewerLiveStatusDotColor(session: session), size: 15)
                if showsState {
                    Text(liveStatusText)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(session.state)

            Divider().frame(height: 18).opacity(0.6)

            if compact {
                Menu {
                    ViewerSessionToolMenu(
                        session: session,
                        panning: $panning,
                        keyboardPanelShown: $keyboardPanelShown,
                        detailsExpanded: $detailsExpanded,
                        platform: platform,
                        onHideControls: onHideControls
                    )
                } label: {
                    Label("Controls", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(EightRemoteStyle.insetSurface(for: colorScheme),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
                Toggle(isOn: $keyboardPanelShown) {
                    Image(systemName: "keyboard")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 34, height: 30)
                }
                .toggleStyle(.button)
                .buttonStyle(.plain)
                .background(
                    keyboardPanelShown ? EightRemoteStyle.accent.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(keyboardPanelShown ? activeColor.opacity(0.5) : .clear, lineWidth: 1)
                )
                .foregroundStyle(keyboardPanelShown ? activeColor : .primary)
                .help("Keyboard")
            } else {
                ViewerSessionToolButtons(
                    session: session,
                    labelMode: labelMode,
                    isCompactWidth: isCompactWidth,
                    panning: $panning,
                    keyboardPanelShown: $keyboardPanelShown,
                    platform: platform
                )
            }

            Spacer(minLength: 4)

            ViewerSaveHostButton(session: session, disabled: savedHostsBusy, onSave: onSaveCurrentMac)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(5)
                .fixedSize()
                .help("Save Host")

            Button(action: session.disconnect) {
                Text(session.reconnectPending ? "Cancel" : "Disconnect")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(EightRemotePressButtonStyle())
            .fixedSize()

            Button(action: onHideControls) {
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: 30, height: 30)
                    .background(EightRemoteStyle.insetSurface(for: colorScheme), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(EightRemotePressButtonStyle())
            .accessibilityLabel("Hide Controls")
            .help("Hide Controls")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

private struct ViewerSessionBar: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let isCompactWidth: Bool
    let savedHostsBusy: Bool
    @Binding var panning: Bool
    @Binding var keyboardPanelShown: Bool
    @Binding var detailsExpanded: Bool
    let platform: ViewerSessionPlatform
    let onSaveCurrentMac: () -> Void
    let onHideControls: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(compact: false, labelMode: .all)
            row(compact: false, labelMode: .core)
            row(compact: false, labelMode: .iconsOnly)
            row(compact: true, labelMode: .iconsOnly)
            row(compact: true, labelMode: .iconsOnly, showsState: false)
        }
    }

    private func row(compact: Bool, labelMode: ViewerToolLabelMode, showsState: Bool = true) -> some View {
        ViewerSessionBarRow(
            session: session,
            viewerTone: viewerTone,
            compact: compact,
            labelMode: labelMode,
            showsState: showsState,
            isCompactWidth: isCompactWidth,
            savedHostsBusy: savedHostsBusy,
            panning: $panning,
            keyboardPanelShown: $keyboardPanelShown,
            detailsExpanded: $detailsExpanded,
            platform: platform,
            onSaveCurrentMac: onSaveCurrentMac,
            onHideControls: onHideControls
        )
    }
}

private struct ViewerKeycapButton: View {
    var label: String? = nil
    var systemImage: String? = nil
    var accessibility: String? = nil
    var fillWidth: Bool = false
    var compactPill: Bool = false
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Group {
                if let label {
                    Text(label)
                        .font((compactPill ? Font.caption : Font.subheadline).weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, label.count <= 2 ? 10 : 11)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 10)
                }
            }
            .frame(minWidth: compactPill ? nil : 36,
                   maxWidth: fillWidth ? .infinity : nil,
                   minHeight: compactPill ? 30 : 36)
            .background(EightRemoteStyle.insetSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: compactPill ? 8 : 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: compactPill ? 8 : 9, style: .continuous)
                .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: compactPill ? 8 : 9, style: .continuous))
        }
        .buttonStyle(EightRemotePressButtonStyle())
        .accessibilityLabel(accessibility ?? label ?? "")
    }
}

private struct ViewerModifierKeyButton: View {
    let label: String
    let mask: UInt64
    let accessibility: String
    @Binding var stickyModifiers: UInt64
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let active = stickyModifiers & mask != 0
        let activeColor = EightRemoteStyle.activeTint(for: colorScheme)
        Button {
            if active { stickyModifiers &= ~mask } else { stickyModifiers |= mask }
        } label: {
            Text(label)
                .font(.caption.weight(.semibold))
                .frame(minWidth: 30, minHeight: 30)
                .background(
                    active ? EightRemoteStyle.accent.opacity(0.18) : EightRemoteStyle.insetSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(active ? activeColor.opacity(0.55) : EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1)
                )
                .foregroundStyle(active ? activeColor : .primary)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(EightRemotePressButtonStyle())
        .accessibilityLabel(accessibility)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct ViewerSpecialKeysRow: View {
    let isCompactWidth: Bool
    let fillWidth: Bool
    let onPressKey: (UInt16) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ViewerKeycapButton(label: "Esc", fillWidth: fillWidth) { onPressKey(53) }
            ViewerKeycapButton(label: "Tab", fillWidth: fillWidth) { onPressKey(48) }
            ViewerKeycapButton(label: isCompactWidth ? nil : "Return",
                               systemImage: isCompactWidth ? "return" : nil,
                               accessibility: "Return", fillWidth: fillWidth) { onPressKey(36) }
            ViewerKeycapButton(label: isCompactWidth ? nil : "Delete",
                               systemImage: isCompactWidth ? "delete.left" : nil,
                               accessibility: "Backspace", fillWidth: fillWidth) { onPressKey(51) }
            ViewerKeycapButton(label: "←", accessibility: "Left arrow", fillWidth: fillWidth) { onPressKey(123) }
            ViewerKeycapButton(label: "↑", accessibility: "Up arrow", fillWidth: fillWidth) { onPressKey(126) }
            ViewerKeycapButton(label: "↓", accessibility: "Down arrow", fillWidth: fillWidth) { onPressKey(125) }
            ViewerKeycapButton(label: "→", accessibility: "Right arrow", fillWidth: fillWidth) { onPressKey(124) }
        }
    }
}

private struct ViewerShortcutKeysRow: View {
    let session: ViewerSession
    @Binding var stickyModifiers: UInt64
    let onPasteClipboard: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ViewerModifierKeyButton(label: "⌘", mask: 0x100000, accessibility: "Command", stickyModifiers: $stickyModifiers)
                ViewerModifierKeyButton(label: "⌥", mask: 0x080000, accessibility: "Option", stickyModifiers: $stickyModifiers)
                ViewerModifierKeyButton(label: "⌃", mask: 0x040000, accessibility: "Control", stickyModifiers: $stickyModifiers)
                ViewerModifierKeyButton(label: "⇧", mask: 0x020000, accessibility: "Shift", stickyModifiers: $stickyModifiers)
                Divider().frame(height: 18).opacity(0.6).padding(.horizontal, 2)
                ViewerKeycapButton(label: "⌘Tab", compactPill: true) { session.press(48, modifiers: 0x100000) }
                ViewerKeycapButton(label: "⌘Space", compactPill: true) { session.press(49, modifiers: 0x100000) }
                ViewerKeycapButton(label: "⌘C", compactPill: true) { session.press(8, modifiers: 0x100000) }
                ViewerKeycapButton(label: "⌘V", compactPill: true) { session.press(9, modifiers: 0x100000) }
                ViewerKeycapButton(label: "⌘Z", compactPill: true) { session.press(6, modifiers: 0x100000) }
                ViewerKeycapButton(label: "⌘W", compactPill: true) { session.press(13, modifiers: 0x100000) }
                Button(action: onPasteClipboard) {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(EightRemoteStyle.insetSurface(for: colorScheme),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .help("Paste local clipboard to host")
            }
        }
    }
}

private struct ViewerKeyboardDrawer: View {
    let session: ViewerSession
    let isCompactWidth: Bool
    let remoteInputEnabled: Bool
    @Binding var shortcutsShown: Bool
    @Binding var stickyModifiers: UInt64
    @Binding var text: String
    var textFocused: FocusState<Bool>.Binding
    @Binding var pendingLocalFocus: Bool
    let platform: ViewerSessionPlatform
    let onPasteClipboard: () -> Void
    let onSendText: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let rowHeight: CGFloat = isCompactWidth ? 34 : 38
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    ViewerSpecialKeysRow(isCompactWidth: isCompactWidth, fillWidth: true, onPressKey: pressKey)
                    ScrollView(.horizontal, showsIndicators: false) {
                        ViewerSpecialKeysRow(isCompactWidth: isCompactWidth, fillWidth: false, onPressKey: pressKey)
                    }
                }
                .disabled(!remoteInputEnabled)
                #if os(iOS)
                if !isCompactWidth {
                    hardwareKeyboardSwitch
                        .disabled(!remoteInputEnabled)
                        .opacity(remoteInputEnabled ? 1 : 0.45)
                }
                #endif
            }
            if shortcutsShown {
                ViewerShortcutKeysRow(session: session, stickyModifiers: $stickyModifiers, onPasteClipboard: onPasteClipboard)
                    .disabled(!remoteInputEnabled)
            }
            HStack(spacing: 8) {
                TextField("Text to send", text: $text)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .frame(minHeight: rowHeight)
                    .background(EightRemoteStyle.wellSurface(for: colorScheme),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
                    .focused(textFocused)
                    .onSubmit(onSendText)
                    #if DEBUG && os(iOS)
                    .onAppear {
                        if pendingLocalFocus {
                            pendingLocalFocus = false
                            textFocused.wrappedValue = true
                        }
                    }
                    #endif
                #if os(iOS)
                if isCompactWidth {
                    compactHardwareKeyboardButton
                        .opacity(remoteInputEnabled ? 1 : 0.45)
                }
                #endif
                shortcutsToggleButton
                Button(action: onSendText) {
                    Text("Send")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, isCompactWidth ? 14 : 18)
                        .frame(minHeight: rowHeight)
                        .background(EightRemoteStyle.accent,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .disabled(text.isEmpty)
                .opacity(text.isEmpty ? 0.5 : 1)
            }
            .disabled(!remoteInputEnabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func pressKey(_ code: UInt16) {
        if stickyModifiers != 0 {
            session.press(code, modifiers: stickyModifiers)
            stickyModifiers = 0
        } else {
            session.press(code)
        }
    }

    private var shortcutsToggleButton: some View {
        let highlighted = shortcutsShown || stickyModifiers != 0
        let activeColor = EightRemoteStyle.activeTint(for: colorScheme)
        let fill: Color = highlighted ? EightRemoteStyle.accent.opacity(0.18) : EightRemoteStyle.insetSurface(for: colorScheme)
        let border: Color = highlighted ? activeColor.opacity(0.55) : EightRemoteStyle.cardBorder(for: colorScheme)
        let fg: Color = highlighted ? activeColor : .primary
        return Button {
            shortcutsShown.toggle()
        } label: {
            Text("⌘")
                .font(.subheadline.weight(.semibold))
                .frame(width: 34, height: isCompactWidth ? 34 : 38)
                .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(border, lineWidth: 1))
                .foregroundStyle(fg)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(EightRemotePressButtonStyle())
        .accessibilityLabel("Shortcuts and clipboard")
        .accessibilityAddTraits(shortcutsShown ? .isSelected : [])
        .help("Shortcuts and Paste")
    }

    #if os(iOS)
    private var hardwareKeyboardSwitch: some View {
        HStack(spacing: 8) {
            Text("Hardware\nkeyboard")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize()
            Toggle("Hardware keyboard", isOn: Binding(
                get: { platform.hardwareKeyboardActive },
                set: { enabled in
                    if enabled {
                        platform.onRequestHardwareKeyboard()
                    } else {
                        platform.onResignHardwareKeyboard()
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .accessibilityHint("Sends physical keyboard input to the connected host.")
        }
        .fixedSize()
    }

    private var compactHardwareKeyboardButton: some View {
        let active = platform.hardwareKeyboardActive
        let activeColor = EightRemoteStyle.activeTint(for: colorScheme)
        let fill: Color = active ? EightRemoteStyle.accent.opacity(0.18) : EightRemoteStyle.insetSurface(for: colorScheme)
        let border: Color = active ? activeColor.opacity(0.55) : EightRemoteStyle.cardBorder(for: colorScheme)
        let fg: Color = active ? activeColor : .primary
        return Button {
            if active { platform.onResignHardwareKeyboard() } else { platform.onRequestHardwareKeyboard() }
        } label: {
            Image(systemName: "keyboard")
                .font(.subheadline.weight(.medium))
                .frame(width: 34, height: 34)
                .background(fill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(border, lineWidth: 1))
                .foregroundStyle(fg)
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(EightRemotePressButtonStyle())
        .accessibilityLabel("Hardware keyboard")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
    #endif
}

private struct ViewerTelemetryFooter: View {
    @ObservedObject var session: ViewerSession
    let isCompactWidth: Bool
    @Binding var detailsExpanded: Bool

    var body: some View {
        let usesAV = viewerUsesAVRenderer()
        let shown = session.rates.displayedFPS.formatted(.number.precision(.fractionLength(0)))
        let decoded = session.rates.decodedFPS.formatted(.number.precision(.fractionLength(0)))
        let bitrate = session.rates.videoMbps.formatted(.number.precision(.fractionLength(1)))
        let decodeTime = session.rates.meanDecodeMs.formatted(.number.precision(.fractionLength(1)))
        let resolution = session.videoDimensions.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "Waiting for video"
        let screen = session.maximumDisplayFPS.map { " · \($0) Hz" } ?? ""
        let pingSuffix = (!isCompactWidth ? session.pingMs.map { " · ping \(Int($0.rounded())) ms" } : nil) ?? ""
        let accessibleScreen = session.maximumDisplayFPS.map { ", screen maximum \($0) hertz" } ?? ""
        let fpsLabel = usesAV ? "\(decoded) decoded fps" : "\(shown) shown fps"
        let compactFPS = "\(usesAV ? decoded : shown) fps"
        let codec = session.activeCodec.map { "\($0.label) · " } ?? ""
        let summaryText = "\(resolution) · \(!isCompactWidth ? codec : "")\(isCompactWidth ? compactFPS : fpsLabel) · \(bitrate) Mbps · decode \(decodeTime) ms\(screen)\(pingSuffix)"
        let presentMean = session.rates.meanPresentationMs.formatted(.number.precision(.fractionLength(1)))
        let presentMax = session.rates.maximumPresentationMs.formatted(.number.precision(.fractionLength(1)))
        let presentGaps = session.rates.presentationGaps.formatted()
        let diagScreen = session.maximumDisplayFPS.map { " · screen \($0) Hz" } ?? ""
        let route = session.routeBadge.map { " · route \($0)" } ?? ""
        let udpBadge = session.udpVideoActive ? " · UDP" : ""
        let audioBadge = session.hostAudioActive ? (session.audioMuted ? " · Muted" : " · Audio") : ""
        let padBadge = (session.gamepadBackendReady && session.connectedGamepadCount > 0) ? " · Pad ×\(session.connectedGamepadCount)" : ""
        let extraBadges = isCompactWidth ? "" : "\(udpBadge)\(audioBadge)\(padBadge)"

        VStack(alignment: .leading, spacing: 0) {
            Button {
                detailsExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Text(summaryText + extraBadges)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Image(systemName: detailsExpanded ? "chevron.up" : "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(resolution), \(fpsLabel), \(bitrate) megabits per second of video, mean decode \(decodeTime) milliseconds\(accessibleScreen)")
            .accessibilityHint("Shows or hides detailed video diagnostics.")

            if detailsExpanded {
                let diagTransport: String = {
                    if session.udpVideoActive { return " · UDP" }
                    if session.hostSupportsUDP && !session.udpVideoRequested { return " · TCP (UDP off)" }
                    if session.hostSupportsUDP && session.udpVideoRequested { return " · TCP (UDP pending)" }
                    return " · TCP"
                }()
                Divider().opacity(0.45)
                VStack(alignment: .leading, spacing: 3) {
                    if usesAV {
                        Text("\(codec)Decode \(decodeTime) ms\(diagScreen)\(route)\(diagTransport)\(audioBadge)\(padBadge)")
                        Text("Display timing unavailable.")
                    } else {
                        Text("\(codec)\(decoded) decoded fps · decode \(decodeTime) ms\(diagScreen)\(route)\(diagTransport)\(audioBadge)\(padBadge)")
                        Text("Present \(presentMean) ms avg / \(presentMax) ms max · \(presentGaps) gaps >25 ms")
                            .accessibilityLabel("Texture ready to presentation, \(presentMean) milliseconds average, \(presentMax) maximum, \(presentGaps) gaps over 25 milliseconds")
                    }
                    if session.udpVideoActive || session.udpFECRecoveredCount > 0 || session.udpDroppedFrames > 0 {
                        if session.udpDroppedFrames > 0 {
                            Text("UDP FEC recovered \(session.udpFECRecoveredCount) · dropped \(session.udpDroppedFrames) (exp \(session.udpDropExpired) reo \(session.udpDropReorder) unr \(session.udpDropUnrec) ooo \(session.udpDropOOO) dec \(session.udpDropDecode))")
                        } else {
                            Text("UDP FEC recovered \(session.udpFECRecoveredCount) · dropped 0")
                        }
                    }
                    let maxDecodeGap = session.rates.maximumDecodeGapMs.formatted(.number.precision(.fractionLength(0)))
                    let maxSrcGap = session.rates.maximumSourceGapMs.formatted(.number.precision(.fractionLength(0)))
                    Text("Decode gap \(maxDecodeGap) ms (src \(maxSrcGap) ms) · \(session.rates.decodeGapsOver40Ms) >40 ms · IDR \(session.tcpKeyframeCount) · kfReq \(session.udpKeyframeReqCount)")
                    if let pc = session.hostTelemetry {
                        let pcFps = pc.fps.formatted(.number.precision(.fractionLength(0)))
                        let pcCap = pc.capMaxMs.formatted(.number.precision(.fractionLength(1)))
                        let pcEnc = pc.encMaxMs.formatted(.number.precision(.fractionLength(1)))
                        let pcWait = pc.creditWaitMaxMs.formatted(.number.precision(.fractionLength(1)))
                        let pcGap = pc.hostGapMaxMs.formatted(.number.precision(.fractionLength(0)))
                        Text("PC \(pcFps) fps · cap \(pcCap) ms · enc \(pcEnc) ms · wait \(pcWait) ms · gap \(pcGap) ms · prio \(pc.gpuPrio ? 1 : 0)")
                    }
                    if !session.scrollDiag.isEmpty {
                        Text("Scroll · \(session.scrollDiag)")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }
}

private struct ViewerSessionErrors: View {
    let sessionError: String?
    let savedHostsError: String?
    let savedHostsBusy: Bool
    let onReloadSavedHosts: () -> Void

    var body: some View {
        if let sessionError {
            Label(sessionError, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .frame(maxWidth: 520, alignment: .leading)
                .padding(10)
                .eightRemoteFloatingPanel(radius: 12)
        }
        if let savedHostsError {
            HStack {
                Label(savedHostsError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Spacer()
                Button("Reload Saved Hosts", action: onReloadSavedHosts)
                    .disabled(savedHostsBusy)
            }
            .font(.callout)
            .frame(maxWidth: 520)
            .padding(10)
            .eightRemoteFloatingPanel(radius: 12)
        }
    }
}

private struct ViewerCollapsedPill: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let isCompactWidth: Bool
    let containerSize: CGSize
    @Binding var hiddenPillOffset: CGSize
    let onShowControls: () -> Void
    @GestureState private var hiddenPillDrag: CGSize = .zero

    var body: some View {
        let usesAV = viewerUsesAVRenderer()
        let displayedFPS = Int((usesAV ? session.rates.decodedFPS : session.rates.displayedFPS).rounded())
        let liveOffset = viewerClampedPillOffset(
            CGSize(width: hiddenPillOffset.width + hiddenPillDrag.width,
                   height: hiddenPillOffset.height + hiddenPillDrag.height),
            in: containerSize
        )
        Button(action: onShowControls) {
            HStack(spacing: 8) {
                EightRemoteStatusDot(tone: viewerTone, overrideColor: viewerLiveStatusDotColor(session: session), size: 15)
                if !isCompactWidth {
                    Text(session.connected ? "Connected" : session.state)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                if session.connected {
                    Text("\(displayedFPS) fps")
                        .font(.subheadline.weight(isCompactWidth ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(isCompactWidth ? .primary : .secondary)
                }
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .eightRemoteFloatingPill()
        }
        .buttonStyle(EightRemotePressButtonStyle())
        .accessibilityLabel("Show controls")
        .padding(.top, 10)
        .offset(x: liveOffset.width, y: liveOffset.height)
        .gesture(
            DragGesture(minimumDistance: 6)
                .updating($hiddenPillDrag) { value, state, _ in
                    state = value.translation
                }
                .onEnded { value in
                    let candidate = CGSize(width: hiddenPillOffset.width + value.translation.width,
                                           height: hiddenPillOffset.height + value.translation.height)
                    hiddenPillOffset = viewerClampedPillOffset(candidate, in: containerSize)
                }
        )
    }
}

private struct ViewerSessionHUD: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let isCompactWidth: Bool
    let savedHostsBusy: Bool
    let savedHostsError: String?
    @Binding var panning: Bool
    @Binding var controlsHidden: Bool
    @Binding var keyboardPanelShown: Bool
    @Binding var shortcutsShown: Bool
    @Binding var stickyModifiers: UInt64
    @Binding var detailsExpanded: Bool
    @Binding var text: String
    var textFocused: FocusState<Bool>.Binding
    @Binding var pendingLocalFocus: Bool
    let platform: ViewerSessionPlatform
    let onSaveCurrentMac: () -> Void
    let onReloadSavedHosts: () -> Void
    let onPasteClipboardToMac: () -> Void
    let onSendText: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                ViewerSessionBar(
                    session: session,
                    viewerTone: viewerTone,
                    isCompactWidth: isCompactWidth,
                    savedHostsBusy: savedHostsBusy,
                    panning: $panning,
                    keyboardPanelShown: $keyboardPanelShown,
                    detailsExpanded: $detailsExpanded,
                    platform: platform,
                    onSaveCurrentMac: onSaveCurrentMac,
                    onHideControls: {
                        textFocused.wrappedValue = false
                        controlsHidden = true
                    }
                )
                if keyboardPanelShown {
                    Divider().opacity(0.6)
                    ViewerKeyboardDrawer(
                        session: session,
                        isCompactWidth: isCompactWidth,
                        remoteInputEnabled: !panning,
                        shortcutsShown: $shortcutsShown,
                        stickyModifiers: $stickyModifiers,
                        text: $text,
                        textFocused: textFocused,
                        pendingLocalFocus: $pendingLocalFocus,
                        platform: platform,
                        onPasteClipboard: onPasteClipboardToMac,
                        onSendText: onSendText
                    )
                }
                Divider().opacity(0.6)
                ViewerTelemetryFooter(session: session, isCompactWidth: isCompactWidth, detailsExpanded: $detailsExpanded)
            }
            .eightRemoteFloatingPanel(radius: 18)

            ViewerSessionErrors(
                sessionError: session.error,
                savedHostsError: savedHostsError,
                savedHostsBusy: savedHostsBusy,
                onReloadSavedHosts: onReloadSavedHosts
            )
        }
        .frame(maxWidth: 720)
    }
}

private struct ViewerSessionView: View {
    @ObservedObject var session: ViewerSession
    let viewerTone: EightRemoteStatusTone
    let isCompactWidth: Bool
    let savedHostsBusy: Bool
    let savedHostsError: String?
    let showingNameEdit: Bool
    @Binding var panning: Bool
    @Binding var controlsHidden: Bool
    @Binding var keyboardPanelShown: Bool
    @Binding var shortcutsShown: Bool
    @Binding var stickyModifiers: UInt64
    @Binding var hiddenPillOffset: CGSize
    @Binding var detailsExpanded: Bool
    @Binding var text: String
    var textFocused: FocusState<Bool>.Binding
    @Binding var pendingLocalFocus: Bool
    let platform: ViewerSessionPlatform
    let onSaveCurrentMac: () -> Void
    let onReloadSavedHosts: () -> Void
    let onPasteClipboardToMac: () -> Void
    let onSendText: () -> Void
    @State private var sessionViewSize: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black
            if let renderer = session.renderer {
                #if os(iOS)
                RemoteSurface(
                    session: session, renderer: renderer, panning: panning,
                    trackpadMode: platform.trackpadMode,
                    relativeMouseMode: platform.relativeMouseMode,
                    pointerLockRequested: platform.relativeMouseMode && session.connected
                        && session.hostSupportsRelativeMouse && !panning && !showingNameEdit
                        && !keyboardPanelShown && !textFocused.wrappedValue && !platform.inviteFocused,
                    controlsHidden: controlsHidden, zoom: session.zoom,
                    keyboardFocusRequest: platform.keyboardFocusRequest,
                    keyboardResignRequest: platform.keyboardResignRequest,
                    isKeyboardFocusCurrent: { request in
                        platform.keyboardFocusRequest == request && !showingNameEdit && !panning
                            && session.connected
                    },
                    canApplyKeyboardFocus: { !textFocused.wrappedValue && !platform.inviteFocused },
                    canAutoFocusHardwareKeyboard: {
                        !platform.hardwareKeyboardUserDisabled && !showingNameEdit
                            && !textFocused.wrappedValue && !platform.inviteFocused
                    },
                    onHardwareKeyboardChanged: { active in
                        platform.hardwareKeyboardActive = active
                        if active { platform.hardwareKeyboardUserDisabled = false }
                    },
                    onPointerLockChanged: { locked in
                        platform.pointerLockActive = locked
                    }
                )
                #if DEBUG
                .onAVCheckControlsHidden { hidden in controlsHidden = hidden }
                .onAVFocusCheckAction { action in
                    switch action {
                    case .requestRemote:
                        platform.onRequestHardwareKeyboard()
                    case .focusLocal:
                        // The local text field lives in the Keyboard panel; focus it once it exists.
                        if keyboardPanelShown {
                            textFocused.wrappedValue = true
                        } else {
                            pendingLocalFocus = true
                            keyboardPanelShown = true
                        }
                    case .clearLocal:
                        pendingLocalFocus = false
                        textFocused.wrappedValue = false
                    }
                }
                #endif
                .persistentSystemOverlays(platform.relativeMouseMode ? .hidden : .automatic)
                #else
                RemoteSurface(session: session, renderer: renderer, panning: panning)
                #endif
            }
            if session.videoDimensions == nil {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Waiting for the first frame…").foregroundStyle(.white.opacity(0.8))
                }
                .allowsHitTesting(false)
            }
            #if os(iOS)
            if !platform.relativeMouseMode {
                LocalCursorOverlay(session: session, cursor: session.cursorModel,
                                   showFallbackCursor: platform.trackpadMode && !panning)
                    .allowsHitTesting(false)
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { sessionViewSize = proxy.size }
                    .onChange(of: proxy.size) { _, newSize in
                        sessionViewSize = newSize
                        hiddenPillOffset = viewerClampedPillOffset(hiddenPillOffset, in: newSize)
                    }
            }
        )
        .accessibilityLabel("Remote display")
        .overlay(alignment: .top) {
            if !controlsHidden {
                ViewerSessionHUD(
                    session: session,
                    viewerTone: viewerTone,
                    isCompactWidth: isCompactWidth,
                    savedHostsBusy: savedHostsBusy,
                    savedHostsError: savedHostsError,
                    panning: $panning,
                    controlsHidden: $controlsHidden,
                    keyboardPanelShown: $keyboardPanelShown,
                    shortcutsShown: $shortcutsShown,
                    stickyModifiers: $stickyModifiers,
                    detailsExpanded: $detailsExpanded,
                    text: $text,
                    textFocused: textFocused,
                    pendingLocalFocus: $pendingLocalFocus,
                    platform: platform,
                    onSaveCurrentMac: onSaveCurrentMac,
                    onReloadSavedHosts: onReloadSavedHosts,
                    onPasteClipboardToMac: onPasteClipboardToMac,
                    onSendText: onSendText
                )
                .padding(12)
            }
        }
        .overlay(alignment: .top) {
            if controlsHidden {
                ZStack(alignment: .top) {
                    ViewerCollapsedPill(
                        session: session,
                        viewerTone: viewerTone,
                        isCompactWidth: isCompactWidth,
                        containerSize: sessionViewSize,
                        hiddenPillOffset: $hiddenPillOffset,
                        onShowControls: { controlsHidden = false }
                    )
                    ViewerSessionErrors(
                        sessionError: session.error,
                        savedHostsError: savedHostsError,
                        savedHostsBusy: savedHostsBusy,
                        onReloadSavedHosts: onReloadSavedHosts
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 56)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            if panning {
                #if os(iOS)
                let reach = "Taps don't reach the host."
                #else
                let reach = "Clicks don't reach the host."
                #endif
                Text(controlsHidden ? "Pan mode: drag to move the picture. " + reach : "Drag to pan.")
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .eightRemoteFloatingPanel(radius: 12)
                    .padding(16)
                    .allowsHitTesting(false)
            } else {
                #if os(iOS)
                if platform.relativeMouseMode && !platform.pointerLockActive {
                    Text("Game Mouse · tap screen or use Full Screen (not Stage Manager) for 360° lock")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .eightRemoteFloatingPanel(radius: 12)
                        .padding(16)
                        .allowsHitTesting(false)
                } else if platform.relativeMouseMode && platform.pointerLockActive && !controlsHidden {
                    Text("Game Mouse locked (360°) · Esc for menu · tap Game Mouse to unlock")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .eightRemoteFloatingPanel(radius: 12)
                        .padding(16)
                        .allowsHitTesting(false)
                } else if platform.trackpadMode && !controlsHidden {
                    Text("Trackpad · 1 finger moves cursor · tap clicks · tap & hold drags")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .eightRemoteFloatingPanel(radius: 12)
                        .padding(16)
                        .allowsHitTesting(false)
                }
                #endif
            }
        }
    }
}

#if os(iOS)
private struct LocalCursorOverlay: View {
    @ObservedObject var session: ViewerSession
    @ObservedObject var cursor: LocalCursorModel
    let showFallbackCursor: Bool

    var body: some View {
        let _ = session.viewportRevision
        let _ = session.zoom
        GeometryReader { geometry in
            if let remote = session.videoDimensions,
               let point = cursor.point ?? (showFallbackCursor ? CGPoint(x: 0.5, y: 0.5) : nil),
               let rect = session.renderer?.currentViewport.imageRect(viewSize: geometry.size, remoteSize: remote),
               cursor.hostHidesCursor ? cursor.visible : showFallbackCursor {
                let x = rect.minX + point.x * rect.width
                let y = rect.minY + point.y * rect.height
                if x >= -24 && x <= geometry.size.width + 24 && y >= -24 && y <= geometry.size.height + 24 {
                    CursorGlyph(kind: cursor.hostHidesCursor ? cursor.kind : .crosshair,
                                subtle: !cursor.hostHidesCursor)
                        .position(x: x, y: y)
                }
            }
        }
    }
}

private struct CursorGlyph: View {
    let kind: LocalCursorKind
    let subtle: Bool

    var body: some View {
        Group {
            switch kind {
            case .arrow:
                ZStack {
                    PointerArrowShape()
                        .fill(Color.black.opacity(0.92))
                    PointerArrowShape()
                        .stroke(Color.white, lineWidth: 1.4)
                }
                .frame(width: 18, height: 22)
                .offset(x: 7, y: 9)
            case .iBeam:
                Image(systemName: "character.cursor.ibeam")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white, .black)
            case .pointingHand:
                Image(systemName: "hand.point.up.left.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.black)
                    .background(Circle().fill(.white.opacity(0.85)).padding(2))
                    .offset(x: 4, y: 6)
            case .openHand, .closedHand:
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.black)
                    .padding(2)
                    .background(Circle().fill(.white.opacity(0.85)))
            case .crosshair:
                ZStack {
                    Circle()
                        .strokeBorder(Color.white.opacity(subtle ? 0.8 : 0.95), lineWidth: 1.5)
                    Circle()
                        .strokeBorder(Color.black.opacity(subtle ? 0.6 : 0.85), lineWidth: 0.75)
                        .padding(1.2)
                    Circle()
                        .fill(subtle ? Color.accentColor : Color.white)
                        .frame(width: 3, height: 3)
                }
                .frame(width: 16, height: 16)
            case .resizeEW:
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(3)
                    .background(Capsule().fill(.white.opacity(0.9)))
            case .resizeNS:
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(3)
                    .background(Capsule().fill(.white.opacity(0.9)))
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
    }
}

private struct PointerArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 1, y: rect.minY + 1))
        path.addLine(to: CGPoint(x: rect.minX + 1, y: rect.maxY - 4))
        path.addLine(to: CGPoint(x: rect.minX + 5.5, y: rect.maxY - 8))
        path.addLine(to: CGPoint(x: rect.minX + 9, y: rect.maxY - 1))
        path.addLine(to: CGPoint(x: rect.minX + 11.5, y: rect.maxY - 2))
        path.addLine(to: CGPoint(x: rect.minX + 8, y: rect.maxY - 9))
        path.addLine(to: CGPoint(x: rect.maxX - 3, y: rect.maxY - 9))
        path.closeSubpath()
        return path
    }
}

private struct QRInviteScannerSheet: View {
    private enum CameraPermission {
        case checking
        case authorized
        case denied
        case restricted
    }

    @Environment(\.dismiss) private var dismiss
    @State private var permission: CameraPermission = .checking
    @State private var cameraError: String?
    @State private var invalidScanWarning = false
    @State private var warningResetTask: Task<Void, Never>?
    @State private var torchAvailable = false
    @State private var torchEnabled = false

    let onValidScan: (String) -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch permission {
                case .checking:
                    ProgressView("Preparing camera…")
                case .authorized:
                    if let cameraError {
                        ContentUnavailableView(
                            "Camera Unavailable",
                            systemImage: "camera.metering.unknown",
                            description: Text(cameraError)
                        )
                    } else {
                        ZStack {
                            QRScannerCameraView(
                                torchEnabled: torchEnabled,
                                onValidScan: onValidScan,
                                onInvalidScan: showInvalidScanWarning,
                                onCameraError: { message in cameraError = message },
                                onTorchAvailabilityChanged: { available in torchAvailable = available },
                                onTorchStateChanged: { active in torchEnabled = active }
                            )
                            .ignoresSafeArea()

                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(.white.opacity(0.88), lineWidth: 2.5)
                                .frame(width: 240, height: 240)
                                .shadow(color: .black.opacity(0.35), radius: 6)
                                .allowsHitTesting(false)
                        }
                        .overlay(alignment: .bottom) {
                            Text(invalidScanWarning
                                 ? "Not an 8Remote invite QR code."
                                 : "Point the camera at the QR code in 8Remote on your host.")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(
                                    (invalidScanWarning ? Color.orange.opacity(0.92) : Color.black.opacity(0.72)),
                                    in: Capsule()
                                )
                                .padding(.horizontal, 24)
                                .padding(.bottom, 28)
                                .allowsHitTesting(false)
                        }
                    }
                case .denied:
                    ContentUnavailableView {
                        Label("Camera Access Needed", systemImage: "camera")
                    } description: {
                        Text("Allow camera access in Settings to scan an 8Remote pairing QR code.")
                    } actions: {
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") {
                                UIApplication.shared.open(settingsURL)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                case .restricted:
                    ContentUnavailableView(
                        "Camera Restricted",
                        systemImage: "camera.badge.ellipsis",
                        description: Text("Camera access is restricted on this device. Paste the invite text instead.")
                    )
                }
            }
            .navigationTitle("Scan 8Remote QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if permission == .authorized, cameraError == nil, torchAvailable {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            torchEnabled.toggle()
                        } label: {
                            Image(systemName: torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                        }
                        .accessibilityLabel(torchEnabled ? "Turn flashlight off" : "Turn flashlight on")
                    }
                }
            }
        }
        .task { await resolvePermission() }
        .onDisappear { warningResetTask?.cancel() }
    }

    private func resolvePermission() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permission = .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permission = granted ? .authorized : .denied
        case .denied:
            permission = .denied
        case .restricted:
            permission = .restricted
        @unknown default:
            permission = .restricted
        }
    }

    private func showInvalidScanWarning() {
        invalidScanWarning = true
        warningResetTask?.cancel()
        warningResetTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            invalidScanWarning = false
        }
    }
}

private struct QRScannerCameraView: UIViewControllerRepresentable {
    let torchEnabled: Bool
    let onValidScan: (String) -> Void
    let onInvalidScan: () -> Void
    let onCameraError: (String) -> Void
    let onTorchAvailabilityChanged: (Bool) -> Void
    let onTorchStateChanged: (Bool) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        updateCallbacks(controller)
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        updateCallbacks(uiViewController)
        uiViewController.setTorch(enabled: torchEnabled)
    }

    static func dismantleUIViewController(_ uiViewController: QRScannerViewController, coordinator: ()) {
        uiViewController.stopSession()
    }

    private func updateCallbacks(_ controller: QRScannerViewController) {
        controller.onValidScan = onValidScan
        controller.onInvalidScan = onInvalidScan
        controller.onCameraError = onCameraError
        controller.onTorchAvailabilityChanged = onTorchAvailabilityChanged
        controller.onTorchStateChanged = onTorchStateChanged
    }
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onValidScan: ((String) -> Void)?
    var onInvalidScan: (() -> Void)?
    var onCameraError: ((String) -> Void)?
    var onTorchAvailabilityChanged: ((Bool) -> Void)?
    var onTorchStateChanged: ((Bool) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.eightremote.qr-scanner")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var captureDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var configured = false
    private var hasScannedValidInvite = false
    private var lastInvalidNoticeNanoseconds: UInt64 = 0

    deinit {
        rotationObservation?.invalidate()
        let captureSession = session
        sessionQueue.async {
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        configureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        if let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview {
            applyPreviewRotation(angle)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.configured, !self.hasScannedValidInvite, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSession()
    }

    func setTorch(enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.captureDevice, device.hasTorch, device.isTorchAvailable else {
                if enabled {
                    DispatchQueue.main.async { self?.onTorchStateChanged?(false) }
                }
                return
            }
            let desired: AVCaptureDevice.TorchMode = enabled ? .on : .off
            guard device.torchMode != desired else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = desired
                device.unlockForConfiguration()
            } catch {
                DispatchQueue.main.async { self.onTorchStateChanged?(device.torchMode == .on) }
            }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let device = self.captureDevice, device.hasTorch, device.torchMode != .off {
                try? device.lockForConfiguration()
                device.torchMode = .off
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.onTorchStateChanged?(false) }
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video) else {
                DispatchQueue.main.async {
                    self.onCameraError?("No camera is available on this device.")
                }
                return
            }

            self.session.beginConfiguration()
            var succeeded = false
            defer {
                self.session.commitConfiguration()
                if succeeded {
                    self.configured = true
                    self.session.startRunning()
                }
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard self.session.canAddInput(input) else {
                    DispatchQueue.main.async {
                        self.onCameraError?("Could not start the camera input.")
                    }
                    return
                }
                self.session.addInput(input)

                let output = AVCaptureMetadataOutput()
                guard self.session.canAddOutput(output) else {
                    DispatchQueue.main.async {
                        self.onCameraError?("Could not configure QR code scanning.")
                    }
                    return
                }
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: self.sessionQueue)
                guard output.availableMetadataObjectTypes.contains(.qr) else {
                    DispatchQueue.main.async {
                        self.onCameraError?("QR code scanning is not supported on this camera.")
                    }
                    return
                }
                output.metadataObjectTypes = [.qr]
                self.captureDevice = device
                succeeded = true

                let torchAvailable = device.hasTorch && device.isTorchAvailable
                DispatchQueue.main.async { [weak self] in
                    guard let self, let previewLayer = self.previewLayer else { return }
                    self.onTorchAvailabilityChanged?(torchAvailable)
                    let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
                    self.rotationCoordinator = coordinator
                    self.rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                                   options: [.initial, .new]) { [weak self] coord, _ in
                        let angle = coord.videoRotationAngleForHorizonLevelPreview
                        DispatchQueue.main.async {
                            self?.applyPreviewRotation(angle)
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.onCameraError?("Could not access the camera.")
                }
            }
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !hasScannedValidInvite else { return }
        guard let qr = metadataObjects.first(where: { $0.type == .qr }) as? AVMetadataMachineReadableCodeObject,
              let raw = qr.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return
        }

        if raw.utf8.count <= 4096, (try? ConnectionInvite.parse(raw)) != nil {
            hasScannedValidInvite = true
            if let device = captureDevice, device.hasTorch, device.torchMode != .off {
                try? device.lockForConfiguration()
                device.torchMode = .off
                device.unlockForConfiguration()
            }
            session.stopRunning()
            DispatchQueue.main.async { [weak self] in
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self?.onTorchStateChanged?(false)
                self?.onValidScan?(raw)
            }
            return
        }

        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastInvalidNoticeNanoseconds >= 1_500_000_000 {
            lastInvalidNoticeNanoseconds = now
            DispatchQueue.main.async { [weak self] in
                self?.onInvalidScan?()
            }
        }
    }
}
#endif

#if DEBUG
private struct DebugQuicMediaProbeWindow: View {
    @StateObject private var probe = DebugQuicMediaClient()
    @Environment(\.scenePhase) private var phase
    @State private var started = false
    @State private var failed = false
    #if os(iOS)
    @State private var previousIdleTimer: Bool?
    #endif
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Synthetic QUIC recovery test").font(.title2)
            Text("Testing a recorded fixture with the hardware decoder. No screen sharing or remote input.")
            Text(failed ? "The diagnostic could not start." : probe.state)
            Button("Stop Test") { stop() }
        }
        .padding(24)
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .active && !started {
                started = true
                do {
                    try probe.start()
                    #if os(iOS)
                    previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
                    UIApplication.shared.isIdleTimerDisabled = true
                    #endif
                } catch { failed = true }
            } else if phase != .active && started { stop(reason: phase == .background ? .sceneBackground : .sceneInactive) }
        }
        .onDisappear { stop(reason: .viewDisappeared) }
    }
    private func stop(reason: DebugQuicMediaEndpoint.EndReason = .callerStopped) {
        probe.stop(reason: reason)
        #if os(iOS)
        if let previousIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimer
            self.previousIdleTimer = nil
        }
        #endif
    }
}

/// An explicit synthetic diagnostic never creates the ordinary saved-host session.
private struct DebugDatagramProbeWindow: View {
    @StateObject private var probe = DebugDatagramTransportClient()
    @Environment(\.scenePhase) private var phase
    @State private var started = false
    @State private var startFailed = false
    #if os(iOS)
    @State private var previousIdleTimer: Bool?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Synthetic QUIC datagram test").font(.title2)
            Text("No screen sharing or remote input. Measuring transport only.")
            Text(startFailed ? "The diagnostic could not start." : probe.state)
            Button("Stop Test") { stop() }
        }
        .padding(24)
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .active && !started {
                started = true
                do {
                    try probe.start()
                    #if os(iOS)
                    previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
                    UIApplication.shared.isIdleTimerDisabled = true
                    #endif
                } catch { startFailed = true }
            } else if phase != .active && started { stop() }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        probe.stop()
        #if os(iOS)
        if let previousIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimer
            self.previousIdleTimer = nil
        }
        #endif
    }
}
#endif

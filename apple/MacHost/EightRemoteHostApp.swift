import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

// BEGIN HostTerminationSignal
/// SIGTERM (`kill`, `killall`, a shutdown) would end the Host at once, before the quit path that
/// releases held remote input and clears a copied invite. The Host takes that path instead. A
/// second SIGTERM, or a quit that has not ended the process `fallbackSeconds` after the first,
/// ends it as SIGTERM would have, so a Host whose main thread hangs still ends. SIGKILL, a crash
/// and Force Quit cannot be caught; the next launch clears an invite copy they leave behind.
enum HostTerminationSignal {
    static let fallbackSeconds = 5

    /// Returns once the signal is watched. Until then SIGTERM still ends the process at once.
    static func install(fallbackSeconds: Int = fallbackSeconds,
                        quit: @escaping @MainActor () -> Void) -> DispatchSourceSignal {
        let queue = DispatchQueue(label: "8Remote.termination-signal")
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        let watched = DispatchSemaphore(value: 0)
        // Ignored only once the kernel reports the signal to the source, so it is never lost.
        source.setRegistrationHandler {
            signal(SIGTERM, SIG_IGN)
            watched.signal()
        }
        source.setEventHandler {
            // From here on SIGTERM ends the process again.
            signal(SIGTERM, SIG_DFL)
            queue.asyncAfter(deadline: .now() + .seconds(fallbackSeconds)) { _ = kill(getpid(), SIGTERM) }
            DispatchQueue.main.async { MainActor.assumeIsolated { quit() } }
        }
        source.resume()
        _ = watched.wait(timeout: .now() + .seconds(1))
        return source
    }
}
// END HostTerminationSignal

@MainActor
private final class HostAppDelegate: NSObject, NSApplicationDelegate {
    let session = HostSession()
    private var quitTimer: Timer?
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        HostLifecycleLog.record(.launched)
        terminationSignal = HostTerminationSignal.install {
            HostLifecycleLog.record(.terminationSignal)
            NSApp.terminate(nil)
        }
        // A Host that ended without its quit path may have left a copied invite.
        let leftovers = HostInvitePasteboard.clearLeftovers(.general)
        HostLifecycleLog.record(.inviteLeftovers, leftovers.count, leftovers.filter { $0 == .cleared }.count)
        #if DEBUG
        if ProcessInfo.processInfo.environment["EIGHTREMOTE_GUARDED_SCROLL_AUTOSTART"] == "1" {
            session.startGuardedScrollTrialIfRequested()
        } else {
            session.resumeSavedSharingIfRequested()
        }
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        HostLifecycleLog.record(.willTerminate, session.lifecycleStateBits)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        HostLifecycleLog.record(.shouldTerminate, session.lifecycleStateBits, quitTimer == nil ? 0 : 1)
        guard quitTimer == nil else { return .terminateLater }
        let deadline = ContinuousClock.now + .seconds(1)
        session.beginQuitDrain()
        guard session.isWaitingForQuitDrain else {
            HostLifecycleLog.record(.terminateNow, session.lifecycleStateBits)
            return .terminateNow
        }
        guard ContinuousClock.now < deadline else {
            HostLifecycleLog.record(.terminateNow, session.lifecycleStateBits, 1)
            session.finishQuitDrain()
            return .terminateNow
        }

        let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.quitTimer === timer,
                      !self.session.isWaitingForQuitDrain || ContinuousClock.now >= deadline else { return }
                HostLifecycleLog.record(.drainFinished, self.session.lifecycleStateBits,
                                        self.session.isWaitingForQuitDrain ? 1 : 0)
                timer.invalidate()
                self.quitTimer = nil
                self.session.finishQuitDrain()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        quitTimer = timer
        // Service the same deadline before and during AppKit's deferred-quit mode.
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        HostLifecycleLog.record(.deferred, session.lifecycleStateBits)
        return .terminateLater
    }
}

@main
struct EightRemoteHostApp: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var delegate
    @AppStorage("eightRemoteRole") private var role: EightRemoteRole = .host

    var body: some Scene {
        let session = delegate.session
        Window("8Remote", id: "host") {
            HostWorkspace(session: session, role: $role)
        }
        .commands { HostSharingCommands(session: session) }
        MenuBarExtra {
            HostMenuBarMenu(session: session)
        } label: {
            HostMenuBarLabel(session: session)
        }
    }
}

private struct HostMenuBarLabel: View {
    @ObservedObject var session: HostSession

    var body: some View {
        Image(systemName: session.sharing ? "dot.radiowaves.left.and.right" : "display")
            .accessibilityLabel(session.sharing ? "8Remote sharing active" : "8Remote idle")
    }
}

private struct HostMenuBarMenu: View {
    @ObservedObject var session: HostSession
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(session.state)
        Divider()
        if session.sharing {
            Button("Stop Sharing") { session.stopSharing() }
            if session.canControl && !session.syntheticVideoRequested {
                Toggle("Allow Remote Input", isOn: Binding(
                    get: { session.controlEnabled },
                    set: { session.setControlEnabled($0) }
                ))
            }
            if session.invite != nil {
                Button("Copy Invite") { session.copyInvite() }
            }
        } else {
            Button("Start Sharing") { session.start() }
                .disabled(session.resettingPairing || session.isQuitting)
        }
        Toggle("Keep Mac Awake While Sharing", isOn: Binding(
            get: { session.keepAwake },
            set: { session.setKeepAwake($0) }
        ))
        .disabled(session.isQuitting)
        Divider()
        Button("Open 8Remote") {
            openWindow(id: "host")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}

/// The mode bar over the Share (Host) or Connect (Client) page. The bar is locked while sharing or
/// while a viewer session is active, so a click on the other mode cannot end either one. Only the
/// bar observes the session: HostView must not be rebuilt by a parent on every session change, or
/// its one-second check timer would start over each time.
private struct HostWorkspace: View {
    let session: HostSession
    @Binding var role: EightRemoteRole
    @State private var viewerSessionActive = false

    var body: some View {
        VStack(spacing: 0) {
            HostModeBar(session: session, role: $role, viewerSessionActive: viewerSessionActive)
            switch role {
            case .host: HostView(session: session)
            case .client: ViewerWindow(sessionActive: $viewerSessionActive)
            }
        }
    }
}

private struct HostModeBar: View {
    @ObservedObject var session: HostSession
    @Binding var role: EightRemoteRole
    let viewerSessionActive: Bool

    var body: some View {
        EightRemoteRolePicker(role: $role, lockReason: role == .host
                              ? (session.sharing ? "Stop sharing to switch." : nil)
                              : (viewerSessionActive ? "End the session to switch." : nil))
    }
}

private struct HostSharingCommands: Commands {
    @ObservedObject var session: HostSession

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Stop Sharing") { session.stopSharing() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!session.sharing)
        }
    }
}

private struct HostView: View {
    @ObservedObject var session: HostSession
    @State private var confirmingPairingReset = false
    @State private var inviteCopied = false
    @State private var copyCount = 0
    @State private var addressCopied = false
    @State private var addressCopyCount = 0
    @State private var lastStartUptime: TimeInterval = 0
    @State private var permissionsExpanded = false
    @State private var videoExpanded = false
    @State private var connectionExpanded = false
    @State private var showingQR = false
    @AppStorage("hostShowsDetails") private var detailsExpanded = false
    // scripts/test-system-stop-wiring.sh pins these two declarations, the body right after them, and the
    // one-second check as the body's last modifier; the view's parts live in the extension below.
    @Environment(\.colorScheme) private var colorScheme
    private let permissionsTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                heroCard
                accordionCard
                EightRemoteHelpLinks()
            }
            .padding(18)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .background(EightRemoteStyle.pageCanvas(for: colorScheme))
        .tint(EightRemoteStyle.accent)
        .confirmationDialog("Reset reusable pairing?", isPresented: $confirmingPairingReset,
                            titleVisibility: .visible) {
            Button("Reset Pairing", role: .destructive) { session.resetPairing() }
        } message: {
            Text("This stops sharing and revokes saved invites. Pair your viewer again after starting sharing.")
        }
        .frame(minWidth: 420, idealWidth: 450, minHeight: 540)
        .onAppear { session.refreshPermissions() }
        .onDisappear { session.stopForClosedWindow() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            session.setControlEnabled(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            session.displayConfigurationChanged()
        }
        .onReceive(permissionsTimer) { _ in session.refreshPermissions() }
    }
}

private extension HostView {
    private var tone: EightRemoteStatusTone {
        HostStatusTone.of(state: session.state, sharing: session.sharing, resettingPairing: session.resettingPairing)
    }

    private var heroTitle: String {
        switch tone {
        case .idle where session.state == "Sharing off":
            return "Ready to share"
        case .live:
            return "Sharing your screen"
        default:
            return session.state
        }
    }

    private var heroSubtitle: String {
        switch tone {
        case .idle:
            return "No peer connected"
        case .working:
            return session.sharing ? "No peer connected" : "Updating sharing state"
        case .live:
            return session.state.contains("local network") ? "1 peer connected · local network" : "1 peer connected"
        case .attention:
            // Only Screen Recording blocks a start; Accessibility is optional (view only).
            return !session.canCapture ? "Grant required permissions below, then start sharing." : "Start sharing again when ready."
        }
    }

    private var permissionsMissing: Bool { !session.canCapture || !session.canControl }

    private var permissionsSummary: String {
        let granted = (session.canCapture ? 1 : 0) + (session.canControl ? 1 : 0)
        return "\(granted) of 2 granted"
    }

    private var activeAddressLabel: String {
        session.reusableConnection && !session.useRelay ? "Tailscale address" : "Local address"
    }

    private var activeAddressValue: String {
        if session.reusableConnection && !session.useRelay {
            let trimmed = session.tailscaleAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return session.displayedTailscaleAddress ?? "Unavailable"
        }
        return session.displayedLocalAddress
    }

    private var shortQualitySummary: String {
        session.streamQuality.shortLabel
    }

    private var videoSummary: String {
        let codecSuffix = session.preferHEVC && HostVideoEncoder.supportsHardwareHEVC ? " · HEVC" : ""
        return "\(shortQualitySummary) · \(session.streamFrameRate.label)\(codecSuffix)"
    }

    private var connectionSummary: String {
        if session.useRelay { return "Relay" }
        if session.reusableConnection {
            return session.allowLocalConnections ? "Tailscale · LAN" : "Tailscale"
        }
        return "Direct"
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                EightRemoteStatusDot(tone: tone, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(heroTitle)
                        .font(.headline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(heroSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            Divider().opacity(0.6)

            HStack(spacing: 8) {
                Text(activeAddressLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(activeAddressValue)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .textSelection(.enabled)
                if activeAddressValue != "Unavailable" {
                    Button {
                        copyAddress(activeAddressValue)
                    } label: {
                        Image(systemName: addressCopied ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(addressCopied ? .green : .secondary)
                            .padding(5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(EightRemotePressButtonStyle())
                    .accessibilityLabel("Copy address")
                    .help("Copy address")
                }
            }

            if session.sharing {
                HStack(spacing: 10) {
                    hostMetricTile(title: "Frames sent", row: .sentFrames)
                    hostMetricTile(title: "Input events", row: .executedInputs)
                }
            }

            if session.sharing {
                Button {
                    guard ProcessInfo.processInfo.systemUptime - lastStartUptime >= 0.45 else { return }
                    session.stopSharing()
                } label: {
                    Text("Stop Sharing")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(EightRemoteStyle.insetSurface(for: colorScheme),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(EightRemotePressButtonStyle())
            } else {
                Button {
                    lastStartUptime = ProcessInfo.processInfo.systemUptime
                    session.start()
                } label: {
                    Text("Start Sharing")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(EightRemoteStyle.accent,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .disabled(session.resettingPairing || session.isQuitting)
                .opacity(session.resettingPairing || session.isQuitting ? 0.55 : 1)
            }

            if let invite = session.invite {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pairing invite")
                                .font(.subheadline.weight(.medium))
                            Text(invite.persistentID == nil
                                 ? "One-shot access for this session."
                                 : "Reusable until Reset Pairing.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button(showingQR ? "Hide QR" : "QR Code", systemImage: "qrcode") {
                            showingQR.toggle()
                        }
                        .buttonStyle(.bordered)
                        Button(inviteCopied ? "Copied" : "Copy Invite") {
                            session.copyInvite()
                            inviteCopied = true
                            copyCount += 1
                            let copy = copyCount
                            Task {
                                try? await Task.sleep(for: .seconds(2))
                                if copyCount == copy { inviteCopied = false }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    if showingQR, let qr = qrImage(for: invite.url) {
                        VStack(alignment: .leading, spacing: 6) {
                            qr
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 168, height: 168)
                                .padding(8)
                                .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            Text("Scan locally with a trusted device. Never share this QR code publicly.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
                .background(EightRemoteStyle.insetSurface(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Divider().opacity(0.6)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow remote input")
                        .font(.subheadline.weight(.semibold))
                    if !session.canControl {
                        Text("Needs \(HostInputPermission.listName()) permission.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if session.syntheticVideoRequested {
                        Text("Not available in this test.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if session.inputEventFailed && !session.controlEnabled {
                        Text("Turned off: macOS could not create a keyboard or mouse event.")
                            .font(.caption)
                            .foregroundStyle(EightRemoteStatusTone.attention.color)
                    }
                }
                Spacer(minLength: 8)
                Toggle("Allow remote input", isOn: Binding(
                    get: { session.controlEnabled },
                    set: { session.setControlEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!session.sharing || !session.canControl || session.syntheticVideoRequested)
            }

            Divider().opacity(0.6)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep Mac awake while sharing")
                        .font(.subheadline.weight(.semibold))
                    Text("Prevents display and system idle sleep. Manual lock or sleep still stops sharing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("Keep Mac awake while sharing", isOn: Binding(
                    get: { session.keepAwake },
                    set: { session.setKeepAwake($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(session.isQuitting)
            }
        }
        .eightRemoteCard(radius: 16, padding: 18)
        .onChange(of: session.invite) { _, _ in
            inviteCopied = false
            showingQR = false
        }
    }

    private func hostMetricTile(title: String, row: HostSession.PresentationMetrics.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HostMetricValue(metrics: session.presentationMetrics, row: row)
                .font(.title2.weight(.bold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(EightRemoteStyle.wellSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
    }

    private func copyAddress(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        addressCopied = true
        addressCopyCount += 1
        let count = addressCopyCount
        Task {
            try? await Task.sleep(for: .seconds(2))
            if addressCopyCount == count { addressCopied = false }
        }
    }

    private var accordionCard: some View {
        VStack(spacing: 0) {
            accordionRow(
                title: "Permissions",
                summary: permissionsSummary,
                summaryColor: permissionsMissing ? .orange : .secondary,
                lockedOpen: permissionsMissing,
                isExpanded: Binding(
                    get: { permissionsMissing || permissionsExpanded },
                    set: { if !permissionsMissing { permissionsExpanded = $0 } }
                )
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    permissionRow("Screen Recording", granted: session.canCapture,
                                  purpose: "Required to share this Mac's screen.",
                                  request: session.requestCapturePermission, pane: "Privacy_ScreenCapture")
                    Divider().opacity(0.45)
                    permissionRow(HostInputPermission.listName(), granted: session.canControl,
                                  purpose: HostInputPermission.guidance(),
                                  request: session.requestControlPermission,
                                  pane: HostInputPermission.settingsPane())
                }
            }

            Divider().opacity(0.6).padding(.horizontal, 16)

            accordionRow(
                title: "Video",
                summary: videoSummary,
                isExpanded: $videoExpanded
            ) {
                videoContent
            }

            Divider().opacity(0.6).padding(.horizontal, 16)

            accordionRow(
                title: "Connection",
                summary: connectionSummary,
                isExpanded: $connectionExpanded
            ) {
                connectionContent
            }

            Divider().opacity(0.6).padding(.horizontal, 16)

            accordionRow(
                title: "Details",
                summary: session.sharing ? "Live diagnostics" : "Diagnostics",
                isExpanded: $detailsExpanded
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    HostSharingMetrics(metrics: session.presentationMetrics)
                    HostVideoMetrics(metrics: session.presentationMetrics,
                                     showBitrateTarget: session.supportsAdaptive60 && session.adaptive60,
                                     syntheticVideo: session.syntheticVideoRequested)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EightRemoteStyle.cardSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
        .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.045), radius: 10, y: 3)
    }

    private func accordionRow<Content: View>(
        title: String,
        summary: String,
        summaryColor: Color = .secondary,
        lockedOpen: Bool = false,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !lockedOpen else { return }
                isExpanded.wrappedValue.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(summaryColor)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded.wrappedValue {
                content()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .padding(.top, 2)
            }
        }
    }

    private func qrImage(for value: String) -> Image? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return Image(nsImage: NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)))
    }

    private func permissionRow(_ title: String, granted: Bool, purpose: String,
                               request: @escaping () -> Void, pane: String?) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline)
                if !granted {
                    Text(purpose).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            } else {
                HStack(spacing: 8) {
                    Button("Request", action: request)
                        .accessibilityLabel("Request \(title)")
                    Button("Open Settings") { session.openSettings(pane) }
                        .accessibilityLabel("Open Settings for \(title)")
                }
            }
        }
    }

    private var videoContent: some View {
        let quality = session.streamQuality.settings
        let bitrate = session.streamFrameRate.bitrate(base: quality.bitrate) / 1_000_000
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Stream quality").font(.subheadline)
                Spacer(minLength: 8)
                Picker("Stream quality", selection: Binding(
                    get: { session.streamQuality },
                    set: { session.setStreamQuality($0) }
                )) {
                    ForEach(HostStreamQuality.allCases) { quality in
                        Text(quality.rawValue).tag(quality)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(session.sharing)
            }
            HStack {
                Text("Target frame rate").font(.subheadline)
                Spacer(minLength: 8)
                Picker("Target frame rate", selection: Binding(
                    get: { session.streamFrameRate },
                    set: { session.setStreamFrameRate($0) }
                )) {
                    ForEach(HostFrameRate.allCases) { frameRate in
                        Text(frameRate.label).tag(frameRate)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(session.sharing)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lower latency").font(.subheadline)
                    Text("Prioritize faster response. Motion may be less even.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("Lower latency", isOn: Binding(
                    get: { session.lowerLatency },
                    set: { session.setLowerLatency($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prefer HEVC (H.265)").font(.subheadline)
                    Text("Smaller hardware-encoded frames when the viewer supports HEVC.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("Prefer HEVC (H.265)", isOn: Binding(
                    get: { session.preferHEVC },
                    set: { session.setPreferHEVC($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(session.sharing || !HostVideoEncoder.supportsHardwareHEVC)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Adaptive bitrate").font(.subheadline)
                    Text("Reduces video bitrate when the connection falls behind.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("Adaptive bitrate", isOn: Binding(
                    get: { session.adaptive60 },
                    set: { session.setAdaptive60($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(session.sharing)
            }
            if session.supportsFastNativeEncoder {
                HStack {
                    Text("Faster Native encoding").font(.subheadline)
                    Spacer(minLength: 8)
                    Toggle("Faster Native encoding", isOn: Binding(
                        get: { session.fastNativeEncoder },
                        set: { session.setFastNativeEncoder($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(session.sharing)
                    .help("Improve full-resolution throughput. This can use more network bandwidth.")
                }
            }
            Text("Up to \(quality.maxWidth.formatted()) × \(quality.maxHeight.formatted()), targeting \(bitrate) Mbps."
                 + (session.sharing ? " Stop sharing to change quality, frame rate, HEVC or Adaptive bitrate. Lower latency can change at any time." : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var connectionContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("This Mac on the local network").font(.subheadline)
                Spacer(minLength: 8)
                Text(session.displayedLocalAddress)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reusable connection over Tailscale").font(.subheadline)
                    Text("Saved viewers can reconnect without a new invite.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("Reusable connection over Tailscale", isOn: $session.reusableConnection)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(session.sharing || session.useRelay)
            }
            if session.reusableConnection {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow local connections").font(.subheadline)
                        Text("Paired viewers can connect over your local network when available.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("Allow local connections", isOn: Binding(
                        get: { session.allowLocalConnections },
                        set: { session.setAllowLocalConnections($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(session.sharing)
                }
                HStack {
                    Text("Tailscale address").font(.subheadline)
                    Spacer(minLength: 8)
                    TextField("Tailscale address", text: $session.tailscaleAddress,
                              prompt: Text(session.displayedTailscaleAddress ?? "Enter the IP shown in Tailscale"))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 210)
                        .disabled(session.sharing)
                }
                HStack {
                    Text("Tailscale port").font(.subheadline)
                    Spacer(minLength: 8)
                    TextField("Tailscale port", text: $session.tailscalePort)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 110)
                        .disabled(session.sharing)
                }
                Button("Reset Pairing…", role: .destructive) { confirmingPairingReset = true }
                    .disabled(session.resettingPairing)
            }
            HStack {
                Text("Use a relay").font(.subheadline)
                Spacer(minLength: 8)
                Toggle("Use a relay", isOn: $session.useRelay)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(session.sharing || session.reusableConnection)
            }
            if session.useRelay {
                HStack {
                    Text("Relay address").font(.subheadline)
                    Spacer(minLength: 8)
                    TextField("Relay address", text: $session.relayAddress)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 210)
                        .disabled(session.sharing)
                }
                HStack {
                    Text("Relay port").font(.subheadline)
                    Spacer(minLength: 8)
                    TextField("Relay port", text: $session.relayPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 110)
                        .disabled(session.sharing)
                }
            }
            if session.reusableConnection {
                Text("The Tailscale address must belong to an active VPN tunnel on this Mac. The host waits for reconnects while the app stays open and the Mac stays awake and unlocked with its display on. If you enable remote input, it stays enabled between connections until sharing stops, you hide the app, or you lose permission.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct HostSharingMetrics: View {
    let metrics: HostSession.PresentationMetrics
    @ObservedObject private var layout: HostSession.PresentationMetrics.Layout

    init(metrics: HostSession.PresentationMetrics) {
        self.metrics = metrics
        layout = metrics.layout
    }

    var body: some View {
        ForEach(layout.sharing, id: \.self) { row in
            HStack {
                Text(row.label).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                HostMetricValue(metrics: metrics, row: row).font(.caption.monospacedDigit())
            }
        }
    }
}

private struct HostVideoMetrics: View {
    let metrics: HostSession.PresentationMetrics
    let showBitrateTarget: Bool
    let syntheticVideo: Bool
    @ObservedObject private var layout: HostSession.PresentationMetrics.Layout

    init(metrics: HostSession.PresentationMetrics, showBitrateTarget: Bool, syntheticVideo: Bool) {
        self.metrics = metrics
        self.showBitrateTarget = showBitrateTarget
        self.syntheticVideo = syntheticVideo
        layout = metrics.layout
    }

    var body: some View {
        ForEach(layout.video, id: \.self) { row in
            if row != .bitrate || showBitrateTarget {
                HStack {
                    Text(syntheticVideo && row == .captureRate ? "Generated frame rate" : row.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    HostMetricValue(metrics: metrics, row: row).font(.caption.monospacedDigit())
                }
            }
        }
    }
}

private struct HostMetricValue: View {
    @ObservedObject var metrics: HostSession.PresentationMetrics
    let row: HostSession.PresentationMetrics.Row

    var body: some View { Text(row.value(in: metrics)) }
}

private extension HostSession.PresentationMetrics.Row {
    var label: String {
        switch self {
        case .sentFrames: return "Local video frames sent (last sample)"
        case .executedInputs: return "Input events accepted"
        case .inputRate: return "Input / scroll received"
        case .inputTiming: return "Input mean / max"
        case .resolution: return "Capture resolution"
        case .bitrate: return "Encoder bitrate target"
        case .captureRate: return "Capture rate"
        case .sendRate: return "Local video send rate"
        case .replacedFrames: return "Raw frames replaced in last sample"
        case .captureToEncode: return "Capture callback → encode (mean / max)"
        case .captureToSend: return "Capture callback → send (mean / max)"
        case .windowServer: return "WindowServer → capture callback (mean / max)"
        case .encodeQueue: return "Encode callback queue wait (mean / max)"
        case .meanEncode: return "Mean encode callback"
        case .meanSend: return "Mean local send completion"
        case .outstanding: return "Video frames awaiting decoded ACK"
        case .ackValidation: return "Decoded ACK capture validation (mean / max)"
        case .meanACK: return "Mean decoded ACK round trip"
        }
    }

    func value(in p: HostSession.PresentationMetrics) -> String {
        switch self {
        case .sentFrames: return p.sentFrames.formatted()
        case .executedInputs: return p.executedInputs.formatted()
        case .resolution:
            guard let resolution = p.captureResolution else { return "—" }
            if let codec = p.videoMetrics?.codec { return "\(resolution) · \(codec.label)" }
            return resolution
        case .inputRate, .inputTiming:
            guard let m = p.inputMetrics else { return "—" }
            if self == .inputRate {
                return "\(metric(m.eventsPerSecond)) / \(metric(m.scrollsPerSecond)) per s · \(m.nonzeroScrolls) nonzero, \(m.roundedZeroScrolls) rounded to zero"
            }
            return "Main \(timing(m.mainWait)) · Handle \(timing(m.handling))"
        default:
            guard let m = p.videoMetrics else { return "—" }
            switch self {
            case .bitrate: return "\(metric(Double(m.targetBitrate) / 1_000_000)) Mbps"
            case .captureRate: return "\(metric(m.captureFPS)) fps"
            case .sendRate: return "\(metric(m.sentFPS)) fps, \(metric(m.sentMegabitsPerSecond)) Mbps"
            case .replacedFrames: return m.busySkips.formatted()
            case .captureToEncode: return pair(m.captureToEncode.meanMilliseconds, m.captureToEncode.maxMilliseconds)
            case .captureToSend: return pair(m.captureToSend.meanMilliseconds, m.captureToSend.maxMilliseconds)
            case .windowServer: return pair(m.windowServerToCallback.meanMilliseconds, m.windowServerToCallback.maxMilliseconds)
            case .encodeQueue: return pair(m.encodeCallbackToQueue.meanMilliseconds, m.encodeCallbackToQueue.maxMilliseconds)
            case .meanEncode: return milliseconds(m.meanEncodeMilliseconds)
            case .meanSend: return milliseconds(m.meanLocalSendMilliseconds)
            case .outstanding: return m.outstandingVideoFrames?.formatted() ?? "—"
            case .ackValidation: return pair(m.decodedACKValidation.meanMilliseconds, m.decodedACKValidation.maxMilliseconds)
            case .meanACK: return milliseconds(m.meanDecodedACKMilliseconds)
            default: return "—"
            }
        }
    }

    func metric(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }

    func timing(_ value: HostSession.Timing) -> String {
        guard value.count > 0 else { return "—" }
        return "\(metric(value.meanMilliseconds))/\(metric(value.maxMilliseconds)) ms"
    }

    func pair(_ mean: Double?, _ maximum: Double) -> String {
        guard let mean else { return "—" }
        return "\(metric(mean))/\(metric(maximum)) ms"
    }

    func milliseconds(_ value: Double?) -> String {
        value.map { "\(metric($0)) ms" } ?? "—"
    }
}

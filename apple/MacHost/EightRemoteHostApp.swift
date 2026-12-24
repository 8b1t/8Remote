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
    @State private var lastSwitchUptime: TimeInterval = 0
    @State private var keepAwakeOffered = false
    @State private var videoExpanded = false
    @State private var connectionExpanded = false
    // Nil until the owner opens or closes the row; until then the page decides.
    @State private var advancedExpanded: Bool?
    @State private var permissionsExpanded: Bool?
    @State private var showingQR = false
    @AppStorage("hostShowsDetails") private var detailsExpanded = false
    // scripts/test-system-stop-wiring.sh pins these two declarations, the body right after them, and the
    // one-second check as the body's last modifier; the view's parts live in the extension below.
    @Environment(\.colorScheme) private var colorScheme
    private let permissionsTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                statusCard
                settingsCard
                footer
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

// MARK: What is happening, and what to do about it

private extension HostView {
    private var status: HostStatus {
        HostStatus.of(state: session.state, sharing: session.sharing,
                      resettingPairing: session.resettingPairing, canCapture: session.canCapture)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: status.symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(status.tone.color)
                    .frame(width: 38, height: 38)
                    .background(status.tone.color.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title).font(.title3.weight(.semibold))
                    if let detail = status.detail {
                        Text(detail).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 38)
            }
            .accessibilityElement(children: .combine)

            panel(EightRemoteStatusTone.attention.color.opacity(0.12)) { offeredSettings }
            VStack(spacing: 8) {
                if let invite = session.invite { inviteControls(invite) }
                mainButtons
                // Not while Screen Recording is missing or the connection itself is refused.
                if status.help == .none || status.help == .keepAwake { addressLine }
            }
        }
        .eightRemoteCard(radius: 16, padding: 18)
        .onChange(of: status, initial: true) { _, _ in
            // Decided here and not on every redraw, so the row stays under the pointer when it is switched on.
            keepAwakeOffered = status.help == .keepAwake && !session.keepAwake
        }
        .onChange(of: session.invite) { _, _ in
            inviteCopied = false
            showingQR = false
        }
    }

    /// The settings that the words above are about, so that the next step is next to the reason.
    @ViewBuilder private var offeredSettings: some View {
        switch status.help {
        case .none, .screenRecording:
            EmptyView()
        case .keepAwake:
            if keepAwakeOffered { keepAwakeRow }
        case .reusableConnection:
            reusableRow
        case .address:
            addressRow
        case .port:
            portRow
        case .addressAndPort:
            addressRow
            portRow
        }
    }

    @ViewBuilder private var mainButtons: some View {
        if session.sharing {
            wideButton("Stop Sharing") {
                switchSharing { session.stopSharing() }
            }
        } else if status.help == .screenRecording {
            wideButton("Allow Screen Recording", prominent: true, action: session.requestCapturePermission)
            wideButton("Open Settings") { session.openSettings("Privacy_ScreenCapture") }
        } else {
            wideButton("Start Sharing", prominent: true) {
                switchSharing { session.start() }
            }
            .disabled(session.resettingPairing || session.isQuitting)
            .opacity(session.resettingPairing || session.isQuitting ? 0.55 : 1)
        }
    }

    /// Start and Stop take each other's place, so the second click of a double click must not undo the first.
    private func switchSharing(_ action: () -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwitchUptime >= 0.45 else { return }
        lastSwitchUptime = now
        action()
    }

    private func inviteControls(_ invite: ConnectionInvite) -> some View {
        let lifetime = invite.persistentID == nil ? "One-shot access for this session." : "Reusable until Reset Pairing."
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                wideButton(showingQR ? "Hide QR" : "QR Code", icon: "qrcode") { showingQR.toggle() }
                wideButton(inviteCopied ? "Copied" : "Copy Invite", icon: inviteCopied ? "checkmark" : "doc.on.doc") {
                    session.copyInvite()
                    inviteCopied = true
                    copyCount += 1
                    let copy = copyCount
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        if copyCount == copy { inviteCopied = false }
                    }
                }
                .help(lifetime)
            }
            if showingQR, let qr = qrImage(for: invite.url) {
                qr
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 168, height: 168)
                    .padding(8)
                    .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("\(lifetime) Scan locally with a trusted device. Never share this QR code publicly.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity)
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

    /// Where a viewer connects: this Mac's Tailscale or local address, or the relay.
    private var address: String? {
        func entered(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if session.useRelay { return entered(session.relayAddress) }
        if session.reusableConnection { return entered(session.tailscaleAddress) ?? session.displayedTailscaleAddress }
        return session.displayedLocalAddress == "Unavailable" ? nil : session.displayedLocalAddress
    }

    private var route: String {
        if session.useRelay { return "Relay" }
        if session.reusableConnection { return session.allowLocalConnections ? "Tailscale + LAN" : "Tailscale" }
        return "Local network"
    }

    private var addressLine: some View {
        HStack(spacing: 6) {
            if let address {
                Text(address)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button {
                    copyAddress(address)
                } label: {
                    Image(systemName: addressCopied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(addressCopied ? Color.green : Color.secondary)
                        .frame(width: 14)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(EightRemotePressButtonStyle())
                .accessibilityLabel("Copy address")
                .help("Copy address")
                .padding(-6)
                Text("·").accessibilityHidden(true)
                Text(route)
            } else {
                Text("No \(session.useRelay ? "relay" : session.reusableConnection ? "Tailscale" : "local") address")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 26)
        .padding(.bottom, -6)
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
}

// MARK: Settings and counters

private extension HostView {
    private var settingsCard: some View {
        VStack(spacing: 0) {
            remoteInputRow.padding(.horizontal, 16).padding(.vertical, 12)
            rowDivider
            // While it is offered in the status card it is not shown twice.
            if !keepAwakeOffered {
                keepAwakeRow.padding(.horizontal, 16).padding(.vertical, 12)
                rowDivider
            }
            section("Video", summary: videoSummary, isExpanded: $videoExpanded) { videoContent }
            rowDivider
            section("Connection", summary: route, isExpanded: $connectionExpanded) { connectionContent }
            rowDivider
            section("Permissions", summary: "\((session.canCapture ? 1 : 0) + (session.canControl ? 1 : 0)) of 2 granted",
                    summaryColor: session.canCapture && session.canControl ? .secondary : .orange,
                    // Screen Recording comes first and has its buttons in the status card.
                    isExpanded: Binding(get: { permissionsExpanded ?? (session.canCapture && !session.canControl) },
                                        set: { permissionsExpanded = $0 })) {
                permissionsContent
            }
        }
        .eightRemoteCard(radius: 16, padding: 0)
    }

    @ViewBuilder private var footer: some View {
        EightRemoteHelpLinks(diagnostics: $detailsExpanded).foregroundStyle(.secondary)
        if detailsExpanded {
            VStack(alignment: .leading, spacing: 8) {
                HostSharingMetrics(metrics: session.presentationMetrics)
                HostVideoMetrics(metrics: session.presentationMetrics,
                                 showBitrateTarget: session.supportsAdaptive60 && session.adaptive60,
                                 syntheticVideo: session.syntheticVideoRequested)
            }
            .eightRemoteCard(radius: 16)
        }
    }

    private var rowDivider: some View { Divider().opacity(0.6).padding(.horizontal, 16) }

    /// One setting: its name and a line about it on the left, its control on the right.
    private func settingRow<Control: View>(_ title: Text, _ caption: Text? = nil,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                title
                if let caption {
                    caption.font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            control().labelsHidden().toggleStyle(.switch)
        }
    }

    /// The line that opens and closes a part of the page: its name, what is set now, and an arrow.
    private func disclosure(_ title: String, summary: String, summaryColor: Color = .secondary,
                            isExpanded: Binding<Bool>, horizontal: CGFloat = 16, vertical: CGFloat = 12) -> some View {
        Button {
            isExpanded.wrappedValue.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 8)
                Text(summary).foregroundStyle(summaryColor)
                Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
    }

    private func section<Content: View>(_ title: String, summary: String, summaryColor: Color = .secondary,
                                        isExpanded: Binding<Bool>, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            disclosure(title, summary: summary, summaryColor: summaryColor, isExpanded: isExpanded)
            if isExpanded.wrappedValue {
                panel(EightRemoteStyle.insetSurface(for: colorScheme), content: content)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
            }
        }
    }

    /// Rows on a ground of their own, each set apart from the one above it. Without rows it is not there at all.
    private func panel<Content: View>(_ ground: Color, @ViewBuilder content: () -> Content) -> some View {
        Group(subviews: content()) { rows in
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().opacity(0.6) }
                        row
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func wideButton(_ title: String, icon: String? = nil, prominent: Bool = false,
                            action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button(action: action) {
            Group {
                if let icon { Label(title, systemImage: icon) } else { Text(title) }
            }
            .fontWeight(.semibold)
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(prominent ? EightRemoteStyle.accent : EightRemoteStyle.insetSurface(for: colorScheme), in: shape)
            .overlay(shape.strokeBorder(prominent ? Color.clear : EightRemoteStyle.cardBorder(for: colorScheme),
                                        lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(EightRemotePressButtonStyle())
    }

    private var remoteInputRow: some View {
        let title = Text("Allow remote input")
        let caption: Text = if !session.canControl {
            Text("Needs \(HostInputPermission.listName()) permission.")
        } else if session.syntheticVideoRequested {
            Text("Not available in this test.")
        } else if session.inputEventFailed && !session.controlEnabled {
            Text("Turned off: macOS could not create a keyboard or mouse event.")
                .foregroundStyle(EightRemoteStatusTone.attention.color)
        } else if !session.sharing {
            Text("Available while sharing.")
        } else if session.controlEnabled {
            Text("Stays on until sharing stops or you hide the app.")
        } else {
            Text("The viewer can only watch.")
        }
        return settingRow(title, caption) {
            Toggle("Allow remote input", isOn: Binding(
                get: { session.controlEnabled },
                set: { session.setControlEnabled($0) }
            ))
            .disabled(!session.sharing || !session.canControl || session.syntheticVideoRequested)
        }
    }

    private var keepAwakeRow: some View {
        settingRow(Text("Keep Mac awake while sharing")) {
            Toggle("Keep Mac awake while sharing", isOn: Binding(
                get: { session.keepAwake },
                set: { session.setKeepAwake($0) }
            ))
            .disabled(session.isQuitting)
        }
        .help("Locking the Mac or putting it to sleep still stops sharing.")
    }

    private var videoSummary: String {
        let codecSuffix = session.preferHEVC && HostVideoEncoder.supportsHardwareHEVC ? " · HEVC" : ""
        return "\(session.streamQuality.shortLabel) · \(session.streamFrameRate.label)\(codecSuffix)"
    }

    @ViewBuilder private var videoContent: some View {
        let quality = session.streamQuality.settings
        let bitrate = session.streamFrameRate.bitrate(base: quality.bitrate) / 1_000_000
        settingRow(Text("Stream quality")) {
            Picker("Stream quality", selection: Binding(
                get: { session.streamQuality },
                set: { session.setStreamQuality($0) }
            )) {
                ForEach(HostStreamQuality.allCases) { quality in
                    Text(quality.rawValue).tag(quality)
                }
            }
            .fixedSize()
            .disabled(session.sharing)
        }
        settingRow(Text("Target frame rate")) {
            Picker("Target frame rate", selection: Binding(
                get: { session.streamFrameRate },
                set: { session.setStreamFrameRate($0) }
            )) {
                ForEach(HostFrameRate.allCases) { frameRate in
                    Text(frameRate.label).tag(frameRate)
                }
            }
            .fixedSize()
            .disabled(session.sharing)
        }
        settingRow(Text("Lower latency"), Text("Prioritize faster response. Motion may be less even.")) {
            Toggle("Lower latency", isOn: Binding(
                get: { session.lowerLatency },
                set: { session.setLowerLatency($0) }
            ))
        }
        settingRow(Text("Prefer HEVC (H.265)"),
                   Text("Smaller hardware-encoded frames when the viewer supports HEVC.")) {
            Toggle("Prefer HEVC (H.265)", isOn: Binding(
                get: { session.preferHEVC },
                set: { session.setPreferHEVC($0) }
            ))
            .disabled(session.sharing || !HostVideoEncoder.supportsHardwareHEVC)
        }
        settingRow(Text("Adaptive bitrate"), Text("Reduces video bitrate when the connection falls behind.")) {
            Toggle("Adaptive bitrate", isOn: Binding(
                get: { session.adaptive60 },
                set: { session.setAdaptive60($0) }
            ))
            .disabled(session.sharing)
        }
        if session.supportsFastNativeEncoder {
            settingRow(Text("Faster Native encoding")) {
                Toggle("Faster Native encoding", isOn: Binding(
                    get: { session.fastNativeEncoder },
                    set: { session.setFastNativeEncoder($0) }
                ))
                .disabled(session.sharing)
                .help("Improve full-resolution throughput. This can use more network bandwidth.")
            }
        }
        note("Up to \(quality.maxWidth.formatted()) × \(quality.maxHeight.formatted()), targeting \(bitrate) Mbps."
             + (session.sharing ? " Stop sharing to change quality, frame rate, HEVC or Adaptive bitrate. Lower latency can change at any time." : ""))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var reusableRow: some View {
        settingRow(Text("Reusable connection over Tailscale"),
                   Text(session.useRelay ? "Not available with a relay."
                        : "Saved viewers can reconnect while this app is open and the Mac is awake and unlocked.")) {
            Toggle("Reusable connection over Tailscale", isOn: $session.reusableConnection)
                .disabled(session.sharing || session.useRelay)
        }
    }

    /// Of the relay or of Tailscale, whichever is used. One-time sharing on the local network has neither.
    @ViewBuilder private var addressRow: some View {
        if session.useRelay {
            fieldRow("Relay address", text: $session.relayAddress, width: 210)
        } else if session.reusableConnection {
            fieldRow("Tailscale address", Text("Must belong to an active VPN on this Mac."),
                     text: $session.tailscaleAddress, prompt: Text("Automatic"), width: 150)
        }
    }

    @ViewBuilder private var portRow: some View {
        if session.useRelay {
            fieldRow("Relay port", text: $session.relayPort, width: 80)
        } else if session.reusableConnection {
            fieldRow("Tailscale port", text: $session.tailscalePort, width: 80)
        }
    }

    private func fieldRow(_ title: String, _ caption: Text? = nil, text: Binding<String>, prompt: Text? = nil,
                          width: CGFloat) -> some View {
        settingRow(Text(title), caption) {
            TextField(title, text: text, prompt: prompt)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(title)
                .frame(maxWidth: width)
                .disabled(session.sharing)
        }
    }

    @ViewBuilder private var connectionContent: some View {
        reusableRow
        if session.reusableConnection {
            settingRow(Text("Allow local connections"), Text("Paired viewers can use your local network.")) {
                Toggle("Allow local connections", isOn: Binding(
                    get: { session.allowLocalConnections },
                    set: { session.setAllowLocalConnections($0) }
                ))
                .disabled(session.sharing)
            }
        }
        let advanced = advancedExpanded ?? session.useRelay
        disclosure("Advanced", summary: "Address, port, relay",
                   isExpanded: Binding(get: { advanced }, set: { advancedExpanded = $0 }), horizontal: 0, vertical: 10)
            .padding(.vertical, -10)
        if advanced { advancedContent }
        if session.sharing { note("Stop sharing to change the connection.") }
        if session.reusableConnection {
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    confirmingPairingReset = true
                } label: {
                    Text("Reset Pairing…").foregroundStyle(.red).padding(.vertical, 10).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
                .disabled(session.resettingPairing)
                Spacer(minLength: 0)
                note("Stops sharing and revokes saved invites.").multilineTextAlignment(.trailing)
            }
        }
    }

    @ViewBuilder private var advancedContent: some View {
        settingRow(Text("This Mac on the local network")) {
            Text(session.displayedLocalAddress).monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled)
        }
        if !session.useRelay {
            addressRow
            portRow
        }
        settingRow(Text("Use a relay"),
                   session.reusableConnection ? Text("Not available with a reusable connection.") : nil) {
            Toggle("Use a relay", isOn: Binding(
                get: { session.useRelay },
                // Advanced may be open only because of the relay; it must not close under the pointer.
                set: { advancedExpanded = true; session.useRelay = $0 }
            ))
            .disabled(session.sharing || session.reusableConnection)
        }
        if session.useRelay {
            addressRow
            portRow
        }
    }

    @ViewBuilder private var permissionsContent: some View {
        permissionRow("Screen Recording", granted: session.canCapture,
                      purpose: "Required to share this Mac's screen.",
                      request: session.requestCapturePermission, pane: "Privacy_ScreenCapture")
        permissionRow(HostInputPermission.listName(), granted: session.canControl,
                      purpose: HostInputPermission.guidance(),
                      request: session.requestControlPermission,
                      pane: HostInputPermission.settingsPane())
    }

    private func permissionRow(_ title: String, granted: Bool, purpose: String,
                               request: @escaping () -> Void, pane: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            settingRow(Text(title), granted ? nil : Text(purpose)) {
                if granted {
                    Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            if !granted {
                HStack(spacing: 8) {
                    Button("Request", action: request)
                        .accessibilityLabel("Request \(title)")
                    Button("Open Settings") { session.openSettings(pane) }
                        .accessibilityLabel("Open Settings for \(title)")
                }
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

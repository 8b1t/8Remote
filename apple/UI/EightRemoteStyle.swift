import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The look shared by the Host and the Viewer apps: one accent, one card shape, one status language.
/// Only presentation lives here; no session behaviour depends on it.
enum EightRemoteStyle {
    /// The brand blue, also the asset catalog's AccentColor.
    static let accent = Color(red: 0.145, green: 0.388, blue: 0.996)
    static let accentDeep = Color(red: 0.055, green: 0.204, blue: 0.741)
    static let cardRadius: CGFloat = 18
    static let panelRadius: CGFloat = 18

    static var pageBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var cardBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    static func pageCanvas(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.051, green: 0.059, blue: 0.075)
            : Color(red: 0.957, green: 0.961, blue: 0.973)
    }

    static func cardSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.086, green: 0.094, blue: 0.122)
            : Color.white
    }

    static func cardBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.07)
    }

    static func insetSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.118, green: 0.129, blue: 0.169)
            : Color(red: 0.945, green: 0.953, blue: 0.969)
    }

    /// Recessed surface for metric tiles and text fields inside cards and HUD panels.
    static func wellSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.055, green: 0.062, blue: 0.082)
            : Color(red: 0.945, green: 0.953, blue: 0.969)
    }

    /// Opaque floating HUD surface so the compositor never samples live video underneath.
    static func hudSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.075, green: 0.082, blue: 0.106)
            : Color.white
    }

    static func hudBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.09)
    }

    /// High-contrast blue tint for active icons/labels inside dark HUD panels and dark cards.
    static func activeTint(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.42, green: 0.62, blue: 1.0)
            : accent
    }
}

/// How a status line looks. The words always stay those of the session that wrote them.
enum EightRemoteStatusTone: Equatable {
    case idle
    case working
    case live
    case attention

    var color: Color {
        switch self {
        case .idle: return .secondary
        case .working: return EightRemoteStyle.accent
        case .live: return .green
        case .attention: return .orange
        }
    }

    var symbol: String {
        switch self {
        case .idle: return "pause.circle.fill"
        case .working: return "antenna.radiowaves.left.and.right"
        case .live: return "dot.radiowaves.left.and.right"
        case .attention: return "exclamationmark.triangle.fill"
        }
    }
}

/// What the Mac Host's status card says. The session keeps its state as one text; here it becomes a title and
/// one line below it, with a symbol and the help that state calls for. Only known texts are reworded. Any other
/// is shown whole, and a test mode keeps its own words, so it never passes for real sharing.
struct HostStatus: Equatable {
    /// What the card offers under its words. The last four are settings of the connection.
    enum Help { case none, keepAwake, screenRecording, reusableConnection, address, port, addressAndPort }

    let tone: EightRemoteStatusTone
    let title: String
    let detail: String?
    let symbol: String
    var help = Help.none

    static func of(state: String, sharing: Bool, resettingPairing: Bool, canCapture: Bool) -> HostStatus {
        // First, so that nothing below can hide that the screen is being shared.
        if sharing { return whileSharing(state) }
        if resettingPairing {
            return HostStatus(tone: .working, title: "Resetting pairing", detail: "Saved invites are being revoked.",
                              symbol: "arrow.counterclockwise")
        }
        let captureLost = "Screen Recording permission was lost"
        guard canCapture else {
            return HostStatus(tone: .attention, title: "Screen Recording is off",
                              detail: (state == captureLost ? "Sharing stopped. " : "")
                                  + "8Remote needs it to share this Mac's screen.",
                              symbol: "lock.shield.fill", help: .screenRecording)
        }
        switch state {
        // The last two are about a permission that has been granted since.
        case "Sharing off", "Grant Screen Recording access to share", captureLost:
            return HostStatus(tone: .idle, title: "Ready to share", detail: "This Mac isn't being shared.",
                              symbol: "display")
        case "Pairing reset. Start Sharing to create a new invite.":
            return HostStatus(tone: .idle, title: "Pairing reset", detail: "Start sharing to create a new invite.",
                              symbol: "display")
        default:
            break
        }
        let warning = EightRemoteStatusTone.attention.symbol
        for title in ["Sharing stopped", "Sharing not started"] where state.hasPrefix(title + ": ") {
            let reason = String(state.dropFirst(title.count + 2))
            let asleep = reason.contains("sleep")
            return HostStatus(tone: .attention, title: title, detail: sentence(reason),
                              symbol: asleep ? "moon.fill" : reason.contains("locked") ? "lock.fill" : warning,
                              help: asleep && title == "Sharing stopped" ? .keepAwake : .none)
        }
        return HostStatus(tone: .attention, title: "Not sharing", detail: sentence(state), symbol: warning,
                          help: connectionRefusals[state] ?? .none)
    }

    private static func whileSharing(_ state: String) -> HostStatus {
        let tone: EightRemoteStatusTone = state.contains("Streaming") ? .live : .working
        func card(_ title: String, _ detail: String?) -> HostStatus {
            HostStatus(tone: tone, title: title, detail: detail, symbol: tone.symbol)
        }
        let refusal = " · Refused a connection from a non-private address"
        if state.hasSuffix(refusal) {
            return card(whileSharing(String(state.dropLast(refusal.count))).title,
                        "Refused a connection from a non-private address.")
        }
        switch state {
        case "Streaming main display":
            return card("Sharing your screen", "1 viewer connected")
        case "Streaming main display over local network":
            return card("Sharing your screen", "1 viewer connected · local network")
        case "Streaming main display over Tailscale":
            return card("Sharing your screen", "1 viewer connected · Tailscale")
        case "Starting capture", "Starting capture over local network", "Waiting for the first display frame":
            return card(state, "1 viewer connected")
        case "Waiting for a saved viewer on Tailscale":
            return card("Waiting for a viewer", "Connect from a saved viewer, or pair a new one with the invite.")
        case "Waiting for a viewer", "Waiting for a relay viewer":
            return card(state, "Scan the QR code or paste the invite on your iPhone or iPad.")
        case "Preparing display", "Connecting to relay", "Authenticating viewer", "Authenticating local viewer":
            return card(state, "No viewer connected yet.")
        case let waiting where waiting.hasPrefix("Waiting for the sharing port"):
            return card(state, "No viewer connected yet.")
        default:
            return card(state, nil)
        }
    }

    /// Refusals that a setting of the connection settles, and which one.
    private static let connectionRefusals: [String: Help] = [
        "Enter a relay address and a port from 1 to 65535": .addressAndPort,
        "Enter a Tailscale port from 1 to 65535": .port,
        "Turn on Tailscale and enter this Mac’s Tailscale IPv4 address": .address,
        "Could not listen on the Tailscale address and port": .addressAndPort,
        "Could not bind the Tailscale port": .port,
        "The sharing port is already in use. Wait for the other listener to stop or choose a different port.": .port,
        "This Mac's network address is not private. Use reusable sharing over Tailscale, or a relay.": .reusableConnection
    ]

    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = trimmed.prefix(1).uppercased() + trimmed.dropFirst()
        return start.last.map(".!?…".contains) == true ? start : start + "."
    }
}

/// An iPad or iPhone sharing its own app: live once a viewer receives it, working while it runs,
/// at rest when the person stopped it, and anything else while stopped is a refusal or a failure.
enum MobileHostStatusTone {
    static func of(state: String, running: Bool) -> EightRemoteStatusTone {
        if running { return state.hasPrefix("Sharing this app") ? .live : .working }
        return state == "Stopped" ? .idle : .attention
    }
}

/// The Viewer's tone comes from its session's flags alone.
enum ViewerStatusTone {
    static func of(connected: Bool, hasSession: Bool, reconnectPending: Bool, hasError: Bool) -> EightRemoteStatusTone {
        if connected { return .live }
        if hasSession || reconnectPending { return .working }
        return hasError ? .attention : .idle
    }
}

/// The brand mark: the app icon's "8" on its blue tile, for headers.
struct EightRemoteMark: View {
    var size: CGFloat = 28

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(LinearGradient(colors: [EightRemoteStyle.accent, EightRemoteStyle.accentDeep],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                Text("8")
                    .font(.system(size: size * 0.66, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Compact non-animated status dot: hollow ring when idle, haloed dot when active or needing attention.
struct EightRemoteStatusDot: View {
    let tone: EightRemoteStatusTone
    var overrideColor: Color? = nil
    var size: CGFloat = 16

    var body: some View {
        ZStack {
            if tone == .idle && overrideColor == nil {
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.55), lineWidth: max(1.5, size * 0.11))
                    .frame(width: size * 0.58, height: size * 0.58)
            } else {
                let tint = overrideColor ?? (tone == .attention ? Color.orange : EightRemoteStyle.accent)
                Circle()
                    .fill(tint.opacity(0.22))
                    .frame(width: size, height: size)
                Circle()
                    .fill(tint)
                    .frame(width: size * 0.46, height: size * 0.46)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A status line with its tone: a tinted symbol, a title and an optional detail. Nothing animates:
/// a Host may wait for a viewer for hours.
struct EightRemoteStatusBadge: View {
    let tone: EightRemoteStatusTone
    let title: String
    var detail: String? = nil
    var size: CGFloat = 34

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(tone.color.opacity(0.14))
                Image(systemName: tone.symbol)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(tone.color)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// A grouped card on the page background, as on the Viewer's connect page.
    func eightRemoteCard(radius: CGFloat = EightRemoteStyle.cardRadius, padding: CGFloat = 16) -> some View {
        modifier(EightRemoteCardModifier(radius: radius, padding: padding))
    }

    /// An opaque panel that floats over the remote picture without changing its size. Opaque on
    /// purpose: a blurred material would make the compositor sample the live video on every frame.
    func eightRemoteFloatingPanel(radius: CGFloat = EightRemoteStyle.panelRadius) -> some View {
        modifier(EightRemoteFloatingPanel(radius: radius))
    }

    /// An opaque floating pill over the remote picture without blurring live video per frame.
    func eightRemoteFloatingPill() -> some View {
        modifier(EightRemoteFloatingPill())
    }
}

private struct EightRemoteCardModifier: ViewModifier {
    let radius: CGFloat
    let padding: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(EightRemoteStyle.cardSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(EightRemoteStyle.cardBorder(for: colorScheme), lineWidth: 1))
            .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.045), radius: 10, y: 3)
    }
}

private struct EightRemoteFloatingPanel: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(EightRemoteStyle.hudSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(EightRemoteStyle.hudBorder(for: colorScheme), lineWidth: 1))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.14),
                    radius: colorScheme == .dark ? 18 : 14, y: 5)
    }
}

private struct EightRemoteFloatingPill: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(EightRemoteStyle.hudSurface(for: colorScheme), in: Capsule())
            .overlay(Capsule().strokeBorder(EightRemoteStyle.hudBorder(for: colorScheme), lineWidth: 1))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.14),
                    radius: colorScheme == .dark ? 16 : 12, y: 4)
    }
}

/// Subtle tactile press feedback for custom-styled buttons without continuous animation.
struct EightRemotePressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
    }
}

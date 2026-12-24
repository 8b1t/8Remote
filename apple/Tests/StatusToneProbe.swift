import AppKit
import Foundation

/// Checks how the apps choose the look of a status line, and how the Mac Host's status card splits the
/// session's words into a title and one line. The argument is a file with every text the session can say,
/// one per line, as scripts/test-status-tone.sh finds them in the sources.
@main
struct StatusToneProbe {
    static func main() {
        var failures = 0
        func expect(_ got: EightRemoteStatusTone, _ want: EightRemoteStatusTone, _ name: String) {
            if got != want {
                failures += 1
                print("FAIL \(name): \(got) instead of \(want)")
            }
        }

        checkHostCard(&failures)

        // The iPad or iPhone sharing its own app: its words and whether it runs.
        expect(MobileHostStatusTone.of(state: "Stopped", running: false), .idle, "app share stopped")
        expect(MobileHostStatusTone.of(state: "Requesting screen recording…", running: true), .working, "app share asking")
        expect(MobileHostStatusTone.of(state: "Waiting for a viewer", running: true), .working, "app share waiting")
        expect(MobileHostStatusTone.of(state: "Sharing this app (view only)", running: true), .live, "app share live")
        expect(MobileHostStatusTone.of(state: "Sharing stopped. Start again to create a new invitation.", running: false),
               .attention, "app share failed")
        expect(MobileHostStatusTone.of(state: "Screen capture and a private Wi-Fi address are required.", running: false),
               .attention, "app share refused")

        // The Viewer: only its session's flags.
        expect(ViewerStatusTone.of(connected: false, hasSession: false, reconnectPending: false, hasError: false),
               .idle, "viewer idle")
        expect(ViewerStatusTone.of(connected: false, hasSession: true, reconnectPending: false, hasError: false),
               .working, "viewer connecting")
        expect(ViewerStatusTone.of(connected: false, hasSession: false, reconnectPending: true, hasError: true),
               .working, "viewer waiting to reconnect")
        expect(ViewerStatusTone.of(connected: true, hasSession: true, reconnectPending: false, hasError: false),
               .live, "viewer connected")
        expect(ViewerStatusTone.of(connected: false, hasSession: false, reconnectPending: false, hasError: true),
               .attention, "viewer error")

        if failures > 0 {
            print("status tone probe: \(failures) failed")
            exit(1)
        }
        print("status tone probe: all checks passed")
    }

    static func checkHostCard(_ failures: inout Int) {
        guard CommandLine.arguments.count == 2,
              let file = try? String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8) else {
            print("FAIL the file with the session's texts is missing")
            failures += 1
            return
        }
        let said = Set(file.split(separator: "\n").map(String.init))
        var wrong = 0
        func fail(_ message: String) {
            wrong += 1
            print("FAIL " + message)
        }
        func card(_ state: String, sharing: Bool = false, resetting: Bool = false, canCapture: Bool = true) -> HostStatus {
            HostStatus.of(state: state, sharing: sharing, resettingPairing: resetting, canCapture: canCapture)
        }
        /// One row of the table. `composed` marks a text the session puts together from parts.
        func row(_ state: String, sharing: Bool = false, resetting: Bool = false, canCapture: Bool = true,
                 composed: Bool = false, _ title: String, _ detail: String?, _ tone: EightRemoteStatusTone,
                 _ help: HostStatus.Help = .none) {
            let got = card(state, sharing: sharing, resetting: resetting, canCapture: canCapture)
            if got.title != title || got.detail != detail || got.tone != tone || got.help != help {
                fail("card for \"\(state)\" (sharing \(sharing), may capture \(canCapture)): \(got)")
            }
            if NSImage(systemSymbolName: got.symbol, accessibilityDescription: nil) == nil {
                fail("no such symbol: \(got.symbol)")
            }
            if !composed && !said.contains(state) { fail("the session no longer says: \(state)") }
        }

        let resting = "This Mac isn't being shared."
        let needsCapture = "8Remote needs it to share this Mac's screen."
        row("Sharing off", "Ready to share", resting, .idle)
        row("Pairing reset. Start Sharing to create a new invite.",
            "Pairing reset", "Start sharing to create a new invite.", .idle)
        row("Resetting reusable pairing", resetting: true, "Resetting pairing", "Saved invites are being revoked.", .working)
        row("Resetting reusable pairing", resetting: true, canCapture: false,
            "Resetting pairing", "Saved invites are being revoked.", .working)

        // Stopped by the system. Only sleep can be avoided by keeping the Mac awake.
        row("Sharing stopped: the display went to sleep", "Sharing stopped", "The display went to sleep.", .attention, .keepAwake)
        row("Sharing stopped: the Mac went to sleep", "Sharing stopped", "The Mac went to sleep.", .attention, .keepAwake)
        row("Sharing stopped: the screen was locked", "Sharing stopped", "The screen was locked.", .attention)
        row("Sharing stopped: another user's session came to the front",
            "Sharing stopped", "Another user's session came to the front.", .attention)
        row("Sharing not started: the screen is locked", composed: true, "Sharing not started", "The screen is locked.", .attention)

        // Without Screen Recording that is what the card is about, whatever was said before.
        row("Sharing off", canCapture: false, "Screen Recording is off", needsCapture, .attention, .screenRecording)
        row("Grant Screen Recording access to share", canCapture: false,
            "Screen Recording is off", needsCapture, .attention, .screenRecording)
        row("Screen Recording permission was lost", canCapture: false,
            "Screen Recording is off", "Sharing stopped. " + needsCapture, .attention, .screenRecording)
        // Granted since: the old refusal no longer holds.
        row("Grant Screen Recording access to share", "Ready to share", resting, .idle)
        row("Screen Recording permission was lost", "Ready to share", resting, .idle)

        // Sharing comes first: nothing else may hide that the screen can be seen.
        row("Streaming main display", sharing: true, canCapture: false, "Sharing your screen", "1 viewer connected", .live)
        // The words of a session that has ended do not count as sharing.
        row("Streaming main display", "Not sharing", "Streaming main display.", .attention)

        // Sharing, before anyone sees the screen.
        let nobody = "No viewer connected yet."
        let pair = "Scan the QR code or paste the invite on your iPhone or iPad."
        for state in ["Preparing display", "Connecting to relay", "Authenticating viewer", "Authenticating local viewer",
                      "Waiting for the sharing port"] {
            row(state, sharing: true, state, nobody, .working)
        }
        row("Waiting for the sharing port (12 s remaining)", sharing: true, composed: true,
            "Waiting for the sharing port (12 s remaining)", nobody, .working)
        row("Waiting for a saved viewer on Tailscale", sharing: true,
            "Waiting for a viewer", "Connect from a saved viewer, or pair a new one with the invite.", .working)
        row("Waiting for a viewer", sharing: true, "Waiting for a viewer", pair, .working)
        row("Waiting for a relay viewer", sharing: true, "Waiting for a relay viewer", pair, .working)
        for waiting in ["Waiting for a saved viewer on Tailscale", "Waiting for a viewer"] {
            row(waiting + " · Refused a connection from a non-private address", sharing: true, composed: true,
                "Waiting for a viewer", "Refused a connection from a non-private address.", .working)
        }
        for state in ["Starting capture", "Starting capture over local network", "Waiting for the first display frame"] {
            row(state, sharing: true, state, "1 viewer connected", .working)
        }

        let live = ["Streaming main display": "1 viewer connected",
                    "Streaming main display over local network": "1 viewer connected · local network",
                    "Streaming main display over Tailscale": "1 viewer connected · Tailscale"]
        for (state, detail) in live { row(state, sharing: true, "Sharing your screen", detail, .live) }

        // Any other words while sharing are shown as they are.
        row("Peer disconnected.", sharing: true, "Peer disconnected.", nil, .working)

        // A test never passes for the real thing: it keeps its own words.
        for state in ["Synthetic 240 fps test: Streaming generated video", "QUIC video test: Streaming main display",
                      "LAN test: Streaming main display"] {
            row(state, sharing: true, state, nil, .live)
        }
        row("LAN test: Waiting for a saved viewer · Refused a connection from a non-private address", sharing: true,
            composed: true, "LAN test: Waiting for a saved viewer", "Refused a connection from a non-private address.", .working)

        // Refused or ended with an error: the whole sentence, and the setting it is about.
        let refusals: [(String, HostStatus.Help)] = [
            ("Enter a relay address and a port from 1 to 65535", .addressAndPort),
            ("Enter a Tailscale port from 1 to 65535", .port),
            ("Turn on Tailscale and enter this Mac’s Tailscale IPv4 address", .address),
            ("Could not listen on the Tailscale address and port", .addressAndPort),
            ("Could not bind the Tailscale port", .port)]
        for (state, help) in refusals { row(state, "Not sharing", state + ".", .attention, help) }
        let wholeSentences: [(String, HostStatus.Help)] = [
            ("This Mac's network address is not private. Use reusable sharing over Tailscale, or a relay.", .reusableConnection),
            ("The sharing port is already in use. Wait for the other listener to stop or choose a different port.", .port)]
        for (state, help) in wholeSentences { row(state, "Not sharing", state, .attention, help) }
        row("Display configuration changed", "Not sharing", "Display configuration changed.", .attention)
        row("Peer disconnected.", "Not sharing", "Peer disconnected.", .attention)
        let long = String(repeating: "A sentence this page has never seen before, ", count: 12) + "and its end"
        row(long, composed: true, "Not sharing", long + ".", .attention)
        row("A system message.\n ", composed: true, "Not sharing", "A system message.", .attention)

        // Whatever else the session, the capture or the channel says: nothing is dropped, and only the
        // three ordinary lines above ever claim that the screen is being shared.
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let reworded: Set = ["Sharing off", "Pairing reset. Start Sharing to create a new invite.",
                             "Grant Screen Recording access to share", "Screen Recording permission was lost",
                             "Waiting for a saved viewer on Tailscale", "Waiting for a viewer"]
        for state in said {
            for sharing in [false, true] {
                let got = card(state, sharing: sharing)
                if (got.title == "Sharing your screen") != (sharing && live[state] != nil) {
                    fail("\"\(state)\" (sharing \(sharing)) is titled \(got.title)")
                }
                if reworded.contains(state) || (sharing && live[state] != nil) { continue }
                let shown = words(got.title + " " + (got.detail ?? ""))
                let lost = words(state).filter { !shown.contains($0) }
                if !lost.isEmpty { fail("\"\(state)\" (sharing \(sharing)) loses \(lost)") }
            }
        }
        if said.count < 60 { fail("only \(said.count) texts were found in the sources") }
        failures += wrong
    }
}

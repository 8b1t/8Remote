import Foundation

/// Checks how the apps choose the look of a status line. The text itself is never changed.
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

        // The Mac Host: the session's own words, whether it shares, whether pairing is being reset.
        expect(HostStatusTone.of(state: "Sharing off", sharing: false, resettingPairing: false), .idle, "idle")
        expect(HostStatusTone.of(state: "Pairing reset. Start Sharing to create a new invite.",
                                 sharing: false, resettingPairing: false), .idle, "pairing reset")
        expect(HostStatusTone.of(state: "Resetting reusable pairing", sharing: false, resettingPairing: true),
               .working, "resetting pairing")
        expect(HostStatusTone.of(state: "Preparing display", sharing: true, resettingPairing: false), .working, "preparing")
        expect(HostStatusTone.of(state: "Waiting for a viewer", sharing: true, resettingPairing: false), .working, "waiting")
        expect(HostStatusTone.of(state: "Peer disconnected.", sharing: true, resettingPairing: false),
               .working, "viewer left while sharing")
        expect(HostStatusTone.of(state: "Streaming main display", sharing: true, resettingPairing: false), .live, "streaming")
        expect(HostStatusTone.of(state: "Streaming main display over local network", sharing: true, resettingPairing: false),
               .live, "streaming locally")
        expect(HostStatusTone.of(state: "LAN test: Streaming main display", sharing: true, resettingPairing: false),
               .live, "test stream")
        expect(HostStatusTone.of(state: "Sharing stopped: the screen was locked", sharing: false, resettingPairing: false),
               .attention, "stopped by the system")
        expect(HostStatusTone.of(state: "Grant Screen Recording access to share", sharing: false, resettingPairing: false),
               .attention, "refused")
        expect(HostStatusTone.of(state: "Peer disconnected.", sharing: false, resettingPairing: false),
               .attention, "ended with an error")
        expect(HostStatusTone.of(state: "Streaming main display", sharing: false, resettingPairing: false),
               .attention, "stale streaming text after a stop")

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
}

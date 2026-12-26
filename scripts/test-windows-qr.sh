#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."

build_dir="$PWD/.build/windows-qr-test"
rm -rf "$build_dir"
mkdir -p "$build_dir/go" "$build_dir/png" "$build_dir/module-cache"
trap 'rm -rf "$build_dir"' EXIT

cp windows-host/qr.go windows-host/ui_canvas.go windows-host/ui_layout.go windows-host/session_controller.go windows-host/auth_guard.go "$build_dir/go/"
cat > "$build_dir/go/main.go" <<'GO'
package main

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
)

func consoleSupportsANSI() bool             { return true }
func hostLogPath() string                   { return "8RemoteHost.log" }
func hostLogf(string, ...any)               {}
func presetDimensionsAndBitrate(string, int) (int, int, int, error) { return 1920, 1080, 12_000_000, nil }
func effectiveTargetBitrate(string, int, int, bool) (int, int, int, error) { return 1920, 1080, 12_000_000, nil }
func detectLocalIPv4Candidates() ([]string, []string) { return nil, nil }
func randomBytes(int) ([]byte, error)       { return nil, nil }
func acceptPrivateViewer(net.Listener) (net.Conn, error) { return nil, nil }
func acceptPublicViewer(net.Listener, *AuthRateLimiter) (net.Conn, error) { return nil, nil }
func serveConnection(HostConfig, net.Conn, []byte, string, *WindowsInput, func()) {}
func serveConnectionWithAuth(HostConfig, net.Conn, []byte, string, *WindowsInput, func()) bool { return false }
func newPlatformKeepAwake(bool) (*KeepAwake, error) { return &KeepAwake{}, nil }
type HostConfig struct {
	HostAddress, RelayAddress, Codec, PublicHost, Quality string
	Port, UDPPort, MaxWidth, MaxHeight, FPS, Bitrate, CreditWindow, BitrateOverrideMbps, DisplayIndex int
	AllowInput, AllowPublic, KeepAwake, Reusable, CLI, ForceH264, LowPing, DisableFEC, MatchDisplay bool
	AuthGuard *AuthRateLimiter
	AllowInputCheck func() bool
	OnStreamInfo func(int, int, string)
	OnFramesSent func(uint64)
	OnChannelReady func(*HostChannel)
	OnSessionReady func()
	OnSessionClosed func(string)
}
type PersistentHostIdentity struct {
	ID  string
	Key []byte
}
type HostIdentityManager struct{}
func (m *HostIdentityManager) LoadOrCreate() (PersistentHostIdentity, error) { return PersistentHostIdentity{}, nil }
func (m *HostIdentityManager) Reset() (PersistentHostIdentity, error)        { return PersistentHostIdentity{}, nil }
func defaultHostIdentityManager() *HostIdentityManager                       { return &HostIdentityManager{} }
type HostPreferences struct {
	Reusable    bool
	KeepAwake   bool
	AllowPublic bool
	PublicHost  string
	UDPPort     int
	Quality     string
	FPS         int
	Codec       string
	LowPing     bool
	BitrateMbps int
	DisplayIndex int
	MatchDisplay bool
}
func SaveHostPreferences(HostPreferences) {}
type DisplayInfo struct {
	Index, Left, Top, Width, Height, RefreshHz int
	DeviceName string
	IsPrimary  bool
}
func (d DisplayInfo) Label() string      { return d.DeviceName }
func EnumWindowsDisplays() []DisplayInfo { return nil }
func RestoreAnyMatchedDisplay()          {}
type HostChannel struct{}
func (c *HostChannel) Close(string) {}
type WindowsInput struct{}
func NewWindowsInput() *WindowsInput { return &WindowsInput{} }
func (w *WindowsInput) ReleaseAll() {}
type KeepAwake struct{}
func (k *KeepAwake) Active() bool { return false }
func (k *KeepAwake) Release() {}
type ConnectionInvite struct {
	Host, Room, Ticket, PersistentID string
	Port uint16
	Key []byte
	Relay bool
}
func (c ConnectionInvite) URL() (string, error) { return "", nil }
func base64RawURL([]byte) string { return "" }

func writePBM(path string, grid [][]bool, addQuiet int) error {
	h := len(grid)
	w := len(grid[0])
	scale := 8
	totH := (h + 2*addQuiet) * scale
	totW := (w + 2*addQuiet) * scale
	var sb strings.Builder
	fmt.Fprintf(&sb, "P1\n%d %d\n", totW, totH)
	for r := 0; r < totH; r++ {
		mr := r/scale - addQuiet
		for c := 0; c < totW; c++ {
			mc := c/scale - addQuiet
			dark := mr >= 0 && mr < h && mc >= 0 && mc < w && grid[mr][mc]
			if dark {
				sb.WriteString("1 ")
			} else {
				sb.WriteString("0 ")
			}
		}
		sb.WriteByte('\n')
	}
	return os.WriteFile(path, []byte(sb.String()), 0o600)
}

func rasterizeANSI(rendered string) ([][]bool, error) {
	lines := strings.Split(strings.TrimSuffix(rendered, "\n"), "\n")
	var grid [][]bool
	for _, line := range lines {
		if !strings.HasPrefix(line, "\x1b[30;107m") || !strings.HasSuffix(line, "\x1b[0m") {
			return nil, fmt.Errorf("missing ANSI black-on-white wrapper")
		}
		body := strings.TrimSuffix(strings.TrimPrefix(line, "\x1b[30;107m"), "\x1b[0m")
		var top, bot []bool
		for _, ch := range body {
			switch ch {
			case '█':
				top = append(top, true)
				bot = append(bot, true)
			case '▀':
				top = append(top, true)
				bot = append(bot, false)
			case '▄':
				top = append(top, false)
				bot = append(bot, true)
			case ' ':
				top = append(top, false)
				bot = append(bot, false)
			default:
				return nil, fmt.Errorf("unexpected rune %q", ch)
			}
		}
		grid = append(grid, top, bot)
	}
	return grid, nil
}

func main() {
	outDir := os.Args[1]
	cases := []struct {
		name    string
		payload string
		invite  bool
		ansi    bool
	}{
		{"v1", "0123456789", false, false},
		{"v2", strings.Repeat("A", 25), false, false},
		{"v3", strings.Repeat("B", 45), false, false},
		{"v4", strings.Repeat("C", 70), false, false},
		{"v5-direct-lan", "eightremote://connect?v=1&host=192.168.1.50&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo", true, false},
		{"v5-direct-term-ansi", "eightremote://connect?v=1&host=192.168.1.50&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo", true, true},
		{"v6-tailscale", "eightremote://connect?v=1&host=100.100.100.100&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo", true, false},
		{"v6-padded", "eightremote://connect?v=1&host=100.100.100.100&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&pad=123456789012345", false, false},
		{"v7", strings.Repeat("D", 150), false, false},
		{"v8-relay", "eightremote://connect?v=1&host=192.168.1.50&port=48731&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&relay=1&room=AAAAAAAAAAAAAAAAAAAAAA&ticket=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA", true, false},
		{"v9", strings.Repeat("E", 220), false, false},
		{"v10", strings.Repeat("F", 260), false, false},
	}

	manifest, err := os.Create(filepath.Join(outDir, "manifest.tsv"))
	if err != nil {
		panic(err)
	}
	defer manifest.Close()

	for _, tc := range cases {
		var grid [][]bool
		quiet := 4
		if tc.ansi {
			rendered, err := renderTerminalQR(tc.payload, true)
			if err != nil {
				panic(err)
			}
			grid, err = rasterizeANSI(rendered)
			if err != nil {
				panic(err)
			}
			quiet = 0
		} else {
			grid, err = encodeQRMatrix(tc.payload)
			if err != nil {
				panic(err)
			}
		}
		pbm := filepath.Join(outDir, tc.name+".pbm")
		if err := writePBM(pbm, grid, quiet); err != nil {
			panic(err)
		}
		invFlag := "0"
		if tc.invite {
			invFlag = "1"
		}
		fmt.Fprintf(manifest, "%s\t%s\t%s\n", tc.name, invFlag, tc.payload)
	}

	// Verify QR straight from the full 740x592 rendered Windows GUI waiting screen.
	directPayload := "eightremote://connect?v=1&host=192.168.1.50&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo"
	qr, err := encodeQRMatrix(directPayload)
	if err != nil {
		panic(err)
	}
	snap := HostStatusSnapshot{
		Phase:        PhaseWaiting,
		Title:        "Waiting for viewer",
		AddressLabel: "Local IP",
		AddressValue: "192.168.1.50",
		Quality:      "1080p",
		FPS:          60,
		BitrateMbps:  12,
		AllowInput:   true,
		KeepAwake:    true,
		InviteURL:    directPayload,
		QRMatrix:     qr,
	}
	canvas := newUICanvas(uiLogicalW, uiLogicalH)
	layout := computeUILayout(uiLogicalW, uiLogicalH, 96, snap)
	_ = renderUI(canvas, layout, snap, uiInteractionState{}, 96)
	pngBytes, err := canvas.EncodePNG()
	if err != nil {
		panic(err)
	}
	if err := os.WriteFile(filepath.Join(outDir, "ui-waiting-card.png"), pngBytes, 0o600); err != nil {
		panic(err)
	}
	fmt.Fprintf(manifest, "ui-waiting-card\t1\t%s\n", directPayload)

	// Verify reusable invite QR with persist=<UUID> from the full Windows GUI waiting screen.
	reusablePayload := "eightremote://connect?v=1&host=100.64.10.20&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&persist=12345678-ABCD-4EF0-9123-456789ABCDEF"
	qrReusable, err := encodeQRMatrix(reusablePayload)
	if err != nil {
		panic(err)
	}
	snapReusable := snap
	snapReusable.AddressLabel = "Tailscale"
	snapReusable.AddressValue = "100.64.10.20"
	snapReusable.Codec = "hevc"
	snapReusable.Reusable = true
	snapReusable.InviteURL = reusablePayload
	snapReusable.QRMatrix = qrReusable
	canvasR := newUICanvas(uiLogicalW, uiLogicalH)
	layoutR := computeUILayout(uiLogicalW, uiLogicalH, 96, snapReusable)
	_ = renderUI(canvasR, layoutR, snapReusable, uiInteractionState{}, 96)
	pngBytesR, err := canvasR.EncodePNG()
	if err != nil {
		panic(err)
	}
	if err := os.WriteFile(filepath.Join(outDir, "ui-waiting-reusable.png"), pngBytesR, 0o600); err != nil {
		panic(err)
	}
	fmt.Fprintf(manifest, "ui-waiting-reusable\t1\t%s\n", reusablePayload)

	// Verify public direct reusable invite QR from the full Windows GUI waiting screen (RFC 5737 fixture IP).
	publicPayload := "eightremote://connect?v=1&host=203.0.113.10&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&persist=12345678-ABCD-4EF0-9123-456789ABCDEF"
	qrPublic, err := encodeQRMatrix(publicPayload)
	if err != nil {
		panic(err)
	}
	snapPublic := snapReusable
	snapPublic.AddressLabel = "Public IP"
	snapPublic.AddressValue = "203.0.113.10"
	snapPublic.AllowPublic = true
	snapPublic.PublicHost = "203.0.113.10"
	snapPublic.TCPPort = 48732
	snapPublic.UDPPort = 48733
	snapPublic.InviteURL = publicPayload
	snapPublic.QRMatrix = qrPublic
	canvasP := newUICanvas(uiLogicalW, uiLogicalH)
	layoutP := computeUILayout(uiLogicalW, uiLogicalH, 96, snapPublic)
	_ = renderUI(canvasP, layoutP, snapPublic, uiInteractionState{}, 96)
	pngBytesP, err := canvasP.EncodePNG()
	if err != nil {
		panic(err)
	}
	if err := os.WriteFile(filepath.Join(outDir, "ui-waiting-public.png"), pngBytesP, 0o600); err != nil {
		panic(err)
	}
	fmt.Fprintf(manifest, "ui-waiting-public\t1\t%s\n", publicPayload)
}
GO

(cd "$build_dir/go" && go run main.go qr.go ui_canvas.go ui_layout.go session_controller.go auth_guard.go "$build_dir/png")
for pbm in "$build_dir/png"/*.pbm; do
    name="$(basename "$pbm" .pbm)"
    sips -s format png "$pbm" --out "$build_dir/png/$name.png" >/dev/null
done

cat > "$build_dir/verify.swift" <<'SWIFT'
import CoreImage
import Foundation

@main
struct VerifyWindowsQR {
    static func main() throws {
        let dir = CommandLine.arguments[1]
        let manifestPath = (dir as NSString).appendingPathComponent("manifest.tsv")
        let manifest = try String(contentsOfFile: manifestPath, encoding: .utf8)
        guard let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        ) else {
            fputs("FAIL: could not create CIDetector\n", stderr)
            exit(1)
        }
        var count = 0
        for line in manifest.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            precondition(parts.count == 3, "bad manifest line: \(line)")
            let name = String(parts[0])
            let parseInvite = parts[1] == "1"
            let expected = String(parts[2])
            let pngPath = (dir as NSString).appendingPathComponent("\(name).png")
            guard let image = CIImage(contentsOf: URL(fileURLWithPath: pngPath)) else {
                fputs("FAIL: could not load \(pngPath)\n", stderr)
                exit(1)
            }
            let features = detector.features(in: image).compactMap { $0 as? CIQRCodeFeature }
            guard features.count == 1, let got = features[0].messageString else {
                fputs("FAIL: \(name) expected 1 QR feature, got \(features.count)\n", stderr)
                exit(1)
            }
            guard got == expected else {
                fputs("FAIL: \(name) payload mismatch\n", stderr)
                exit(1)
            }
            if parseInvite {
                let parsed = try ConnectionInvite.parse(got)
                if name == "ui-waiting-reusable" || name == "ui-waiting-public" {
                    guard parsed.persistentID?.uuidString == "12345678-ABCD-4EF0-9123-456789ABCDEF" else {
                        fputs("FAIL: \(name) missing persistentID\n", stderr)
                        exit(1)
                    }
                }
            }
            count += 1
            print("PASS \(name)\(parseInvite ? " (ConnectionInvite.parse OK)" : "")")
        }
        print("PASS \(count)/\(count) Windows QR codes decoded by Apple CIDetector")
    }
}
SWIFT

xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path "$build_dir/module-cache" \
    apple/Shared/CryptoSession.swift apple/Shared/Protocol.swift \
    "$build_dir/verify.swift" -o "$build_dir/verify"
"$build_dir/verify" "$build_dir/png"

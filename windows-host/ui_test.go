package main

import (
	"bytes"
	"encoding/json"
	"image/png"
	"net"
	"strings"
	"testing"
	"time"
)

func testSnapshots() map[string]HostStatusSnapshot {
	directURL := "eightremote://connect?v=1&host=192.168.1.50&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo"
	qr, _ := encodeQRMatrix(directURL)
	return map[string]HostStatusSnapshot{
		"idle": {
			Phase:            PhaseIdle,
			Title:            "Ready to share",
			Subtitle:         "No peer connected",
			AddressLabel:     "Tailscale",
			AddressValue:     "100.64.10.20",
			CanSwitchAddress: true,
			UseTailscale:     true,
			Quality:          "1080p",
			FPS:              60,
			Codec:            "auto",
			BitrateMbps:      12,
			AllowInput:       false,
			KeepAwake:        true,
		},
		"waiting": {
			Phase:            PhaseWaiting,
			Title:            "Waiting for viewer",
			Subtitle:         "Port 48732 · Reusable · Private only",
			AddressLabel:     "Local IP",
			AddressValue:     "192.168.1.50",
			CanSwitchAddress: false,
			Quality:          "1440p",
			FPS:              60,
			Codec:            "hevc",
			BitrateMbps:      18,
			AllowInput:       true,
			KeepAwake:        true,
			KeepAwakeActive:  true,
			Reusable:         true,
			InviteURL:        directURL,
			QRMatrix:         qr,
		},
		"streaming": {
			Phase:           PhaseStreaming,
			Title:           "Sharing your screen",
			Subtitle:        "1 viewer connected",
			AddressLabel:    "Local IP",
			AddressValue:    "192.168.1.50",
			Quality:         "native",
			FPS:             120,
			Codec:           "hevc",
			BitrateMbps:     48,
			AllowInput:      true,
			KeepAwake:       true,
			KeepAwakeActive: true,
			Reusable:        true,
			StreamWidth:     2560,
			StreamHeight:    1440,
			EncoderSummary:  "H.264 High · Hardware MFT",
			FramesSent:      1420,
		},
		"public_waiting": {
			Phase:        PhaseWaiting,
			Title:        "Waiting for viewer",
			Subtitle:     "TCP 48732 · UDP 48733 · Reusable · Public",
			AddressLabel: "Public IP",
			AddressValue: "203.0.113.10",
			AllowPublic:  true,
			PublicHost:   "203.0.113.10",
			TCPPort:      48732,
			UDPPort:      48733,
			Quality:      "1080p",
			FPS:          60,
			Codec:        "auto",
			BitrateMbps:  12,
			AllowInput:   true,
			KeepAwake:    true,
			Reusable:     true,
			InviteURL:    directURL,
			QRMatrix:     qr,
		},
		"error": {
			Phase:        PhaseError,
			Title:        "Sharing stopped",
			Subtitle:     "Check details on the right",
			AddressLabel: "Local IP",
			AddressValue: "192.168.1.50",
			Quality:      "1080p",
			FPS:          60,
			Codec:        "h264",
			BitrateMbps:  12,
			ErrorMessage: "Could not listen on port 48732",
		},
	}
}

func TestUILayoutDPIAndBounds(t *testing.T) {
	snaps := testSnapshots()
	for _, dpi := range []int{96, 120, 144, 192} {
		w := scalePx(uiLogicalW, float64(dpi)/96.0)
		h := scalePx(uiLogicalH, float64(dpi)/96.0)
		bounds := uiRect{X: 0, Y: 0, W: w, H: h}
		for name, snap := range snaps {
			l := computeUILayout(w, h, dpi, snap)
			staticRects := []struct {
				label string
				rect  uiRect
			}{
				{"BrandMark", l.BrandMark},
				{"StatusBox", l.StatusBox},
				{"LeftCard", l.LeftCard},
				{"RightCard", l.RightCard},
				{"StartStopBtn", l.StartStopBtn},
				{"AddrRow", l.AddrRow},
				{"CopyAddrBtn", l.CopyAddrBtn},
				{"InputRow", l.InputRow},
				{"InputToggle", l.InputToggle},
				{"AwakeRow", l.AwakeRow},
				{"AwakeToggle", l.AwakeToggle},
				{"ReusableRow", l.ReusableRow},
				{"ReusableToggle", l.ReusableToggle},
				{"ResetPairingBtn", l.ResetPairingBtn},
				{"PublicRow", l.PublicRow},
				{"PublicToggle", l.PublicToggle},
				{"PastePublicBtn", l.PastePublicBtn},
				{"LowPingRow", l.LowPingRow},
				{"LowPingToggle", l.LowPingToggle},
				{"MatchDisplayRow", l.MatchDisplayRow},
				{"MatchDisplayToggle", l.MatchDisplayToggle},
				{"DisplayRow", l.DisplayRow},
				{"DisplayCycleBtn", l.DisplayCycleBtn},
				{"QualityTrack", l.QualityTrack},
				{"BitrateTrack", l.BitrateTrack},
				{"FPSTrack", l.FPSTrack},
				{"CodecTrack", l.CodecTrack},
				{"QRCard", l.QRCard},
				{"CopyInvite", l.CopyInvite},
			}
			for _, item := range staticRects {
				if item.rect.X < bounds.X || item.rect.Y < bounds.Y ||
					item.rect.X+item.rect.W > bounds.W || item.rect.Y+item.rect.H > bounds.H {
					t.Fatalf("dpi=%d state=%s %s out of bounds: %+v not in %+v", dpi, name, item.label, item.rect, bounds)
				}
			}
			if l.LeftCard.Overlaps(l.RightCard) {
				t.Fatalf("dpi=%d cards overlap", dpi)
			}
			if l.InputRow.Overlaps(l.AwakeRow) || l.AwakeRow.Overlaps(l.ReusableRow) || l.ReusableRow.Overlaps(l.PublicRow) || l.PublicRow.Overlaps(l.LowPingRow) || l.LowPingRow.Overlaps(l.MatchDisplayRow) || l.MatchDisplayRow.Overlaps(l.DisplayRow) || l.DisplayRow.Overlaps(l.QualityTrack) || l.QualityTrack.Overlaps(l.BitrateTrack) || l.BitrateTrack.Overlaps(l.FPSTrack) || l.FPSTrack.Overlaps(l.CodecTrack) {
				t.Fatalf("dpi=%d left card rows overlap", dpi)
			}
			if l.PastePublicBtn.Overlaps(l.PublicToggle) {
				t.Fatalf("dpi=%d PastePublicBtn overlaps PublicToggle", dpi)
			}
			if l.CodecTrack.X < l.LeftCard.X || l.CodecTrack.Y < l.LeftCard.Y ||
				l.CodecTrack.X+l.CodecTrack.W > l.LeftCard.X+l.LeftCard.W ||
				l.CodecTrack.Y+l.CodecTrack.H > l.LeftCard.Y+l.LeftCard.H {
				t.Fatalf("dpi=%d state=%s CodecTrack not inside LeftCard: %+v not in %+v", dpi, name, l.CodecTrack, l.LeftCard)
			}
			if l.ResetPairingBtn.Overlaps(l.ReusableToggle) {
				t.Fatalf("dpi=%d ResetPairingBtn overlaps ReusableToggle", dpi)
			}
			if l.QRCard.Overlaps(l.CopyInvite) {
				t.Fatalf("dpi=%d QRCard overlaps CopyInvite", dpi)
			}
			if snap.CanSwitchAddress && !snap.IsSharing() {
				if l.SwitchBtn.Overlaps(l.CopyAddrBtn) {
					t.Fatalf("dpi=%d SwitchBtn overlaps CopyAddrBtn", dpi)
				}
			}
		}
	}
}

func TestUIHitTestControls(t *testing.T) {
	snaps := testSnapshots()
	idle := snaps["idle"]
	l := computeUILayout(uiLogicalW, uiLogicalH, 96, idle)
	hit := func(lay uiLayout, r uiRect, s HostStatusSnapshot) uiControlID {
		x, y := r.X+r.W/2, r.Y+r.H/2
		return lay.HitTest(x, y, s)
	}

	if got := hit(l, l.StartStopBtn, idle); got != ctlStartStop {
		t.Fatalf("StartStopBtn hit=%v", got)
	}
	if got := hit(l, l.CopyAddrBtn, idle); got != ctlCopyAddr {
		t.Fatalf("CopyAddrBtn hit=%v", got)
	}
	if got := hit(l, l.SwitchBtn, idle); got != ctlSwitchAddr {
		t.Fatalf("SwitchBtn hit=%v", got)
	}
	if got := hit(l, l.InputToggle, idle); got != ctlToggleInput {
		t.Fatalf("InputToggle hit=%v", got)
	}
	if got := hit(l, l.AwakeToggle, idle); got != ctlToggleAwake {
		t.Fatalf("AwakeToggle hit=%v", got)
	}
	if got := hit(l, l.ReusableToggle, idle); got != ctlToggleReusable {
		t.Fatalf("ReusableToggle hit=%v", got)
	}
	if got := hit(l, l.ResetPairingBtn, idle); got != ctlResetPairing {
		t.Fatalf("ResetPairingBtn hit=%v", got)
	}
	if got := hit(l, l.PublicToggle, idle); got != ctlTogglePublic {
		t.Fatalf("PublicToggle hit=%v", got)
	}
	if got := hit(l, l.PastePublicBtn, idle); got != ctlPastePublicIP {
		t.Fatalf("PastePublicBtn hit=%v", got)
	}
	if got := hit(l, l.LowPingToggle, idle); got != ctlToggleLowPing {
		t.Fatalf("LowPingToggle hit=%v", got)
	}
	if got := hit(l, l.MatchDisplayToggle, idle); got != ctlToggleMatchDisplay {
		t.Fatalf("MatchDisplayToggle hit=%v", got)
	}
	multiDisp := idle
	multiDisp.Displays = []DisplayInfo{
		{Index: 0, Width: 3440, Height: 1440, RefreshHz: 144, IsPrimary: true},
		{Index: 1, Width: 2360, Height: 1640, RefreshHz: 60, IsPrimary: false},
	}
	lm := computeUILayout(uiLogicalW, uiLogicalH, 96, multiDisp)
	if got := hit(lm, lm.DisplayCycleBtn, multiDisp); got != ctlCycleDisplay {
		t.Fatalf("DisplayCycleBtn hit=%v", got)
	}
	for i, btn := range l.BitrateBtns {
		if got := hit(l, btn, idle); got != ctlBitrate0+uiControlID(i) {
			t.Fatalf("BitrateBtn[%d] hit=%v", i, got)
		}
	}
	unsetPublic := idle
	unsetPublic.AllowPublic = true
	unsetPublic.AddressValue = publicHostPlaceholder
	if got := hit(computeUILayout(uiLogicalW, uiLogicalH, 96, unsetPublic), l.CopyAddrBtn, unsetPublic); got != ctlNone {
		t.Fatalf("CopyAddrBtn must be disabled for placeholder public host, got=%v", got)
	}
	if got := hit(l, l.CopyInvite, idle); got != ctlNone {
		t.Fatalf("CopyInvite must be inactive while idle, got=%v", got)
	}
	for i, btn := range l.QualityBtns {
		if got := hit(l, btn, idle); got != ctlQuality0+uiControlID(i) {
			t.Fatalf("QualityBtn[%d] hit=%v", i, got)
		}
	}
	for i, btn := range l.FPSBtns {
		if got := hit(l, btn, idle); got != ctlFPS0+uiControlID(i) {
			t.Fatalf("FPSBtn[%d] hit=%v", i, got)
		}
	}
	for i, btn := range l.CodecBtns {
		if got := hit(l, btn, idle); got != ctlCodec0+uiControlID(i) {
			t.Fatalf("CodecBtn[%d] hit=%v", i, got)
		}
	}

	waiting := snaps["waiting"]
	lw := computeUILayout(uiLogicalW, uiLogicalH, 96, waiting)
	if got := hit(lw, lw.CopyInvite, waiting); got != ctlCopyInvite {
		t.Fatalf("CopyInvite hit=%v while waiting", got)
	}
	if got := hit(lw, lw.QualityBtns[0], waiting); got != ctlNone {
		t.Fatalf("QualityBtn must be locked while waiting, got=%v", got)
	}
	if got := hit(lw, lw.FPSBtns[0], waiting); got != ctlNone {
		t.Fatalf("FPSBtn must be locked while waiting, got=%v", got)
	}
	if got := hit(lw, lw.CodecBtns[0], waiting); got != ctlNone {
		t.Fatalf("CodecBtn must be locked while waiting, got=%v", got)
	}
	if got := hit(lw, lw.LowPingToggle, waiting); got != ctlNone {
		t.Fatalf("LowPingToggle must be locked while waiting, got=%v", got)
	}
	if got := hit(lw, lw.MatchDisplayToggle, waiting); got != ctlNone {
		t.Fatalf("MatchDisplayToggle must be locked while waiting, got=%v", got)
	}
	if got := hit(lw, lw.BitrateBtns[0], waiting); got != ctlNone {
		t.Fatalf("BitrateBtn must be locked while waiting, got=%v", got)
	}
	if got := hit(lw, lw.InputToggle, waiting); got != ctlToggleInput {
		t.Fatalf("ToggleInput must stay live while sharing, got=%v", got)
	}
	if got := hit(lw, lw.ReusableToggle, waiting); got != ctlNone {
		t.Fatalf("ReusableToggle must be locked while sharing, got=%v", got)
	}
	if got := hit(lw, lw.ResetPairingBtn, waiting); got != ctlNone {
		t.Fatalf("ResetPairingBtn must be locked while sharing, got=%v", got)
	}
	if got := hit(lw, lw.PublicToggle, waiting); got != ctlNone {
		t.Fatalf("PublicToggle must be locked while sharing, got=%v", got)
	}
	if got := hit(lw, lw.PastePublicBtn, waiting); got != ctlNone {
		t.Fatalf("PastePublicBtn must be locked while sharing, got=%v", got)
	}
}

func TestLowPingAndBitrateControls(t *testing.T) {
	_, _, base1080, err := effectiveTargetBitrate("1080p", 60, 0, false)
	if err != nil || base1080 != 12_000_000 {
		t.Fatalf("1080p@60 base = %d err=%v, want 12000000", base1080, err)
	}
	_, _, lp1080, err := effectiveTargetBitrate("1080p", 60, 0, true)
	if err != nil || lp1080 != 6_000_000 {
		t.Fatalf("1080p@60 lowPing = %d err=%v, want 6000000", lp1080, err)
	}
	_, _, lp720, err := effectiveTargetBitrate("720p", 30, 0, true)
	if err != nil || lp720 != 3_000_000 {
		t.Fatalf("720p@30 lowPing floor = %d err=%v, want 3000000", lp720, err)
	}
	_, _, ov, err := effectiveTargetBitrate("1080p", 60, 8, true)
	if err != nil || ov != 8_000_000 {
		t.Fatalf("manual override = %d err=%v, want 8000000", ov, err)
	}

	ctrl := NewHostController(HostConfig{MaxWidth: 1920, MaxHeight: 1080, FPS: 60}, nil)
	if ctrl.Snapshot().BitrateMbps != 12 || ctrl.Snapshot().LowPing {
		t.Fatalf("unexpected initial snap: %+v", ctrl.Snapshot())
	}
	ctrl.SetLowPing(true)
	if !ctrl.Snapshot().LowPing || ctrl.Snapshot().BitrateMbps != 6 {
		t.Fatalf("after SetLowPing(true): lowPing=%v br=%d", ctrl.Snapshot().LowPing, ctrl.Snapshot().BitrateMbps)
	}
	ctrl.SetBitrateMbps(4)
	if ctrl.Snapshot().BitrateOverrideMbps != 4 || ctrl.Snapshot().BitrateMbps != 4 {
		t.Fatalf("after SetBitrateMbps(4): ov=%d br=%d", ctrl.Snapshot().BitrateOverrideMbps, ctrl.Snapshot().BitrateMbps)
	}
	ctrl.SetBitrateMbps(0)
	if ctrl.Snapshot().BitrateOverrideMbps != 0 || ctrl.Snapshot().BitrateMbps != 6 {
		t.Fatalf("after SetBitrateMbps(0): ov=%d br=%d", ctrl.Snapshot().BitrateOverrideMbps, ctrl.Snapshot().BitrateMbps)
	}
	ctrl.SetBitrateMbps(99)
	if ctrl.Snapshot().BitrateOverrideMbps != 0 {
		t.Fatalf("invalid bitrate override accepted: %d", ctrl.Snapshot().BitrateOverrideMbps)
	}
}

func TestUIRenderStatesAndPNG(t *testing.T) {
	snaps := testSnapshots()
	for name, snap := range snaps {
		canvas := newUICanvas(uiLogicalW, uiLogicalH)
		l := computeUILayout(uiLogicalW, uiLogicalH, 96, snap)
		cmds := renderUI(canvas, l, snap, uiInteractionState{Hovered: ctlStartStop}, 96)
		if len(cmds) < 5 {
			t.Fatalf("state=%s produced unexpectedly few text commands: %d", name, len(cmds))
		}
		pngBytes, err := canvas.EncodePNG()
		if err != nil {
			t.Fatalf("state=%s PNG encode failed: %v", name, err)
		}
		if _, err := png.Decode(bytes.NewReader(pngBytes)); err != nil {
			t.Fatalf("state=%s produced invalid PNG: %v", name, err)
		}
		if name == "waiting" {
			// Ensure QR card border/quiet-zone corner is pure white.
			qx, qy := l.QRCard.X+12, l.QRCard.Y+12
			off := (qy*canvas.W + qx) * 4
			if canvas.Pix[off] != 255 || canvas.Pix[off+1] != 255 || canvas.Pix[off+2] != 255 {
				t.Fatalf("waiting QR quiet zone pixel not pure white: BGR=%v", canvas.Pix[off:off+3])
			}
		}
	}
}

func TestHostControllerLoopbackLifecycle(t *testing.T) {
	notifyCh := make(chan struct{}, 64)
	ctrl := NewHostController(HostConfig{
		HostAddress: "127.0.0.1",
		Port:        0,
		MaxWidth:    1920,
		MaxHeight:   1080,
		FPS:         60,
		Bitrate:     12_000_000,
		AllowInput:  false,
		KeepAwake:   false,
	}, func() {
		select {
		case notifyCh <- struct{}{}:
		default:
		}
	})
	defer ctrl.Shutdown()

	ctrl.SetQuality("1440p")
	ctrl.SetFPS(120)
	ctrl.SetCodec("hevc")
	s0 := ctrl.Snapshot()
	if s0.Quality != "1440p" || s0.FPS != 120 || s0.Codec != "hevc" || s0.IsSharing() {
		t.Fatalf("unexpected initial snapshot after edits: %+v", s0)
	}

	ctrl.Start()
	deadline := time.Now().Add(3 * time.Second)
	var waiting HostStatusSnapshot
	for time.Now().Before(deadline) {
		waiting = ctrl.Snapshot()
		if waiting.Phase == PhaseWaiting && waiting.InviteURL != "" && len(waiting.QRMatrix) > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if waiting.Phase != PhaseWaiting || !strings.HasPrefix(waiting.InviteURL, "eightremote://connect?") || len(waiting.QRMatrix) == 0 {
		t.Fatalf("controller did not reach PhaseWaiting cleanly: %+v", waiting)
	}
	if _, err := ParseConnectionInvite(waiting.InviteURL); err != nil {
		t.Fatalf("generated invite invalid: %v", err)
	}

	// Quality, FPS, and Codec must be locked while sharing.
	ctrl.SetQuality("720p")
	ctrl.SetFPS(30)
	ctrl.SetCodec("h264")
	if s := ctrl.Snapshot(); s.Quality != "1440p" || s.FPS != 120 || s.Codec != "hevc" {
		t.Fatalf("quality/fps/codec mutated while sharing: %+v", s)
	}

	// AllowInput stays live-toggleable while sharing.
	ctrl.SetAllowInput(true)
	if !ctrl.allowInput.Load() || !ctrl.Snapshot().AllowInput {
		t.Fatal("SetAllowInput(true) did not take effect while sharing")
	}
	ctrl.SetAllowInput(false)
	if ctrl.allowInput.Load() || ctrl.Snapshot().AllowInput {
		t.Fatal("SetAllowInput(false) did not take effect while sharing")
	}

	ctrl.Stop()
	after := ctrl.Snapshot()
	if after.Phase != PhaseIdle || after.InviteURL != "" || len(after.QRMatrix) != 0 || after.IsSharing() {
		t.Fatalf("Stop did not reset controller cleanly: %+v", after)
	}
}

func testViewerHandshake(t *testing.T, addr string, secret []byte, sendDisconnect bool) error {
	t.Helper()
	conn, err := net.DialTimeout("tcp", addr, 2*time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))

	clientNonce, err := randomBytes(32)
	if err != nil {
		return err
	}
	hello, err := MakeViewerHello(secret, clientNonce)
	if err != nil {
		return err
	}
	hb, err := json.Marshal(hello)
	if err != nil {
		return err
	}
	if err := writeFramed(conn, hb); err != nil {
		return err
	}
	respBytes, err := readFramed(conn, MaxHandshakeBytes)
	if err != nil {
		return err
	}
	var resp HandshakeMessage
	if err := json.Unmarshal(respBytes, &resp); err != nil {
		return err
	}
	if !VerifyHostResponse(resp, secret, clientNonce) {
		return errAuthRejected
	}
	v2hKey, err := DeriveDirectionKey(secret, clientNonce, resp.Nonce, viewerDirectionInfo)
	if err != nil {
		return err
	}
	sendDir, err := NewCipherDirection(v2hKey, viewerDirectionInfo)
	if err != nil {
		return err
	}
	readyMsg, err := FrameMessage(MsgTypeReady, nil)
	if err != nil {
		return err
	}
	box, err := sendDir.Seal(readyMsg)
	if err != nil {
		return err
	}
	if err := writeFramed(conn, box); err != nil {
		return err
	}
	if sendDisconnect {
		disc, _ := FrameMessage(MsgTypeDisconnect, nil)
		discBox, _ := sendDir.Seal(disc)
		_ = writeFramed(conn, discBox)
	}
	return nil
}

var errAuthRejected = &testError{"auth rejected"}

type testError struct{ msg string }

func (e *testError) Error() string { return e.msg }

func TestHostControllerReusableReconnectAndReset(t *testing.T) {
	store := &testIdentityStore{}
	ctrl := NewHostController(HostConfig{
		HostAddress: "127.0.0.1",
		Port:        0,
		MaxWidth:    1920,
		MaxHeight:   1080,
		FPS:         60,
		Bitrate:     12_000_000,
	}, nil)
	ctrl.identityMgr = NewHostIdentityManager(store)
	defer ctrl.Shutdown()

	ctrl.SetReusable(true)
	ctrl.Start()

	waitForWaiting := func(prevURL string) HostStatusSnapshot {
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			s := ctrl.Snapshot()
			if s.Phase == PhaseWaiting && s.InviteURL != "" && (prevURL == "" || s.InviteURL == prevURL) {
				return s
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("controller did not reach PhaseWaiting (last=%+v)", ctrl.Snapshot())
		return HostStatusSnapshot{}
	}

	w1 := waitForWaiting("")
	inv1, err := ParseConnectionInvite(w1.InviteURL)
	if err != nil {
		t.Fatalf("invalid reusable invite: %v", err)
	}
	if !isCanonicalUUID(inv1.PersistentID) {
		t.Fatalf("expected canonical uppercase persist UUID, got %q", inv1.PersistentID)
	}
	addr1 := "127.0.0.1:" + itoaPort(inv1.Port)

	// Viewer #1 connects, authenticates, disconnects.
	if err := testViewerHandshake(t, addr1, inv1.Key, true); err != nil {
		t.Fatalf("viewer #1 failed: %v", err)
	}
	// Must return to PhaseWaiting with the SAME invite URL and open listener.
	time.Sleep(60 * time.Millisecond)
	w2 := waitForWaiting(w1.InviteURL)
	if w2.InviteURL != w1.InviteURL {
		t.Fatalf("reusable invite changed after disconnect")
	}

	// Viewer #2 reconnects using the SAME saved key without restarting sharing.
	if err := testViewerHandshake(t, addr1, inv1.Key, true); err != nil {
		t.Fatalf("viewer #2 reconnect failed: %v", err)
	}

	// ResetPairing stops sharing and rotates UUID + key.
	ctrl.ResetPairing()
	if s := ctrl.Snapshot(); s.IsSharing() {
		t.Fatalf("ResetPairing did not stop sharing: %+v", s)
	}

	ctrl.Start()
	w3 := waitForWaiting("")
	inv2, err := ParseConnectionInvite(w3.InviteURL)
	if err != nil {
		t.Fatalf("invalid post-reset invite: %v", err)
	}
	if inv2.PersistentID == inv1.PersistentID || bytes.Equal(inv2.Key, inv1.Key) {
		t.Fatal("ResetPairing did not rotate both persistent UUID and key")
	}
	addr2 := "127.0.0.1:" + itoaPort(inv2.Port)
	if err := testViewerHandshake(t, addr2, inv1.Key, true); err == nil {
		t.Fatal("expected old pairing key to be rejected after ResetPairing")
	}
}

func itoaPort(p uint16) string {
	return strings.TrimSpace(string(appendUint(nil, uint64(p))))
}

func appendUint(dst []byte, v uint64) []byte {
	if v == 0 {
		return append(dst, '0')
	}
	var buf [20]byte
	i := len(buf)
	for v > 0 {
		i--
		buf[i] = byte('0' + v%10)
		v /= 10
	}
	return append(dst, buf[i:]...)
}

func TestCodecNormalizationAndPrefsRoundTrip(t *testing.T) {
	cases := map[string]string{
		"auto":    "auto",
		"hevc":    "hevc",
		"h265":    "hevc",
		"H.265":   "hevc",
		"265":     "hevc",
		"h264":    "h264",
		"H.264":   "h264",
		"264":     "h264",
		"":        "auto",
		"invalid": "auto",
	}
	for in, want := range cases {
		if got := normalizeCodecKey(in); got != want {
			t.Fatalf("normalizeCodecKey(%q)=%q, want %q", in, got, want)
		}
	}

	tmp := t.TempDir()
	t.Setenv("LOCALAPPDATA", tmp)
	want := HostPreferences{
		Reusable:    true,
		KeepAwake:   true,
		AllowPublic: true,
		PublicHost:  "203.0.113.10",
		UDPPort:     48733,
		Quality:     "1440p",
		FPS:         120,
		Codec:       "h265",
	}
	SaveHostPreferences(want)
	got := LoadHostPreferences()
	if got.Codec != "hevc" || got.Quality != "1440p" || got.FPS != 120 || !got.Reusable || !got.KeepAwake || !got.AllowPublic || got.PublicHost != "203.0.113.10" || got.UDPPort != 48733 {
		t.Fatalf("prefs round-trip mismatch: got=%+v", got)
	}

	// Verify invalid persisted public host and port are sanitized.
	SaveHostPreferences(HostPreferences{AllowPublic: true, PublicHost: "http://bad", UDPPort: 70000})
	sanitized := LoadHostPreferences()
	if sanitized.PublicHost != "" || sanitized.UDPPort != 0 {
		t.Fatalf("expected invalid prefs sanitized, got=%+v", sanitized)
	}
}

func TestHostControllerPublicDirectAndAuthBan(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("LOCALAPPDATA", tmp)

	ctrl := NewHostController(HostConfig{
		Port:      0,
		MaxWidth:  1920,
		MaxHeight: 1080,
		FPS:       60,
		Bitrate:   12_000_000,
	}, nil)
	defer ctrl.Shutdown()

	// Enabling public mode without setting a public IP must refuse to start.
	ctrl.SetAllowPublic(true)
	if s := ctrl.Snapshot(); !s.AllowPublic || s.AddressValue != publicHostPlaceholder {
		t.Fatalf("expected placeholder address when public host unset, got %+v", s)
	}
	ctrl.Start()
	if s := ctrl.Snapshot(); s.Phase != PhaseError || !strings.Contains(s.ErrorMessage, "Paste IP") {
		t.Fatalf("expected PhaseError requiring Paste IP, got %+v", s)
	}

	// Invalid public host is rejected.
	if ctrl.SetPublicHost("http://not-valid") {
		t.Fatal("expected invalid public host rejected")
	}
	// Valid static IP sets host and allows starting.
	if !ctrl.SetPublicHost("203.0.113.10") {
		t.Fatal("expected valid RFC 5737 public host accepted")
	}
	ctrl.Start()
	deadline := time.Now().Add(3 * time.Second)
	var waiting HostStatusSnapshot
	for time.Now().Before(deadline) {
		waiting = ctrl.Snapshot()
		if waiting.Phase == PhaseWaiting && waiting.InviteURL != "" {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if waiting.Phase != PhaseWaiting || waiting.TCPPort <= 0 || waiting.UDPPort != waiting.TCPPort+1 {
		t.Fatalf("unexpected public waiting snapshot: %+v", waiting)
	}
	inv, err := ParseConnectionInvite(waiting.InviteURL)
	if err != nil || inv.Host != "203.0.113.10" {
		t.Fatalf("unexpected public invite: inv=%+v err=%v", inv, err)
	}

	// Five failed handshakes on the live loopback listener must keep PhaseWaiting
	// and ban the source IP from further attempts.
	wrongKey := bytes.Repeat([]byte{0xee}, 32)
	addr := "127.0.0.1:" + itoaPort(inv.Port)
	for i := 0; i < authGuardMaxFailures; i++ {
		if err := testViewerHandshake(t, addr, wrongKey, false); err == nil {
			t.Fatalf("wrong key handshake %d unexpectedly succeeded", i+1)
		}
	}
	time.Sleep(50 * time.Millisecond)
	if s := ctrl.Snapshot(); s.Phase != PhaseWaiting {
		t.Fatalf("expected one-shot public listener to remain PhaseWaiting after failed handshakes, got %+v", s)
	}
	loopAddr := &net.TCPAddr{IP: net.ParseIP("127.0.0.1").To4(), Port: 50000}
	if allowed, banned := ctrl.authGuard.AllowAttempt(loopAddr, time.Now()); allowed || !banned {
		t.Fatalf("expected loopback source banned after %d failures, got allowed=%v banned=%v", authGuardMaxFailures, allowed, banned)
	}
	ctrl.Stop()
}

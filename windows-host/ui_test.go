package main

import (
	"bytes"
	"image/png"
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
			BitrateMbps:      12,
			AllowInput:       false,
			KeepAwake:        true,
		},
		"waiting": {
			Phase:            PhaseWaiting,
			Title:            "Waiting for viewer",
			Subtitle:         "Port 48732 · Private addresses only",
			AddressLabel:     "Local IP",
			AddressValue:     "192.168.1.50",
			CanSwitchAddress: false,
			Quality:          "1440p",
			FPS:              60,
			BitrateMbps:      18,
			AllowInput:       true,
			KeepAwake:        true,
			KeepAwakeActive:  true,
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
			BitrateMbps:     48,
			AllowInput:      true,
			KeepAwake:       true,
			KeepAwakeActive: true,
			StreamWidth:     2560,
			StreamHeight:    1440,
			EncoderSummary:  "H.264 High · Hardware MFT",
			FramesSent:      1420,
		},
		"error": {
			Phase:        PhaseError,
			Title:        "Sharing stopped",
			Subtitle:     "Check details on the right",
			AddressLabel: "Local IP",
			AddressValue: "192.168.1.50",
			Quality:      "1080p",
			FPS:          60,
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
				{"QualityTrack", l.QualityTrack},
				{"FPSTrack", l.FPSTrack},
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
			if l.InputRow.Overlaps(l.AwakeRow) || l.AwakeRow.Overlaps(l.QualityTrack) || l.QualityTrack.Overlaps(l.FPSTrack) {
				t.Fatalf("dpi=%d left card rows overlap", dpi)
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
	if got := hit(lw, lw.InputToggle, waiting); got != ctlToggleInput {
		t.Fatalf("ToggleInput must stay live while sharing, got=%v", got)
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
	s0 := ctrl.Snapshot()
	if s0.Quality != "1440p" || s0.FPS != 120 || s0.IsSharing() {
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

	// Quality & FPS must be locked while sharing.
	ctrl.SetQuality("720p")
	ctrl.SetFPS(30)
	if s := ctrl.Snapshot(); s.Quality != "1440p" || s.FPS != 120 {
		t.Fatalf("quality/fps mutated while sharing: %+v", s)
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

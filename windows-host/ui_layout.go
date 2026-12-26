package main

import (
	"fmt"
	"math"
	"path/filepath"
	"strings"
)

const (
	uiLogicalW = 740
	uiLogicalH = 848
)

var (
	uiQualities      = []string{"720p", "1080p", "1440p", "ipad", "native"}
	uiQualityLabels  = []string{"720p", "1080p", "1440p", "iPad", "Native"}
	uiBitrateOptions = []int{0, 4, 6, 8, 12, 20}
	uiBitrateLabels  = []string{"Auto", "4M", "6M", "8M", "12M", "20M"}
	uiFPSOptions     = []int{30, 60, 120}
	uiCodecKeys      = []string{"auto", "hevc", "h264"}
	uiCodecLabels    = []string{"Auto", "HEVC (H.265)", "H.264"}
)

type uiControlID int

const (
	ctlNone uiControlID = iota
	ctlStartStop
	ctlCopyAddr
	ctlSwitchAddr
	ctlToggleInput
	ctlToggleAwake
	ctlToggleReusable
	ctlResetPairing
	ctlTogglePublic
	ctlPastePublicIP
	ctlToggleLowPing
	ctlToggleMatchDisplay
	ctlCycleDisplay
	ctlCopyInvite
	ctlQuality0
	ctlQuality1
	ctlQuality2
	ctlQuality3
	ctlQuality4
	ctlBitrate0
	ctlBitrate1
	ctlBitrate2
	ctlBitrate3
	ctlBitrate4
	ctlBitrate5
	ctlFPS0
	ctlFPS1
	ctlFPS2
	ctlCodec0
	ctlCodec1
	ctlCodec2
)

type uiRect struct {
	X, Y, W, H int
}

func (r uiRect) Contains(px, py int) bool {
	return px >= r.X && py >= r.Y && px < r.X+r.W && py < r.Y+r.H
}

func (r uiRect) Overlaps(o uiRect) bool {
	return r.W > 0 && r.H > 0 && o.W > 0 && o.H > 0 &&
		r.X < o.X+o.W && o.X < r.X+r.W && r.Y < o.Y+o.H && o.Y < r.Y+r.H
}

type uiTextStyle int

const (
	fontBrand uiTextStyle = iota
	fontBadge
	fontStatus
	fontButton
	fontSection
	fontLabel
	fontCaption
	fontMono
	fontMetricVal
	fontPill
)

type uiTextAlign int

const (
	alignLeft uiTextAlign = iota
	alignCenter
	alignRight
)

type uiTextCmd struct {
	Rect       uiRect
	Text       string
	Style      uiTextStyle
	Color      uiColor
	Align      uiTextAlign
	SingleLine bool
}

type uiInteractionState struct {
	Hovered      uiControlID
	Pressed      uiControlID
	AddrCopied    bool
	InviteCopied  bool
	PairingReset  bool
	PublicSaved   bool
	PublicInvalid bool
}

type uiLayout struct {
	W, H      int
	DPI       int
	Scale     float64
	BrandMark uiRect
	BrandText uiRect
	BadgeBox  uiRect
	StatusBox uiRect
	LeftCard  uiRect
	RightCard uiRect

	StartStopBtn uiRect
	AddrRow      uiRect
	AddrLabel    uiRect
	AddrValue    uiRect
	SwitchBtn    uiRect
	CopyAddrBtn  uiRect

	InputRow        uiRect
	InputToggle     uiRect
	AwakeRow        uiRect
	AwakeToggle     uiRect
	ReusableRow     uiRect
	ReusableToggle  uiRect
	ResetPairingBtn uiRect
	PublicRow       uiRect
	PublicToggle    uiRect
	PastePublicBtn  uiRect
	LowPingRow         uiRect
	LowPingToggle      uiRect
	MatchDisplayRow    uiRect
	MatchDisplayToggle uiRect
	DisplayRow         uiRect
	DisplayCycleBtn    uiRect

	QualityLabel uiRect
	QualityTrack uiRect
	QualityBtns  [5]uiRect

	BitrateLabel uiRect
	BitrateTrack uiRect
	BitrateBtns  [6]uiRect

	FPSLabel uiRect
	FPSTrack uiRect
	FPSBtns  [3]uiRect

	CodecLabel uiRect
	CodecTrack uiRect
	CodecBtns  [3]uiRect

	RightTitle   uiRect
	QRCard       uiRect
	CopyInvite   uiRect
	RightNote    uiRect
	EmblemBox    uiRect
	Metrics      [4]uiRect
	FooterLeft   uiRect
	FooterRight  uiRect
}

func scalePx(v int, s float64) int {
	return int(math.Round(float64(v) * s))
}

func computeUILayout(w, h, dpi int, snap HostStatusSnapshot) uiLayout {
	if dpi <= 0 {
		dpi = 96
	}
	s := float64(dpi) / 96.0
	p := func(v int) int { return scalePx(v, s) }
	r := func(x, y, rw, rh int) uiRect { return uiRect{X: p(x), Y: p(y), W: p(rw), H: p(rh)} }

	l := uiLayout{
		W:     w,
		H:     h,
		DPI:   dpi,
		Scale: s,

		BrandMark: r(20, 14, 28, 28),
		BrandText: r(58, 12, 92, 32),
		BadgeBox:  r(152, 18, 96, 20),
		StatusBox: r(516, 14, 204, 28),

		LeftCard:  r(20, 62, 384, 748),
		RightCard: r(420, 62, 300, 748),

		// Left card internal layout (x: 38..386, width 348)
		StartStopBtn: r(38, 78, 348, 42),
		AddrRow:      r(38, 130, 348, 38),

		InputRow:    r(38, 184, 348, 44),
		InputToggle: r(342, 194, 44, 24),

		AwakeRow:    r(38, 236, 348, 44),
		AwakeToggle: r(342, 246, 44, 24),

		ReusableRow:     r(38, 288, 348, 44),
		ReusableToggle:  r(342, 298, 44, 24),
		ResetPairingBtn: r(276, 297, 58, 26),

		PublicRow:      r(38, 340, 348, 44),
		PublicToggle:   r(342, 350, 44, 24),
		PastePublicBtn: r(264, 349, 70, 26),

		LowPingRow:         r(38, 392, 348, 44),
		LowPingToggle:      r(342, 402, 44, 24),
		MatchDisplayRow:    r(38, 444, 348, 44),
		MatchDisplayToggle: r(342, 454, 44, 24),
		DisplayRow:         r(38, 496, 348, 38),
		DisplayCycleBtn:    r(314, 502, 64, 26),

		QualityLabel: r(38, 548, 348, 18),
		QualityTrack: r(38, 568, 348, 32),

		BitrateLabel: r(38, 610, 348, 18),
		BitrateTrack: r(38, 630, 348, 30),

		FPSLabel: r(38, 670, 348, 18),
		FPSTrack: r(38, 690, 348, 30),

		CodecLabel: r(38, 730, 348, 18),
		CodecTrack: r(38, 750, 348, 30),

		// Right card internal layout (x: 438..702, width 264)
		RightTitle: r(438, 82, 264, 26),
		QRCard:     r(458, 146, 224, 224),
		CopyInvite: r(458, 392, 224, 38),
		RightNote:  r(438, 496, 264, 28),
		EmblemBox:  r(480, 178, 180, 140),

		Metrics: [4]uiRect{
			r(438, 162, 126, 76),
			r(576, 162, 126, 76),
			r(438, 248, 126, 76),
			r(576, 248, 126, 76),
		},

		FooterLeft:  r(22, 818, 420, 22),
		FooterRight: r(450, 818, 268, 22),
	}

	// Address row segments.
	l.AddrLabel = r(50, 130, 62, 38)
	l.CopyAddrBtn = r(322, 136, 56, 26)
	if snap.CanSwitchAddress && !snap.IsSharing() {
		l.SwitchBtn = r(258, 136, 58, 26)
		l.AddrValue = r(114, 130, 138, 38)
	} else {
		l.AddrValue = r(114, 130, 200, 38)
	}

	// Quality segmented buttons inside track.
	qPad := p(3)
	qInnerW := l.QualityTrack.W - qPad*2
	qBtnH := l.QualityTrack.H - qPad*2
	for i := 0; i < 5; i++ {
		bx0 := l.QualityTrack.X + qPad + (qInnerW*i)/5
		bx1 := l.QualityTrack.X + qPad + (qInnerW*(i+1))/5
		l.QualityBtns[i] = uiRect{X: bx0, Y: l.QualityTrack.Y + qPad, W: bx1 - bx0, H: qBtnH}
	}

	// Bitrate segmented buttons inside track.
	bPad := p(3)
	bInnerW := l.BitrateTrack.W - bPad*2
	bBtnH := l.BitrateTrack.H - bPad*2
	for i := 0; i < 6; i++ {
		bx0 := l.BitrateTrack.X + bPad + (bInnerW*i)/6
		bx1 := l.BitrateTrack.X + bPad + (bInnerW*(i+1))/6
		l.BitrateBtns[i] = uiRect{X: bx0, Y: l.BitrateTrack.Y + bPad, W: bx1 - bx0, H: bBtnH}
	}

	// FPS segmented buttons inside track.
	fPad := p(3)
	fInnerW := l.FPSTrack.W - fPad*2
	fBtnH := l.FPSTrack.H - fPad*2
	for i := 0; i < 3; i++ {
		bx0 := l.FPSTrack.X + fPad + (fInnerW*i)/3
		bx1 := l.FPSTrack.X + fPad + (fInnerW*(i+1))/3
		l.FPSBtns[i] = uiRect{X: bx0, Y: l.FPSTrack.Y + fPad, W: bx1 - bx0, H: fBtnH}
	}

	// Codec segmented buttons inside track.
	cPad := p(3)
	cInnerW := l.CodecTrack.W - cPad*2
	cBtnH := l.CodecTrack.H - cPad*2
	for i := 0; i < 3; i++ {
		bx0 := l.CodecTrack.X + cPad + (cInnerW*i)/3
		bx1 := l.CodecTrack.X + cPad + (cInnerW*(i+1))/3
		l.CodecBtns[i] = uiRect{X: bx0, Y: l.CodecTrack.Y + cPad, W: bx1 - bx0, H: cBtnH}
	}

	return l
}

func (l uiLayout) HitTest(x, y int, snap HostStatusSnapshot) uiControlID {
	if l.StartStopBtn.Contains(x, y) {
		return ctlStartStop
	}
	if snap.AddressValue != "" && snap.AddressValue != publicHostPlaceholder && l.CopyAddrBtn.Contains(x, y) {
		return ctlCopyAddr
	}
	if snap.CanSwitchAddress && !snap.IsSharing() && l.SwitchBtn.Contains(x, y) {
		return ctlSwitchAddr
	}
	if l.InputRow.Contains(x, y) {
		return ctlToggleInput
	}
	if l.AwakeRow.Contains(x, y) {
		return ctlToggleAwake
	}
	if !snap.IsSharing() && !snap.RelayMode {
		if l.ResetPairingBtn.Contains(x, y) {
			return ctlResetPairing
		}
		if l.ReusableRow.Contains(x, y) {
			return ctlToggleReusable
		}
		if l.PastePublicBtn.Contains(x, y) {
			return ctlPastePublicIP
		}
		if l.PublicRow.Contains(x, y) {
			return ctlTogglePublic
		}
	}
	if snap.InviteURL != "" && l.CopyInvite.Contains(x, y) {
		return ctlCopyInvite
	}
	if !snap.IsSharing() {
		if l.LowPingRow.Contains(x, y) {
			return ctlToggleLowPing
		}
		if l.MatchDisplayRow.Contains(x, y) {
			return ctlToggleMatchDisplay
		}
		if len(snap.Displays) > 1 && l.DisplayCycleBtn.Contains(x, y) {
			return ctlCycleDisplay
		}
		for i, btn := range l.QualityBtns {
			if btn.Contains(x, y) {
				return ctlQuality0 + uiControlID(i)
			}
		}
		for i, btn := range l.BitrateBtns {
			if btn.Contains(x, y) {
				return ctlBitrate0 + uiControlID(i)
			}
		}
		for i, btn := range l.FPSBtns {
			if btn.Contains(x, y) {
				return ctlFPS0 + uiControlID(i)
			}
		}
		for i, btn := range l.CodecBtns {
			if btn.Contains(x, y) {
				return ctlCodec0 + uiControlID(i)
			}
		}
	}
	return ctlNone
}

func renderUI(canvas *uiCanvas, l uiLayout, snap HostStatusSnapshot, ui uiInteractionState, dpi int) []uiTextCmd {
	s := l.Scale
	p := func(v int) int { return scalePx(v, s) }
	var texts []uiTextCmd
	addText := func(rect uiRect, text string, style uiTextStyle, col uiColor, align uiTextAlign, single bool) {
		if text == "" {
			return
		}
		texts = append(texts, uiTextCmd{
			Rect:       rect,
			Text:       text,
			Style:      style,
			Color:      col,
			Align:      align,
			SingleLine: single,
		})
	}

	canvas.Clear(colCanvas)

	// Header
	canvas.DrawBrandMark(l.BrandMark.X, l.BrandMark.Y, l.BrandMark.W)
	addText(l.BrandText, "8Remote", fontBrand, colTextPrimary, alignLeft, true)

	canvas.FillRoundedRect(l.BadgeBox.X, l.BadgeBox.Y, l.BadgeBox.W, l.BadgeBox.H, l.BadgeBox.H/2, colInset)
	canvas.StrokeRoundedRect(l.BadgeBox.X, l.BadgeBox.Y, l.BadgeBox.W, l.BadgeBox.H, l.BadgeBox.H/2, colCardBorder)
	addText(l.BadgeBox, "WINDOWS HOST", fontBadge, colTextSecondary, alignCenter, true)

	// Status pill in header
	pillBg := colCard
	pillBorder := colCardBorder
	statusColor := colTextSecondary
	switch snap.Phase {
	case PhaseStreaming:
		statusColor = colLive
		pillBg = rgb(16, 28, 22)
		pillBorder = rgb(31, 66, 46)
	case PhaseStarting, PhaseWaiting:
		statusColor = colAccentTint
		pillBg = rgb(18, 24, 38)
		pillBorder = rgb(36, 56, 98)
	case PhaseError:
		statusColor = colAttention
		pillBg = rgb(32, 24, 15)
		pillBorder = rgb(78, 54, 24)
	}
	canvas.FillRoundedRect(l.StatusBox.X, l.StatusBox.Y, l.StatusBox.W, l.StatusBox.H, l.StatusBox.H/2, pillBg)
	canvas.StrokeRoundedRect(l.StatusBox.X, l.StatusBox.Y, l.StatusBox.W, l.StatusBox.H, l.StatusBox.H/2, pillBorder)
	dotCX := float64(l.StatusBox.X + p(16))
	dotCY := float64(l.StatusBox.Y + l.StatusBox.H/2)
	canvas.DrawStatusDot(dotCX, dotCY, float64(p(14)), snap.Phase)
	statusTextRect := uiRect{
		X: l.StatusBox.X + p(29),
		Y: l.StatusBox.Y,
		W: l.StatusBox.W - p(37),
		H: l.StatusBox.H,
	}
	addText(statusTextRect, snap.Title, fontStatus, statusColor, alignLeft, true)

	// Main cards
	cardR := p(16)
	canvas.FillRoundedRect(l.LeftCard.X, l.LeftCard.Y, l.LeftCard.W, l.LeftCard.H, cardR, colCard)
	canvas.StrokeRoundedRect(l.LeftCard.X, l.LeftCard.Y, l.LeftCard.W, l.LeftCard.H, cardR, colCardBorder)

	canvas.FillRoundedRect(l.RightCard.X, l.RightCard.Y, l.RightCard.W, l.RightCard.H, cardR, colCard)
	canvas.StrokeRoundedRect(l.RightCard.X, l.RightCard.Y, l.RightCard.W, l.RightCard.H, cardR, colCardBorder)

	// Primary Start/Stop button
	btnR := p(10)
	if snap.IsSharing() {
		bg := colStopBg
		if ui.Hovered == ctlStartStop || ui.Pressed == ctlStartStop {
			bg = colStopBgHover
		}
		canvas.FillRoundedRect(l.StartStopBtn.X, l.StartStopBtn.Y, l.StartStopBtn.W, l.StartStopBtn.H, btnR, bg)
		canvas.StrokeRoundedRect(l.StartStopBtn.X, l.StartStopBtn.Y, l.StartStopBtn.W, l.StartStopBtn.H, btnR, colStopBorder)
		addText(l.StartStopBtn, "Stop Sharing", fontButton, colTextPrimary, alignCenter, true)
	} else {
		top, bot := colAccent, colAccentDeep
		if ui.Hovered == ctlStartStop {
			top = colAccentHover
		}
		if ui.Pressed == ctlStartStop {
			top = colAccentDeep
		}
		canvas.FillRoundedRectGradientV(l.StartStopBtn.X, l.StartStopBtn.Y, l.StartStopBtn.W, l.StartStopBtn.H, btnR, top, bot)
		addText(l.StartStopBtn, "Start Sharing", fontButton, colWhite, alignCenter, true)
	}

	// Address inset bar
	canvas.FillRoundedRect(l.AddrRow.X, l.AddrRow.Y, l.AddrRow.W, l.AddrRow.H, p(10), colWell)
	canvas.StrokeRoundedRect(l.AddrRow.X, l.AddrRow.Y, l.AddrRow.W, l.AddrRow.H, p(10), colCardBorder)
	addText(l.AddrLabel, snap.AddressLabel, fontCaption, colTextSecondary, alignLeft, true)
	addText(l.AddrValue, snap.AddressValue, fontMono, colTextPrimary, alignLeft, true)

	if snap.CanSwitchAddress && !snap.IsSharing() {
		swBg := colInset
		if ui.Hovered == ctlSwitchAddr || ui.Pressed == ctlSwitchAddr {
			swBg = colInsetHover
		}
		canvas.FillRoundedRect(l.SwitchBtn.X, l.SwitchBtn.Y, l.SwitchBtn.W, l.SwitchBtn.H, p(7), swBg)
		canvas.StrokeRoundedRect(l.SwitchBtn.X, l.SwitchBtn.Y, l.SwitchBtn.W, l.SwitchBtn.H, p(7), colCardBorder)
		switchLabel := "LAN"
		if !snap.UseTailscale {
			switchLabel = "VPN"
		}
		addText(l.SwitchBtn, switchLabel, fontPill, colTextSecondary, alignCenter, true)
	}

	copyBg := colInset
	copyCol := colTextPrimary
	copyLabel := "Copy"
	if ui.AddrCopied {
		copyBg = rgb(20, 42, 28)
		copyCol = colLive
		copyLabel = "Copied"
	} else if ui.Hovered == ctlCopyAddr || ui.Pressed == ctlCopyAddr {
		copyBg = colInsetHover
	}
	canvas.FillRoundedRect(l.CopyAddrBtn.X, l.CopyAddrBtn.Y, l.CopyAddrBtn.W, l.CopyAddrBtn.H, p(7), copyBg)
	canvas.StrokeRoundedRect(l.CopyAddrBtn.X, l.CopyAddrBtn.Y, l.CopyAddrBtn.W, l.CopyAddrBtn.H, p(7), colCardBorder)
	addText(l.CopyAddrBtn, copyLabel, fontPill, copyCol, alignCenter, true)

	// Toggle dividers
	canvas.FillRect(l.LeftCard.X+p(18), l.InputRow.Y-p(6), l.LeftCard.W-p(36), 1, colDivider)

	// Toggle 1: Allow remote input
	inputTitleRect := uiRect{X: l.InputRow.X, Y: l.InputRow.Y + p(4), W: l.InputToggle.X - l.InputRow.X - p(10), H: p(20)}
	inputSubRect := uiRect{X: l.InputRow.X, Y: l.InputRow.Y + p(24), W: l.InputToggle.X - l.InputRow.X - p(10), H: p(18)}
	addText(inputTitleRect, "Allow remote input", fontLabel, colTextPrimary, alignLeft, true)
	addText(inputSubRect, "Control mouse and keyboard", fontCaption, colTextSecondary, alignLeft, true)
	canvas.DrawToggle(l.InputToggle.X, l.InputToggle.Y, l.InputToggle.W, l.InputToggle.H, snap.AllowInput, ui.Hovered == ctlToggleInput)

	canvas.FillRect(l.LeftCard.X+p(18), l.AwakeRow.Y-p(5), l.LeftCard.W-p(36), 1, colDivider)

	// Toggle 2: Keep PC awake while sharing
	awakeTitleRect := uiRect{X: l.AwakeRow.X, Y: l.AwakeRow.Y + p(4), W: l.AwakeToggle.X - l.AwakeRow.X - p(10), H: p(20)}
	awakeSubRect := uiRect{X: l.AwakeRow.X, Y: l.AwakeRow.Y + p(24), W: l.AwakeToggle.X - l.AwakeRow.X - p(10), H: p(18)}
	awakeSub := "Prevents display and system idle sleep"
	if snap.KeepAwakeActive {
		awakeSub = "Active — PC and display stay awake"
	}
	awakeSubCol := colTextSecondary
	if snap.KeepAwakeActive {
		awakeSubCol = colLive
	}
	addText(awakeTitleRect, "Keep PC awake while sharing", fontLabel, colTextPrimary, alignLeft, true)
	addText(awakeSubRect, awakeSub, fontCaption, awakeSubCol, alignLeft, true)
	canvas.DrawToggle(l.AwakeToggle.X, l.AwakeToggle.Y, l.AwakeToggle.W, l.AwakeToggle.H, snap.KeepAwake, ui.Hovered == ctlToggleAwake)

	canvas.FillRect(l.LeftCard.X+p(18), l.ReusableRow.Y-p(5), l.LeftCard.W-p(36), 1, colDivider)

	// Toggle 3: Reusable pairing (with Reset button when idle)
	reusableTextRight := l.ReusableToggle.X - p(10)
	if !snap.IsSharing() && !snap.RelayMode {
		reusableTextRight = l.ResetPairingBtn.X - p(8)
	}
	reusableTitleRect := uiRect{X: l.ReusableRow.X, Y: l.ReusableRow.Y + p(4), W: reusableTextRight - l.ReusableRow.X, H: p(20)}
	reusableSubRect := uiRect{X: l.ReusableRow.X, Y: l.ReusableRow.Y + p(24), W: reusableTextRight - l.ReusableRow.X, H: p(18)}
	reusableSub := "One-time QR code per session"
	reusableSubCol := colTextSecondary
	if snap.RelayMode {
		reusableSub = "Unavailable in relay mode"
		reusableSubCol = colTextMuted
	} else if snap.Reusable && snap.IsSharing() {
		reusableSub = "Active — saveable in Viewer"
		reusableSubCol = colLive
	} else if snap.Reusable {
		reusableSub = "Save in Viewer · keeps waiting"
		reusableSubCol = colAccentTint
	}
	reusableTitleCol := colTextPrimary
	if snap.RelayMode {
		reusableTitleCol = colTextMuted
	}
	addText(reusableTitleRect, "Reusable pairing", fontLabel, reusableTitleCol, alignLeft, true)
	addText(reusableSubRect, reusableSub, fontCaption, reusableSubCol, alignLeft, true)
	if !snap.IsSharing() && !snap.RelayMode {
		rstBg := colInset
		rstCol := colTextSecondary
		rstLabel := "Reset"
		if ui.PairingReset {
			rstBg = rgb(20, 42, 28)
			rstCol = colLive
			rstLabel = "Reset!"
		} else if ui.Hovered == ctlResetPairing || ui.Pressed == ctlResetPairing {
			rstBg = colInsetHover
			rstCol = colTextPrimary
		}
		canvas.FillRoundedRect(l.ResetPairingBtn.X, l.ResetPairingBtn.Y, l.ResetPairingBtn.W, l.ResetPairingBtn.H, p(7), rstBg)
		canvas.StrokeRoundedRect(l.ResetPairingBtn.X, l.ResetPairingBtn.Y, l.ResetPairingBtn.W, l.ResetPairingBtn.H, p(7), colCardBorder)
		addText(l.ResetPairingBtn, rstLabel, fontPill, rstCol, alignCenter, true)
	}
	canvas.DrawToggle(l.ReusableToggle.X, l.ReusableToggle.Y, l.ReusableToggle.W, l.ReusableToggle.H, snap.Reusable && !snap.RelayMode, !snap.IsSharing() && !snap.RelayMode && ui.Hovered == ctlToggleReusable)

	canvas.FillRect(l.LeftCard.X+p(18), l.PublicRow.Y-p(5), l.LeftCard.W-p(36), 1, colDivider)

	// Toggle 4: Public direct IP (with Paste IP button when idle)
	publicTextRight := l.PublicToggle.X - p(10)
	if !snap.IsSharing() && !snap.RelayMode {
		publicTextRight = l.PastePublicBtn.X - p(8)
	}
	publicTitleRect := uiRect{X: l.PublicRow.X, Y: l.PublicRow.Y + p(4), W: publicTextRight - l.PublicRow.X, H: p(20)}
	publicSubRect := uiRect{X: l.PublicRow.X, Y: l.PublicRow.Y + p(24), W: publicTextRight - l.PublicRow.X, H: p(18)}
	publicSub := "Private network only (LAN / Tailscale)"
	publicSubCol := colTextSecondary
	tcpPort := snap.TCPPort
	if tcpPort <= 0 {
		tcpPort = 48732
	}
	udpPort := snap.UDPPort
	if udpPort <= 0 && snap.AllowPublic {
		udpPort = int(effectiveUDPPort(true, tcpPort, 0))
	}
	if snap.RelayMode {
		publicSub = "Unavailable in relay mode"
		publicSubCol = colTextMuted
	} else if snap.AllowPublic {
		if snap.AddressValue != "" && snap.AddressValue != publicHostPlaceholder {
			publicSub = fmt.Sprintf("Forward TCP %d + UDP %d · Rate-limited", tcpPort, udpPort)
			if snap.IsSharing() {
				publicSubCol = colLive
			} else {
				publicSubCol = colAccentTint
			}
		} else {
			publicSub = "Copy your static IP, then click Paste IP"
			publicSubCol = colAttention
		}
	}
	publicTitleCol := colTextPrimary
	if snap.RelayMode {
		publicTitleCol = colTextMuted
	}
	addText(publicTitleRect, "Public direct IP", fontLabel, publicTitleCol, alignLeft, true)
	addText(publicSubRect, publicSub, fontCaption, publicSubCol, alignLeft, true)
	if !snap.IsSharing() && !snap.RelayMode {
		pasteBg := colInset
		pasteCol := colTextSecondary
		pasteLabel := "Paste IP"
		if ui.PublicSaved {
			pasteBg = rgb(20, 42, 28)
			pasteCol = colLive
			pasteLabel = "Saved!"
		} else if ui.PublicInvalid {
			pasteBg = rgb(42, 28, 16)
			pasteCol = colAttention
			pasteLabel = "Invalid"
		} else if ui.Hovered == ctlPastePublicIP || ui.Pressed == ctlPastePublicIP {
			pasteBg = colInsetHover
			pasteCol = colTextPrimary
		}
		canvas.FillRoundedRect(l.PastePublicBtn.X, l.PastePublicBtn.Y, l.PastePublicBtn.W, l.PastePublicBtn.H, p(7), pasteBg)
		canvas.StrokeRoundedRect(l.PastePublicBtn.X, l.PastePublicBtn.Y, l.PastePublicBtn.W, l.PastePublicBtn.H, p(7), colCardBorder)
		addText(l.PastePublicBtn, pasteLabel, fontPill, pasteCol, alignCenter, true)
	}
	canvas.DrawToggle(l.PublicToggle.X, l.PublicToggle.Y, l.PublicToggle.W, l.PublicToggle.H, snap.AllowPublic && !snap.RelayMode, !snap.IsSharing() && !snap.RelayMode && ui.Hovered == ctlTogglePublic)

	canvas.FillRect(l.LeftCard.X+p(18), l.LowPingRow.Y-p(4), l.LeftCard.W-p(36), 1, colDivider)

	// Toggle 5: Lowest ping mode
	lpTitleRect := uiRect{X: l.LowPingRow.X, Y: l.LowPingRow.Y + p(3), W: l.LowPingToggle.X - l.LowPingRow.X - p(10), H: p(20)}
	lpSubRect := uiRect{X: l.LowPingRow.X, Y: l.LowPingRow.Y + p(23), W: l.LowPingToggle.X - l.LowPingRow.X - p(10), H: p(18)}
	lpSub := "Balanced · 3-frame · XOR FEC"
	lpSubCol := colTextSecondary
	if snap.LowPing {
		lpSub = "2-frame · UDP paced · no FEC"
		lpSubCol = colLive
		if snap.IsSharing() {
			lpSubCol = colAccentTint
		}
	}
	lpTitleCol := colTextPrimary
	if snap.IsSharing() {
		lpTitleCol = colTextSecondary
	}
	addText(lpTitleRect, "Lowest ping mode", fontLabel, lpTitleCol, alignLeft, true)
	addText(lpSubRect, lpSub, fontCaption, lpSubCol, alignLeft, true)
	canvas.DrawToggle(l.LowPingToggle.X, l.LowPingToggle.Y, l.LowPingToggle.W, l.LowPingToggle.H, snap.LowPing, !snap.IsSharing() && ui.Hovered == ctlToggleLowPing)

	canvas.FillRect(l.LeftCard.X+p(18), l.MatchDisplayRow.Y-p(4), l.LeftCard.W-p(36), 1, colDivider)

	// Toggle 6: Match iPad Hz (Apollo/Sunshine style temporary display mode match)
	mdTitleRect := uiRect{X: l.MatchDisplayRow.X, Y: l.MatchDisplayRow.Y + p(3), W: l.MatchDisplayToggle.X - l.MatchDisplayRow.X - p(10), H: p(20)}
	mdSubRect := uiRect{X: l.MatchDisplayRow.X, Y: l.MatchDisplayRow.Y + p(23), W: l.MatchDisplayToggle.X - l.MatchDisplayRow.X - p(10), H: p(18)}
	mdSub := "Sync display Hz & 1:1 mode (auto-restores)"
	mdSubCol := colTextSecondary
	if snap.MatchDisplay {
		mdSubCol = colLive
		if snap.IsSharing() {
			mdSubCol = colAccentTint
		}
	}
	mdTitleCol := colTextPrimary
	if snap.IsSharing() {
		mdTitleCol = colTextSecondary
	}
	addText(mdTitleRect, "Match iPad Hz", fontLabel, mdTitleCol, alignLeft, true)
	addText(mdSubRect, mdSub, fontCaption, mdSubCol, alignLeft, true)
	canvas.DrawToggle(l.MatchDisplayToggle.X, l.MatchDisplayToggle.Y, l.MatchDisplayToggle.W, l.MatchDisplayToggle.H, snap.MatchDisplay, !snap.IsSharing() && ui.Hovered == ctlToggleMatchDisplay)

	// Display selector row
	canvas.FillRoundedRect(l.DisplayRow.X, l.DisplayRow.Y, l.DisplayRow.W, l.DisplayRow.H, p(9), colWell)
	canvas.StrokeRoundedRect(l.DisplayRow.X, l.DisplayRow.Y, l.DisplayRow.W, l.DisplayRow.H, p(9), colCardBorder)
	dispText := "Primary display"
	if len(snap.Displays) > 0 {
		idx := snap.DisplayIndex
		if idx < 0 || idx >= len(snap.Displays) {
			idx = 0
		}
		dispText = snap.Displays[idx].Label()
	}
	dispTextRight := l.DisplayRow.X + l.DisplayRow.W - p(12)
	if len(snap.Displays) > 1 && !snap.IsSharing() {
		dispTextRight = l.DisplayCycleBtn.X - p(8)
		swBg := colInset
		if ui.Hovered == ctlCycleDisplay || ui.Pressed == ctlCycleDisplay {
			swBg = colInsetHover
		}
		canvas.FillRoundedRect(l.DisplayCycleBtn.X, l.DisplayCycleBtn.Y, l.DisplayCycleBtn.W, l.DisplayCycleBtn.H, p(7), swBg)
		canvas.StrokeRoundedRect(l.DisplayCycleBtn.X, l.DisplayCycleBtn.Y, l.DisplayCycleBtn.W, l.DisplayCycleBtn.H, p(7), colCardBorder)
		addText(l.DisplayCycleBtn, "Switch", fontPill, colTextSecondary, alignCenter, true)
	}
	dispTextRect := uiRect{X: l.DisplayRow.X + p(12), Y: l.DisplayRow.Y, W: dispTextRight - (l.DisplayRow.X + p(12)), H: l.DisplayRow.H}
	addText(dispTextRect, dispText, fontCaption, colTextPrimary, alignLeft, true)

	canvas.FillRect(l.LeftCard.X+p(18), l.QualityLabel.Y-p(8), l.LeftCard.W-p(36), 1, colDivider)

	// Segmented Quality selector
	qLockNote := fmt.Sprintf("Quality · %d Mbps target", snap.BitrateMbps)
	if snap.IsSharing() {
		qLockNote = fmt.Sprintf("Quality · %d Mbps (stop to change)", snap.BitrateMbps)
	}
	addText(l.QualityLabel, qLockNote, fontCaption, colTextSecondary, alignLeft, true)
	canvas.FillRoundedRect(l.QualityTrack.X, l.QualityTrack.Y, l.QualityTrack.W, l.QualityTrack.H, p(9), colWell)
	canvas.StrokeRoundedRect(l.QualityTrack.X, l.QualityTrack.Y, l.QualityTrack.W, l.QualityTrack.H, p(9), colCardBorder)
	for i, key := range uiQualities {
		btn := l.QualityBtns[i]
		selected := snap.Quality == key
		hovered := !snap.IsSharing() && ui.Hovered == ctlQuality0+uiControlID(i)
		if selected {
			selCol := colInsetHover
			if snap.IsSharing() {
				selCol = colInset
			}
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), selCol)
			canvas.StrokeRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), colStopBorder)
		} else if hovered {
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), rgba(255, 255, 255, 10))
		}
		col := colTextSecondary
		if selected {
			col = colTextPrimary
			if snap.IsSharing() {
				col = colTextSecondary
			}
		} else if snap.IsSharing() {
			col = colTextMuted
		}
		addText(btn, uiQualityLabels[i], fontPill, col, alignCenter, true)
	}

	// Segmented Bitrate selector
	bLabel := fmt.Sprintf("Bitrate · %d Mbps target", snap.BitrateMbps)
	if snap.BitrateOverrideMbps == 0 && snap.LowPing {
		bLabel = fmt.Sprintf("Bitrate · %d Mbps (lowest ping)", snap.BitrateMbps)
	}
	addText(l.BitrateLabel, bLabel, fontCaption, colTextSecondary, alignLeft, true)
	canvas.FillRoundedRect(l.BitrateTrack.X, l.BitrateTrack.Y, l.BitrateTrack.W, l.BitrateTrack.H, p(9), colWell)
	canvas.StrokeRoundedRect(l.BitrateTrack.X, l.BitrateTrack.Y, l.BitrateTrack.W, l.BitrateTrack.H, p(9), colCardBorder)
	for i, mbps := range uiBitrateOptions {
		btn := l.BitrateBtns[i]
		selected := snap.BitrateOverrideMbps == mbps
		hovered := !snap.IsSharing() && ui.Hovered == ctlBitrate0+uiControlID(i)
		if selected {
			selCol := colInsetHover
			if snap.IsSharing() {
				selCol = colInset
			}
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), selCol)
			canvas.StrokeRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), colStopBorder)
		} else if hovered {
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), rgba(255, 255, 255, 10))
		}
		col := colTextSecondary
		if selected {
			col = colTextPrimary
			if snap.IsSharing() {
				col = colTextSecondary
			}
		} else if snap.IsSharing() {
			col = colTextMuted
		}
		addText(btn, uiBitrateLabels[i], fontPill, col, alignCenter, true)
	}

	// Segmented FPS selector
	addText(l.FPSLabel, "Target frame rate", fontCaption, colTextSecondary, alignLeft, true)
	canvas.FillRoundedRect(l.FPSTrack.X, l.FPSTrack.Y, l.FPSTrack.W, l.FPSTrack.H, p(9), colWell)
	canvas.StrokeRoundedRect(l.FPSTrack.X, l.FPSTrack.Y, l.FPSTrack.W, l.FPSTrack.H, p(9), colCardBorder)
	for i, fps := range uiFPSOptions {
		btn := l.FPSBtns[i]
		selected := snap.FPS == fps
		hovered := !snap.IsSharing() && ui.Hovered == ctlFPS0+uiControlID(i)
		if selected {
			selCol := colInsetHover
			if snap.IsSharing() {
				selCol = colInset
			}
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), selCol)
			canvas.StrokeRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), colStopBorder)
		} else if hovered {
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), rgba(255, 255, 255, 10))
		}
		col := colTextSecondary
		if selected {
			col = colTextPrimary
			if snap.IsSharing() {
				col = colTextSecondary
			}
		} else if snap.IsSharing() {
			col = colTextMuted
		}
		addText(btn, fmt.Sprintf("%d fps", fps), fontPill, col, alignCenter, true)
	}

	// Segmented Codec selector
	addText(l.CodecLabel, "Video codec", fontCaption, colTextSecondary, alignLeft, true)
	canvas.FillRoundedRect(l.CodecTrack.X, l.CodecTrack.Y, l.CodecTrack.W, l.CodecTrack.H, p(9), colWell)
	canvas.StrokeRoundedRect(l.CodecTrack.X, l.CodecTrack.Y, l.CodecTrack.W, l.CodecTrack.H, p(9), colCardBorder)
	activeCodec := normalizeCodecKey(snap.Codec)
	for i, key := range uiCodecKeys {
		btn := l.CodecBtns[i]
		selected := activeCodec == key
		hovered := !snap.IsSharing() && ui.Hovered == ctlCodec0+uiControlID(i)
		if selected {
			selCol := colInsetHover
			if snap.IsSharing() {
				selCol = colInset
			}
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), selCol)
			canvas.StrokeRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), colStopBorder)
		} else if hovered {
			canvas.FillRoundedRect(btn.X, btn.Y, btn.W, btn.H, p(6), rgba(255, 255, 255, 10))
		}
		col := colTextSecondary
		if selected {
			col = colTextPrimary
			if snap.IsSharing() {
				col = colTextSecondary
			}
		} else if snap.IsSharing() {
			col = colTextMuted
		}
		addText(btn, uiCodecLabels[i], fontPill, col, alignCenter, true)
	}

	// Right card content by state
	switch {
	case snap.Phase == PhaseWaiting && snap.InviteURL != "":
		addText(l.RightTitle, "Scan to connect", fontSection, colTextPrimary, alignCenter, true)
		canvas.DrawQRCard(l.QRCard.X, l.QRCard.Y, l.QRCard.W, snap.QRMatrix)
		invBg := colInset
		invCol := colTextPrimary
		invLabel := "Copy Invite URL"
		if ui.InviteCopied {
			invBg = rgb(20, 42, 28)
			invCol = colLive
			invLabel = "Copied Invite URL"
		} else if ui.Hovered == ctlCopyInvite || ui.Pressed == ctlCopyInvite {
			invBg = colInsetHover
		}
		canvas.FillRoundedRect(l.CopyInvite.X, l.CopyInvite.Y, l.CopyInvite.W, l.CopyInvite.H, p(9), invBg)
		canvas.StrokeRoundedRect(l.CopyInvite.X, l.CopyInvite.Y, l.CopyInvite.W, l.CopyInvite.H, p(9), colStopBorder)
		addText(l.CopyInvite, invLabel, fontPill, invCol, alignCenter, true)
		rightNote := "Never share this QR code publicly."
		if snap.Reusable {
			rightNote = "Reusable · Tap Save Host in Viewer"
		}
		addText(l.RightNote, rightNote, fontCaption, colTextMuted, alignCenter, true)

	case snap.Phase == PhaseStreaming:
		addText(l.RightTitle, "Viewer connected", fontSection, colLive, alignCenter, true)
		subRect := uiRect{X: l.RightCard.X + p(18), Y: l.RightTitle.Y + p(24), W: l.RightCard.W - p(36), H: p(18)}
		sub := "Encrypted session active"
		if snap.EncoderSummary != "" {
			sub = snap.EncoderSummary
		}
		addText(subRect, sub, fontCaption, colTextSecondary, alignCenter, true)

		resText := "—"
		if snap.StreamWidth > 0 && snap.StreamHeight > 0 {
			resText = fmt.Sprintf("%d × %d", snap.StreamWidth, snap.StreamHeight)
		}
		inputText := "View only"
		inputCol := colTextSecondary
		if snap.AllowInput {
			inputText = "Enabled"
			inputCol = colLive
		}
		labels := [4]string{"Resolution", "Target", "Frames sent", "Remote input"}
		values := [4]string{
			resText,
			fmt.Sprintf("%d fps · %dM", snap.FPS, snap.BitrateMbps),
			fmt.Sprintf("%d", snap.FramesSent),
			inputText,
		}
		valCols := [4]uiColor{colTextPrimary, colTextPrimary, colTextPrimary, inputCol}
		for i, tile := range l.Metrics {
			canvas.FillRoundedRect(tile.X, tile.Y, tile.W, tile.H, p(12), colWell)
			canvas.StrokeRoundedRect(tile.X, tile.Y, tile.W, tile.H, p(12), colCardBorder)
			lr := uiRect{X: tile.X + p(12), Y: tile.Y + p(14), W: tile.W - p(24), H: p(16)}
			vr := uiRect{X: tile.X + p(12), Y: tile.Y + p(34), W: tile.W - p(24), H: p(26)}
			addText(lr, labels[i], fontCaption, colTextSecondary, alignLeft, true)
			addText(vr, values[i], fontMetricVal, valCols[i], alignLeft, true)
		}
		awakePill := uiRect{X: l.RightCard.X + p(24), Y: l.RightCard.Y + p(272), W: l.RightCard.W - p(48), H: p(34)}
		pBg, pBorder, pCol, pText := colWell, colCardBorder, colTextSecondary, "Idle sleep: system default"
		if snap.KeepAwakeActive {
			pBg, pBorder, pCol, pText = rgb(16, 28, 22), rgb(31, 66, 46), colLive, "Keep awake: active"
		}
		canvas.FillRoundedRect(awakePill.X, awakePill.Y, awakePill.W, awakePill.H, p(9), pBg)
		canvas.StrokeRoundedRect(awakePill.X, awakePill.Y, awakePill.W, awakePill.H, p(9), pBorder)
		addText(awakePill, pText, fontCaption, pCol, alignCenter, true)
		if snap.Reusable {
			reusablePill := uiRect{X: l.RightCard.X + p(24), Y: l.RightCard.Y + p(316), W: l.RightCard.W - p(48), H: p(34)}
			canvas.FillRoundedRect(reusablePill.X, reusablePill.Y, reusablePill.W, reusablePill.H, p(9), rgb(18, 24, 38))
			canvas.StrokeRoundedRect(reusablePill.X, reusablePill.Y, reusablePill.W, reusablePill.H, p(9), rgb(36, 56, 98))
			addText(reusablePill, "Reusable · stays ready on disconnect", fontCaption, colAccentTint, alignCenter, true)
		}
		if snap.LowPing {
			lpPillY := l.RightCard.Y + p(316)
			if snap.Reusable {
				lpPillY = l.RightCard.Y + p(360)
			}
			lpPill := uiRect{X: l.RightCard.X + p(24), Y: lpPillY, W: l.RightCard.W - p(48), H: p(34)}
			canvas.FillRoundedRect(lpPill.X, lpPill.Y, lpPill.W, lpPill.H, p(9), rgb(16, 28, 22))
			canvas.StrokeRoundedRect(lpPill.X, lpPill.Y, lpPill.W, lpPill.H, p(9), rgb(31, 66, 46))
			addText(lpPill, "Lowest ping · 2-frame · UDP fast-path", fontCaption, colLive, alignCenter, true)
		}
		addText(l.RightNote, "Use Stop Sharing to disconnect.", fontCaption, colTextMuted, alignCenter, true)

	case snap.Phase == PhaseError:
		addText(l.RightTitle, "Session stopped", fontSection, colAttention, alignCenter, true)
		box := uiRect{X: l.RightCard.X + p(20), Y: l.RightCard.Y + p(76), W: l.RightCard.W - p(40), H: p(180)}
		canvas.FillRoundedRect(box.X, box.Y, box.W, box.H, p(12), colWell)
		canvas.StrokeRoundedRect(box.X, box.Y, box.W, box.H, p(12), rgb(78, 54, 24))
		canvas.DrawStatusDot(float64(box.X+box.W/2), float64(box.Y+p(38)), float64(p(24)), PhaseError)
		msg := snap.ErrorMessage
		if msg == "" {
			msg = "The session ended unexpectedly."
		}
		msgRect := uiRect{X: box.X + p(16), Y: box.Y + p(66), W: box.W - p(32), H: box.H - p(82)}
		addText(msgRect, msg, fontCaption, colTextPrimary, alignCenter, false)
		addText(l.RightNote, "Click Start Sharing to try again.", fontCaption, colTextSecondary, alignCenter, true)

	case snap.Phase == PhaseStarting:
		addText(l.RightTitle, "Preparing session", fontSection, colTextPrimary, alignCenter, true)
		canvas.FillRoundedRect(l.EmblemBox.X, l.EmblemBox.Y, l.EmblemBox.W, l.EmblemBox.H, p(16), colWell)
		canvas.StrokeRoundedRect(l.EmblemBox.X, l.EmblemBox.Y, l.EmblemBox.W, l.EmblemBox.H, p(16), colCardBorder)
		canvas.DrawStatusDot(float64(l.EmblemBox.X+l.EmblemBox.W/2), float64(l.EmblemBox.Y+l.EmblemBox.H/2), float64(p(36)), PhaseStarting)
		desc := uiRect{X: l.RightCard.X + p(24), Y: l.EmblemBox.Y + l.EmblemBox.H + p(24), W: l.RightCard.W - p(48), H: p(48)}
		addText(desc, "Generating a fresh pairing key and opening the listener…", fontCaption, colTextSecondary, alignCenter, false)

	default: // PhaseIdle
		addText(l.RightTitle, "Ready to share", fontSection, colTextPrimary, alignCenter, true)
		canvas.FillRoundedRect(l.EmblemBox.X, l.EmblemBox.Y, l.EmblemBox.W, l.EmblemBox.H, p(16), colWell)
		canvas.StrokeRoundedRect(l.EmblemBox.X, l.EmblemBox.Y, l.EmblemBox.W, l.EmblemBox.H, p(16), colCardBorder)
		canvas.DrawPlaceholderQREmblem(l.EmblemBox.X+l.EmblemBox.W/2, l.EmblemBox.Y+l.EmblemBox.H/2, p(74))
		desc := uiRect{X: l.RightCard.X + p(24), Y: l.EmblemBox.Y + l.EmblemBox.H + p(22), W: l.RightCard.W - p(48), H: p(52)}
		addText(desc, "Press Start Sharing to create a fresh encrypted pairing QR code.", fontCaption, colTextSecondary, alignCenter, false)
		idleNote := "Private network only · Encrypted TCP"
		if snap.AllowPublic && !snap.RelayMode {
			idleNote = "Public direct · Forward TCP & UDP"
		}
		addText(l.RightNote, idleNote, fontCaption, colTextMuted, alignCenter, true)
	}

	// Footer
	footLeft := "Encrypted TCP · Private addresses only"
	if snap.RelayMode {
		footLeft = "Encrypted TCP · Relay mode"
	} else if snap.AllowPublic {
		footLeft = "Encrypted TCP · Public direct (rate-limited)"
	}
	addText(l.FooterLeft, footLeft, fontCaption, colTextMuted, alignLeft, true)
	footRight := "Log: 8RemoteHost.log"
	if snap.LogPath != "" {
		base := filepath.Base(snap.LogPath)
		if !strings.ContainsAny(base, `/\`) {
			footRight = "Log: " + base
		}
	}
	addText(l.FooterRight, footRight, fontCaption, colTextMuted, alignRight, true)

	return texts
}

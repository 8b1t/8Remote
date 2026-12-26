//go:build windows

package main

import (
	"math"
	"runtime"
	"sync/atomic"
	"syscall"
	"unicode/utf16"
	"unsafe"
)

var (
	modDwmapi = syscall.NewLazyDLL("dwmapi.dll")

	procRegisterClassExW        = modUser32.NewProc("RegisterClassExW")
	procCreateWindowExW         = modUser32.NewProc("CreateWindowExW")
	procDefWindowProcW          = modUser32.NewProc("DefWindowProcW")
	procGetMessageW             = modUser32.NewProc("GetMessageW")
	procTranslateMessage        = modUser32.NewProc("TranslateMessage")
	procDispatchMessageW        = modUser32.NewProc("DispatchMessageW")
	procPostQuitMessage         = modUser32.NewProc("PostQuitMessage")
	procPostMessageW            = modUser32.NewProc("PostMessageW")
	procInvalidateRect          = modUser32.NewProc("InvalidateRect")
	procBeginPaint              = modUser32.NewProc("BeginPaint")
	procEndPaint                = modUser32.NewProc("EndPaint")
	procGetClientRect           = modUser32.NewProc("GetClientRect")
	procAdjustWindowRectEx      = modUser32.NewProc("AdjustWindowRectEx")
	procAdjustWindowRectExDpi   = modUser32.NewProc("AdjustWindowRectExForDpi")
	procGetDpiForWindow         = modUser32.NewProc("GetDpiForWindow")
	procSystemParametersInfoW   = modUser32.NewProc("SystemParametersInfoW")
	procLoadCursorW             = modUser32.NewProc("LoadCursorW")
	procSetCursor               = modUser32.NewProc("SetCursor")
	procTrackMouseEvent         = modUser32.NewProc("TrackMouseEvent")
	procSetTimer                = modUser32.NewProc("SetTimer")
	procKillTimer               = modUser32.NewProc("KillTimer")
	procOpenClipboard           = modUser32.NewProc("OpenClipboard")
	procEmptyClipboard          = modUser32.NewProc("EmptyClipboard")
	procGetClipboardData        = modUser32.NewProc("GetClipboardData")
	procSetClipboardData        = modUser32.NewProc("SetClipboardData")
	procCloseClipboard          = modUser32.NewProc("CloseClipboard")
	procCreateIconIndirect      = modUser32.NewProc("CreateIconIndirect")
	procDestroyIcon             = modUser32.NewProc("DestroyIcon")
	procDrawTextW               = modUser32.NewProc("DrawTextW")
	procShowWindow              = modUser32.NewProc("ShowWindow")
	procUpdateWindow            = modUser32.NewProc("UpdateWindow")
	procSetForegroundWindow     = modUser32.NewProc("SetForegroundWindow")
	procSetWindowPos            = modUser32.NewProc("SetWindowPos")
	procSetCapture              = modUser32.NewProc("SetCapture")
	procReleaseCapture          = modUser32.NewProc("ReleaseCapture")
	procSendMessageW            = modUser32.NewProc("SendMessageW")

	procCreateFontIndirectW = modGdi32.NewProc("CreateFontIndirectW")
	procSetBkMode           = modGdi32.NewProc("SetBkMode")
	procSetTextColor        = modGdi32.NewProc("SetTextColor")
	procCreateBitmap        = modGdi32.NewProc("CreateBitmap")
	procGdiFlush            = modGdi32.NewProc("GdiFlush")

	procGetModuleHandleW = modKernel32.NewProc("GetModuleHandleW")
	procGlobalAlloc      = modKernel32.NewProc("GlobalAlloc")
	procGlobalSize       = modKernel32.NewProc("GlobalSize")
	procGlobalLock       = modKernel32.NewProc("GlobalLock")
	procGlobalUnlock     = modKernel32.NewProc("GlobalUnlock")
	procGlobalFree       = modKernel32.NewProc("GlobalFree")
	procRtlMoveMemory    = modKernel32.NewProc("RtlMoveMemory")

	procDwmSetWindowAttribute = modDwmapi.NewProc("DwmSetWindowAttribute")
)

const (
	wmDestroy     = 0x0002
	wmPaint       = 0x000F
	wmClose       = 0x0010
	wmQuit        = 0x0012
	wmEraseBkgnd  = 0x0014
	wmSetCursor   = 0x0020
	wmSetIcon     = 0x0080
	wmTimer       = 0x0113
	wmMouseMove   = 0x0200
	wmLButtonDown = 0x0201
	wmLButtonUp   = 0x0202
	wmMouseLeave  = 0x02A3
	wmDpiChanged  = 0x02E0
	wmApp         = 0x8000
	wmStateChange = wmApp + 1

	wsOverlapped   = 0x00000000
	wsCaption      = 0x00C00000
	wsSysMenu      = 0x00080000
	wsMinimizeBox  = 0x00020000
	wsClipChildren = 0x02000000
	winStyle       = wsOverlapped | wsCaption | wsSysMenu | wsMinimizeBox | wsClipChildren

	swShow         = 5
	swpNoZOrder    = 0x0004
	swpNoActivate  = 0x0010
	spiGetWorkArea = 0x0030

	idcArrow = 32512
	idcHand  = 32649

	tmeLeave = 0x00000002

	iconSmall = 0
	iconBig   = 1

	transparentBk = 1
	dtLeft        = 0x0000
	dtCenter      = 0x0001
	dtRight       = 0x0002
	dtVCenter     = 0x0004
	dtWordBreak   = 0x0010
	dtSingleLine  = 0x0020
	dtNoPrefix    = 0x0800
	dtWordEllips  = 0x00040000

	fwNormal       = 400
	fwMedium       = 500
	fwSemiBold     = 600
	fwBold         = 700
	defaultCharset = 1
	clearTypeQual  = 5

	cfUnicodeText = 13
	gmemMoveable  = 0x0002

	dwmUseImmersiveDarkMode    = 20
	dwmUseImmersiveDarkModeOld = 19
	dwmWindowCornerPreference  = 33
	dwmCornerRound             = 2

	timerAddrCopied     = 1
	timerInviteCopied   = 2
	timerPairingReset   = 3
	timerPublicFeedback = 4
)

type winPoint struct {
	X, Y int32
}

type winRect struct {
	Left, Top, Right, Bottom int32
}

type winMsg struct {
	Hwnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      winPoint
	LPriv   uint32
}

type wndClassExW struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type paintStruct struct {
	HDC         uintptr
	FErase      int32
	RcPaint     winRect
	FRestore    int32
	FIncUpdate  int32
	RgbReserved [32]byte
}

type trackMouseEvent struct {
	CbSize      uint32
	DwFlags     uint32
	HwndTrack   uintptr
	DwHoverTime uint32
}

type iconInfo struct {
	FIcon    int32
	XHotspot uint32
	YHotspot uint32
	HbmMask  uintptr
	HbmColor uintptr
}

type logFontW struct {
	LfHeight         int32
	LfWidth          int32
	LfEscapement     int32
	LfOrientation    int32
	LfWeight         int32
	LfItalic         byte
	LfUnderline      byte
	LfStrikeOut      byte
	LfCharSet        byte
	LfOutPrecision   byte
	LfClipPrecision  byte
	LfQuality        byte
	LfPitchAndFamily byte
	LfFaceName       [32]uint16
}

// Compile-time checks for exact Win64 ABI struct sizes.
var (
	_ [80 - unsafe.Sizeof(wndClassExW{})]byte
	_ [unsafe.Sizeof(wndClassExW{}) - 80]byte
	_ [48 - unsafe.Sizeof(winMsg{})]byte
	_ [unsafe.Sizeof(winMsg{}) - 48]byte
	_ [72 - unsafe.Sizeof(paintStruct{})]byte
	_ [unsafe.Sizeof(paintStruct{}) - 72]byte
	_ [24 - unsafe.Sizeof(trackMouseEvent{})]byte
	_ [unsafe.Sizeof(trackMouseEvent{}) - 24]byte
	_ [32 - unsafe.Sizeof(iconInfo{})]byte
	_ [unsafe.Sizeof(iconInfo{}) - 32]byte
	_ [92 - unsafe.Sizeof(logFontW{})]byte
	_ [unsafe.Sizeof(logFontW{}) - 92]byte
)

type guiApp struct {
	ctrl       *HostController
	hwnd       atomic.Uintptr
	dpi        int
	cursorArr  uintptr
	cursorHand uintptr
	icon       uintptr

	memDC      uintptr
	dib        uintptr
	oldObj     uintptr
	dibW, dibH int
	canvas     *uiCanvas
	fonts      [10]uintptr

	trackingLeave bool
	uiState       uiInteractionState
}

var activeGUI *guiApp

func utf16Ptr(s string) *uint16 {
	p, err := syscall.UTF16PtrFromString(s)
	if err != nil {
		p, _ = syscall.UTF16PtrFromString("")
	}
	return p
}

func makeFont(face string, logicalPx int, weight int32, dpi int) uintptr {
	var lf logFontW
	lf.LfHeight = -int32(math.Round(float64(logicalPx) * float64(dpi) / 96.0))
	lf.LfWeight = weight
	lf.LfCharSet = defaultCharset
	lf.LfQuality = clearTypeQual
	u := utf16.Encode([]rune(face))
	for i := 0; i < len(u) && i < len(lf.LfFaceName)-1; i++ {
		lf.LfFaceName[i] = u[i]
	}
	h, _, _ := procCreateFontIndirectW.Call(uintptr(unsafe.Pointer(&lf)))
	return h
}

func (a *guiApp) rebuildFonts() {
	a.freeFonts()
	a.fonts[fontBrand] = makeFont("Segoe UI", 18, fwBold, a.dpi)
	a.fonts[fontBadge] = makeFont("Segoe UI", 10, fwSemiBold, a.dpi)
	a.fonts[fontStatus] = makeFont("Segoe UI", 12, fwSemiBold, a.dpi)
	a.fonts[fontButton] = makeFont("Segoe UI", 14, fwSemiBold, a.dpi)
	a.fonts[fontSection] = makeFont("Segoe UI", 15, fwSemiBold, a.dpi)
	a.fonts[fontLabel] = makeFont("Segoe UI", 13, fwSemiBold, a.dpi)
	a.fonts[fontCaption] = makeFont("Segoe UI", 11, fwNormal, a.dpi)
	a.fonts[fontMono] = makeFont("Consolas", 12, fwSemiBold, a.dpi)
	a.fonts[fontMetricVal] = makeFont("Segoe UI", 15, fwBold, a.dpi)
	a.fonts[fontPill] = makeFont("Segoe UI", 12, fwSemiBold, a.dpi)
}

func (a *guiApp) freeFonts() {
	for i, h := range a.fonts {
		if h != 0 {
			_, _, _ = procDeleteObject.Call(h)
			a.fonts[i] = 0
		}
	}
}

func (a *guiApp) ensureBuffer(w, h int) bool {
	if w <= 0 || h <= 0 {
		return false
	}
	if a.dib != 0 && a.dibW == w && a.dibH == h && a.memDC != 0 && a.canvas != nil {
		return true
	}
	a.freeBuffer()
	screenDC, _, _ := procGetDC.Call(0)
	if screenDC == 0 {
		return false
	}
	defer procReleaseDC.Call(0, screenDC)

	memDC, _, _ := procCreateCompatibleDC.Call(screenDC)
	if memDC == 0 {
		return false
	}
	var bi bitmapInfo
	bi.bmiHeader = bitmapInfoHeader{
		biSize:        uint32(unsafe.Sizeof(bi.bmiHeader)),
		biWidth:       int32(w),
		biHeight:      -int32(h), // top-down
		biPlanes:      1,
		biBitCount:    32,
		biCompression: biRGB,
	}
	var bits unsafe.Pointer
	bmp, _, _ := procCreateDIBSection.Call(
		memDC,
		uintptr(unsafe.Pointer(&bi)),
		dibRGBColors,
		uintptr(unsafe.Pointer(&bits)),
		0,
		0,
	)
	if bmp == 0 || bits == nil {
		_, _, _ = procDeleteDC.Call(memDC)
		return false
	}
	old, _, _ := procSelectObject.Call(memDC, bmp)
	a.memDC = memDC
	a.dib = bmp
	a.oldObj = old
	a.dibW = w
	a.dibH = h
	a.canvas = &uiCanvas{
		W:   w,
		H:   h,
		Pix: unsafe.Slice((*byte)(bits), w*h*4),
	}
	return true
}

func (a *guiApp) freeBuffer() {
	if a.oldObj != 0 && a.memDC != 0 {
		_, _, _ = procSelectObject.Call(a.memDC, a.oldObj)
		a.oldObj = 0
	}
	if a.dib != 0 {
		_, _, _ = procDeleteObject.Call(a.dib)
		a.dib = 0
	}
	if a.memDC != 0 {
		_, _, _ = procDeleteDC.Call(a.memDC)
		a.memDC = 0
	}
	a.dibW = 0
	a.dibH = 0
	a.canvas = nil
}

func (a *guiApp) paint(hwnd uintptr) {
	var ps paintStruct
	hdc, _, _ := procBeginPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
	if hdc == 0 {
		return
	}
	defer procEndPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))

	var rc winRect
	_, _, _ = procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
	w := int(rc.Right - rc.Left)
	h := int(rc.Bottom - rc.Top)
	if !a.ensureBuffer(w, h) {
		return
	}
	_, _, _ = procGdiFlush.Call()

	snap := a.ctrl.Snapshot()
	layout := computeUILayout(w, h, a.dpi, snap)
	cmds := renderUI(a.canvas, layout, snap, a.uiState, a.dpi)

	_, _, _ = procSetBkMode.Call(a.memDC, transparentBk)
	for _, cmd := range cmds {
		font := a.fonts[cmd.Style]
		if font == 0 {
			continue
		}
		oldFont, _, _ := procSelectObject.Call(a.memDC, font)
		_, _, _ = procSetTextColor.Call(a.memDC, uintptr(cmd.Color.colorRef()))
		flags := uintptr(dtNoPrefix)
		switch cmd.Align {
		case alignCenter:
			flags |= dtCenter
		case alignRight:
			flags |= dtRight
		default:
			flags |= dtLeft
		}
		if cmd.SingleLine {
			flags |= dtSingleLine | dtVCenter | dtWordEllips
		} else {
			flags |= dtWordBreak
		}
		tr := winRect{
			Left:   int32(cmd.Rect.X),
			Top:    int32(cmd.Rect.Y),
			Right:  int32(cmd.Rect.X + cmd.Rect.W),
			Bottom: int32(cmd.Rect.Y + cmd.Rect.H),
		}
		textUTF16 := utf16.Encode([]rune(cmd.Text))
		if len(textUTF16) > 0 {
			_, _, _ = procDrawTextW.Call(
				a.memDC,
				uintptr(unsafe.Pointer(&textUTF16[0])),
				uintptr(len(textUTF16)),
				uintptr(unsafe.Pointer(&tr)),
				flags,
			)
		}
		_, _, _ = procSelectObject.Call(a.memDC, oldFont)
	}

	_, _, _ = procBitBlt.Call(hdc, 0, 0, uintptr(w), uintptr(h), a.memDC, 0, 0, srcCopy)
}

func (a *guiApp) invalidate(hwnd uintptr) {
	if hwnd != 0 {
		_, _, _ = procInvalidateRect.Call(hwnd, 0, 0)
	}
}

func (a *guiApp) handleClick(hwnd uintptr, ctl uiControlID) {
	switch ctl {
	case ctlStartStop:
		if a.ctrl.Snapshot().IsSharing() {
			a.ctrl.Stop()
		} else {
			a.ctrl.Start()
		}
	case ctlCopyAddr:
		addr := a.ctrl.Snapshot().AddressValue
		if addr != "" && addr != publicHostPlaceholder && copyTextToClipboard(hwnd, addr) {
			a.uiState.AddrCopied = true
			_, _, _ = procSetTimer.Call(hwnd, timerAddrCopied, 2000, 0)
			a.invalidate(hwnd)
		}
	case ctlSwitchAddr:
		a.ctrl.SwitchAddressMode()
	case ctlToggleInput:
		a.ctrl.SetAllowInput(!a.ctrl.Snapshot().AllowInput)
	case ctlToggleAwake:
		a.ctrl.SetKeepAwake(!a.ctrl.Snapshot().KeepAwake)
	case ctlToggleReusable:
		a.ctrl.SetReusable(!a.ctrl.Snapshot().Reusable)
	case ctlResetPairing:
		a.ctrl.ResetPairing()
		if a.ctrl.Snapshot().Phase != PhaseError {
			a.uiState.PairingReset = true
			_, _, _ = procSetTimer.Call(hwnd, timerPairingReset, 2000, 0)
		}
		a.invalidate(hwnd)
	case ctlTogglePublic:
		a.ctrl.SetAllowPublic(!a.ctrl.Snapshot().AllowPublic)
	case ctlToggleLowPing:
		a.ctrl.SetLowPing(!a.ctrl.Snapshot().LowPing)
	case ctlToggleMatchDisplay:
		a.ctrl.SetMatchDisplay(!a.ctrl.Snapshot().MatchDisplay)
	case ctlCycleDisplay:
		a.ctrl.CycleDisplay()
	case ctlPastePublicIP:
		raw := getTextFromClipboard(hwnd)
		if a.ctrl.SetPublicHost(raw) {
			a.uiState.PublicSaved = true
			a.uiState.PublicInvalid = false
		} else {
			a.uiState.PublicSaved = false
			a.uiState.PublicInvalid = true
		}
		_, _, _ = procSetTimer.Call(hwnd, timerPublicFeedback, 2000, 0)
		a.invalidate(hwnd)
	case ctlCopyInvite:
		url := a.ctrl.Snapshot().InviteURL
		if url != "" && copyTextToClipboard(hwnd, url) {
			a.uiState.InviteCopied = true
			_, _, _ = procSetTimer.Call(hwnd, timerInviteCopied, 2000, 0)
			a.invalidate(hwnd)
		}
	case ctlQuality0, ctlQuality1, ctlQuality2, ctlQuality3, ctlQuality4:
		a.ctrl.SetQuality(uiQualities[ctl-ctlQuality0])
	case ctlBitrate0, ctlBitrate1, ctlBitrate2, ctlBitrate3, ctlBitrate4, ctlBitrate5:
		a.ctrl.SetBitrateMbps(uiBitrateOptions[ctl-ctlBitrate0])
	case ctlFPS0, ctlFPS1, ctlFPS2:
		a.ctrl.SetFPS(uiFPSOptions[ctl-ctlFPS0])
	case ctlCodec0, ctlCodec1, ctlCodec2:
		a.ctrl.SetCodec(uiCodecKeys[ctl-ctlCodec0])
	}
}

func lParamPoint(lp uintptr) (int, int) {
	x := int(int16(uint16(lp & 0xFFFF)))
	y := int(int16(uint16((lp >> 16) & 0xFFFF)))
	return x, y
}

func wndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	a := activeGUI
	if a == nil {
		r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
		return r
	}
	switch msg {
	case wmEraseBkgnd:
		return 1
	case wmPaint:
		a.paint(hwnd)
		return 0
	case wmStateChange:
		a.invalidate(hwnd)
		return 0
	case wmMouseMove:
		x, y := lParamPoint(lParam)
		if !a.trackingLeave {
			tme := trackMouseEvent{
				CbSize:    uint32(unsafe.Sizeof(trackMouseEvent{})),
				DwFlags:   tmeLeave,
				HwndTrack: hwnd,
			}
			_, _, _ = procTrackMouseEvent.Call(uintptr(unsafe.Pointer(&tme)))
			a.trackingLeave = true
		}
		var rc winRect
		_, _, _ = procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
		snap := a.ctrl.Snapshot()
		l := computeUILayout(int(rc.Right-rc.Left), int(rc.Bottom-rc.Top), a.dpi, snap)
		hit := l.HitTest(x, y, snap)
		if hit != a.uiState.Hovered {
			a.uiState.Hovered = hit
			a.invalidate(hwnd)
		}
		if hit != ctlNone {
			_, _, _ = procSetCursor.Call(a.cursorHand)
		} else {
			_, _, _ = procSetCursor.Call(a.cursorArr)
		}
		return 0
	case wmMouseLeave:
		a.trackingLeave = false
		if a.uiState.Hovered != ctlNone {
			a.uiState.Hovered = ctlNone
			a.invalidate(hwnd)
		}
		return 0
	case wmSetCursor:
		if uint16(lParam&0xFFFF) == 1 { // HTCLIENT
			if a.uiState.Hovered != ctlNone {
				_, _, _ = procSetCursor.Call(a.cursorHand)
			} else {
				_, _, _ = procSetCursor.Call(a.cursorArr)
			}
			return 1
		}
	case wmLButtonDown:
		x, y := lParamPoint(lParam)
		var rc winRect
		_, _, _ = procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
		snap := a.ctrl.Snapshot()
		l := computeUILayout(int(rc.Right-rc.Left), int(rc.Bottom-rc.Top), a.dpi, snap)
		hit := l.HitTest(x, y, snap)
		if hit != ctlNone {
			a.uiState.Pressed = hit
			_, _, _ = procSetCapture.Call(hwnd)
			a.invalidate(hwnd)
		}
		return 0
	case wmLButtonUp:
		if a.uiState.Pressed != ctlNone {
			pressed := a.uiState.Pressed
			a.uiState.Pressed = ctlNone
			_, _, _ = procReleaseCapture.Call()
			x, y := lParamPoint(lParam)
			var rc winRect
			_, _, _ = procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
			snap := a.ctrl.Snapshot()
			l := computeUILayout(int(rc.Right-rc.Left), int(rc.Bottom-rc.Top), a.dpi, snap)
			if l.HitTest(x, y, snap) == pressed {
				a.handleClick(hwnd, pressed)
			}
			a.invalidate(hwnd)
		}
		return 0
	case wmTimer:
		switch wParam {
		case timerAddrCopied:
			_, _, _ = procKillTimer.Call(hwnd, timerAddrCopied)
			a.uiState.AddrCopied = false
			a.invalidate(hwnd)
		case timerInviteCopied:
			_, _, _ = procKillTimer.Call(hwnd, timerInviteCopied)
			a.uiState.InviteCopied = false
			a.invalidate(hwnd)
		case timerPairingReset:
			_, _, _ = procKillTimer.Call(hwnd, timerPairingReset)
			a.uiState.PairingReset = false
			a.invalidate(hwnd)
		case timerPublicFeedback:
			_, _, _ = procKillTimer.Call(hwnd, timerPublicFeedback)
			a.uiState.PublicSaved = false
			a.uiState.PublicInvalid = false
			a.invalidate(hwnd)
		}
		return 0
	case wmDpiChanged:
		newDPI := int(uint16(wParam & 0xFFFF))
		if newDPI > 0 {
			a.dpi = newDPI
			a.rebuildFonts()
			if lParam != 0 {
				var suggested winRect
				_, _, _ = procRtlMoveMemory.Call(uintptr(unsafe.Pointer(&suggested)), lParam, unsafe.Sizeof(suggested))
				_, _, _ = procSetWindowPos.Call(
					hwnd, 0,
					uintptr(suggested.Left), uintptr(suggested.Top),
					uintptr(suggested.Right-suggested.Left), uintptr(suggested.Bottom-suggested.Top),
					swpNoZOrder|swpNoActivate,
				)
			}
			a.invalidate(hwnd)
		}
		return 0
	case wmClose:
		a.ctrl.Shutdown()
		a.hwnd.Store(0)
	case wmDestroy:
		a.ctrl.Shutdown()
		a.freeBuffer()
		a.freeFonts()
		if a.icon != 0 {
			_, _, _ = procDestroyIcon.Call(a.icon)
			a.icon = 0
		}
		_, _, _ = procPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return r
}

func createAppIcon(size int) uintptr {
	c := newUICanvas(size, size)
	c.DrawBrandMark(0, 0, size)
	// Premultiplied BGRA not required for alpha icon mask; transparent outside rounded corners.
	hColor, _, _ := procCreateBitmap.Call(
		uintptr(size), uintptr(size), 1, 32, uintptr(unsafe.Pointer(&c.Pix[0])),
	)
	if hColor == 0 {
		return 0
	}
	maskStride := ((size + 15) / 16) * 2
	maskBytes := make([]byte, maskStride*size)
	for y := 0; y < size; y++ {
		for x := 0; x < size; x++ {
			if c.Pix[(y*size+x)*4+3] == 0 {
				maskBytes[y*maskStride+x/8] |= 1 << (7 - uint(x%8))
			}
		}
	}
	hMask, _, _ := procCreateBitmap.Call(
		uintptr(size), uintptr(size), 1, 1, uintptr(unsafe.Pointer(&maskBytes[0])),
	)
	if hMask == 0 {
		_, _, _ = procDeleteObject.Call(hColor)
		return 0
	}
	ii := iconInfo{FIcon: 1, HbmMask: hMask, HbmColor: hColor}
	hIcon, _, _ := procCreateIconIndirect.Call(uintptr(unsafe.Pointer(&ii)))
	_, _, _ = procDeleteObject.Call(hColor)
	_, _, _ = procDeleteObject.Call(hMask)
	return hIcon
}

func applyDwmDarkChrome(hwnd uintptr) {
	if procDwmSetWindowAttribute.Find() != nil {
		return
	}
	var dark int32 = 1
	r, _, _ := procDwmSetWindowAttribute.Call(hwnd, dwmUseImmersiveDarkMode, uintptr(unsafe.Pointer(&dark)), unsafe.Sizeof(dark))
	if r != 0 {
		_, _, _ = procDwmSetWindowAttribute.Call(hwnd, dwmUseImmersiveDarkModeOld, uintptr(unsafe.Pointer(&dark)), unsafe.Sizeof(dark))
	}
	var corner int32 = dwmCornerRound
	_, _, _ = procDwmSetWindowAttribute.Call(hwnd, dwmWindowCornerPreference, uintptr(unsafe.Pointer(&corner)), unsafe.Sizeof(corner))
}

func copyTextToClipboard(hwnd uintptr, text string) bool {
	u16 := utf16.Encode([]rune(text))
	u16 = append(u16, 0)
	byteLen := uintptr(len(u16) * 2)
	hMem, _, _ := procGlobalAlloc.Call(gmemMoveable, byteLen)
	if hMem == 0 {
		return false
	}
	ptr, _, _ := procGlobalLock.Call(hMem)
	if ptr == 0 {
		_, _, _ = procGlobalFree.Call(hMem)
		return false
	}
	_, _, _ = procRtlMoveMemory.Call(ptr, uintptr(unsafe.Pointer(&u16[0])), byteLen)
	_, _, _ = procGlobalUnlock.Call(hMem)

	opened, _, _ := procOpenClipboard.Call(hwnd)
	if opened == 0 {
		_, _, _ = procGlobalFree.Call(hMem)
		return false
	}
	defer procCloseClipboard.Call()
	_, _, _ = procEmptyClipboard.Call()
	set, _, _ := procSetClipboardData.Call(cfUnicodeText, hMem)
	if set == 0 {
		_, _, _ = procGlobalFree.Call(hMem)
		return false
	}
	return true
}

func getTextFromClipboard(hwnd uintptr) string {
	opened, _, _ := procOpenClipboard.Call(hwnd)
	if opened == 0 {
		return ""
	}
	defer procCloseClipboard.Call()
	hMem, _, _ := procGetClipboardData.Call(cfUnicodeText)
	if hMem == 0 {
		return ""
	}
	byteSize, _, _ := procGlobalSize.Call(hMem)
	if byteSize < 2 {
		return ""
	}
	const maxBytes = 512 * 2
	if byteSize > maxBytes {
		byteSize = maxBytes
	}
	byteSize &^= 1
	ptr, _, _ := procGlobalLock.Call(hMem)
	if ptr == 0 {
		return ""
	}
	defer procGlobalUnlock.Call(hMem)
	raw := make([]byte, byteSize)
	_, _, _ = procRtlMoveMemory.Call(uintptr(unsafe.Pointer(&raw[0])), ptr, byteSize)
	units := make([]uint16, 0, byteSize/2)
	for i := 0; i+1 < len(raw); i += 2 {
		u := uint16(raw[i]) | (uint16(raw[i+1]) << 8)
		if u == 0 {
			break
		}
		units = append(units, u)
	}
	if len(units) == 0 {
		return ""
	}
	return string(utf16.Decode(units))
}

func runPlatformUI(cfg HostConfig) bool {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	EnablePerMonitorDPIAwareness()

	app := &guiApp{dpi: 96}
	app.ctrl = NewHostController(cfg, func() {
		if h := app.hwnd.Load(); h != 0 {
			_, _, _ = procPostMessageW.Call(h, wmStateChange, 0, 0)
		}
	})
	app.ctrl.EnablePreferencesPersistence()
	activeGUI = app
	defer func() {
		app.ctrl.Shutdown()
		activeGUI = nil
	}()

	hInst, _, _ := procGetModuleHandleW.Call(0)
	app.cursorArr, _, _ = procLoadCursorW.Call(0, idcArrow)
	app.cursorHand, _, _ = procLoadCursorW.Call(0, idcHand)
	app.icon = createAppIcon(32)

	className := utf16Ptr("EightRemoteHostWindowClass")
	wc := wndClassExW{
		CbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		LpfnWndProc:   syscall.NewCallback(wndProc),
		HInstance:     hInst,
		HIcon:         app.icon,
		HIconSm:       app.icon,
		HCursor:       app.cursorArr,
		LpszClassName: className,
	}
	atom, _, regErr := procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	if atom == 0 {
		hostLogf("RegisterClassExW failed: %v", regErr)
		return false
	}

	// Compute initial window frame at 96 DPI, then refine if monitor DPI differs.
	var frame winRect = winRect{Right: uiLogicalW, Bottom: uiLogicalH}
	_, _, _ = procAdjustWindowRectEx.Call(uintptr(unsafe.Pointer(&frame)), winStyle, 0, 0)
	winW := int32(frame.Right - frame.Left)
	winH := int32(frame.Bottom - frame.Top)
	var work winRect
	_, _, _ = procSystemParametersInfoW.Call(spiGetWorkArea, 0, uintptr(unsafe.Pointer(&work)), 0)
	posX := work.Left + (work.Right-work.Left-winW)/2
	posY := work.Top + (work.Bottom-work.Top-winH)/2

	hwnd, _, createErr := procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(utf16Ptr("8Remote — Windows Host"))),
		winStyle,
		uintptr(posX), uintptr(posY),
		uintptr(winW), uintptr(winH),
		0, 0, hInst, 0,
	)
	if hwnd == 0 {
		hostLogf("CreateWindowExW failed: %v", createErr)
		return false
	}
	app.hwnd.Store(hwnd)

	if procGetDpiForWindow.Find() == nil {
		if d, _, _ := procGetDpiForWindow.Call(hwnd); d > 0 {
			app.dpi = int(d)
		}
	}
	if app.dpi != 96 {
		scaled := winRect{
			Right:  int32(scalePx(uiLogicalW, float64(app.dpi)/96.0)),
			Bottom: int32(scalePx(uiLogicalH, float64(app.dpi)/96.0)),
		}
		if procAdjustWindowRectExDpi.Find() == nil {
			_, _, _ = procAdjustWindowRectExDpi.Call(uintptr(unsafe.Pointer(&scaled)), winStyle, 0, 0, uintptr(app.dpi))
		} else {
			_, _, _ = procAdjustWindowRectEx.Call(uintptr(unsafe.Pointer(&scaled)), winStyle, 0, 0)
		}
		winW = scaled.Right - scaled.Left
		winH = scaled.Bottom - scaled.Top
		posX = work.Left + (work.Right-work.Left-winW)/2
		posY = work.Top + (work.Bottom-work.Top-winH)/2
		_, _, _ = procSetWindowPos.Call(hwnd, 0, uintptr(posX), uintptr(posY), uintptr(winW), uintptr(winH), swpNoZOrder)
	}

	app.rebuildFonts()
	if app.icon != 0 {
		_, _, _ = procSendMessageW.Call(hwnd, wmSetIcon, iconBig, app.icon)
		_, _, _ = procSendMessageW.Call(hwnd, wmSetIcon, iconSmall, app.icon)
	}
	applyDwmDarkChrome(hwnd)

	_, _, _ = procShowWindow.Call(hwnd, swShow)
	_, _, _ = procUpdateWindow.Call(hwnd)
	_, _, _ = procSetForegroundWindow.Call(hwnd)
	hostLogf("Windows GUI ready (dpi=%d)", app.dpi)

	var msg winMsg
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		_, _, _ = procTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		_, _, _ = procDispatchMessageW.Call(uintptr(unsafe.Pointer(&msg)))
	}
	return true
}

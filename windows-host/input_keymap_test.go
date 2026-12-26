package main

import (
	"reflect"
	"testing"
)

func u16Ptr(v uint16) *uint16  { return &v }
func u64Ptr(v uint64) *uint64  { return &v }
func f64Ptr(v float64) *float64 { return &v }
func intPtr(v int) *int        { return &v }
func strPtr(v string) *string  { return &v }

func testScanCode(vk uint16) uint16 {
	return 0x100 + vk
}

func TestMacKeyToWinVKCoversAllRemoteSurfaceCodes(t *testing.T) {
	allCodes := []uint16{
		0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
		20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37,
		38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 53, 54, 55, 56,
		57, 58, 59, 60, 61, 62, 64, 65, 67, 69, 71, 75, 76, 78, 79, 80, 81, 82,
		83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 96, 97, 98, 99, 100, 101, 103,
		105, 106, 107, 109, 111, 113, 114, 115, 116, 117, 118, 119, 120, 121,
		122, 123, 124, 125, 126,
	}
	for _, code := range allCodes {
		vk, _, ok := macKeyToWinVK(code)
		if !ok || vk == 0 {
			t.Errorf("macKeyToWinVK(%d) = (0x%X, %v), want valid non-zero VK", code, vk, ok)
		}
	}
	// Verify newly added ISO, F7, Insert, and numpad mappings explicitly.
	checks := []struct {
		code uint16
		vk   uint16
		ext  bool
	}{
		{10, 0xE2, false},  // VK_OEM_102
		{98, 0x76, false},  // VK_F7
		{114, 0x2D, true},  // VK_INSERT
		{71, 0x90, true},   // VK_NUMLOCK
		{75, 0x6F, true},   // VK_DIVIDE
		{81, 0xBB, false},  // Keypad Equal
		{82, 0x60, false},  // VK_NUMPAD0
		{92, 0x69, false},  // VK_NUMPAD9
		{105, 0x7C, false}, // VK_F13
		{90, 0x83, false},  // VK_F20
	}
	for _, c := range checks {
		vk, ext, ok := macKeyToWinVK(c.code)
		if !ok || vk != c.vk || ext != c.ext {
			t.Errorf("macKeyToWinVK(%d) = (0x%X, %v, %v), want (0x%X, %v, true)",
				c.code, vk, ext, ok, c.vk, c.ext)
		}
	}
}

func TestInputEngineScanCodesAndUnicodeText(t *testing.T) {
	e := newInputEngine(testScanCode)

	down := e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(0), Modifiers: u64Ptr(0)})
	wantDown := []inputOp{{inputType: inputKeyboard, vk: 0, scan: 0x1E, flags: keyEventScanCode}}
	if !reflect.DeepEqual(down, wantDown) {
		t.Fatalf("keyDown A = %+v, want %+v", down, wantDown)
	}

	up := e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(0), Modifiers: u64Ptr(0)})
	wantUp := []inputOp{{inputType: inputKeyboard, vk: 0, scan: 0x1E, flags: keyEventScanCode | keyEventKeyUp}}
	if !reflect.DeepEqual(up, wantUp) {
		t.Fatalf("keyUp A = %+v, want %+v", up, wantUp)
	}

	// Virtual-only F13 has no Set-1 scan code and falls back to VK injection.
	f13Down := e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(105), Modifiers: u64Ptr(0)})
	wantF13 := []inputOp{{inputType: inputKeyboard, vk: 0x7C, scan: testScanCode(0x7C), flags: 0}}
	if !reflect.DeepEqual(f13Down, wantF13) {
		t.Fatalf("keyDown F13 = %+v, want %+v", f13Down, wantF13)
	}
	_ = e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(105), Modifiers: u64Ptr(0)})

	txt := e.apply(InputMessage{Kind: "text", Text: strPtr("č")})
	wantTxt := []inputOp{
		{inputType: inputKeyboard, vk: 0, scan: 0x010D, flags: keyEventUnicode},
		{inputType: inputKeyboard, vk: 0, scan: 0x010D, flags: keyEventUnicode | keyEventKeyUp},
	}
	if !reflect.DeepEqual(txt, wantTxt) {
		t.Fatalf("text = %+v, want %+v", txt, wantTxt)
	}
}

func TestInputEngineGameKeysDirectInputScanCodes(t *testing.T) {
	e := newInputEngine(testScanCode)
	cases := []struct {
		name string
		code uint16
		scan uint16
		ext  bool
	}{
		{"W", 13, 0x11, false},
		{"A", 0, 0x1E, false},
		{"S", 1, 0x1F, false},
		{"D", 2, 0x20, false},
		{"Space", 49, 0x39, false},
		{"Esc", 53, 0x01, false},
		{"Tab", 48, 0x0F, false},
		{"Enter", 36, 0x1C, false},
		{"1", 18, 0x02, false},
		{"2", 19, 0x03, false},
		{"3", 20, 0x04, false},
		{"4", 21, 0x05, false},
		{"5", 23, 0x06, false},
		{"6", 22, 0x07, false},
		{"7", 26, 0x08, false},
		{"8", 28, 0x09, false},
		{"9", 25, 0x0A, false},
		{"0", 29, 0x0B, false},
		{"LShift", 56, 0x2A, false},
		{"RShift", 60, 0x36, false},
		{"LCtrl", 59, 0x1D, false},
		{"RCtrl", 62, 0x1D, true},
		{"LAlt", 58, 0x38, false},
		{"RAlt", 61, 0x38, true},
		{"F1", 122, 0x3B, false},
		{"F2", 120, 0x3C, false},
		{"F3", 99, 0x3D, false},
		{"F4", 118, 0x3E, false},
		{"F5", 96, 0x3F, false},
		{"F6", 97, 0x40, false},
		{"F7", 98, 0x41, false},
		{"F8", 100, 0x42, false},
		{"F9", 101, 0x43, false},
		{"F10", 109, 0x44, false},
		{"F11", 103, 0x57, false},
		{"F12", 111, 0x58, false},
		{"Left", 123, 0x4B, true},
		{"Right", 124, 0x4D, true},
		{"Down", 125, 0x50, true},
		{"Up", 126, 0x48, true},
	}

	wantHeld := make(map[inputOp]bool, len(cases))
	for _, tc := range cases {
		ops := e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(tc.code)})
		wantFlags := uint32(keyEventScanCode)
		if tc.ext {
			wantFlags |= keyEventExtended
		}
		want := []inputOp{{inputType: inputKeyboard, vk: 0, scan: tc.scan, flags: wantFlags}}
		if !reflect.DeepEqual(ops, want) {
			t.Errorf("%s (code %d) keyDown = %+v, want %+v", tc.name, tc.code, ops, want)
		}
		wantHeld[inputOp{inputType: inputKeyboard, vk: 0, scan: tc.scan, flags: wantFlags | keyEventKeyUp}] = true
	}

	rel := e.apply(InputMessage{Kind: "releaseAll"})
	if len(rel) != len(wantHeld) {
		t.Fatalf("releaseAll emitted %d ops, want %d: %+v", len(rel), len(wantHeld), rel)
	}
	for _, op := range rel {
		if !wantHeld[op] {
			t.Errorf("unexpected releaseAll op: %+v", op)
		}
		delete(wantHeld, op)
	}
	if len(wantHeld) != 0 {
		t.Fatalf("releaseAll missed %d keyUp ops: %+v", len(wantHeld), wantHeld)
	}

	// Verify NumpadEnter separately because it shares VK_RETURN (0x0D) in heldKeys with main Enter.
	numEnterDown := e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(76)})
	wantNumEnterDown := []inputOp{{inputType: inputKeyboard, vk: 0, scan: 0x1C, flags: keyEventScanCode | keyEventExtended}}
	if !reflect.DeepEqual(numEnterDown, wantNumEnterDown) {
		t.Fatalf("NumpadEnter keyDown = %+v, want %+v", numEnterDown, wantNumEnterDown)
	}
	numEnterRel := e.apply(InputMessage{Kind: "releaseAll"})
	wantNumEnterRel := []inputOp{{inputType: inputKeyboard, vk: 0, scan: 0x1C, flags: keyEventScanCode | keyEventExtended | keyEventKeyUp}}
	if !reflect.DeepEqual(numEnterRel, wantNumEnterRel) {
		t.Fatalf("NumpadEnter releaseAll = %+v, want %+v", numEnterRel, wantNumEnterRel)
	}
}

func TestInputEngineShiftANoDoubleOrStuckModifier(t *testing.T) {
	e := newInputEngine(testScanCode)
	const shiftFlag uint64 = 0x00020000

	var got []inputOp
	got = append(got, e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(56), Modifiers: u64Ptr(shiftFlag)})...)
	got = append(got, e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(0), Modifiers: u64Ptr(shiftFlag)})...)
	got = append(got, e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(0), Modifiers: u64Ptr(shiftFlag)})...)
	// Stale shift bit still present on keyUp.
	got = append(got, e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(56), Modifiers: u64Ptr(shiftFlag)})...)

	want := []inputOp{
		{inputType: inputKeyboard, vk: 0, scan: 0x2A, flags: keyEventScanCode},
		{inputType: inputKeyboard, vk: 0, scan: 0x1E, flags: keyEventScanCode},
		{inputType: inputKeyboard, vk: 0, scan: 0x1E, flags: keyEventScanCode | keyEventKeyUp},
		{inputType: inputKeyboard, vk: 0, scan: 0x2A, flags: keyEventScanCode | keyEventKeyUp},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("Shift+A ops = %+v, want %+v", got, want)
	}
	if len(e.heldKeys) != 0 || len(e.heldModifier) != 0 {
		t.Fatalf("held state not empty: heldKeys=%v heldModifier=%v", e.heldKeys, e.heldModifier)
	}
}

func TestInputEngineRightOptionNoGenericMenu(t *testing.T) {
	e := newInputEngine(testScanCode)
	const altFlag uint64 = 0x00080000

	var got []inputOp
	got = append(got, e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(61), Modifiers: u64Ptr(altFlag)})...)
	got = append(got, e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(12), Modifiers: u64Ptr(altFlag)})...)
	got = append(got, e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(12), Modifiers: u64Ptr(altFlag)})...)
	got = append(got, e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(61), Modifiers: u64Ptr(0)})...)

	want := []inputOp{
		{inputType: inputKeyboard, vk: 0, scan: 0x38, flags: keyEventExtended | keyEventScanCode},
		{inputType: inputKeyboard, vk: 0, scan: 0x10, flags: keyEventScanCode},
		{inputType: inputKeyboard, vk: 0, scan: 0x10, flags: keyEventScanCode | keyEventKeyUp},
		{inputType: inputKeyboard, vk: 0, scan: 0x38, flags: keyEventExtended | keyEventScanCode | keyEventKeyUp},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("RightOption+Q ops = %+v, want %+v", got, want)
	}
	if len(e.heldKeys) != 0 || len(e.heldModifier) != 0 {
		t.Fatalf("held state not empty: heldKeys=%v heldModifier=%v", e.heldKeys, e.heldModifier)
	}
}

func TestInputEngineMissedModifierKeyUpRecovery(t *testing.T) {
	e := newInputEngine(testScanCode)
	const shiftFlag uint64 = 0x00020000

	_ = e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(56), Modifiers: u64Ptr(shiftFlag)})
	got := e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(0), Modifiers: u64Ptr(0)})

	want := []inputOp{
		{inputType: inputKeyboard, vk: 0, scan: 0x2A, flags: keyEventScanCode | keyEventKeyUp},
		{inputType: inputKeyboard, vk: 0, scan: 0x1E, flags: keyEventScanCode},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("missed keyUp recovery = %+v, want %+v", got, want)
	}
	if _, held := e.heldKeys[0xA0]; held {
		t.Fatalf("expected VK_LSHIFT to be released")
	}
}

func TestInputEngineSynthesizedPointerModifierAndReleaseAll(t *testing.T) {
	e := newInputEngine(testScanCode)
	const ctrlFlag uint64 = 0x00040000
	const winFlag uint64 = 0x00100000

	downOps := e.apply(InputMessage{
		Kind: "down", X: f64Ptr(0.5), Y: f64Ptr(0.5), Button: intPtr(0), Modifiers: u64Ptr(ctrlFlag),
	})
	if len(downOps) != 2 || downOps[0].vk != 0 || downOps[0].scan != 0x1D || downOps[0].flags != keyEventScanCode {
		t.Fatalf("unexpected pointer down ops: %+v", downOps)
	}
	upOps := e.apply(InputMessage{
		Kind: "up", X: f64Ptr(0.5), Y: f64Ptr(0.5), Button: intPtr(0), Modifiers: u64Ptr(0),
	})
	if len(upOps) != 2 || upOps[0].vk != 0 || upOps[0].scan != 0x1D || upOps[0].flags != (keyEventScanCode|keyEventKeyUp) {
		t.Fatalf("unexpected pointer up ops: %+v", upOps)
	}

	// Leave a button, a physical key, and a synthesized extended VK_LWIN held, then releaseAll.
	_ = e.apply(InputMessage{Kind: "down", X: f64Ptr(0.2), Y: f64Ptr(0.3), Button: intPtr(1), Modifiers: u64Ptr(winFlag)})
	_ = e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(123), Modifiers: u64Ptr(winFlag)}) // VK_LEFT (ext)
	// Simulate stale generic modifier released via releaseAll on separate family.
	e.heldModifier[0x10] = false
	rel := e.apply(InputMessage{Kind: "releaseAll"})
	if len(rel) != 4 {
		t.Fatalf("releaseAll returned %d ops (%+v), want 4", len(rel), rel)
	}
	var sawBtn, sawLeft, sawWin, sawShift bool
	for _, op := range rel {
		if op.inputType == inputMouse && op.flags == mouseEventRightUp {
			sawBtn = true
		} else if op.inputType == inputKeyboard && op.vk == 0 && op.scan == 0x4B && op.flags == (keyEventExtended|keyEventScanCode|keyEventKeyUp) {
			sawLeft = true
		} else if op.inputType == inputKeyboard && op.vk == 0 && op.scan == 0x5B && op.flags == (keyEventExtended|keyEventScanCode|keyEventKeyUp) {
			sawWin = true
		} else if op.inputType == inputKeyboard && op.vk == 0 && op.scan == 0x2A && op.flags == (keyEventScanCode|keyEventKeyUp) {
			sawShift = true
		}
	}
	if !sawBtn || !sawLeft || !sawWin || !sawShift {
		t.Fatalf("releaseAll missing releases: btn=%v left=%v win=%v shift=%v ops=%+v", sawBtn, sawLeft, sawWin, sawShift, rel)
	}
	if len(e.heldButtons) != 0 || len(e.heldKeys) != 0 || len(e.heldModifier) != 0 {
		t.Fatalf("state not empty after releaseAll")
	}
}

func TestInputEnginePhysicalLeftWinAdoptsSynthesizedGeneric(t *testing.T) {
	e := newInputEngine(testScanCode)
	const winFlag uint64 = 0x00100000

	// Pointer hover synthesizes generic VK_LWIN.
	_ = e.apply(InputMessage{Kind: "move", X: f64Ptr(0.5), Y: f64Ptr(0.5), Modifiers: u64Ptr(winFlag)})
	if _, held := e.heldModifier[0x5B]; !held {
		t.Fatalf("expected synthesized VK_LWIN")
	}
	// Physical Left Cmd arrives next: should adopt without emitting a duplicate keyDown.
	down := e.apply(InputMessage{Kind: "keyDown", KeyCode: u16Ptr(55), Modifiers: u64Ptr(winFlag)})
	if len(down) != 0 {
		t.Fatalf("expected no duplicate VK_LWIN keyDown, got %+v", down)
	}
	if _, held := e.heldKeys[0x5B]; len(e.heldModifier) != 0 || !held {
		t.Fatalf("expected ownership transfer to heldKeys: heldMod=%v heldKeys=%v", e.heldModifier, e.heldKeys)
	}
	up := e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(55), Modifiers: u64Ptr(winFlag)})
	wantUp := []inputOp{{inputType: inputKeyboard, vk: 0, scan: 0x5B, flags: keyEventExtended | keyEventScanCode | keyEventKeyUp}}
	if !reflect.DeepEqual(up, wantUp) {
		t.Fatalf("keyUp LeftWin = %+v, want %+v", up, wantUp)
	}
	if len(e.heldKeys) != 0 || len(e.heldModifier) != 0 {
		t.Fatalf("expected clean state after LeftWin keyUp")
	}
}

func TestInputEngineRelativeMoveAndInPlaceClicks(t *testing.T) {
	e := newInputEngine(testScanCode)

	// Sub-pixel positive deltas accumulate without clamping or mouseEventAbsolute.
	var got []inputOp
	got = append(got, e.apply(InputMessage{Kind: "relativeMove", Dx: f64Ptr(0.4), Dy: f64Ptr(-0.4)})...)
	if len(got) != 0 {
		t.Fatalf("sub-pixel delta < 1 emitted prematurely: %+v", got)
	}
	got = append(got, e.apply(InputMessage{Kind: "relativeMove", Dx: f64Ptr(0.4), Dy: f64Ptr(-0.4)})...)
	if len(got) != 0 {
		t.Fatalf("sub-pixel delta < 1 emitted prematurely: %+v", got)
	}
	got = append(got, e.apply(InputMessage{Kind: "relativeMove", Dx: f64Ptr(0.4), Dy: f64Ptr(-0.5)})...)
	want := []inputOp{{inputType: inputMouse, dx: 1, dy: -1, flags: mouseEventMove}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("relativeMove accumulated ops = %+v, want %+v", got, want)
	}

	// Coordinate-less clicks emit button flags without mouseEventMove or mouseEventAbsolute.
	down := e.apply(InputMessage{Kind: "down", Button: intPtr(0)})
	up := e.apply(InputMessage{Kind: "up", Button: intPtr(0)})
	if !reflect.DeepEqual(down, []inputOp{{inputType: inputMouse, flags: mouseEventLeftDown}}) {
		t.Fatalf("in-place down = %+v", down)
	}
	if !reflect.DeepEqual(up, []inputOp{{inputType: inputMouse, flags: mouseEventLeftUp}}) {
		t.Fatalf("in-place up = %+v", up)
	}

	// releaseAll clears sub-pixel remainder.
	_ = e.apply(InputMessage{Kind: "relativeMove", Dx: f64Ptr(0.7), Dy: f64Ptr(0.7)})
	_ = e.apply(InputMessage{Kind: "releaseAll"})
	after := e.apply(InputMessage{Kind: "relativeMove", Dx: f64Ptr(0.4), Dy: f64Ptr(0.4)})
	if len(after) != 0 {
		t.Fatalf("expected remainder cleared by releaseAll, got %+v", after)
	}
}

func TestInputEngineScrollNotchesAndMovePersistence(t *testing.T) {
	e := newInputEngine(testScanCode)

	// 1. Single notch dy=10 emits exact +120 WHEEL_DELTA.
	got := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(10.0)})
	want := []inputOp{{inputType: inputMouse, mouseData: 120, flags: mouseEventWheel}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("single notch = %+v, want %+v", got, want)
	}

	// 2. Fractional dy=4 interleaved with relativeMove/move accumulates to 144 -> emits +120, keeps remainder 24.
	if ops := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(4.0)}); len(ops) != 0 {
		t.Fatalf("fractional scroll 1 emitted prematurely: %+v", ops)
	}
	_ = e.apply(InputMessage{Kind: "relativeMove", Dx: f64Ptr(2), Dy: f64Ptr(-1)})
	if ops := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(4.0)}); len(ops) != 0 {
		t.Fatalf("fractional scroll 2 emitted prematurely: %+v", ops)
	}
	_ = e.apply(InputMessage{Kind: "move", X: f64Ptr(0.5), Y: f64Ptr(0.5)})
	got3 := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(4.0)})
	if !reflect.DeepEqual(got3, want) {
		t.Fatalf("accumulated fractional notch = %+v, want %+v", got3, want)
	}
	if e.scrollRemY != 24.0 {
		t.Fatalf("scrollRemY = %v, want 24", e.scrollRemY)
	}

	// 3. Direction reversal clears positive remainder and emits exact -120.
	neg := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(-10.0)})
	neg120 := int32(-120)
	wantNeg := []inputOp{{inputType: inputMouse, mouseData: uint32(neg120), flags: mouseEventWheel}}
	if !reflect.DeepEqual(neg, wantNeg) {
		t.Fatalf("direction reversal notch = %+v, want %+v", neg, wantNeg)
	}
	if e.scrollRemY != 0 {
		t.Fatalf("scrollRemY after reversal = %v, want 0", e.scrollRemY)
	}

	// 4. Horizontal scroll dx=10 emits -120 on mouseEventHWheel.
	h := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(10.0), Dy: f64Ptr(0)})
	wantH := []inputOp{{inputType: inputMouse, mouseData: uint32(neg120), flags: mouseEventHWheel}}
	if !reflect.DeepEqual(h, wantH) {
		t.Fatalf("horizontal notch = %+v, want %+v", h, wantH)
	}

	// 5. Fast spin dy=30 emits 3 individual +120 ops; dy=100 (10 notches > 8) emits 1 bulk +1200 op.
	spin3 := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(30.0)})
	wantSpin3 := []inputOp{
		{inputType: inputMouse, mouseData: 120, flags: mouseEventWheel},
		{inputType: inputMouse, mouseData: 120, flags: mouseEventWheel},
		{inputType: inputMouse, mouseData: 120, flags: mouseEventWheel},
	}
	if !reflect.DeepEqual(spin3, wantSpin3) {
		t.Fatalf("3-notch spin = %+v, want %+v", spin3, wantSpin3)
	}
	bulk10 := e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(0), Dy: f64Ptr(100.0)})
	wantBulk10 := []inputOp{{inputType: inputMouse, mouseData: 1200, flags: mouseEventWheel}}
	if !reflect.DeepEqual(bulk10, wantBulk10) {
		t.Fatalf("10-notch bulk spin = %+v, want %+v", bulk10, wantBulk10)
	}

	// 6. releaseAll resets scroll remainder.
	_ = e.apply(InputMessage{Kind: "scroll", Dx: f64Ptr(5.0), Dy: f64Ptr(5.0)})
	_ = e.apply(InputMessage{Kind: "releaseAll"})
	if e.scrollRemX != 0 || e.scrollRemY != 0 {
		t.Fatalf("scroll remainders not cleared by releaseAll: x=%v y=%v", e.scrollRemX, e.scrollRemY)
	}
}

func TestInputEngineMultiMonitorVirtualDesktopMapping(t *testing.T) {
	e := newInputEngine(testScanCode)
	// Primary 3440x1440 at (0,0), virtual iPad display 2360x1640 at (3440,0) -> total width 5800, height 1640.
	e.setDisplayBounds(
		desktopRect{left: 3440, top: 0, width: 2360, height: 1640},
		desktopRect{left: 0, top: 0, width: 5800, height: 1640},
	)
	got := e.apply(InputMessage{Kind: "move", X: f64Ptr(0.5), Y: f64Ptr(0.5)})
	wantX := normToAbs((3440.0 + 1180.0) / 5800.0)
	wantY := normToAbs(0.5)
	want := []inputOp{{inputType: inputMouse, dx: wantX, dy: wantY, flags: mouseEventMove | mouseEventAbsolute | mouseEventVirtualDesk}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("multi-monitor move = %+v, want %+v", got, want)
	}
}

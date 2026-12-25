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
	wantDown := []inputOp{{inputType: inputKeyboard, vk: 'A', scan: testScanCode('A'), flags: 0}}
	if !reflect.DeepEqual(down, wantDown) {
		t.Fatalf("keyDown A = %+v, want %+v", down, wantDown)
	}

	up := e.apply(InputMessage{Kind: "keyUp", KeyCode: u16Ptr(0), Modifiers: u64Ptr(0)})
	wantUp := []inputOp{{inputType: inputKeyboard, vk: 'A', scan: testScanCode('A'), flags: keyEventKeyUp}}
	if !reflect.DeepEqual(up, wantUp) {
		t.Fatalf("keyUp A = %+v, want %+v", up, wantUp)
	}

	txt := e.apply(InputMessage{Kind: "text", Text: strPtr("č")})
	wantTxt := []inputOp{
		{inputType: inputKeyboard, vk: 0, scan: 0x010D, flags: keyEventUnicode},
		{inputType: inputKeyboard, vk: 0, scan: 0x010D, flags: keyEventUnicode | keyEventKeyUp},
	}
	if !reflect.DeepEqual(txt, wantTxt) {
		t.Fatalf("text = %+v, want %+v", txt, wantTxt)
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
		{inputType: inputKeyboard, vk: 0xA0, scan: testScanCode(0xA0), flags: 0},
		{inputType: inputKeyboard, vk: 'A', scan: testScanCode('A'), flags: 0},
		{inputType: inputKeyboard, vk: 'A', scan: testScanCode('A'), flags: keyEventKeyUp},
		{inputType: inputKeyboard, vk: 0xA0, scan: testScanCode(0xA0), flags: keyEventKeyUp},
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
		{inputType: inputKeyboard, vk: 0xA5, scan: testScanCode(0xA5), flags: keyEventExtended},
		{inputType: inputKeyboard, vk: 'Q', scan: testScanCode('Q'), flags: 0},
		{inputType: inputKeyboard, vk: 'Q', scan: testScanCode('Q'), flags: keyEventKeyUp},
		{inputType: inputKeyboard, vk: 0xA5, scan: testScanCode(0xA5), flags: keyEventExtended | keyEventKeyUp},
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
		{inputType: inputKeyboard, vk: 0xA0, scan: testScanCode(0xA0), flags: keyEventKeyUp},
		{inputType: inputKeyboard, vk: 'A', scan: testScanCode('A'), flags: 0},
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
	if len(downOps) != 2 || downOps[0].vk != 0x11 || downOps[0].scan != testScanCode(0x11) || downOps[0].flags != 0 {
		t.Fatalf("unexpected pointer down ops: %+v", downOps)
	}
	upOps := e.apply(InputMessage{
		Kind: "up", X: f64Ptr(0.5), Y: f64Ptr(0.5), Button: intPtr(0), Modifiers: u64Ptr(0),
	})
	if len(upOps) != 2 || upOps[0].vk != 0x11 || upOps[0].scan != testScanCode(0x11) || upOps[0].flags != keyEventKeyUp {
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
		} else if op.inputType == inputKeyboard && op.vk == 0x25 && op.scan == testScanCode(0x25) && op.flags == (keyEventExtended|keyEventKeyUp) {
			sawLeft = true
		} else if op.inputType == inputKeyboard && op.vk == 0x5B && op.scan == testScanCode(0x5B) && op.flags == (keyEventExtended|keyEventKeyUp) {
			sawWin = true
		} else if op.inputType == inputKeyboard && op.vk == 0x10 && op.scan == testScanCode(0x10) && op.flags == keyEventKeyUp {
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
	wantUp := []inputOp{{inputType: inputKeyboard, vk: 0x5B, scan: testScanCode(0x5B), flags: keyEventExtended | keyEventKeyUp}}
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

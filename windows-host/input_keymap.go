package main

import (
	"math"
	"unicode/utf16"
)

const (
	inputMouse    = 0
	inputKeyboard = 1

	mouseEventMove       = 0x0001
	mouseEventLeftDown   = 0x0002
	mouseEventLeftUp     = 0x0004
	mouseEventRightDown  = 0x0008
	mouseEventRightUp    = 0x0010
	mouseEventMiddleDown = 0x0020
	mouseEventMiddleUp   = 0x0040
	mouseEventWheel       = 0x0800
	mouseEventHWheel      = 0x1000
	mouseEventVirtualDesk = 0x4000
	mouseEventAbsolute    = 0x8000

	keyEventExtended = 0x0001
	keyEventKeyUp    = 0x0002
	keyEventUnicode  = 0x0004
	keyEventScanCode = 0x0008

	wheelDelta = 120
)

type inputOp struct {
	inputType uint32
	dx        int32
	dy        int32
	mouseData uint32
	vk        uint16
	scan      uint16
	flags     uint32
}

var modifierBits = [4]struct {
	bit      uint64
	vk       uint16
	extended bool
	physical [2]uint16
}{
	{0x00020000, 0x10, false, [2]uint16{0xA0, 0xA1}}, // VK_SHIFT: LSHIFT, RSHIFT
	{0x00040000, 0x11, false, [2]uint16{0xA2, 0xA3}}, // VK_CONTROL: LCONTROL, RCONTROL
	{0x00080000, 0x12, false, [2]uint16{0xA4, 0xA5}}, // VK_MENU: LMENU, RMENU
	{0x00100000, 0x5B, true, [2]uint16{0x5B, 0x5C}},  // VK_LWIN: LWIN, RWIN
}

func modifierFamily(vk uint16) uint16 {
	switch vk {
	case 0xA0, 0xA1, 0x10:
		return 0x10 // VK_SHIFT
	case 0xA2, 0xA3, 0x11:
		return 0x11 // VK_CONTROL
	case 0xA4, 0xA5, 0x12:
		return 0x12 // VK_MENU
	case 0x5B, 0x5C:
		return 0x5B // VK_LWIN
	default:
		return 0
	}
}

func normToAbs(v float64) int32 {
	if v < 0 {
		v = 0
	} else if v > 1 {
		v = 1
	}
	return int32(math.Round(v * 65535.0))
}

type desktopRect struct {
	left, top, width, height int
}

type inputEngine struct {
	heldButtons  map[int]bool
	heldKeys     map[uint16]bool
	heldModifier map[uint16]bool
	scrollRemX   float64
	scrollRemY   float64
	mouseRemX    float64
	mouseRemY    float64
	dispRect     desktopRect
	virtRect     desktopRect
	multiMon     bool
	scanCode     func(vk uint16) uint16
}

func (e *inputEngine) setDisplayBounds(disp, virt desktopRect) {
	if disp.width > 0 && disp.height > 0 && virt.width > 0 && virt.height > 0 &&
		(disp.left != 0 || disp.top != 0 || disp.width != virt.width || disp.height != virt.height) {
		e.dispRect = disp
		e.virtRect = virt
		e.multiMon = true
	} else {
		e.dispRect = desktopRect{}
		e.virtRect = desktopRect{}
		e.multiMon = false
	}
}

func (e *inputEngine) absMousePoint(x, y float64) (int32, int32, uint32) {
	if x < 0 {
		x = 0
	} else if x > 1 {
		x = 1
	}
	if y < 0 {
		y = 0
	} else if y > 1 {
		y = 1
	}
	if !e.multiMon {
		return normToAbs(x), normToAbs(y), mouseEventAbsolute
	}
	vx := (float64(e.dispRect.left) + x*float64(e.dispRect.width) - float64(e.virtRect.left)) / float64(e.virtRect.width)
	vy := (float64(e.dispRect.top) + y*float64(e.dispRect.height) - float64(e.virtRect.top)) / float64(e.virtRect.height)
	return normToAbs(vx), normToAbs(vy), mouseEventAbsolute | mouseEventVirtualDesk
}

func newInputEngine(scanCode func(vk uint16) uint16) *inputEngine {
	return &inputEngine{
		heldButtons:  make(map[int]bool),
		heldKeys:     make(map[uint16]bool),
		heldModifier: make(map[uint16]bool),
		scanCode:     scanCode,
	}
}

func (e *inputEngine) lookupScan(vk uint16) uint16 {
	if e.scanCode == nil || vk == 0 {
		return 0
	}
	return e.scanCode(vk)
}

func (e *inputEngine) vkOp(vk uint16, extended, keyUp bool) inputOp {
	var flags uint32
	if extended {
		flags |= keyEventExtended
	}
	if keyUp {
		flags |= keyEventKeyUp
	}
	if scan := winVKToSet1Scan(vk); scan != 0 {
		return inputOp{
			inputType: inputKeyboard,
			vk:        0,
			scan:      scan,
			flags:     flags | keyEventScanCode,
		}
	}
	return inputOp{
		inputType: inputKeyboard,
		vk:        vk,
		scan:      e.lookupScan(vk),
		flags:     flags,
	}
}

// winVKToSet1Scan maps Win32 virtual-key codes to fixed AT Set-1 hardware make codes
// so DirectInput/RawInput games receive layout-independent scan codes with KEYEVENTF_SCANCODE.
// Virtual-only keys (e.g. F13-F20) return 0 and fall back to VK injection.
func winVKToSet1Scan(vk uint16) uint16 {
	switch vk {
	// Letters
	case 'Q':
		return 0x10
	case 'W':
		return 0x11
	case 'E':
		return 0x12
	case 'R':
		return 0x13
	case 'T':
		return 0x14
	case 'Y':
		return 0x15
	case 'U':
		return 0x16
	case 'I':
		return 0x17
	case 'O':
		return 0x18
	case 'P':
		return 0x19
	case 'A':
		return 0x1E
	case 'S':
		return 0x1F
	case 'D':
		return 0x20
	case 'F':
		return 0x21
	case 'G':
		return 0x22
	case 'H':
		return 0x23
	case 'J':
		return 0x24
	case 'K':
		return 0x25
	case 'L':
		return 0x26
	case 'Z':
		return 0x2C
	case 'X':
		return 0x2D
	case 'C':
		return 0x2E
	case 'V':
		return 0x2F
	case 'B':
		return 0x30
	case 'N':
		return 0x31
	case 'M':
		return 0x32
	// Digits
	case '1':
		return 0x02
	case '2':
		return 0x03
	case '3':
		return 0x04
	case '4':
		return 0x05
	case '5':
		return 0x06
	case '6':
		return 0x07
	case '7':
		return 0x08
	case '8':
		return 0x09
	case '9':
		return 0x0A
	case '0':
		return 0x0B
	// Controls & whitespace
	case 0x1B: // VK_ESCAPE
		return 0x01
	case 0x08: // VK_BACK
		return 0x0E
	case 0x09: // VK_TAB
		return 0x0F
	case 0x0D: // VK_RETURN / Numpad Enter (extended)
		return 0x1C
	case 0x20: // VK_SPACE
		return 0x39
	case 0x14: // VK_CAPITAL
		return 0x3A
	// Punctuation / OEM
	case 0xBD: // -
		return 0x0C
	case 0xBB: // =
		return 0x0D
	case 0xDB: // [
		return 0x1A
	case 0xDD: // ]
		return 0x1B
	case 0xBA: // ;
		return 0x27
	case 0xDE: // '
		return 0x28
	case 0xC0: // `
		return 0x29
	case 0xDC: // \
		return 0x2B
	case 0xBC: // ,
		return 0x33
	case 0xBE: // .
		return 0x34
	case 0xBF: // /
		return 0x35
	case 0xE2: // VK_OEM_102
		return 0x56
	// Modifiers (RShift 0x36 is NOT extended; RCtrl/RAlt/LWin/RWin use extended from macKeyToWinVK/modifierBits)
	case 0x10, 0xA0: // VK_SHIFT, VK_LSHIFT
		return 0x2A
	case 0xA1: // VK_RSHIFT
		return 0x36
	case 0x11, 0xA2, 0xA3: // VK_CONTROL, VK_LCONTROL, VK_RCONTROL
		return 0x1D
	case 0x12, 0xA4, 0xA5: // VK_MENU, VK_LMENU, VK_RMENU
		return 0x38
	case 0x5B: // VK_LWIN
		return 0x5B
	case 0x5C: // VK_RWIN
		return 0x5C
	// Function keys F1-F12
	case 0x70:
		return 0x3B
	case 0x71:
		return 0x3C
	case 0x72:
		return 0x3D
	case 0x73:
		return 0x3E
	case 0x74:
		return 0x3F
	case 0x75:
		return 0x40
	case 0x76:
		return 0x41
	case 0x77:
		return 0x42
	case 0x78:
		return 0x43
	case 0x79:
		return 0x44
	case 0x7A:
		return 0x57
	case 0x7B:
		return 0x58
	// Navigation (extended in macKeyToWinVK)
	case 0x2D: // VK_INSERT
		return 0x52
	case 0x2E: // VK_DELETE
		return 0x53
	case 0x24: // VK_HOME
		return 0x47
	case 0x23: // VK_END
		return 0x4F
	case 0x21: // VK_PRIOR
		return 0x49
	case 0x22: // VK_NEXT
		return 0x51
	case 0x26: // VK_UP
		return 0x48
	case 0x28: // VK_DOWN
		return 0x50
	case 0x25: // VK_LEFT
		return 0x4B
	case 0x27: // VK_RIGHT
		return 0x4D
	// Numpad
	case 0x90: // VK_NUMLOCK (extended)
		return 0x45
	case 0x6F: // VK_DIVIDE (extended)
		return 0x35
	case 0x6A: // VK_MULTIPLY
		return 0x37
	case 0x6D: // VK_SUBTRACT
		return 0x4A
	case 0x6B: // VK_ADD
		return 0x4E
	case 0x67: // VK_NUMPAD7
		return 0x47
	case 0x68: // VK_NUMPAD8
		return 0x48
	case 0x69: // VK_NUMPAD9
		return 0x49
	case 0x64: // VK_NUMPAD4
		return 0x4B
	case 0x65: // VK_NUMPAD5
		return 0x4C
	case 0x66: // VK_NUMPAD6
		return 0x4D
	case 0x61: // VK_NUMPAD1
		return 0x4F
	case 0x62: // VK_NUMPAD2
		return 0x50
	case 0x63: // VK_NUMPAD3
		return 0x51
	case 0x60: // VK_NUMPAD0
		return 0x52
	case 0x6E: // VK_DECIMAL
		return 0x53
	default:
		return 0
	}
}

func mouseOp(dx, dy int32, mouseData, flags uint32) inputOp {
	return inputOp{
		inputType: inputMouse,
		dx:        dx,
		dy:        dy,
		mouseData: mouseData,
		flags:     flags,
	}
}

func (e *inputEngine) hasPhysicalModifier(physical [2]uint16) bool {
	if _, ok := e.heldKeys[physical[0]]; ok {
		return true
	}
	_, ok := e.heldKeys[physical[1]]
	return ok
}

func (e *inputEngine) apply(msg InputMessage) []inputOp {
	if msg.Kind == "releaseAll" {
		return e.releaseAll()
	}

	var vk uint16
	var ext, keyOK bool
	var eventModFamily uint16
	if msg.Kind == "keyDown" || msg.Kind == "keyUp" {
		vk, ext, keyOK = macKeyToWinVK(*msg.KeyCode)
		if keyOK {
			eventModFamily = modifierFamily(vk)
		}
	}

	var stack [8]inputOp
	batch := stack[:0]
	if msg.Modifiers != nil {
		releaseOrphanPhysical := msg.Kind == "keyDown" && keyOK && eventModFamily == 0
		batch = e.appendModifierSync(batch, *msg.Modifiers, eventModFamily, releaseOrphanPhysical)
	}

	switch msg.Kind {
	case "move":
		e.mouseRemX, e.mouseRemY = 0, 0
		ax, ay, absFlag := e.absMousePoint(*msg.X, *msg.Y)
		batch = append(batch, mouseOp(ax, ay, 0, mouseEventMove|absFlag))
	case "relativeMove":
		e.mouseRemX += *msg.Dx
		e.mouseRemY += *msg.Dy
		ix := int32(math.Trunc(e.mouseRemX))
		iy := int32(math.Trunc(e.mouseRemY))
		e.mouseRemX -= float64(ix)
		e.mouseRemY -= float64(iy)
		if ix != 0 || iy != 0 {
			batch = append(batch, mouseOp(ix, iy, 0, mouseEventMove))
		}
	case "down":
		var flag uint32
		switch *msg.Button {
		case 0:
			flag = mouseEventLeftDown
		case 1:
			flag = mouseEventRightDown
		case 2:
			flag = mouseEventMiddleDown
		default:
			return batch
		}
		e.heldButtons[*msg.Button] = true
		if msg.X != nil && msg.Y != nil {
			ax, ay, absFlag := e.absMousePoint(*msg.X, *msg.Y)
			batch = append(batch, mouseOp(ax, ay, 0, mouseEventMove|absFlag|flag))
		} else {
			batch = append(batch, mouseOp(0, 0, 0, flag))
		}
	case "up":
		var flag uint32
		switch *msg.Button {
		case 0:
			flag = mouseEventLeftUp
		case 1:
			flag = mouseEventRightUp
		case 2:
			flag = mouseEventMiddleUp
		default:
			return batch
		}
		delete(e.heldButtons, *msg.Button)
		if msg.X != nil && msg.Y != nil {
			ax, ay, absFlag := e.absMousePoint(*msg.X, *msg.Y)
			batch = append(batch, mouseOp(ax, ay, 0, mouseEventMove|absFlag|flag))
		} else {
			batch = append(batch, mouseOp(0, 0, 0, flag))
		}
	case "scroll":
		if (e.scrollRemX > 0 && *msg.Dx < 0) || (e.scrollRemX < 0 && *msg.Dx > 0) {
			e.scrollRemX = 0
		}
		if (e.scrollRemY > 0 && *msg.Dy < 0) || (e.scrollRemY < 0 && *msg.Dy > 0) {
			e.scrollRemY = 0
		}
		e.scrollRemX += *msg.Dx * 12.0
		e.scrollRemY += *msg.Dy * 12.0
		vNotches := int32(math.Trunc(e.scrollRemY / float64(wheelDelta)))
		hNotches := int32(math.Trunc(e.scrollRemX / float64(wheelDelta)))
		if vNotches != 0 {
			iy := vNotches * wheelDelta
			e.scrollRemY -= float64(iy)
			n := vNotches
			step := int32(wheelDelta)
			if n < 0 {
				n = -n
				step = -step
			}
			if n <= 8 {
				for i := int32(0); i < n; i++ {
					batch = append(batch, mouseOp(0, 0, uint32(step), mouseEventWheel))
				}
			} else {
				batch = append(batch, mouseOp(0, 0, uint32(iy), mouseEventWheel))
			}
		}
		if hNotches != 0 {
			ix := hNotches * wheelDelta
			e.scrollRemX -= float64(ix)
			n := hNotches
			step := int32(-wheelDelta)
			if n < 0 {
				n = -n
				step = -step
			}
			if n <= 8 {
				for i := int32(0); i < n; i++ {
					batch = append(batch, mouseOp(0, 0, uint32(step), mouseEventHWheel))
				}
			} else {
				batch = append(batch, mouseOp(0, 0, uint32(-ix), mouseEventHWheel))
			}
		}
	case "keyDown":
		if keyOK {
			if eventModFamily != 0 {
				if modExt, hadGeneric := e.heldModifier[eventModFamily]; hadGeneric {
					delete(e.heldModifier, eventModFamily)
					if eventModFamily == vk {
						// Generic VK_LWIN is already pressed; transfer ownership without duplicate keyDown.
						e.heldKeys[vk] = ext
						break
					}
					batch = append(batch, e.vkOp(eventModFamily, modExt, true))
				}
			}
			e.heldKeys[vk] = ext
			batch = append(batch, e.vkOp(vk, ext, false))
		}
	case "keyUp":
		if keyOK {
			delete(e.heldKeys, vk)
			batch = append(batch, e.vkOp(vk, ext, true))
			if eventModFamily != 0 {
				if modExt, hadGeneric := e.heldModifier[eventModFamily]; hadGeneric {
					delete(e.heldModifier, eventModFamily)
					if eventModFamily != vk {
						batch = append(batch, e.vkOp(eventModFamily, modExt, true))
					}
				}
			}
		}
	case "text":
		units := utf16.Encode([]rune(*msg.Text))
		for _, u := range units {
			batch = append(batch,
				inputOp{inputType: inputKeyboard, scan: u, flags: keyEventUnicode},
				inputOp{inputType: inputKeyboard, scan: u, flags: keyEventUnicode | keyEventKeyUp},
			)
		}
	}
	return batch
}

func (e *inputEngine) releaseAll() []inputOp {
	e.scrollRemX, e.scrollRemY = 0, 0
	e.mouseRemX, e.mouseRemY = 0, 0
	var batch []inputOp
	for btn := range e.heldButtons {
		switch btn {
		case 0:
			batch = append(batch, mouseOp(0, 0, 0, mouseEventLeftUp))
		case 1:
			batch = append(batch, mouseOp(0, 0, 0, mouseEventRightUp))
		case 2:
			batch = append(batch, mouseOp(0, 0, 0, mouseEventMiddleUp))
		}
	}
	e.heldButtons = make(map[int]bool)

	for vk, ext := range e.heldKeys {
		batch = append(batch, e.vkOp(vk, ext, true))
	}
	e.heldKeys = make(map[uint16]bool)

	for vk, ext := range e.heldModifier {
		batch = append(batch, e.vkOp(vk, ext, true))
	}
	e.heldModifier = make(map[uint16]bool)
	return batch
}

func (e *inputEngine) appendModifierSync(batch []inputOp, cgFlags uint64, skipFamily uint16, releaseOrphanPhysical bool) []inputOp {
	for _, m := range modifierBits {
		if m.vk == skipFamily {
			continue
		}
		want := (cgFlags & m.bit) != 0
		if want {
			if _, have := e.heldModifier[m.vk]; !have && !e.hasPhysicalModifier(m.physical) {
				e.heldModifier[m.vk] = m.extended
				batch = append(batch, e.vkOp(m.vk, m.extended, false))
			}
			continue
		}
		if modExt, have := e.heldModifier[m.vk]; have {
			delete(e.heldModifier, m.vk)
			batch = append(batch, e.vkOp(m.vk, modExt, true))
		}
		if releaseOrphanPhysical {
			for _, physVK := range m.physical {
				if ext, held := e.heldKeys[physVK]; held {
					delete(e.heldKeys, physVK)
					batch = append(batch, e.vkOp(physVK, ext, true))
				}
			}
		}
	}
	return batch
}

// macKeyToWinVK maps macOS virtual keycodes (Carbon Events.h / HIToolbox, 0..127) to Win32 VK codes.
func macKeyToWinVK(code uint16) (vk uint16, extended bool, ok bool) {
	switch code {
	case 0:
		return 'A', false, true
	case 1:
		return 'S', false, true
	case 2:
		return 'D', false, true
	case 3:
		return 'F', false, true
	case 4:
		return 'H', false, true
	case 5:
		return 'G', false, true
	case 6:
		return 'Z', false, true
	case 7:
		return 'X', false, true
	case 8:
		return 'C', false, true
	case 9:
		return 'V', false, true
	case 10:
		return 0xE2, false, true // VK_OEM_102 (ISO key next to Left Shift)
	case 11:
		return 'B', false, true
	case 12:
		return 'Q', false, true
	case 13:
		return 'W', false, true
	case 14:
		return 'E', false, true
	case 15:
		return 'R', false, true
	case 16:
		return 'Y', false, true
	case 17:
		return 'T', false, true
	case 18:
		return '1', false, true
	case 19:
		return '2', false, true
	case 20:
		return '3', false, true
	case 21:
		return '4', false, true
	case 22:
		return '6', false, true
	case 23:
		return '5', false, true
	case 24:
		return 0xBB, false, true // VK_OEM_PLUS (=)
	case 25:
		return '9', false, true
	case 26:
		return '7', false, true
	case 27:
		return 0xBD, false, true // VK_OEM_MINUS (-)
	case 28:
		return '8', false, true
	case 29:
		return '0', false, true
	case 30:
		return 0xDD, false, true // ]
	case 31:
		return 'O', false, true
	case 32:
		return 'U', false, true
	case 33:
		return 0xDB, false, true // [
	case 34:
		return 'I', false, true
	case 35:
		return 'P', false, true
	case 36:
		return 0x0D, false, true // VK_RETURN
	case 37:
		return 'L', false, true
	case 38:
		return 'J', false, true
	case 39:
		return 0xDE, false, true // '
	case 40:
		return 'K', false, true
	case 41:
		return 0xBA, false, true // ;
	case 42:
		return 0xDC, false, true // \
	case 43:
		return 0xBC, false, true // ,
	case 44:
		return 0xBF, false, true // /
	case 45:
		return 'N', false, true
	case 46:
		return 'M', false, true
	case 47:
		return 0xBE, false, true // .
	case 48:
		return 0x09, false, true // VK_TAB
	case 49:
		return 0x20, false, true // VK_SPACE
	case 50:
		return 0xC0, false, true // `
	case 51:
		return 0x08, false, true // VK_BACK
	case 53:
		return 0x1B, false, true // VK_ESCAPE
	case 54:
		return 0x5C, true, true // VK_RWIN
	case 55:
		return 0x5B, true, true // VK_LWIN
	case 56:
		return 0xA0, false, true // VK_LSHIFT
	case 57:
		return 0x14, false, true // VK_CAPITAL
	case 58:
		return 0xA4, false, true // VK_LMENU
	case 59:
		return 0xA2, false, true // VK_LCONTROL
	case 60:
		return 0xA1, false, true // VK_RSHIFT
	case 61:
		return 0xA5, true, true // VK_RMENU
	case 62:
		return 0xA3, true, true // VK_RCONTROL
	case 64:
		return 0x80, false, true // VK_F17
	case 65:
		return 0x6E, false, true // VK_DECIMAL
	case 67:
		return 0x6A, false, true // VK_MULTIPLY
	case 69:
		return 0x6B, false, true // VK_ADD
	case 71:
		return 0x90, true, true // VK_NUMLOCK
	case 75:
		return 0x6F, true, true // VK_DIVIDE
	case 76:
		return 0x0D, true, true // Numpad Enter
	case 78:
		return 0x6D, false, true // VK_SUBTRACT
	case 79:
		return 0x81, false, true // VK_F18
	case 80:
		return 0x82, false, true // VK_F19
	case 81:
		return 0xBB, false, true // VK_OEM_PLUS (Keypad Equal)
	case 82:
		return 0x60, false, true // VK_NUMPAD0
	case 83:
		return 0x61, false, true // VK_NUMPAD1
	case 84:
		return 0x62, false, true // VK_NUMPAD2
	case 85:
		return 0x63, false, true // VK_NUMPAD3
	case 86:
		return 0x64, false, true // VK_NUMPAD4
	case 87:
		return 0x65, false, true // VK_NUMPAD5
	case 88:
		return 0x66, false, true // VK_NUMPAD6
	case 89:
		return 0x67, false, true // VK_NUMPAD7
	case 90:
		return 0x83, false, true // VK_F20
	case 91:
		return 0x68, false, true // VK_NUMPAD8
	case 92:
		return 0x69, false, true // VK_NUMPAD9
	case 96:
		return 0x74, false, true // F5
	case 97:
		return 0x75, false, true // F6
	case 98:
		return 0x76, false, true // F7
	case 99:
		return 0x72, false, true // F3
	case 100:
		return 0x77, false, true // F8
	case 101:
		return 0x78, false, true // F9
	case 103:
		return 0x7A, false, true // F11
	case 105:
		return 0x7C, false, true // F13
	case 106:
		return 0x7F, false, true // F16
	case 107:
		return 0x7D, false, true // F14
	case 109:
		return 0x79, false, true // F10
	case 111:
		return 0x7B, false, true // F12
	case 113:
		return 0x7E, false, true // F15
	case 114:
		return 0x2D, true, true // VK_INSERT
	case 115:
		return 0x24, true, true // VK_HOME
	case 116:
		return 0x21, true, true // VK_PRIOR (PageUp)
	case 117:
		return 0x2E, true, true // VK_DELETE
	case 118:
		return 0x73, false, true // F4
	case 119:
		return 0x23, true, true // VK_END
	case 120:
		return 0x71, false, true // F2
	case 121:
		return 0x22, true, true // VK_NEXT (PageDown)
	case 122:
		return 0x70, false, true // F1
	case 123:
		return 0x25, true, true // VK_LEFT
	case 124:
		return 0x27, true, true // VK_RIGHT
	case 125:
		return 0x28, true, true // VK_DOWN
	case 126:
		return 0x26, true, true // VK_UP
	default:
		return 0, false, false
	}
}

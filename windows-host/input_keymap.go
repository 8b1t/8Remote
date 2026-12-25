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
	mouseEventWheel      = 0x0800
	mouseEventHWheel     = 0x1000
	mouseEventAbsolute   = 0x8000

	keyEventExtended = 0x0001
	keyEventKeyUp    = 0x0002
	keyEventUnicode  = 0x0004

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

type inputEngine struct {
	heldButtons  map[int]bool
	heldKeys     map[uint16]bool
	heldModifier map[uint16]bool
	scrollRemX   float64
	scrollRemY   float64
	mouseRemX    float64
	mouseRemY    float64
	scanCode     func(vk uint16) uint16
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
	return inputOp{
		inputType: inputKeyboard,
		vk:        vk,
		scan:      e.lookupScan(vk),
		flags:     flags,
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
		batch = append(batch, mouseOp(normToAbs(*msg.X), normToAbs(*msg.Y), 0, mouseEventMove|mouseEventAbsolute))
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
			batch = append(batch, mouseOp(normToAbs(*msg.X), normToAbs(*msg.Y), 0, mouseEventMove|mouseEventAbsolute|flag))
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
			batch = append(batch, mouseOp(normToAbs(*msg.X), normToAbs(*msg.Y), 0, mouseEventMove|mouseEventAbsolute|flag))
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

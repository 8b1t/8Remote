//go:build windows

package main

import (
	"math"
	"sync"
	"unicode/utf16"
	"unsafe"
)

var procSendInput = modUser32.NewProc("SendInput")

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

// Exact 40-byte Win32 INPUT structure for amd64.
type winInput struct {
	inputType uint32
	pad       uint32
	union     [32]byte
}

func sendWinInputs(inputs ...winInput) {
	if len(inputs) == 0 {
		return
	}
	_, _, _ = procSendInput.Call(
		uintptr(len(inputs)),
		uintptr(unsafe.Pointer(&inputs[0])),
		unsafe.Sizeof(inputs[0]),
	)
}

func mouseInput(dx, dy int32, mouseData, flags uint32) winInput {
	var in winInput
	in.inputType = inputMouse
	*(*int32)(unsafe.Pointer(&in.union[0])) = dx
	*(*int32)(unsafe.Pointer(&in.union[4])) = dy
	*(*uint32)(unsafe.Pointer(&in.union[8])) = mouseData
	*(*uint32)(unsafe.Pointer(&in.union[12])) = flags
	return in
}

func keybdInput(vk, scan uint16, flags uint32) winInput {
	var in winInput
	in.inputType = inputKeyboard
	*(*uint16)(unsafe.Pointer(&in.union[0])) = vk
	*(*uint16)(unsafe.Pointer(&in.union[2])) = scan
	*(*uint32)(unsafe.Pointer(&in.union[4])) = flags
	return in
}

// WindowsInput executes validated 8Remote InputMessages via Win32 SendInput and tracks held keys/buttons.
type WindowsInput struct {
	mu           sync.Mutex
	heldButtons  map[int]bool
	heldKeys     map[uint16]bool
	heldModifier map[uint16]bool
	scrollRemX   float64
	scrollRemY   float64
}

func NewWindowsInput() *WindowsInput {
	return &WindowsInput{
		heldButtons:  make(map[int]bool),
		heldKeys:     make(map[uint16]bool),
		heldModifier: make(map[uint16]bool),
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

func (w *WindowsInput) Apply(msg InputMessage) {
	w.mu.Lock()
	defer w.mu.Unlock()

	if msg.Kind == "releaseAll" {
		w.releaseAllLocked()
		return
	}
	if msg.Kind != "scroll" {
		w.scrollRemX, w.scrollRemY = 0, 0
	}

	if msg.Modifiers != nil {
		w.syncModifiersLocked(*msg.Modifiers)
	}

	switch msg.Kind {
	case "move":
		sendWinInputs(mouseInput(normToAbs(*msg.X), normToAbs(*msg.Y), 0, mouseEventMove|mouseEventAbsolute))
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
			return
		}
		w.heldButtons[*msg.Button] = true
		sendWinInputs(mouseInput(normToAbs(*msg.X), normToAbs(*msg.Y), 0, mouseEventMove|mouseEventAbsolute|flag))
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
			return
		}
		delete(w.heldButtons, *msg.Button)
		sendWinInputs(mouseInput(normToAbs(*msg.X), normToAbs(*msg.Y), 0, mouseEventMove|mouseEventAbsolute|flag))
	case "scroll":
		w.scrollRemX += *msg.Dx * 12.0
		w.scrollRemY += *msg.Dy * 12.0
		ix := int32(math.Trunc(w.scrollRemX))
		iy := int32(math.Trunc(w.scrollRemY))
		w.scrollRemX -= float64(ix)
		w.scrollRemY -= float64(iy)
		var batch []winInput
		if iy != 0 {
			batch = append(batch, mouseInput(0, 0, uint32(iy), mouseEventWheel))
		}
		if ix != 0 {
			batch = append(batch, mouseInput(0, 0, uint32(-ix), mouseEventHWheel))
		}
		sendWinInputs(batch...)
	case "keyDown":
		if vk, ext, ok := macKeyToWinVK(*msg.KeyCode); ok {
			w.heldKeys[vk] = ext
			var flags uint32
			if ext {
				flags |= keyEventExtended
			}
			sendWinInputs(keybdInput(vk, 0, flags))
		}
	case "keyUp":
		if vk, ext, ok := macKeyToWinVK(*msg.KeyCode); ok {
			delete(w.heldKeys, vk)
			flags := uint32(keyEventKeyUp)
			if ext {
				flags |= keyEventExtended
			}
			sendWinInputs(keybdInput(vk, 0, flags))
		}
	case "text":
		units := utf16.Encode([]rune(*msg.Text))
		batch := make([]winInput, 0, len(units)*2)
		for _, u := range units {
			batch = append(batch,
				keybdInput(0, u, keyEventUnicode),
				keybdInput(0, u, keyEventUnicode|keyEventKeyUp),
			)
		}
		sendWinInputs(batch...)
	}
}

func (w *WindowsInput) ReleaseAll() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.releaseAllLocked()
}

func (w *WindowsInput) releaseAllLocked() {
	w.scrollRemX, w.scrollRemY = 0, 0
	var batch []winInput
	for btn := range w.heldButtons {
		switch btn {
		case 0:
			batch = append(batch, mouseInput(0, 0, 0, mouseEventLeftUp))
		case 1:
			batch = append(batch, mouseInput(0, 0, 0, mouseEventRightUp))
		case 2:
			batch = append(batch, mouseInput(0, 0, 0, mouseEventMiddleUp))
		}
	}
	w.heldButtons = make(map[int]bool)

	for vk, ext := range w.heldKeys {
		flags := uint32(keyEventKeyUp)
		if ext {
			flags |= keyEventExtended
		}
		batch = append(batch, keybdInput(vk, 0, flags))
	}
	w.heldKeys = make(map[uint16]bool)

	for vk := range w.heldModifier {
		batch = append(batch, keybdInput(vk, 0, keyEventKeyUp))
	}
	w.heldModifier = make(map[uint16]bool)
	sendWinInputs(batch...)
}

func (w *WindowsInput) syncModifiersLocked(cgFlags uint64) {
	// CGEventFlags bits: Shift=0x020000, Control=0x040000, Option/Alt=0x080000, Command/Win=0x100000.
	desired := map[uint16]bool{
		0x10: (cgFlags & 0x00020000) != 0, // VK_SHIFT
		0x11: (cgFlags & 0x00040000) != 0, // VK_CONTROL
		0x12: (cgFlags & 0x00080000) != 0, // VK_MENU (Alt)
		0x5B: (cgFlags & 0x00100000) != 0, // VK_LWIN
	}
	var batch []winInput
	for vk, want := range desired {
		have := w.heldModifier[vk]
		if want == have {
			continue
		}
		if want {
			w.heldModifier[vk] = true
			batch = append(batch, keybdInput(vk, 0, 0))
		} else {
			delete(w.heldModifier, vk)
			batch = append(batch, keybdInput(vk, 0, keyEventKeyUp))
		}
	}
	sendWinInputs(batch...)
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
	case 76:
		return 0x0D, true, true // Numpad Enter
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
	case 109:
		return 0x79, false, true // F10
	case 111:
		return 0x7B, false, true // F12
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

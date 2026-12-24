//go:build windows

package main

import (
	"sync"
	"unsafe"
)

var (
	procSendInput      = modUser32.NewProc("SendInput")
	procMapVirtualKeyW = modUser32.NewProc("MapVirtualKeyW")
)

const mapVKToVSC = 0

// Exact 40-byte Win32 INPUT structure for amd64.
type winInput struct {
	inputType uint32
	pad       uint32
	union     [32]byte
}

func winScanCode(vk uint16) uint16 {
	r, _, _ := procMapVirtualKeyW.Call(uintptr(vk), mapVKToVSC)
	return uint16(r)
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

func sendInputOps(ops []inputOp) {
	if len(ops) == 0 {
		return
	}
	var stack [8]winInput
	batch := stack[:0]
	if len(ops) > len(stack) {
		batch = make([]winInput, 0, len(ops))
	}
	for _, op := range ops {
		if op.inputType == inputMouse {
			batch = append(batch, mouseInput(op.dx, op.dy, op.mouseData, op.flags))
		} else {
			batch = append(batch, keybdInput(op.vk, op.scan, op.flags))
		}
	}
	sendWinInputs(batch...)
}

// WindowsInput executes validated 8Remote InputMessages via Win32 SendInput and tracks held keys/buttons.
type WindowsInput struct {
	mu     sync.Mutex
	engine *inputEngine
}

func NewWindowsInput() *WindowsInput {
	return &WindowsInput{
		engine: newInputEngine(winScanCode),
	}
}

func (w *WindowsInput) Apply(msg InputMessage) {
	w.mu.Lock()
	ops := w.engine.apply(msg)
	w.mu.Unlock()
	sendInputOps(ops)
}

func (w *WindowsInput) ReleaseAll() {
	w.mu.Lock()
	ops := w.engine.releaseAll()
	w.mu.Unlock()
	sendInputOps(ops)
}

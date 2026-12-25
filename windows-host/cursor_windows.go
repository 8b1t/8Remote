//go:build windows

package main

import (
	"unsafe"
)

var (
	procGetCursorInfo = modUser32.NewProc("GetCursorInfo")
)

const (
	cursorShowing = 0x00000001
	idcIBeam      = 32513
	idcCross      = 32515
	idcSizeWE     = 32644
	idcSizeNS     = 32645
)

// 24-byte CURSORINFO on Win64.
type winCursorInfo struct {
	cbSize  uint32
	flags   uint32
	hCursor uintptr
	ptX     int32
	ptY     int32
}

var _ [24]byte = [unsafe.Sizeof(winCursorInfo{})]byte{}

type windowsCursorMap struct {
	loaded bool
	iBeam  uintptr
	cross  uintptr
	sizeWE uintptr
	sizeNS uintptr
	hand   uintptr
}

var stdCursors windowsCursorMap

func ensureStandardCursors() {
	if stdCursors.loaded {
		return
	}
	stdCursors.loaded = true
	if procLoadCursorW.Find() != nil {
		return
	}
	stdCursors.iBeam, _, _ = procLoadCursorW.Call(0, idcIBeam)
	stdCursors.cross, _, _ = procLoadCursorW.Call(0, idcCross)
	stdCursors.sizeWE, _, _ = procLoadCursorW.Call(0, idcSizeWE)
	stdCursors.sizeNS, _, _ = procLoadCursorW.Call(0, idcSizeNS)
	stdCursors.hand, _, _ = procLoadCursorW.Call(0, idcHand)
}

func mapWindowsCursorKind(hCursor uintptr) LocalCursorKind {
	if hCursor == 0 {
		return CursorArrow
	}
	ensureStandardCursors()
	switch hCursor {
	case stdCursors.iBeam:
		return CursorIBeam
	case stdCursors.cross:
		return CursorCrosshair
	case stdCursors.sizeWE:
		return CursorResizeEW
	case stdCursors.sizeNS:
		return CursorResizeNS
	case stdCursors.hand:
		return CursorPointingHand
	default:
		return CursorArrow
	}
}

func QueryWindowsCursor(srcW, srcH int) (x, y float32, kind LocalCursorKind, visible, ok bool) {
	if srcW <= 0 || srcH <= 0 || procGetCursorInfo.Find() != nil {
		return 0, 0, CursorArrow, false, false
	}
	ci := winCursorInfo{cbSize: uint32(unsafe.Sizeof(winCursorInfo{}))}
	r, _, _ := procGetCursorInfo.Call(uintptr(unsafe.Pointer(&ci)))
	if r == 0 {
		return 0, 0, CursorArrow, false, false
	}
	visible = (ci.flags & cursorShowing) != 0
	fx := float32(ci.ptX) / float32(srcW)
	fy := float32(ci.ptY) / float32(srcH)
	if fx < 0 {
		fx = 0
	} else if fx > 1 {
		fx = 1
	}
	if fy < 0 {
		fy = 0
	} else if fy > 1 {
		fy = 1
	}
	return fx, fy, mapWindowsCursorKind(ci.hCursor), visible, true
}

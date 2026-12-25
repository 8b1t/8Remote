package main

const (
	winCursorShowing    uint32 = 0x00000001
	winCursorSuppressed uint32 = 0x00000002
)

// cursorStateChanged reports whether a DXGI pointer update changes the
// composited cursor appearance. Hidden-cursor moves (common in FPS games)
// return false so they never trigger stale cursor-only frame re-encodes.
func cursorStateChanged(prevVis bool, prevX, prevY int32, vis bool, x, y int32) bool {
	if prevVis != vis {
		return true
	}
	return vis && (prevX != x || prevY != y)
}

// isCursorLockedByGame reports whether Windows cursor state indicates active
// gameplay pointer capture (hidden cursor, null cursor shape, or tiny ClipCursor box).
func isCursorLockedByGame(flags uint32, hCursor uintptr, clipW, clipH int32, hasClip bool) bool {
	hidden := (flags&winCursorShowing) == 0 && (flags&winCursorSuppressed) == 0
	nullCursor := hCursor == 0
	tinyClip := hasClip && clipW > 0 && clipH > 0 && clipW <= 32 && clipH <= 32
	return hidden || nullCursor || tinyClip
}

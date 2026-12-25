package main

// cursorStateChanged reports whether a DXGI pointer update changes the
// composited cursor appearance. Hidden-cursor moves (common in FPS games)
// return false so they never trigger stale cursor-only frame re-encodes.
func cursorStateChanged(prevVis bool, prevX, prevY int32, vis bool, x, y int32) bool {
	if prevVis != vis {
		return true
	}
	return vis && (prevX != x || prevY != y)
}

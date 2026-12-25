package main

import "testing"

func TestCursorStateChanged(t *testing.T) {
	cases := []struct {
		name               string
		prevVis            bool
		prevX, prevY       int32
		vis                bool
		x, y               int32
		want               bool
	}{
		{"hidden-to-hidden-move", false, 100, 100, false, 300, 250, false},
		{"hidden-to-hidden-same", false, 0, 0, false, 0, 0, false},
		{"visible-to-visible-same", true, 120, 240, true, 120, 240, false},
		{"visible-to-visible-move-x", true, 120, 240, true, 121, 240, true},
		{"visible-to-visible-move-y", true, 120, 240, true, 120, 241, true},
		{"visible-to-hidden", true, 120, 240, false, 120, 240, true},
		{"hidden-to-visible", false, 120, 240, true, 120, 240, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := cursorStateChanged(tc.prevVis, tc.prevX, tc.prevY, tc.vis, tc.x, tc.y)
			if got != tc.want {
				t.Fatalf("cursorStateChanged(%v,%d,%d -> %v,%d,%d) = %v, want %v",
					tc.prevVis, tc.prevX, tc.prevY, tc.vis, tc.x, tc.y, got, tc.want)
			}
		})
	}
}

func TestIsCursorLockedByGame(t *testing.T) {
	cases := []struct {
		name         string
		flags        uint32
		hCursor      uintptr
		clipW, clipH int32
		hasClip      bool
		want         bool
	}{
		{"visible-desktop-menu", winCursorShowing, 123, 1920, 1080, true, false},
		{"hidden-show-cursor-false", 0, 123, 1920, 1080, true, true},
		{"null-cursor-shape", winCursorShowing, 0, 1920, 1080, true, true},
		{"touch-suppressed", winCursorSuppressed, 123, 1920, 1080, true, false},
		{"tiny-clip-1x1", winCursorShowing, 123, 1, 1, true, true},
		{"tiny-clip-16x16", winCursorShowing, 123, 16, 16, true, true},
		{"fullscreen-clip-visible", winCursorShowing, 123, 1920, 1080, true, false},
		{"no-clip-visible", winCursorShowing, 123, 0, 0, false, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := isCursorLockedByGame(tc.flags, tc.hCursor, tc.clipW, tc.clipH, tc.hasClip)
			if got != tc.want {
				t.Fatalf("isCursorLockedByGame(flags=%#x, h=%d, clip=%dx%d, hasClip=%v) = %v, want %v",
					tc.flags, tc.hCursor, tc.clipW, tc.clipH, tc.hasClip, got, tc.want)
			}
		})
	}
}

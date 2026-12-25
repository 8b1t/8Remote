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

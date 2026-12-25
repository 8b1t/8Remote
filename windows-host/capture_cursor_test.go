package main

import (
	"testing"
	"time"
)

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

func TestShouldPollCursor(t *testing.T) {
	cases := []struct {
		name         string
		mouseUpdated bool
		visChanged   bool
		lastEmitVis  bool
		hasEmitted   bool
		since        time.Duration
		want         bool
	}{
		{"first-emit-immediate", false, false, false, false, 0, true},
		{"visibility-flip-immediate", true, true, false, true, 0, true},
		{"visible-move-throttled-8ms", true, false, true, true, 8 * time.Millisecond, false},
		{"visible-move-allowed-16ms", true, false, true, true, 16 * time.Millisecond, true},
		{"hidden-move-throttled-25ms", true, false, false, true, 25 * time.Millisecond, false},
		{"hidden-move-allowed-50ms", true, false, false, true, 50 * time.Millisecond, true},
		{"idle-throttled-25ms", false, false, true, true, 25 * time.Millisecond, false},
		{"idle-allowed-50ms", false, false, true, true, 50 * time.Millisecond, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := shouldPollCursor(tc.mouseUpdated, tc.visChanged, tc.lastEmitVis, tc.hasEmitted, tc.since)
			if got != tc.want {
				t.Fatalf("shouldPollCursor(mouse=%v, visChanged=%v, lastVis=%v, hasEmitted=%v, since=%v) = %v, want %v",
					tc.mouseUpdated, tc.visChanged, tc.lastEmitVis, tc.hasEmitted, tc.since, got, tc.want)
			}
		})
	}
}

func TestShouldWaitFullDeadline(t *testing.T) {
	for _, cursorDirty := range []bool{false, true} {
		for _, localCursorMode := range []bool{false, true} {
			for _, gpuZeroCopy := range []bool{false, true} {
				want := !(cursorDirty && !localCursorMode && !gpuZeroCopy)
				got := shouldWaitFullDeadline(cursorDirty, localCursorMode, gpuZeroCopy)
				if got != want {
					t.Fatalf("shouldWaitFullDeadline(dirty=%v, local=%v, gpu=%v) = %v, want %v",
						cursorDirty, localCursorMode, gpuZeroCopy, got, want)
				}
			}
		}
	}
}

func TestCaptureAccessLostExpired(t *testing.T) {
	t0 := time.Date(2026, 12, 25, 20, 0, 0, 0, time.UTC)
	var since time.Time
	if captureAccessLostExpired(&since, t0, 8*time.Second) {
		t.Fatal("first call must record start time without expiring")
	}
	if !since.Equal(t0) {
		t.Fatalf("expected since=%v, got %v", t0, since)
	}
	if captureAccessLostExpired(&since, t0.Add(7999*time.Millisecond), 8*time.Second) {
		t.Fatal("expected not expired before limit")
	}
	if !captureAccessLostExpired(&since, t0.Add(8*time.Second), 8*time.Second) {
		t.Fatal("expected expired at limit")
	}
	// Reset clears start time.
	since = time.Time{}
	if captureAccessLostExpired(&since, t0.Add(20*time.Second), 8*time.Second) {
		t.Fatal("expected reset since to start fresh window")
	}
}

func TestPipelineRecoveryBudget(t *testing.T) {
	t0 := time.Date(2026, 12, 25, 20, 0, 0, 0, time.UTC)
	b := newPipelineRecoveryBudget(3, 10*time.Second)
	if !b.Allow(t0) || !b.Allow(t0.Add(time.Second)) || !b.Allow(t0.Add(2*time.Second)) {
		t.Fatal("expected first 3 recoveries within window to be allowed")
	}
	if b.Allow(t0.Add(3 * time.Second)) {
		t.Fatal("expected 4th recovery within 10s window to be rejected")
	}
	// After oldest (t0) ages past the 10s window while t0+1s and t0+2s remain active, one slot frees up.
	if !b.Allow(t0.Add(10*time.Second + 500*time.Millisecond)) {
		t.Fatal("expected recovery allowed after oldest entry expired")
	}
	if b.Allow(t0.Add(10*time.Second + 600*time.Millisecond)) {
		t.Fatal("expected budget full again immediately after refill")
	}
}

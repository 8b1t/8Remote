package main

import (
	"testing"
	"time"
)

func TestSelectTargetDisplayMode(t *testing.T) {
	modes := []DisplayMode{
		{Width: 3440, Height: 1440, RefreshHz: 144, BitsPerPel: 32},
		{Width: 3440, Height: 1440, RefreshHz: 60, BitsPerPel: 32},
		{Width: 2360, Height: 1640, RefreshHz: 59, BitsPerPel: 32},
		{Width: 2360, Height: 1640, RefreshHz: 60, BitsPerPel: 32},
		{Width: 2360, Height: 1640, RefreshHz: 60, BitsPerPel: 16},
	}

	// Priority 1: virtual display exact viewer res + Hz when allowResChange=true.
	cur := DisplayMode{Width: 3440, Height: 1440, RefreshHz: 144, BitsPerPel: 32}
	chosen, changed := selectTargetDisplayMode(modes, cur, 2360, 1640, 60, true)
	if !changed || chosen != (DisplayMode{Width: 2360, Height: 1640, RefreshHz: 60, BitsPerPel: 32}) {
		t.Fatalf("priority 1 got (%+v, %v), want 2360x1640@60/32bpp true", chosen, changed)
	}

	// Priority 2: preserve current resolution and switch only Hz when allowResChange=false.
	chosen, changed = selectTargetDisplayMode(modes, cur, 2360, 1640, 60, false)
	if !changed || chosen != (DisplayMode{Width: 3440, Height: 1440, RefreshHz: 60, BitsPerPel: 32}) {
		t.Fatalf("priority 2 got (%+v, %v), want 3440x1440@60/32bpp true", chosen, changed)
	}

	// 59 Hz fallback when exact 60 Hz is absent.
	only59 := []DisplayMode{
		{Width: 3440, Height: 1440, RefreshHz: 144, BitsPerPel: 32},
		{Width: 3440, Height: 1440, RefreshHz: 59, BitsPerPel: 32},
	}
	chosen, changed = selectTargetDisplayMode(only59, cur, 2360, 1640, 60, true)
	if !changed || chosen.RefreshHz != 59 || chosen.Width != 3440 || chosen.Height != 1440 {
		t.Fatalf("59Hz fallback got (%+v, %v)", chosen, changed)
	}

	// Already matched (within 1 Hz) is a no-op to avoid screen blink.
	cur59 := DisplayMode{Width: 3440, Height: 1440, RefreshHz: 59, BitsPerPel: 32}
	chosen, changed = selectTargetDisplayMode(modes, cur59, 0, 0, 60, false)
	if changed {
		t.Fatalf("expected no-op for 59Hz vs 60Hz target, got %+v", chosen)
	}
}

func TestEffectiveCaptureBoundsAndStreamFPS(t *testing.T) {
	prof := ViewerDisplayProfile{Width: 2360, Height: 1640, RefreshHz: 60, Flags: 1}

	w, h := effectiveCaptureBounds("ipad", 2360, 1640, prof, true)
	if w != 2360 || h != 1640 {
		t.Fatalf("ipad bounds = %dx%d, want 2360x1640", w, h)
	}
	oddProf := ViewerDisplayProfile{Width: 2361, Height: 1641, RefreshHz: 60}
	w, h = effectiveCaptureBounds("ipad", 1920, 1080, oddProf, true)
	if w != 2360 || h != 1640 {
		t.Fatalf("odd ipad bounds = %dx%d, want even 2360x1640", w, h)
	}
	w, h = effectiveCaptureBounds("1440p", 2560, 1440, prof, true)
	if w != 2560 || h != 1440 {
		t.Fatalf("1440p bounds unexpectedly altered: %dx%d", w, h)
	}

	if got := effectiveStreamFPS(120, true, prof, true); got != 60 {
		t.Fatalf("matchDisplay FPS clamp = %d, want 60", got)
	}
	if got := effectiveStreamFPS(120, false, prof, true); got != 120 {
		t.Fatalf("matchDisplay=false FPS = %d, want 120", got)
	}
	hiProf := ViewerDisplayProfile{Width: 2360, Height: 1640, RefreshHz: 144}
	if got := effectiveStreamFPS(120, true, hiProf, true); got != 120 {
		t.Fatalf("high refresh clamp = %d, want 120", got)
	}
}

func TestFramePacerVBlankAndDriftFreeGrid(t *testing.T) {
	if p := newFramePacer(60, 60.0, true); !p.VBlankLocked() {
		t.Fatal("expected VBlank lock for 60Hz/60fps DXGI")
	}
	if p := newFramePacer(60, 59.94, true); !p.VBlankLocked() {
		t.Fatal("expected VBlank lock for 59.94Hz/60fps DXGI")
	}
	if p := newFramePacer(120, 120.0, true); !p.VBlankLocked() {
		t.Fatal("expected VBlank lock for 120Hz/120fps DXGI")
	}
	if p := newFramePacer(60, 60.0, false); p.VBlankLocked() {
		t.Fatal("GDI must not be VBlank-locked")
	}

	p := newFramePacer(60, 144.0, true)
	if p.VBlankLocked() {
		t.Fatal("144Hz/60fps must use phase-locked grid, not VBlank lock")
	}
	t0 := time.Unix(1000, 0)
	now := t0
	if d := p.WaitDuration(now); d != 0 {
		t.Fatalf("first frame wait = %v, want 0", d)
	}
	p.OnFrameCaptured(now)
	for i := 1; i <= 600; i++ {
		jitter := time.Duration((i%5)-2) * time.Millisecond
		if d := p.WaitDuration(now); d > 0 {
			now = now.Add(d)
		}
		// Simulate slight capture jitter that stays under 1 interval.
		capTime := now.Add(jitter)
		if capTime.Before(t0) {
			capTime = t0
		}
		p.OnFrameCaptured(capTime)
	}
	// After 600 frames on a 60 fps grid, nextAt must sit at t0 + 601*interval (zero drift!).
	wantNext := t0.Add(601 * (time.Second / 60))
	if diff := p.nextAt.Sub(wantNext); diff != 0 {
		t.Fatalf("grid drifted by %v (got %v want %v)", diff, p.nextAt, wantNext)
	}
	// A stall > interval resets the grid instead of bursting catch-up frames.
	stallAt := p.nextAt.Add(120 * time.Millisecond)
	p.OnFrameCaptured(stallAt)
	wantReset := stallAt.Add(time.Second / 60)
	if p.nextAt != wantReset {
		t.Fatalf("stall reset = %v, want %v", p.nextAt, wantReset)
	}

	// Simulate 240Hz display at 60fps where CaptureNext blocks ~14ms per frame (< 16.67ms):
	// keeping the grid advances nextAt by exact 16.67ms so wait is ~2.67ms instead of double-waiting.
	p240 := newFramePacer(60, 240.0, true)
	cur := t0
	p240.OnFrameCaptured(cur)
	cur = cur.Add(14 * time.Millisecond)
	for i := 0; i < 10; i++ {
		w := p240.WaitDuration(cur)
		if w < 2*time.Millisecond || w > 3*time.Millisecond {
			t.Fatalf("iter %d: unexpected 240Hz/60fps wait duration %v", i, w)
		}
		cur = cur.Add(w)
		p240.OnFrameCaptured(cur.Add(14 * time.Millisecond))
		cur = cur.Add(14 * time.Millisecond)
	}

	// Simulate 240Hz display at 120fps with 4.5ms capture jitter (> interval/2 = 4.16ms):
	// grid must hold zero drift over 600 frames and reset cleanly on a 16.7ms stall.
	p120 := newFramePacer(120, 240.0, true)
	t120 := t0
	p120.OnFrameCaptured(t120)
	now120 := t120
	for i := 1; i <= 600; i++ {
		if d := p120.WaitDuration(now120); d > 0 {
			now120 = now120.Add(d)
		}
		capAt := now120.Add(4500 * time.Microsecond)
		p120.OnFrameCaptured(capAt)
		now120 = capAt
	}
	want120 := t120.Add(601 * (time.Second / 120))
	if diff := p120.nextAt.Sub(want120); diff != 0 {
		t.Fatalf("120fps grid drifted by %v (got %v want %v)", diff, p120.nextAt, want120)
	}
	stall120 := p120.nextAt.Add(16700 * time.Microsecond)
	p120.OnFrameCaptured(stall120)
	wantReset120 := stall120.Add(time.Second / 120)
	if p120.nextAt != wantReset120 {
		t.Fatalf("120fps stall reset = %v, want %v", p120.nextAt, wantReset120)
	}
}

func TestFramePacerPhaseOffset(t *testing.T) {
	t0 := time.Unix(5000, 0)

	// VBlank-locked pacer ignores phase offsets.
	locked := newFramePacer(60, 60.0, true)
	locked.SetPhaseOffset(250 * time.Microsecond)
	if locked.phaseOffset != 0 {
		t.Fatalf("vblankLocked pacer accepted phaseOffset %v", locked.phaseOffset)
	}

	// Non-locked 60fps pacer clamps to +/-350us and shifts nextAt by interval+offset.
	p60 := newFramePacer(60, 240.0, true)
	p60.SetPhaseOffset(2 * time.Millisecond)
	if p60.phaseOffset != 350*time.Microsecond {
		t.Fatalf("60fps positive clamp = %v, want 350us", p60.phaseOffset)
	}
	p60.OnFrameCaptured(t0)
	wantPos := t0.Add(time.Second/60 + 350*time.Microsecond)
	if p60.nextAt != wantPos {
		t.Fatalf("nextAt = %v, want %v", p60.nextAt, wantPos)
	}

	p60.SetPhaseOffset(-2 * time.Millisecond)
	if p60.phaseOffset != -350*time.Microsecond {
		t.Fatalf("60fps negative clamp = %v, want -350us", p60.phaseOffset)
	}
	p60.OnFrameCaptured(wantPos)
	wantNeg := wantPos.Add(time.Second/60 - 350*time.Microsecond)
	if p60.nextAt != wantNeg {
		t.Fatalf("nextAt negative = %v, want %v", p60.nextAt, wantNeg)
	}

	p60.Reset()
	if p60.phaseOffset != 0 || !p60.nextAt.IsZero() {
		t.Fatalf("Reset did not clear phaseOffset/nextAt")
	}

	// 120fps pacer clamps to +/-200us.
	p120 := newFramePacer(120, 240.0, true)
	p120.SetPhaseOffset(500 * time.Microsecond)
	if p120.phaseOffset != 200*time.Microsecond {
		t.Fatalf("120fps clamp = %v, want 200us", p120.phaseOffset)
	}
}

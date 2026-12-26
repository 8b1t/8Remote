package main

import (
	"math"
	"testing"
	"time"
)

func TestTargetVSyncLeadAndPhaseErrorSign(t *testing.T) {
	if got := targetVSyncLeadUs(16667); got != 4166 {
		t.Fatalf("60Hz lead = %d, want 4166", got)
	}
	if got := targetVSyncLeadUs(8333); got != 2500 {
		t.Fatalf("120Hz lead = %d, want 2500", got)
	}
	if got := targetVSyncLeadUs(33333); got != 4500 {
		t.Fatalf("30Hz lead = %d, want 4500", got)
	}

	// Arriving too early (9166us before VSync vs 4166us target) -> +5000us (wait longer).
	if got := wrappedPhaseErrorUs(9166, 4166, 16667); got != 5000 {
		t.Fatalf("early err = %d, want +5000", got)
	}
	// Arriving too late (1166us before VSync vs 4166us target) -> -3000us (wait shorter).
	if got := wrappedPhaseErrorUs(1166, 4166, 16667); got != -3000 {
		t.Fatalf("late err = %d, want -3000", got)
	}
	// Just missed VSync (wrapped to 15667us before next VSync): 15667-4166 = 11501 -> wrapped -5166us.
	if got := wrappedPhaseErrorUs(15667, 4166, 16667); got != -5166 {
		t.Fatalf("wrapped miss err = %d, want -5166", got)
	}
}

func TestVSyncPLLConvergence60HzAnd120Hz(t *testing.T) {
	pll := NewVSyncPLL(60, true)
	const period = 16667.0
	lead := float64(targetVSyncLeadUs(uint32(period)))
	// Start 8ms off phase (12.166ms before VSync), 50 ppm clock drift (~0.833us/frame = 5us per 6 frames).
	arrivalToVsync := lead + 8000
	now := time.Unix(2000, 0)

	lockedAtTick := -1
	for tick := 1; tick <= 60; tick++ {
		now = now.Add(100 * time.Millisecond)
		// Deterministic ±700us jitter.
		jitter := float64(((tick*37)%1401) - 700)
		obs := math.Mod(arrivalToVsync+jitter+period*4, period)
		if !pll.Observe(uint32(obs), uint32(period), now) {
			t.Fatalf("tick %d: Observe rejected valid sample", tick)
		}
		_, adjUs, locked := pll.Adjustment(now)
		if adjUs > 350 || adjUs < -350 {
			t.Fatalf("tick %d: adjUs %d exceeds +/-350 bound", tick, adjUs)
		}
		if locked && lockedAtTick < 0 {
			lockedAtTick = tick
		}
		// 6 frames elapsed at 100ms feedback cadence; positive adjUs slows capture so frames arrive later (smaller arrivalToVsync).
		arrivalToVsync = math.Mod(arrivalToVsync-6*float64(adjUs)+6*0.833+period*4, period)
	}
	if lockedAtTick < 0 || lockedAtTick > 40 {
		t.Fatalf("expected 60Hz PLL lock within 40 ticks, got tick %d", lockedAtTick)
	}
	if err := math.Abs(float64(wrappedPhaseErrorUs(uint32(arrivalToVsync), uint32(lead), uint32(period)))); err > 1500 {
		t.Fatalf("final 60Hz phase error %.0fus exceeds 1500us", err)
	}

	// Silence > 1.5s fails closed to zero adjustment.
	if adj, adjUs, locked := pll.Adjustment(now.Add(1600 * time.Millisecond)); adj != 0 || adjUs != 0 || locked {
		t.Fatalf("stale PLL must fail closed: adj=%v adjUs=%d locked=%v", adj, adjUs, locked)
	}

	// 120Hz panel receiving 60fps stream converges to 2.5ms lead.
	pll120 := NewVSyncPLL(60, true)
	const period120 = 8333.0
	lead120 := float64(targetVSyncLeadUs(uint32(period120)))
	pos120 := lead120 + 3500
	now120 := time.Unix(3000, 0)
	for tick := 1; tick <= 45; tick++ {
		now120 = now120.Add(100 * time.Millisecond)
		obs := math.Mod(pos120+period120*4, period120)
		if !pll120.Observe(uint32(obs), uint32(period120), now120) {
			t.Fatalf("120Hz tick %d rejected", tick)
		}
		_, adjUs, _ := pll120.Adjustment(now120)
		pos120 = math.Mod(pos120-6*float64(adjUs)+period120*4, period120)
	}
	_, _, locked120 := pll120.Adjustment(now120)
	if !locked120 {
		t.Fatalf("expected 120Hz/60fps PLL lock, final pos=%.0fus", pos120)
	}
}

func TestVSyncPLLFailsClosedOnInvalidInputs(t *testing.T) {
	now := time.Unix(4000, 0)
	disabled := NewVSyncPLL(60, false)
	if disabled.Observe(4000, 16667, now) {
		t.Fatal("disabled PLL accepted observation")
	}

	pll := NewVSyncPLL(60, true)
	if pll.Observe(4000, 2999, now) {
		t.Fatal("accepted period < 3000us")
	}
	if pll.Observe(4000, 50001, now) {
		t.Fatal("accepted period > 50000us")
	}
	if pll.Observe(16667, 16667, now) {
		t.Fatal("accepted arrival >= period")
	}
	if pll.Observe(2000, 11000, now) {
		t.Fatal("accepted incompatible 91Hz panel for 60fps stream")
	}
	if adj, adjUs, locked := pll.Adjustment(now); adj != 0 || adjUs != 0 || locked {
		t.Fatalf("invalid samples must leave PLL at zero: %v %d %v", adj, adjUs, locked)
	}

	if !pll.Observe(4000, 16667, now) {
		t.Fatal("expected valid 60Hz observation")
	}
	pll.Reset()
	if adj, adjUs, locked := pll.Adjustment(now); adj != 0 || adjUs != 0 || locked {
		t.Fatalf("Reset did not clear PLL state: %v %d %v", adj, adjUs, locked)
	}
}

func TestVSyncPLLCadenceGuard(t *testing.T) {
	pll := NewVSyncPLL(120, true)
	const period = uint32(16667)
	lead := float64(targetVSyncLeadUs(period))
	now := time.Unix(6000, 0)

	// ~92 fps measured cadence under 120 fps target pauses PLL instead of pegging offset.
	for i := 0; i < 30; i++ {
		now = now.Add(10870 * time.Microsecond)
		pll.ObserveFrameInterval(10870*time.Microsecond, now)
	}
	if pll.Observe(uint32(lead)+4000, period, now) {
		t.Fatal("expected PLL Observe to pause at 92fps under 120fps target")
	}
	if adj, adjUs, locked := pll.Adjustment(now); adj != 0 || adjUs != 0 || locked {
		t.Fatalf("expected zero adjustment at 92fps, got %v %d %v", adj, adjUs, locked)
	}

	// ~60 fps garage cadence under 120 fps target stays paused.
	for i := 0; i < 30; i++ {
		now = now.Add(16667 * time.Microsecond)
		pll.ObserveFrameInterval(16667*time.Microsecond, now)
	}
	if pll.Observe(uint32(lead)+4000, period, now) {
		t.Fatal("expected PLL Observe to pause at 60fps under 120fps target")
	}
	if adj, adjUs, locked := pll.Adjustment(now); adj != 0 || adjUs != 0 || locked {
		t.Fatalf("expected zero adjustment at 60fps garage, got %v %d %v", adj, adjUs, locked)
	}

	// Restoring ~120 fps cadence re-engages PLL and converges to lock.
	for i := 0; i < 40; i++ {
		now = now.Add(8333 * time.Microsecond)
		pll.ObserveFrameInterval(8333*time.Microsecond, now)
	}
	pos := lead + 4000
	for tick := 1; tick <= 60; tick++ {
		now = now.Add(100 * time.Millisecond)
		pll.ObserveFrameInterval(8333*time.Microsecond, now)
		if !pll.Observe(uint32(math.Mod(pos+float64(period)*4, float64(period))), period, now) {
			t.Fatalf("tick %d: expected PLL to re-engage at 120fps", tick)
		}
		_, adjUs, _ := pll.Adjustment(now)
		pos = math.Mod(pos-12*float64(adjUs)+float64(period)*4, float64(period))
	}
	if _, _, locked := pll.Adjustment(now); !locked {
		t.Fatalf("expected PLL lock after restoring 120fps cadence, pos=%.0fus", pos)
	}
}

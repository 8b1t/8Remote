package main

import (
	"sync"
	"testing"
	"time"
)

func TestAdaptiveBitrateTiers(t *testing.T) {
	cases := []struct {
		base int
		want []int
	}{
		{12_000_000, []int{12_000_000, 8_400_000, 5_400_000, 3_000_000}},
		{18_000_000, []int{18_000_000, 12_600_000, 8_100_000, 4_500_000}},
		{4_000_000, []int{4_000_000, 2_800_000, 2_000_000, 2_000_000}},
		{1_500_000, []int{1_500_000, 1_500_000, 1_500_000, 1_500_000}},
		{0, []int{2_000_000, 2_000_000, 2_000_000, 2_000_000}},
	}
	for _, tc := range cases {
		c := NewAdaptiveBitrateController(tc.base)
		if len(c.tiers) != len(tc.want) {
			t.Fatalf("base=%d: got %d tiers, want %d", tc.base, len(c.tiers), len(tc.want))
		}
		for i := range tc.want {
			if c.tiers[i] != tc.want[i] {
				t.Fatalf("base=%d tier[%d]: got %d want %d", tc.base, i, c.tiers[i], tc.want[i])
			}
		}
	}
}

func TestAdaptiveBitrateSpikeAndCooldown(t *testing.T) {
	c := NewAdaptiveBitrateController(12_000_000)
	t0 := time.Now()

	bps, changed := c.ObserveAckRTT(150*time.Millisecond, t0)
	if !changed || bps != 8_400_000 {
		t.Fatalf("first spike: got bps=%d changed=%v, want 8400000 true", bps, changed)
	}
	// Cooldown prevents dropping straight to tier 2 within 1.5 s.
	bps, changed = c.ObserveAckRTT(200*time.Millisecond, t0.Add(500*time.Millisecond))
	if changed || bps != 8_400_000 {
		t.Fatalf("within cooldown: got bps=%d changed=%v, want 8400000 false", bps, changed)
	}
	// After cooldown, continued spike drops to tier 2.
	bps, changed = c.ObserveAckRTT(160*time.Millisecond, t0.Add(1600*time.Millisecond))
	if !changed || bps != 5_400_000 {
		t.Fatalf("second spike after cooldown: got bps=%d changed=%v, want 5400000 true", bps, changed)
	}
	// And tier 3.
	bps, changed = c.ObserveAckRTT(180*time.Millisecond, t0.Add(3200*time.Millisecond))
	if !changed || bps != 3_000_000 {
		t.Fatalf("third spike: got bps=%d changed=%v, want 3000000 true", bps, changed)
	}
	// Tier 3 is floor.
	bps, changed = c.ObserveAckRTT(300*time.Millisecond, t0.Add(5000*time.Millisecond))
	if changed || bps != 3_000_000 {
		t.Fatalf("at floor: got bps=%d changed=%v, want 3000000 false", bps, changed)
	}
}

func TestAdaptiveBitrateConsecutiveElevated(t *testing.T) {
	c := NewAdaptiveBitrateController(12_000_000)
	t0 := time.Now()

	if bps, changed := c.ObserveAckRTT(90*time.Millisecond, t0); changed || bps != 12_000_000 {
		t.Fatalf("single 90ms sample should not drop: bps=%d changed=%v", bps, changed)
	}
	if bps, changed := c.ObserveAckRTT(95*time.Millisecond, t0.Add(100*time.Millisecond)); !changed || bps != 8_400_000 {
		t.Fatalf("second consecutive elevated sample should drop: bps=%d changed=%v", bps, changed)
	}
}

func TestAdaptiveBitrateSustainedEMA(t *testing.T) {
	c := NewAdaptiveBitrateController(12_000_000)
	t0 := time.Now()

	dropped := false
	for i := 0; i < 6; i++ {
		_, changed := c.ObserveAckRTT(70*time.Millisecond, t0.Add(time.Duration(i)*250*time.Millisecond))
		if changed {
			dropped = true
			if i < 4 {
				t.Fatalf("dropped too early at i=%d (%dms)", i, i*250)
			}
			break
		}
	}
	if !dropped {
		t.Fatalf("expected sustained 70ms EMA for >=1s to trigger step-down")
	}
}

func TestAdaptiveBitrateUDPKeyframeBurstAndRecovery(t *testing.T) {
	c := NewAdaptiveBitrateController(12_000_000)
	t0 := time.Now()

	if bps, changed := c.ObserveUDPKeyframeRequest(t0); changed || bps != 12_000_000 {
		t.Fatalf("single UDP keyframe req should not drop: bps=%d changed=%v", bps, changed)
	}
	if bps, changed := c.ObserveUDPKeyframeRequest(t0.Add(1*time.Second)); !changed || bps != 8_400_000 {
		t.Fatalf("second UDP keyframe req within 3s should drop: bps=%d changed=%v", bps, changed)
	}

	// Healthy RTT starts recovery clock, but a blip or UDP req resets it.
	start := t0.Add(8 * time.Second)
	for i := 0; i < 5; i++ {
		if _, changed := c.ObserveAckRTT(20*time.Millisecond, start.Add(time.Duration(i)*time.Second)); changed {
			t.Fatalf("recovered too early at i=%d", i)
		}
	}
	// Reset by single 60ms blip (> 55ms healthy max).
	if _, changed := c.ObserveAckRTT(60*time.Millisecond, start.Add(5500*time.Millisecond)); changed {
		t.Fatalf("unexpected change on 60ms blip")
	}
	// Now run full 6s of healthy <30ms RTT -> should recover to tier 0.
	rStart := start.Add(6 * time.Second)
	recovered := false
	for i := 0; i <= 7; i++ {
		bps, changed := c.ObserveAckRTT(18*time.Millisecond, rStart.Add(time.Duration(i)*time.Second))
		if changed {
			if bps != 12_000_000 {
				t.Fatalf("expected recovery to 12000000, got %d", bps)
			}
			recovered = true
			break
		}
	}
	if !recovered {
		t.Fatalf("expected gradual recovery back to tier 0 after 6s healthy RTT")
	}
}

func TestAdaptiveBitrateUDPReqResetsHealthyRecovery(t *testing.T) {
	c := NewAdaptiveBitrateController(12_000_000)
	t0 := time.Now()
	_, _ = c.ObserveAckRTT(150*time.Millisecond, t0)

	// Drain EMA below healthy threshold before the 1s sustained-EMA timer expires.
	for i := 1; i <= 10; i++ {
		_, _ = c.ObserveAckRTT(15*time.Millisecond, t0.Add(time.Duration(i)*80*time.Millisecond))
	}
	// Reset healthySince so the recovery clock starts cleanly at start.
	_, _ = c.ObserveAckRTT(60*time.Millisecond, t0.Add(900*time.Millisecond))
	if got := c.CurrentBitrate(); got != 8_400_000 {
		t.Fatalf("expected tier 1 (8400000) before healthy window, got %d", got)
	}

	start := t0.Add(1 * time.Second)
	for i := 0; i < 5; i++ {
		if bps, changed := c.ObserveAckRTT(15*time.Millisecond, start.Add(time.Duration(i)*time.Second)); changed || bps != 8_400_000 {
			t.Fatalf("unexpected change during initial healthy ramp (i=%d, bps=%d)", i, bps)
		}
	}
	// A single UDP keyframe req resets healthySince and keeps recentUDP > 0 for 6s.
	_, _ = c.ObserveUDPKeyframeRequest(start.Add(5500 * time.Millisecond))
	for i := 6; i < 11; i++ {
		if bps, changed := c.ObserveAckRTT(15*time.Millisecond, start.Add(time.Duration(i)*time.Second)); changed || bps != 8_400_000 {
			t.Fatalf("expected no recovery while UDP keyframe req is within quiet window (i=%d, bps=%d)", i, bps)
		}
	}
}

func TestAdaptiveBitrateConcurrent(t *testing.T) {
	c := NewAdaptiveBitrateController(18_000_000)
	base := time.Now()
	var wg sync.WaitGroup
	for g := 0; g < 4; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 100; i++ {
				now := base.Add(time.Duration(i*50) * time.Millisecond)
				if id%2 == 0 {
					c.ObserveAckRTT(time.Duration(20+((i*17)%160))*time.Millisecond, now)
				} else {
					c.ObserveUDPKeyframeRequest(now)
				}
				_ = c.CurrentBitrate()
				_, _, _, _, _, _ = c.Snapshot()
			}
		}(g)
	}
	wg.Wait()
}

package main

import (
	"math"
	"sync"
	"time"
)

const (
	adaptiveBitrateMinFloorBps   = 2_000_000
	adaptiveBitrateAlpha         = 0.25
	adaptiveBitrateSpikeMs       = 140.0
	adaptiveBitrateElevatedMs    = 85.0
	adaptiveBitrateSustainedMs   = 65.0
	adaptiveBitrateSustainedWait = 1 * time.Second
	adaptiveBitrateHealthyEMAMs  = 38.0
	adaptiveBitrateHealthyMaxMs  = 55.0
	adaptiveBitrateHealthyWait   = 6 * time.Second
	adaptiveBitrateDownCooldown  = 1500 * time.Millisecond
	adaptiveBitrateUpCooldown    = 6 * time.Second
	adaptiveBitrateUDPReqWindow  = 3 * time.Second
	adaptiveBitrateUDPReqQuiet   = 6 * time.Second
	adaptiveBitrateUDPReqBurst   = 2
)

// AdaptiveBitrateController adjusts target encoder bitrate across 4 tiers
// (100% / 70% / 45% / 25% of baseBitrate, floored at 2 Mbps) using decoded-ACK RTT
// and UDP recovery keyframe bursts to drain router bufferbloat without collapsing
// quality on a single transient Wi-Fi blip.
type AdaptiveBitrateController struct {
	mu    sync.Mutex
	tiers []int
	tier  int

	hasRTT         bool
	lastRTTMs      float64
	emaMs          float64
	elevatedStreak int
	sustainedSince time.Time
	healthySince   time.Time
	lastChange     time.Time
	udpReqTimes    []time.Time
}

func computeAdaptiveTiers(baseBitrate int) []int {
	if baseBitrate <= 0 {
		baseBitrate = adaptiveBitrateMinFloorBps
	}
	floor := adaptiveBitrateMinFloorBps
	if baseBitrate < floor {
		floor = baseBitrate
	}
	ratios := []float64{1.0, 0.70, 0.45, 0.25}
	tiers := make([]int, len(ratios))
	for i, r := range ratios {
		if i == 0 {
			tiers[i] = baseBitrate
			continue
		}
		v := int(math.Round(float64(baseBitrate) * r))
		if v < floor {
			v = floor
		}
		if v > tiers[i-1] {
			v = tiers[i-1]
		}
		tiers[i] = v
	}
	return tiers
}

func NewAdaptiveBitrateController(baseBitrate int) *AdaptiveBitrateController {
	return &AdaptiveBitrateController{
		tiers: computeAdaptiveTiers(baseBitrate),
	}
}

func (c *AdaptiveBitrateController) pruneUDPReqsLocked(now time.Time, maxAge time.Duration) {
	cutoff := now.Add(-maxAge)
	keep := c.udpReqTimes[:0]
	for _, t := range c.udpReqTimes {
		if !t.Before(cutoff) && !t.After(now) {
			keep = append(keep, t)
		}
	}
	c.udpReqTimes = keep
}

func (c *AdaptiveBitrateController) countRecentUDPReqsLocked(now time.Time, window time.Duration) int {
	cutoff := now.Add(-window)
	count := 0
	for _, t := range c.udpReqTimes {
		if !t.Before(cutoff) && !t.After(now) {
			count++
		}
	}
	return count
}

func (c *AdaptiveBitrateController) stepDownLocked(now time.Time) bool {
	if c.tier >= len(c.tiers)-1 {
		return false
	}
	if !c.lastChange.IsZero() && now.Sub(c.lastChange) < adaptiveBitrateDownCooldown {
		return false
	}
	prev := c.tiers[c.tier]
	c.tier++
	c.lastChange = now
	c.elevatedStreak = 0
	c.sustainedSince = time.Time{}
	c.healthySince = time.Time{}
	return c.tiers[c.tier] != prev
}

func (c *AdaptiveBitrateController) ObserveAckRTT(rtt time.Duration, now time.Time) (int, bool) {
	if rtt < 0 {
		rtt = 0
	}
	ms := float64(rtt) / float64(time.Millisecond)

	c.mu.Lock()
	defer c.mu.Unlock()

	c.pruneUDPReqsLocked(now, adaptiveBitrateUDPReqQuiet)
	c.lastRTTMs = ms
	if !c.hasRTT {
		c.emaMs = ms
		c.hasRTT = true
	} else {
		c.emaMs = adaptiveBitrateAlpha*ms + (1.0-adaptiveBitrateAlpha)*c.emaMs
	}

	if ms >= adaptiveBitrateElevatedMs {
		c.elevatedStreak++
	} else {
		c.elevatedStreak = 0
	}

	if c.emaMs >= adaptiveBitrateSustainedMs {
		if c.sustainedSince.IsZero() {
			c.sustainedSince = now
		}
	} else {
		c.sustainedSince = time.Time{}
	}

	shouldDrop := ms >= adaptiveBitrateSpikeMs ||
		c.elevatedStreak >= 2 ||
		(!c.sustainedSince.IsZero() && now.Sub(c.sustainedSince) >= adaptiveBitrateSustainedWait)

	if shouldDrop {
		c.healthySince = time.Time{}
		changed := c.stepDownLocked(now)
		return c.tiers[c.tier], changed
	}

	recentUDP := c.countRecentUDPReqsLocked(now, adaptiveBitrateUDPReqQuiet)
	if c.tier > 0 && c.emaMs <= adaptiveBitrateHealthyEMAMs && ms <= adaptiveBitrateHealthyMaxMs && recentUDP == 0 {
		if c.healthySince.IsZero() {
			c.healthySince = now
		} else if now.Sub(c.healthySince) >= adaptiveBitrateHealthyWait &&
			(c.lastChange.IsZero() || now.Sub(c.lastChange) >= adaptiveBitrateUpCooldown) {
			prev := c.tiers[c.tier]
			c.tier--
			c.lastChange = now
			c.healthySince = time.Time{}
			return c.tiers[c.tier], c.tiers[c.tier] != prev
		}
	} else {
		c.healthySince = time.Time{}
	}

	return c.tiers[c.tier], false
}

func (c *AdaptiveBitrateController) ObserveUDPKeyframeRequest(now time.Time) (int, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()

	c.pruneUDPReqsLocked(now, adaptiveBitrateUDPReqQuiet)
	c.udpReqTimes = append(c.udpReqTimes, now)
	c.healthySince = time.Time{}

	if c.countRecentUDPReqsLocked(now, adaptiveBitrateUDPReqWindow) >= adaptiveBitrateUDPReqBurst {
		changed := c.stepDownLocked(now)
		return c.tiers[c.tier], changed
	}
	return c.tiers[c.tier], false
}

func (c *AdaptiveBitrateController) CurrentBitrate() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.tiers[c.tier]
}

func (c *AdaptiveBitrateController) Snapshot() (bitrate int, tier int, maxTier int, lastRttMs float64, emaMs float64, hasRTT bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.tiers[c.tier], c.tier, len(c.tiers) - 1, c.lastRTTMs, c.emaMs, c.hasRTT
}

package main

import (
	"math"
	"sync"
	"time"
)

const (
	vsyncMinPeriodUs = uint32(3000)
	vsyncMaxPeriodUs = uint32(50000)
	vsyncMinLeadUs   = uint32(2500)
	vsyncMaxLeadUs   = uint32(4500)
	vsyncStaleAfter  = 1500 * time.Millisecond
)

// targetVSyncLeadUs targets arrival 25% of panel period before scanout deadline,
// clamped to [2500, 4500] us so decode finishes comfortably before VSync without buffering.
func targetVSyncLeadUs(periodUs uint32) uint32 {
	lead := (periodUs * 25) / 100
	if lead < vsyncMinLeadUs {
		return vsyncMinLeadUs
	}
	if lead > vsyncMaxLeadUs {
		return vsyncMaxLeadUs
	}
	return lead
}

// wrappedPhaseErrorUs returns signed arrival error wrapped into [-period/2, +period/2].
// Positive means frames arrived too early (wait slightly longer between captures).
// Negative means frames arrived too late / just missed VSync (wait slightly shorter).
func wrappedPhaseErrorUs(arrivalToVsyncUs, targetLeadUs, periodUs uint32) int64 {
	err := int64(arrivalToVsyncUs) - int64(targetLeadUs)
	half := int64(periodUs) / 2
	if err > half {
		err -= int64(periodUs)
	} else if err < -half {
		err += int64(periodUs)
	}
	return err
}

func vsyncPeriodCompatible(targetFPS int, periodUs uint32) bool {
	if targetFPS <= 0 || periodUs < vsyncMinPeriodUs || periodUs > vsyncMaxPeriodUs {
		return false
	}
	streamPeriodUs := float64(1_000_000) / float64(targetFPS)
	panel := float64(periodUs)
	ratio := streamPeriodUs / panel
	if ratio < 1 {
		ratio = panel / streamPeriodUs
	}
	nearest := math.Round(ratio)
	if nearest < 1 || nearest > 4 {
		return false
	}
	return math.Abs(ratio-nearest)/nearest <= 0.10
}

func vsyncMeasuredCadenceCompatible(targetFPS int, emaIntervalUs float64, periodUs uint32) bool {
	if targetFPS <= 0 || emaIntervalUs <= 0 || periodUs < vsyncMinPeriodUs || periodUs > vsyncMaxPeriodUs {
		return false
	}
	measuredFPS := 1_000_000.0 / emaIntervalUs
	if measuredFPS < 0.90*float64(targetFPS) || measuredFPS > 1.12*float64(targetFPS) {
		return false
	}
	panelHz := 1_000_000.0 / float64(periodUs)
	ratio := measuredFPS / panelHz
	if ratio < 1 {
		ratio = panelHz / measuredFPS
	}
	nearest := math.Round(ratio)
	if nearest < 1 || nearest > 4 {
		return false
	}
	return math.Abs(ratio-nearest)/nearest <= 0.08
}

// VSyncPLL adjusts host capture spacing by microsecond steps to phase-lock decoded
// frame arrivals onto the viewer's hardware display scanout deadline (zero jitter buffer).
type VSyncPLL struct {
	mu            sync.Mutex
	targetFPS     int
	enabled       bool
	maxStepUs     float64
	hasSample     bool
	lastSampleAt  time.Time
	periodUs      uint32
	targetLeadUs  uint32
	emaErrUs      float64
	freqDriftUs   float64
	currentAdjUs  int32
	locked        bool
	hasMeasured   bool
	emaIntervalUs float64
	lastFrameAt   time.Time
	cadencePaused bool
}

func NewVSyncPLL(targetFPS int, enabled bool) *VSyncPLL {
	if targetFPS <= 0 {
		targetFPS = 60
	}
	maxStep := 350.0
	if targetFPS > 60 {
		maxStep = 200.0
	}
	return &VSyncPLL{
		targetFPS: targetFPS,
		enabled:   enabled,
		maxStepUs: maxStep,
	}
}

func (p *VSyncPLL) ObserveFrameInterval(dt time.Duration, now time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.enabled || dt <= 0 {
		return
	}
	dtUs := float64(dt.Microseconds())
	if dtUs < 2000 {
		dtUs = 2000
	} else if dtUs > 100000 {
		dtUs = 100000
	}
	if !p.hasMeasured || now.Sub(p.lastFrameAt) > vsyncStaleAfter {
		p.emaIntervalUs = dtUs
		p.hasMeasured = true
	} else {
		p.emaIntervalUs = 0.15*dtUs + 0.85*p.emaIntervalUs
	}
	p.lastFrameAt = now
	if p.periodUs > 0 {
		if !vsyncMeasuredCadenceCompatible(p.targetFPS, p.emaIntervalUs, p.periodUs) {
			p.cadencePaused = true
			p.freqDriftUs = 0
			p.currentAdjUs = 0
			p.locked = false
		} else {
			p.cadencePaused = false
		}
	}
}

func (p *VSyncPLL) Observe(arrivalToVsyncUs, periodUs uint32, now time.Time) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.enabled || periodUs < vsyncMinPeriodUs || periodUs > vsyncMaxPeriodUs || arrivalToVsyncUs >= periodUs {
		return false
	}
	if !vsyncPeriodCompatible(p.targetFPS, periodUs) {
		return false
	}
	p.periodUs = periodUs
	if p.hasMeasured && now.Sub(p.lastFrameAt) <= vsyncStaleAfter && !vsyncMeasuredCadenceCompatible(p.targetFPS, p.emaIntervalUs, periodUs) {
		p.cadencePaused = true
		p.freqDriftUs = 0
		p.currentAdjUs = 0
		p.locked = false
		p.lastSampleAt = now
		p.hasSample = true
		return false
	}
	p.cadencePaused = false
	lead := targetVSyncLeadUs(periodUs)
	err := float64(wrappedPhaseErrorUs(arrivalToVsyncUs, lead, periodUs))
	if !p.hasSample || now.Sub(p.lastSampleAt) > vsyncStaleAfter {
		p.emaErrUs = err
		p.freqDriftUs = 0
	} else {
		p.emaErrUs = 0.25*err + 0.75*p.emaErrUs
		p.freqDriftUs += 0.008 * err
		if p.freqDriftUs > 120 {
			p.freqDriftUs = 120
		} else if p.freqDriftUs < -120 {
			p.freqDriftUs = -120
		}
	}
	prop := 0.0
	if math.Abs(p.emaErrUs) >= 400 {
		prop = 0.12 * p.emaErrUs
	}
	adj := prop + p.freqDriftUs
	if adj > p.maxStepUs {
		adj = p.maxStepUs
	} else if adj < -p.maxStepUs {
		adj = -p.maxStepUs
	}
	p.targetLeadUs = lead
	p.currentAdjUs = int32(math.Round(adj))
	p.locked = math.Abs(p.emaErrUs) <= 1500
	p.lastSampleAt = now
	p.hasSample = true
	return true
}

func (p *VSyncPLL) Adjustment(now time.Time) (adj time.Duration, adjUs int32, locked bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.enabled || p.cadencePaused || !p.hasSample || now.Sub(p.lastSampleAt) > vsyncStaleAfter {
		return 0, 0, false
	}
	return time.Duration(p.currentAdjUs) * time.Microsecond, p.currentAdjUs, p.locked
}

func (p *VSyncPLL) Reset() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.hasSample = false
	p.lastSampleAt = time.Time{}
	p.periodUs = 0
	p.targetLeadUs = 0
	p.emaErrUs = 0
	p.freqDriftUs = 0
	p.currentAdjUs = 0
	p.locked = false
	p.hasMeasured = false
	p.emaIntervalUs = 0
	p.lastFrameAt = time.Time{}
	p.cadencePaused = false
}

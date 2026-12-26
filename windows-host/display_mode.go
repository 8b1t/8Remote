package main

import (
	"fmt"
	"time"
)

// DisplayInfo describes an attached desktop display output (physical or virtual).
type DisplayInfo struct {
	Index      int
	DeviceName string
	Left       int
	Top        int
	Width      int
	Height     int
	RefreshHz  int
	IsPrimary  bool
}

func (d DisplayInfo) Label() string {
	num := d.Index + 1
	if d.Width > 0 && d.Height > 0 && d.RefreshHz > 0 {
		return fmt.Sprintf("Display %d · %d×%d %dHz", num, d.Width, d.Height, d.RefreshHz)
	}
	if d.Width > 0 && d.Height > 0 {
		return fmt.Sprintf("Display %d · %d×%d", num, d.Width, d.Height)
	}
	return fmt.Sprintf("Display %d", num)
}

// DisplayMode describes a single enumerated display mode on a Windows output.
type DisplayMode struct {
	Width      int
	Height     int
	RefreshHz  int
	BitsPerPel int
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}

func bestHzMatch(modes []DisplayMode, width, height, targetHz int) (DisplayMode, bool) {
	var fallback DisplayMode
	hasFallback := false
	for _, m := range modes {
		if m.Width != width || m.Height != height {
			continue
		}
		if m.RefreshHz == targetHz {
			return m, true
		}
		// Match Windows fractional rates such as 59 Hz (59.94) for 60 or 119 Hz (119.88) for 120.
		if targetHz > 1 && m.RefreshHz == targetHz-1 && !hasFallback {
			fallback = m
			hasFallback = true
		}
	}
	return fallback, hasFallback
}

// selectTargetDisplayMode chooses the safest display mode matching targetHz (and optionally viewerW x viewerH
// when allowResChange is true, such as on a virtual display offering the exact native viewer resolution).
// Priority 1: exact viewerW x viewerH @ targetHz (or targetHz-1).
// Priority 2: current Width x Height @ targetHz (or targetHz-1).
func selectTargetDisplayMode(modes []DisplayMode, cur DisplayMode, viewerW, viewerH, targetHz int, allowResChange bool) (DisplayMode, bool) {
	if targetHz <= 0 || len(modes) == 0 {
		return cur, false
	}
	var filtered []DisplayMode
	for _, m := range modes {
		if cur.BitsPerPel > 0 {
			if m.BitsPerPel != cur.BitsPerPel {
				continue
			}
		} else if m.BitsPerPel > 0 && m.BitsPerPel < 32 {
			continue
		}
		filtered = append(filtered, m)
	}
	if len(filtered) == 0 {
		return cur, false
	}

	var chosen DisplayMode
	found := false
	if allowResChange && viewerW >= 320 && viewerH >= 240 {
		chosen, found = bestHzMatch(filtered, viewerW, viewerH, targetHz)
	}
	if !found && cur.Width >= 320 && cur.Height >= 240 {
		chosen, found = bestHzMatch(filtered, cur.Width, cur.Height, targetHz)
	}
	if !found {
		return cur, false
	}
	if chosen.Width == cur.Width && chosen.Height == cur.Height && absInt(chosen.RefreshHz-cur.RefreshHz) <= 1 {
		return cur, false
	}
	return chosen, true
}

// effectiveCaptureBounds returns exact viewer pixel bounds when quality is "ipad" and the viewer advertised 8RDP.
func effectiveCaptureBounds(quality string, cfgMaxW, cfgMaxH int, profile ViewerDisplayProfile, hasProfile bool) (int, int) {
	if normalizeQualityKey(quality) == "ipad" && hasProfile && profile.Width >= 320 && profile.Height >= 240 {
		w := int(profile.Width)
		h := int(profile.Height)
		if w > 4096 {
			w = 4096
		}
		if h > 4096 {
			h = 4096
		}
		return w &^ 1, h &^ 1
	}
	return cfgMaxW, cfgMaxH
}

// effectiveStreamFPS clamps stream target FPS to viewer panel Hz when MatchDisplay is enabled.
func effectiveStreamFPS(cfgFPS int, matchDisplay bool, profile ViewerDisplayProfile, hasProfile bool) int {
	if matchDisplay && hasProfile && profile.RefreshHz >= 30 && profile.RefreshHz <= 120 {
		return int(profile.RefreshHz)
	}
	return cfgFPS
}

// framePacer either defers directly to DXGI VBlank (when displayHz matches targetFPS)
// or enforces a phase-locked monotonic grid with zero cumulative drift.
type framePacer struct {
	interval     time.Duration
	phaseOffset  time.Duration
	maxOffset    time.Duration
	displayHz    float64
	targetFPS    int
	dxgi         bool
	vblankLocked bool
	nextAt       time.Time
}

func newFramePacer(targetFPS int, displayHz float64, dxgi bool) *framePacer {
	if targetFPS <= 0 {
		targetFPS = 60
	}
	maxOffset := 350 * time.Microsecond
	if targetFPS > 60 {
		maxOffset = 200 * time.Microsecond
	}
	return &framePacer{
		interval:     time.Second / time.Duration(targetFPS),
		maxOffset:    maxOffset,
		displayHz:    displayHz,
		targetFPS:    targetFPS,
		dxgi:         dxgi,
		vblankLocked: dxgi && displayHz > 0 && displayHz <= float64(targetFPS)+1.5,
	}
}

func (p *framePacer) SetPhaseOffset(offset time.Duration) {
	if p.vblankLocked {
		p.phaseOffset = 0
		return
	}
	if offset > p.maxOffset {
		offset = p.maxOffset
	} else if offset < -p.maxOffset {
		offset = -p.maxOffset
	}
	p.phaseOffset = offset
}

func (p *framePacer) VBlankLocked() bool {
	return p.vblankLocked
}

func (p *framePacer) WaitDuration(now time.Time) time.Duration {
	if p.vblankLocked || p.nextAt.IsZero() {
		return 0
	}
	if d := p.nextAt.Sub(now); d > 0 {
		return d
	}
	return 0
}

func (p *framePacer) OnFrameCaptured(now time.Time) {
	if p.vblankLocked {
		return
	}
	step := p.interval + p.phaseOffset
	if p.nextAt.IsZero() || now.Sub(p.nextAt) > p.interval/2 || p.nextAt.Sub(now) > step {
		p.nextAt = now.Add(step)
		return
	}
	p.nextAt = p.nextAt.Add(step)
}

func (p *framePacer) Reset() {
	p.phaseOffset = 0
	p.nextAt = time.Time{}
}

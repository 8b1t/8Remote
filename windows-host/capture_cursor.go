package main

import "time"

const (
	winCursorShowing    uint32 = 0x00000001
	winCursorSuppressed uint32 = 0x00000002

	cursorPollVisibleInterval = 16 * time.Millisecond
	cursorPollHiddenInterval  = 50 * time.Millisecond
	cursorPollIdleInterval    = 50 * time.Millisecond

	dxgiAccessLostTimeout = 8 * time.Second
)

// captureAccessLostExpired tracks how long DXGI desktop duplication has been
// continuously unavailable so transient Alt-Tab, UAC, or fullscreen transitions
// recover instead of terminating the session.
func captureAccessLostExpired(since *time.Time, now time.Time, limit time.Duration) bool {
	if since.IsZero() {
		*since = now
		return false
	}
	return now.Sub(*since) >= limit
}

// pipelineRecoveryBudget bounds seamless capture/encoder reinitializations
// within a sliding window so persistent hardware failures still fail closed.
type pipelineRecoveryBudget struct {
	window   time.Duration
	maxCount int
	times    []time.Time
}

func newPipelineRecoveryBudget(maxCount int, window time.Duration) *pipelineRecoveryBudget {
	return &pipelineRecoveryBudget{
		window:   window,
		maxCount: maxCount,
	}
}

func (b *pipelineRecoveryBudget) Allow(now time.Time) bool {
	if b == nil || b.maxCount <= 0 {
		return false
	}
	cutoff := now.Add(-b.window)
	keep := b.times[:0]
	for _, t := range b.times {
		if !t.Before(cutoff) && !t.After(now) {
			keep = append(keep, t)
		}
	}
	b.times = keep
	if len(b.times) >= b.maxCount {
		return false
	}
	b.times = append(b.times, now)
	return true
}

// cursorStateChanged reports whether a DXGI pointer update changes the
// composited cursor appearance. Hidden-cursor moves (common in FPS games)
// return false so they never trigger stale cursor-only frame re-encodes.
func cursorStateChanged(prevVis bool, prevX, prevY int32, vis bool, x, y int32) bool {
	if prevVis != vis {
		return true
	}
	return vis && (prevX != x || prevY != y)
}

// shouldPollCursor throttles expensive Win32 cursor state queries inside the
// DXGI capture loop while keeping first emission and visibility flips immediate.
func shouldPollCursor(mouseUpdated, visChanged, lastEmitVis, hasEmitted bool, sinceLastPoll time.Duration) bool {
	if !hasEmitted || visChanged {
		return true
	}
	if mouseUpdated {
		if lastEmitVis {
			return sinceLastPoll >= cursorPollVisibleInterval
		}
		return sinceLastPoll >= cursorPollHiddenInterval
	}
	return sinceLastPoll >= cursorPollIdleInterval
}

// shouldWaitFullDeadline reports whether AcquireNextFrame should wait for the
// full remaining frame budget instead of polling with timeout 0.
func shouldWaitFullDeadline(cursorDirty, localCursorMode, gpuZeroCopy bool) bool {
	return gpuZeroCopy || localCursorMode || !cursorDirty
}

// isCursorLockedByGame reports whether Windows cursor state indicates active
// gameplay pointer capture (hidden cursor, null cursor shape, or tiny ClipCursor box).
func isCursorLockedByGame(flags uint32, hCursor uintptr, clipW, clipH int32, hasClip bool) bool {
	hidden := (flags&winCursorShowing) == 0 && (flags&winCursorSuppressed) == 0
	nullCursor := hCursor == 0
	tinyClip := hasClip && clipW > 0 && clipH > 0 && clipW <= 32 && clipH <= 32
	return hidden || nullCursor || tinyClip
}

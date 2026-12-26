package main

import (
	"errors"
	"sync"
	"time"
)

// VideoFeedbackGate serializes 8RVF FeedbackAccepted with credited VideoPacket writes,
// enforces strictly monotonic timestamps across burst frames, and paces bursts against
// the bounded credit window.
//
// Lock order: sendMu -> mu. mu is never held while writing to the socket so incoming
// viewer decoded-ACKs can update credits immediately without waiting on TCP send calls.
type VideoFeedbackGate struct {
	sendMu         sync.Mutex
	mu             sync.Mutex
	feedbackActive bool
	lossTolerant   bool
	clearedUpTo    uint64
	credits        *CreditWindow
	lastSentTs     uint64
	ackedCount     uint64
	ackTimeout     time.Duration
	wakeCh         chan struct{}
}

func NewVideoFeedbackGate(maxWindow int) *VideoFeedbackGate {
	return &VideoFeedbackGate{
		credits:    NewCreditWindow(maxWindow),
		ackTimeout: 14 * time.Second,
		wakeCh:     make(chan struct{}),
	}
}

func (g *VideoFeedbackGate) broadcastWakeLocked() {
	close(g.wakeCh)
	g.wakeCh = make(chan struct{})
}

func (g *VideoFeedbackGate) WakeCh() <-chan struct{} {
	g.mu.Lock()
	ch := g.wakeCh
	g.mu.Unlock()
	return ch
}

// IsFullAndWakeCh atomically checks whether the credit window is full and returns the
// current broadcast wake channel so callers cannot miss a wakeup between check and select.
func (g *VideoFeedbackGate) IsFullAndWakeCh() (bool, <-chan struct{}) {
	g.mu.Lock()
	full := g.feedbackActive && g.credits.IsFull()
	ch := g.wakeCh
	g.mu.Unlock()
	return full, ch
}

// AcceptFeedback sends FeedbackAccepted and enables credit tracking strictly under sendMu
// so no credited VideoPacket can precede FeedbackAccepted on the wire.
func (g *VideoFeedbackGate) AcceptFeedback(send func() error) error {
	g.sendMu.Lock()
	defer g.sendMu.Unlock()

	g.mu.Lock()
	if g.feedbackActive {
		g.mu.Unlock()
		return nil
	}
	g.mu.Unlock()

	if err := send(); err != nil {
		return err
	}

	g.mu.Lock()
	g.feedbackActive = true
	g.mu.Unlock()
	return nil
}

// SetLossTolerant switches credit ACK matching between strict FIFO (TCP) and cumulative
// AcknowledgeUpTo (hybrid UDP P-frame delivery with keyframe recovery).
func (g *VideoFeedbackGate) SetLossTolerant(enabled bool) {
	g.mu.Lock()
	g.lossTolerant = enabled
	g.mu.Unlock()
}

// SetMaxWindow dynamically adjusts the bounded credit window size (clamped to [2, 8])
// and wakes any waiting sender so Transport v2 can decouple capture from single-frame delays.
func (g *VideoFeedbackGate) SetMaxWindow(maxWindow int) {
	if maxWindow < 2 {
		maxWindow = 2
	}
	if maxWindow > 8 {
		maxWindow = 8
	}
	g.mu.Lock()
	g.credits.maxCount = maxWindow
	g.broadcastWakeLocked()
	g.mu.Unlock()
}

// DisableLossTolerant transitions cleanly from loss-tolerant UDP back to strict TCP mode:
// acquires sendMu before mu so no in-flight UDP send races the transition, records clearedUpTo
// for any already-sent UDP/pre-reset frames, clears outstanding credits so the forced recovery
// IDR is never blocked, switches to strict FIFO for subsequent frames, and wakes any waiter.
func (g *VideoFeedbackGate) DisableLossTolerant() {
	g.sendMu.Lock()
	defer g.sendMu.Unlock()

	g.mu.Lock()
	if g.lastSentTs > g.clearedUpTo {
		g.clearedUpTo = g.lastSentTs
	}
	g.credits.outstanding = g.credits.outstanding[:0]
	g.lossTolerant = false
	g.broadcastWakeLocked()
	g.mu.Unlock()
}

// ResetForKeyframe clears outstanding credits in loss-tolerant UDP mode so a burst of
// dropped P-frames can never deadlock recovery IDR emission behind a full credit window.
// Records clearedUpTo so already-in-flight ACKs for pre-reset frames are ignored safely.
func (g *VideoFeedbackGate) ResetForKeyframe() {
	g.mu.Lock()
	if !g.lossTolerant {
		g.mu.Unlock()
		return
	}
	if g.lastSentTs > g.clearedUpTo {
		g.clearedUpTo = g.lastSentTs
	}
	g.credits.outstanding = g.credits.outstanding[:0]
	g.broadcastWakeLocked()
	g.mu.Unlock()
}

// Acknowledge records a viewer decoded-frame ACK. Invalid or out-of-order ACKs fail closed
// on strict TCP mode; loss-tolerant UDP mode safely ignores stale ACKs from frames cleared
// by ResetForKeyframe() or an earlier cumulative AcknowledgeUpTo while rejecting future ts.
func (g *VideoFeedbackGate) Acknowledge(ts uint64, now time.Time) error {
	_, _, err := g.AcknowledgeWithRTT(ts, now)
	return err
}

// AcknowledgeWithRTT matches Acknowledge and also returns the send-to-ACK elapsed duration
// (hasSample=true) when an active credit entry is acknowledged. Ignored stale pre-reset
// ACKs return hasSample=false with nil error.
func (g *VideoFeedbackGate) AcknowledgeWithRTT(ts uint64, now time.Time) (elapsed time.Duration, hasSample bool, err error) {
	g.mu.Lock()
	if !g.feedbackActive {
		g.mu.Unlock()
		return 0, false, nil
	}
	if g.lossTolerant {
		if ts > g.lastSentTs {
			err = errors.New("unexpected video acknowledgment")
		} else if ts <= g.clearedUpTo || len(g.credits.outstanding) == 0 || ts < g.credits.outstanding[0].timestamp {
			// Stale in-flight ACK from before a keyframe reset or already covered by a cumulative ACK.
			err = nil
		} else {
			var popped int
			popped, elapsed, err = g.credits.AcknowledgeUpTo(ts, now)
			if err == nil {
				g.ackedCount += uint64(popped)
				hasSample = true
			}
		}
	} else {
		if ts > g.lastSentTs {
			err = errors.New("unexpected video acknowledgment")
		} else if g.clearedUpTo > 0 && (ts <= g.clearedUpTo || len(g.credits.outstanding) == 0 || ts < g.credits.outstanding[0].timestamp) {
			// Stale or duplicate in-flight ACK from before/during a UDP->TCP recovery reset.
			err = nil
		} else {
			elapsed, err = g.credits.Acknowledge(ts, now)
			if err == nil {
				g.ackedCount++
				hasSample = true
			}
		}
	}
	if err == nil {
		g.broadcastWakeLocked()
	}
	g.mu.Unlock()
	return elapsed, hasSample, err
}

// AcknowledgeUDPWithRTT handles cumulative loss-tolerant ACKs arriving over UDP.
// Stale, reordered, future, or non-UDP ACKs are ignored cleanly without closing the session.
func (g *VideoFeedbackGate) AcknowledgeUDPWithRTT(ts uint64, now time.Time) (elapsed time.Duration, hasSample bool) {
	g.mu.Lock()
	if !g.feedbackActive || !g.lossTolerant || ts == 0 || ts > g.lastSentTs ||
		ts <= g.clearedUpTo || len(g.credits.outstanding) == 0 || ts < g.credits.outstanding[0].timestamp {
		g.mu.Unlock()
		return 0, false
	}
	popped, e, err := g.credits.AcknowledgeUpTo(ts, now)
	if err != nil {
		g.mu.Unlock()
		return 0, false
	}
	g.ackedCount += uint64(popped)
	g.broadcastWakeLocked()
	g.mu.Unlock()
	return e, true
}

func (g *VideoFeedbackGate) IsFull() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.feedbackActive && g.credits.IsFull()
}

// WaitForEmpty waits up to maxWait for outstanding credits to clear so large TCP
// IDRs can drain from the Wi-Fi AP queue before subsequent UDP P-frames enter it.
func (g *VideoFeedbackGate) WaitForEmpty(maxWait time.Duration, stopCh <-chan struct{}) bool {
	if maxWait <= 0 {
		return false
	}
	deadline := time.Now().Add(maxWait)
	for {
		g.mu.Lock()
		if !g.feedbackActive || g.credits.Count() == 0 {
			g.mu.Unlock()
			return true
		}
		wakeCh := g.wakeCh
		g.mu.Unlock()

		rem := time.Until(deadline)
		if rem <= 0 {
			return false
		}
		timer := time.NewTimer(rem)
		select {
		case <-stopCh:
			timer.Stop()
			return false
		case <-wakeCh:
			timer.Stop()
		case <-timer.C:
			return false
		}
	}
}

func (g *VideoFeedbackGate) OldestAge(now time.Time) (time.Duration, bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.feedbackActive {
		return 0, false
	}
	return g.credits.OldestAge(now)
}

func (g *VideoFeedbackGate) OldestExpired(now time.Time) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.feedbackActive {
		return false
	}
	oldest, ok := g.credits.OldestAge(now)
	return ok && oldest >= g.ackTimeout
}

func (g *VideoFeedbackGate) Stats() (feedbackActive bool, outstanding int, acked uint64) {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.feedbackActive, g.credits.Count(), g.ackedCount
}

// WaitAndSend waits for credit availability (up to ackTimeout), enforces strictly increasing
// timestamps across multi-packet encoder bursts, tracks credit under mu, and writes outside mu.
func (g *VideoFeedbackGate) WaitAndSend(pkt *VideoPacket, stopCh <-chan struct{}, send func([]byte) error) error {
	return g.WaitAndSendPacket(pkt, stopCh, func(raw []byte, _ bool) error {
		return send(raw)
	})
}

// WaitAndSendPacket is identical to WaitAndSend but passes pkt.IsKeyframe to send so hybrid
// transports can route keyframes over reliable TCP and P-frames over UDP + XOR FEC.
func (g *VideoFeedbackGate) WaitAndSendPacket(pkt *VideoPacket, stopCh <-chan struct{}, send func(raw []byte, isKeyframe bool) error) error {
	for {
		g.sendMu.Lock()
		g.mu.Lock()
		wait := g.feedbackActive && g.credits.IsFull()
		if wait {
			if oldest, ok := g.credits.OldestAge(time.Now()); ok && oldest >= g.ackTimeout {
				g.mu.Unlock()
				g.sendMu.Unlock()
				return errors.New("viewer stopped acknowledging video")
			}
			wakeCh := g.wakeCh
			poll := 20 * time.Millisecond
			if g.ackTimeout > 0 && g.ackTimeout < poll {
				poll = g.ackTimeout
			}
			g.mu.Unlock()
			g.sendMu.Unlock()

			timer := time.NewTimer(poll)
			select {
			case <-stopCh:
				timer.Stop()
				return nil
			case <-wakeCh:
				timer.Stop()
			case <-timer.C:
			}
			continue
		}

		if pkt.TimestampUs == 0 || pkt.TimestampUs <= g.lastSentTs {
			pkt.TimestampUs = g.lastSentTs + 1
		}
		g.lastSentTs = pkt.TimestampUs

		raw, err := pkt.Encode()
		if err != nil {
			g.mu.Unlock()
			g.sendMu.Unlock()
			return err
		}
		if g.feedbackActive {
			if err := g.credits.Sent(pkt.TimestampUs, time.Now()); err != nil {
				g.mu.Unlock()
				g.sendMu.Unlock()
				return err
			}
		}
		isKeyframe := pkt.IsKeyframe
		g.mu.Unlock()

		err = send(raw, isKeyframe)
		g.sendMu.Unlock()
		return err
	}
}

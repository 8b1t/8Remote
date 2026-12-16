package main

import (
	"errors"
	"sync"
	"time"
)

// VideoFeedbackGate serializes 8RVF FeedbackAccepted with credited VideoPacket writes,
// enforces strictly monotonic timestamps across burst frames, and paces bursts against
// the bounded 3-frame credit window.
type VideoFeedbackGate struct {
	mu             sync.Mutex
	feedbackActive bool
	credits        *CreditWindow
	lastSentTs     uint64
	ackedCount     uint64
	ackTimeout     time.Duration
	wakeCh         chan struct{}
}

func NewVideoFeedbackGate(maxWindow int) *VideoFeedbackGate {
	return &VideoFeedbackGate{
		credits:    NewCreditWindow(maxWindow),
		ackTimeout: 3 * time.Second,
		wakeCh:     make(chan struct{}, 1),
	}
}

// AcceptFeedback sends FeedbackAccepted and enables credit tracking strictly under mu
// (lock order: gate.mu -> ch.writeMu) so no credited VideoPacket can precede FeedbackAccepted.
func (g *VideoFeedbackGate) AcceptFeedback(send func() error) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.feedbackActive {
		return nil
	}
	if err := send(); err != nil {
		return err
	}
	g.feedbackActive = true
	return nil
}

// Acknowledge records a viewer decoded-frame ACK. Invalid or out-of-order ACKs fail closed.
func (g *VideoFeedbackGate) Acknowledge(ts uint64, now time.Time) error {
	g.mu.Lock()
	if !g.feedbackActive {
		g.mu.Unlock()
		return nil
	}
	_, err := g.credits.Acknowledge(ts, now)
	if err == nil {
		g.ackedCount++
	}
	g.mu.Unlock()
	if err == nil {
		select {
		case g.wakeCh <- struct{}{}:
		default:
		}
	}
	return err
}

func (g *VideoFeedbackGate) IsFull() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.feedbackActive && g.credits.IsFull()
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
// timestamps across multi-packet encoder bursts, tracks credit, and writes the frame.
func (g *VideoFeedbackGate) WaitAndSend(pkt *VideoPacket, stopCh <-chan struct{}, send func([]byte) error) error {
	for {
		g.mu.Lock()
		wait := g.feedbackActive && g.credits.IsFull()
		if wait {
			if oldest, ok := g.credits.OldestAge(time.Now()); ok && oldest >= g.ackTimeout {
				g.mu.Unlock()
				return errors.New("viewer stopped acknowledging video")
			}
			g.mu.Unlock()

			timer := time.NewTimer(250 * time.Millisecond)
			select {
			case <-stopCh:
				timer.Stop()
				return nil
			case <-g.wakeCh:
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
			return err
		}
		if g.feedbackActive {
			if err := g.credits.Sent(pkt.TimestampUs, time.Now()); err != nil {
				g.mu.Unlock()
				return err
			}
		}
		err = send(raw)
		g.mu.Unlock()
		return err
	}
}

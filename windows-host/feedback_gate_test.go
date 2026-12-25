package main

import (
	"testing"
	"time"
)

func TestVideoFeedbackGateDisableLossTolerantTransition(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatalf("AcceptFeedback: %v", err)
	}
	gate.SetLossTolerant(true)

	stopCh := make(chan struct{})
	for _, ts := range []uint64{10, 20, 30} {
		pkt := VideoPacket{TimestampUs: ts, Width: 64, Height: 64, IsKeyframe: ts == 10, AVCC: []byte{0, 0, 0, 1, 0x65}}
		if err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatalf("send ts=%d: %v", ts, err)
		}
	}
	if !gate.IsFull() {
		t.Fatalf("expected gate full after 3 un-ACKed frames")
	}

	gate.DisableLossTolerant()
	if gate.IsFull() {
		t.Fatalf("expected DisableLossTolerant to clear outstanding credits")
	}
	_, out, _ := gate.Stats()
	if out != 0 {
		t.Fatalf("expected 0 outstanding credits after DisableLossTolerant, got %d", out)
	}

	now := time.Now()
	// Stale in-flight ACKs from cleared UDP frames must be ignored safely in TCP mode.
	for _, staleTs := range []uint64{10, 20, 30} {
		if _, hasSample, err := gate.AcknowledgeWithRTT(staleTs, now); err != nil || hasSample {
			t.Fatalf("expected stale ACK ts=%d ignored with hasSample=false after DisableLossTolerant, got hasSample=%v err=%v", staleTs, hasSample, err)
		}
	}
	// Future timestamps must still be rejected.
	if err := gate.Acknowledge(999, now); err == nil {
		t.Fatalf("expected future ts ACK to fail")
	}

	// Subsequent TCP frames must enforce strict FIFO.
	for _, ts := range []uint64{40, 50} {
		pkt := VideoPacket{TimestampUs: ts, Width: 64, Height: 64, IsKeyframe: ts == 40, AVCC: []byte{0, 0, 0, 1, 0x65}}
		if err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatalf("send TCP ts=%d: %v", ts, err)
		}
	}
	if err := gate.Acknowledge(50, time.Now()); err == nil {
		t.Fatalf("expected out-of-order TCP ACK ts=50 before ts=40 to fail")
	}
	if elapsed, hasSample, err := gate.AcknowledgeWithRTT(40, time.Now().Add(20*time.Millisecond)); err != nil || !hasSample || elapsed <= 0 {
		t.Fatalf("expected in-order TCP ACK ts=40 with positive RTT, got elapsed=%v hasSample=%v err=%v", elapsed, hasSample, err)
	}
	if elapsed, hasSample, err := gate.AcknowledgeWithRTT(50, time.Now().Add(25*time.Millisecond)); err != nil || !hasSample || elapsed <= 0 {
		t.Fatalf("expected in-order TCP ACK ts=50 with positive RTT, got elapsed=%v hasSample=%v err=%v", elapsed, hasSample, err)
	}

	// Loss-tolerant cumulative ACK should report RTT sample and ignore covered earlier ts.
	gate.SetLossTolerant(true)
	for _, ts := range []uint64{60, 70} {
		pkt := VideoPacket{TimestampUs: ts, Width: 64, Height: 64, IsKeyframe: ts == 60, AVCC: []byte{0, 0, 0, 1, 0x65}}
		if err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatalf("send UDP ts=%d: %v", ts, err)
		}
	}
	if elapsed, hasSample, err := gate.AcknowledgeWithRTT(70, time.Now().Add(15*time.Millisecond)); err != nil || !hasSample || elapsed <= 0 {
		t.Fatalf("expected cumulative ACK ts=70 with positive RTT, got elapsed=%v hasSample=%v err=%v", elapsed, hasSample, err)
	}
	if _, hasSample, err := gate.AcknowledgeWithRTT(60, time.Now().Add(20*time.Millisecond)); err != nil || hasSample {
		t.Fatalf("expected covered stale ACK ts=60 ignored with hasSample=false, got hasSample=%v err=%v", hasSample, err)
	}
}

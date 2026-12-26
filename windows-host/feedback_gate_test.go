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

func TestVideoFeedbackGateBroadcastWakeNoStall(t *testing.T) {
	runCase := func(name string, lossTolerant bool, trigger func(*VideoFeedbackGate)) {
		t.Run(name, func(t *testing.T) {
			gate := NewVideoFeedbackGate(2)
			if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
				t.Fatalf("AcceptFeedback: %v", err)
			}
			gate.SetLossTolerant(lossTolerant)
			stopCh := make(chan struct{})
			defer close(stopCh)

			for _, ts := range []uint64{10, 20} {
				pkt := VideoPacket{TimestampUs: ts, Width: 64, Height: 64, IsKeyframe: ts == 10, AVCC: []byte{0, 0, 0, 1, 0x65}}
				if err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil }); err != nil {
					t.Fatalf("send ts=%d: %v", ts, err)
				}
			}
			full, capWake := gate.IsFullAndWakeCh()
			if !full {
				t.Fatalf("expected gate full after 2 un-ACKed frames")
			}

			capWoke := make(chan time.Duration, 1)
			go func() {
				start := time.Now()
				select {
				case <-capWake:
					capWoke <- time.Since(start)
				case <-time.After(150 * time.Millisecond):
					capWoke <- -1
				}
			}()

			sendStarted := make(chan struct{})
			sendWoke := make(chan time.Duration, 1)
			sendErr := make(chan error, 1)
			go func() {
				pkt := VideoPacket{TimestampUs: 30, Width: 64, Height: 64, IsKeyframe: true, AVCC: []byte{0, 0, 0, 1, 0x65}}
				close(sendStarted)
				start := time.Now()
				err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil })
				sendWoke <- time.Since(start)
				sendErr <- err
			}()

			<-sendStarted
			// Wait briefly so WaitAndSendPacket enters its select on wakeCh before triggering.
			time.Sleep(5 * time.Millisecond)
			triggerStart := time.Now()
			trigger(gate)

			capElapsed := <-capWoke
			if capElapsed < 0 || time.Since(triggerStart) >= 80*time.Millisecond {
				t.Fatalf("capture waiter failed to wake promptly: elapsed=%v", capElapsed)
			}
			sendElapsed := <-sendWoke
			if err := <-sendErr; err != nil {
				t.Fatalf("WaitAndSendPacket failed: %v", err)
			}
			if sendElapsed >= 80*time.Millisecond {
				t.Fatalf("sender waiter stalled instead of waking immediately: elapsed=%v", sendElapsed)
			}
		})
	}

	runCase("Acknowledge", false, func(g *VideoFeedbackGate) {
		if err := g.Acknowledge(10, time.Now()); err != nil {
			t.Errorf("Acknowledge(10): %v", err)
		}
	})
	runCase("ResetForKeyframe", true, func(g *VideoFeedbackGate) {
		g.ResetForKeyframe()
	})
}

func TestVideoFeedbackGateOldestAgeAndReset(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	if gate.ackTimeout != 14*time.Second {
		t.Fatalf("expected default ackTimeout 14s, got %v", gate.ackTimeout)
	}
	if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatalf("AcceptFeedback: %v", err)
	}
	gate.SetLossTolerant(true)
	stopCh := make(chan struct{})
	pkt := VideoPacket{TimestampUs: 100, Width: 64, Height: 64, IsKeyframe: true, AVCC: []byte{0, 0, 0, 1, 0x65}}
	if err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil }); err != nil {
		t.Fatalf("WaitAndSendPacket: %v", err)
	}
	time.Sleep(20 * time.Millisecond)
	age, ok := gate.OldestAge(time.Now())
	if !ok || age < 15*time.Millisecond {
		t.Fatalf("expected OldestAge >= 15ms with ok=true, got age=%v ok=%v", age, ok)
	}
	gate.ResetForKeyframe()
	if age, ok := gate.OldestAge(time.Now()); ok || age != 0 {
		t.Fatalf("expected OldestAge (0, false) after ResetForKeyframe, got age=%v ok=%v", age, ok)
	}
}

func TestVideoFeedbackGateUDPAckAndRedundantTCPAck(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatalf("AcceptFeedback: %v", err)
	}
	stopCh := make(chan struct{})
	pkt0 := VideoPacket{TimestampUs: 10, Width: 64, Height: 64, IsKeyframe: true, AVCC: []byte{0, 0, 0, 1, 0x65}}
	if err := gate.WaitAndSendPacket(&pkt0, stopCh, func([]byte, bool) error { return nil }); err != nil {
		t.Fatalf("WaitAndSendPacket(10): %v", err)
	}
	// Outside loss-tolerant mode, UDP ACK must be a safe no-op.
	if elapsed, ok := gate.AcknowledgeUDPWithRTT(10, time.Now()); ok || elapsed != 0 {
		t.Fatalf("expected UDP ACK ignored when lossTolerant=false, got elapsed=%v ok=%v", elapsed, ok)
	}
	gate.SetLossTolerant(true)
	for _, ts := range []uint64{20, 30} {
		pkt := VideoPacket{TimestampUs: ts, Width: 64, Height: 64, AVCC: []byte{0, 0, 0, 1, 0x41}}
		if err := gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatalf("WaitAndSendPacket(%d): %v", ts, err)
		}
	}
	if !gate.IsFull() {
		t.Fatalf("expected gate full with 3 un-ACKed frames")
	}
	wakeCh := gate.WakeCh()
	now := time.Now().Add(10 * time.Millisecond)
	if elapsed, ok := gate.AcknowledgeUDPWithRTT(20, now); !ok || elapsed <= 0 {
		t.Fatalf("expected cumulative UDP ACK(20) to succeed, got elapsed=%v ok=%v", elapsed, ok)
	}
	select {
	case <-wakeCh:
	default:
		t.Fatalf("expected AcknowledgeUDPWithRTT to broadcast wake")
	}
	if gate.IsFull() {
		t.Fatalf("expected gate not full after cumulative UDP ACK(20)")
	}
	// Redundant TCP ACK for covered ts must be ignored safely.
	if _, hasSample, err := gate.AcknowledgeWithRTT(20, now.Add(time.Millisecond)); err != nil || hasSample {
		t.Fatalf("expected redundant TCP ACK(20) ignored, got hasSample=%v err=%v", hasSample, err)
	}
	if _, hasSample, err := gate.AcknowledgeWithRTT(10, now.Add(time.Millisecond)); err != nil || hasSample {
		t.Fatalf("expected redundant TCP ACK(10) ignored, got hasSample=%v err=%v", hasSample, err)
	}
	// Future and zero ts over UDP must be safe no-ops.
	if _, ok := gate.AcknowledgeUDPWithRTT(999, now); ok {
		t.Fatalf("expected future UDP ACK ignored")
	}
	if _, ok := gate.AcknowledgeUDPWithRTT(0, now); ok {
		t.Fatalf("expected zero UDP ACK ignored")
	}
}

func TestVideoFeedbackGateDisableLossTolerantAtomicWithSend(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatalf("AcceptFeedback: %v", err)
	}
	gate.SetLossTolerant(true)
	stopCh := make(chan struct{})
	inSend := make(chan struct{})
	releaseSend := make(chan struct{})
	sendDone := make(chan error, 1)
	pkt := VideoPacket{TimestampUs: 100, Width: 64, Height: 64, IsKeyframe: false, AVCC: []byte{0, 0, 0, 1, 0x41}}
	go func() {
		sendDone <- gate.WaitAndSendPacket(&pkt, stopCh, func([]byte, bool) error {
			close(inSend)
			<-releaseSend
			return nil
		})
	}()
	<-inSend
	disabled := make(chan struct{})
	go func() {
		gate.DisableLossTolerant()
		close(disabled)
	}()
	select {
	case <-disabled:
		close(releaseSend)
		t.Fatal("DisableLossTolerant did not wait for in-flight sendMu")
	case <-time.After(15 * time.Millisecond):
	}
	close(releaseSend)
	if err := <-sendDone; err != nil {
		t.Fatalf("WaitAndSendPacket failed: %v", err)
	}
	<-disabled
	if _, out, _ := gate.Stats(); out != 0 {
		t.Fatalf("expected 0 outstanding credits after DisableLossTolerant, got %d", out)
	}
}

func TestVideoFeedbackGatePostUDPDuplicateTCPAckIgnored(t *testing.T) {
	// Pure TCP session (clearedUpTo == 0) must still fail closed on out-of-order ACK.
	tcpGate := NewVideoFeedbackGate(3)
	_ = tcpGate.AcceptFeedback(func() error { return nil })
	stopCh := make(chan struct{})
	for _, ts := range []uint64{10, 20} {
		p := VideoPacket{TimestampUs: ts, Width: 64, Height: 64, AVCC: []byte{0, 0, 0, 1, 0x41}}
		if err := tcpGate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatalf("tcp send %d: %v", ts, err)
		}
	}
	if _, _, err := tcpGate.AcknowledgeWithRTT(20, time.Now()); err == nil {
		t.Fatal("expected pure-TCP out-of-order ACK to fail closed")
	}

	// After UDP->TCP fallback (clearedUpTo > 0), duplicate/already-popped TCP ACKs are ignored.
	gate := NewVideoFeedbackGate(3)
	_ = gate.AcceptFeedback(func() error { return nil })
	gate.SetLossTolerant(true)
	p1 := VideoPacket{TimestampUs: 100, Width: 64, Height: 64, AVCC: []byte{0, 0, 0, 1, 0x41}}
	_ = gate.WaitAndSendPacket(&p1, stopCh, func([]byte, bool) error { return nil })
	gate.DisableLossTolerant()
	p2 := VideoPacket{TimestampUs: 200, Width: 64, Height: 64, IsKeyframe: true, AVCC: []byte{0, 0, 0, 1, 0x65}}
	_ = gate.WaitAndSendPacket(&p2, stopCh, func([]byte, bool) error { return nil })
	if _, hasSample, err := gate.AcknowledgeWithRTT(200, time.Now()); err != nil || !hasSample {
		t.Fatalf("expected post-fallback ACK(200) accepted, got hasSample=%v err=%v", hasSample, err)
	}
	// Duplicate ACK for 200 now that outstanding is empty must be ignored cleanly.
	if _, hasSample, err := gate.AcknowledgeWithRTT(200, time.Now()); err != nil || hasSample {
		t.Fatalf("expected duplicate post-UDP TCP ACK(200) ignored, got hasSample=%v err=%v", hasSample, err)
	}
}

func TestVideoFeedbackGateWaitForEmpty(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	_ = gate.AcceptFeedback(func() error { return nil })
	gate.SetLossTolerant(true)
	stopCh := make(chan struct{})

	// Immediate return when already empty.
	if !gate.WaitForEmpty(50*time.Millisecond, stopCh) {
		t.Fatal("expected immediate true when already empty")
	}

	// Send one frame and verify WaitForEmpty wakes promptly on UDP ACK.
	p1 := VideoPacket{TimestampUs: 100, Width: 64, Height: 64, IsKeyframe: true, AVCC: []byte{0, 0, 0, 1, 0x65}}
	_ = gate.WaitAndSendPacket(&p1, stopCh, func([]byte, bool) error { return nil })
	go func() {
		time.Sleep(10 * time.Millisecond)
		gate.AcknowledgeUDPWithRTT(100, time.Now())
	}()
	t0 := time.Now()
	if !gate.WaitForEmpty(500*time.Millisecond, stopCh) {
		t.Fatal("expected WaitForEmpty to return true when ACK cleared credits")
	}
	if elapsed := time.Since(t0); elapsed >= 150*time.Millisecond {
		t.Fatalf("WaitForEmpty did not wake promptly: %v", elapsed)
	}

	// Unacknowledged frame returns false promptly after maxWait.
	p2 := VideoPacket{TimestampUs: 200, Width: 64, Height: 64, IsKeyframe: true, AVCC: []byte{0, 0, 0, 1, 0x65}}
	_ = gate.WaitAndSendPacket(&p2, stopCh, func([]byte, bool) error { return nil })
	t1 := time.Now()
	if gate.WaitForEmpty(25*time.Millisecond, stopCh) {
		t.Fatal("expected WaitForEmpty to return false on timeout")
	}
	if elapsed := time.Since(t1); elapsed < 20*time.Millisecond {
		t.Fatalf("WaitForEmpty returned too early: %v", elapsed)
	}
}

func TestVideoFeedbackGateSetMaxWindow(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	_ = gate.AcceptFeedback(func() error { return nil })
	gate.SetLossTolerant(true)
	stopCh := make(chan struct{})
	for i := uint64(1); i <= 3; i++ {
		p := VideoPacket{TimestampUs: i * 100, Width: 64, Height: 64, AVCC: []byte{0, 0, 0, 1, 0x41}}
		if err := gate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	if !gate.IsFull() {
		t.Fatal("expected gate full at window=3")
	}
	gate.SetMaxWindow(6)
	if gate.IsFull() {
		t.Fatal("expected gate unlocked after SetMaxWindow(6)")
	}
	for i := uint64(4); i <= 6; i++ {
		p := VideoPacket{TimestampUs: i * 100, Width: 64, Height: 64, AVCC: []byte{0, 0, 0, 1, 0x41}}
		if err := gate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	if !gate.IsFull() {
		t.Fatal("expected gate full at window=6")
	}
	gate.SetMaxWindow(99)
	if got := gate.credits.maxCount; got != 8 {
		t.Fatalf("SetMaxWindow(99) clamped to %d, want 8", got)
	}
}

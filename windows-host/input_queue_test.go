package main

import (
	"reflect"
	"sync"
	"testing"
	"time"
)

func TestInputDispatcherNonBlockingDuringSlowApply(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	var count int
	var mu sync.Mutex
	d := NewInputDispatcher(func(InputMessage) {
		mu.Lock()
		count++
		first := count == 1
		mu.Unlock()
		if first {
			close(started)
			<-release
		}
	}, func() {}, nil)
	defer d.Close()

	k := uint16(0)
	if !d.Enqueue(InputMessage{V: 1, Seq: 1, Kind: "keyDown", KeyCode: &k}) {
		t.Fatal("enqueue #1 failed")
	}
	<-started

	t0 := time.Now()
	for i := uint64(2); i <= 10; i++ {
		if !d.Enqueue(InputMessage{V: 1, Seq: i, Kind: "keyUp", KeyCode: &k}) {
			t.Fatalf("enqueue #%d failed", i)
		}
	}
	if elapsed := time.Since(t0); elapsed >= 5*time.Millisecond {
		close(release)
		t.Fatalf("Enqueue blocked behind slow applyFn (%v)", elapsed)
	}
	close(release)
}

func TestInputDispatcherFIFOAndMoveCoalescing(t *testing.T) {
	var mu sync.Mutex
	var got []string
	var moveX []float64
	done := make(chan struct{})

	// Block worker briefly so subsequent moves coalesce strictly in queue.
	k := uint16(0)
	txt := "hi"
	x1, x2, x3, y := 0.1, 0.5, 0.9, 0.5
	hold := make(chan struct{})
	var firstOnce sync.Once
	d2 := NewInputDispatcher(func(msg InputMessage) {
		firstOnce.Do(func() { <-hold })
		mu.Lock()
		got = append(got, msg.Kind)
		if msg.Kind == "move" && msg.X != nil {
			moveX = append(moveX, *msg.X)
		}
		if len(got) == 4 {
			close(done)
		}
		mu.Unlock()
	}, func() {}, nil)
	defer d2.Close()

	d2.Enqueue(InputMessage{V: 1, Seq: 1, Kind: "keyDown", KeyCode: &k})
	d2.Enqueue(InputMessage{V: 1, Seq: 2, Kind: "move", X: &x1, Y: &y})
	d2.Enqueue(InputMessage{V: 1, Seq: 3, Kind: "move", X: &x2, Y: &y})
	d2.Enqueue(InputMessage{V: 1, Seq: 4, Kind: "move", X: &x3, Y: &y})
	d2.Enqueue(InputMessage{V: 1, Seq: 5, Kind: "keyUp", KeyCode: &k})
	d2.Enqueue(InputMessage{V: 1, Seq: 6, Kind: "text", Text: &txt})
	close(hold)

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for dispatched events")
	}

	mu.Lock()
	defer mu.Unlock()
	wantKinds := []string{"keyDown", "move", "keyUp", "text"}
	if !reflect.DeepEqual(got, wantKinds) {
		t.Fatalf("FIFO/coalesce mismatch: got %v want %v", got, wantKinds)
	}
	if len(moveX) != 1 || moveX[0] != 0.9 {
		t.Fatalf("expected coalesced move X=0.9, got %v", moveX)
	}
}

func TestInputDispatcherReleaseAllPreventsStaleKeyDown(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	var mu sync.Mutex
	var applied []uint64
	var releases int

	d := NewInputDispatcher(func(msg InputMessage) {
		mu.Lock()
		applied = append(applied, msg.Seq)
		first := len(applied) == 1
		mu.Unlock()
		if first {
			close(started)
			<-release
		}
	}, func() {
		mu.Lock()
		releases++
		mu.Unlock()
	}, nil)
	defer d.Close()

	k := uint16(0)
	d.Enqueue(InputMessage{V: 1, Seq: 1, Kind: "keyDown", KeyCode: &k})
	<-started
	d.Enqueue(InputMessage{V: 1, Seq: 2, Kind: "keyDown", KeyCode: &k})
	d.Enqueue(InputMessage{V: 1, Seq: 3, Kind: "keyDown", KeyCode: &k})

	relDone := make(chan struct{})
	go func() {
		d.ReleaseAll()
		close(relDone)
	}()
	time.Sleep(10 * time.Millisecond)
	close(release)
	<-relDone

	time.Sleep(20 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	if !reflect.DeepEqual(applied, []uint64{1}) {
		t.Fatalf("stale keyDown ran after ReleaseAll: applied=%v", applied)
	}
	if releases < 1 {
		t.Fatalf("expected ReleaseAll to call releaseFn, got %d", releases)
	}
}

func TestInputDispatcherRelativeMoveCoalescing(t *testing.T) {
	hold := make(chan struct{})
	done := make(chan struct{})
	var mu sync.Mutex
	var got []InputMessage
	var firstOnce sync.Once
	d := NewInputDispatcher(func(msg InputMessage) {
		firstOnce.Do(func() { <-hold })
		mu.Lock()
		got = append(got, msg)
		if len(got) == 4 {
			close(done)
		}
		mu.Unlock()
	}, func() {}, nil)
	defer d.Close()

	k := uint16(0)
	dx1, dy1 := 10.5, -5.0
	dx2, dy2 := 4.5, 2.0
	dx3, dy3 := 990.0, 0.0
	modA := uint64(0x00020000)
	modB := uint64(0x00040000)

	d.Enqueue(InputMessage{V: 1, Seq: 1, Kind: "keyDown", KeyCode: &k})
	d.Enqueue(InputMessage{V: 1, Seq: 2, Kind: "relativeMove", Dx: &dx1, Dy: &dy1, Modifiers: &modA})
	d.Enqueue(InputMessage{V: 1, Seq: 3, Kind: "relativeMove", Dx: &dx2, Dy: &dy2, Modifiers: &modA})
	// Overflow (>1000) stays separate.
	d.Enqueue(InputMessage{V: 1, Seq: 4, Kind: "relativeMove", Dx: &dx3, Dy: &dy3, Modifiers: &modA})
	// Different modifier stays separate.
	d.Enqueue(InputMessage{V: 1, Seq: 5, Kind: "relativeMove", Dx: &dx2, Dy: &dy2, Modifiers: &modB})
	close(hold)

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for relativeMove events")
	}

	mu.Lock()
	defer mu.Unlock()
	if got[1].Kind != "relativeMove" || *got[1].Dx != 15.0 || *got[1].Dy != -3.0 {
		t.Fatalf("expected merged relativeMove (15,-3), got %+v", got[1])
	}
	if got[2].Kind != "relativeMove" || *got[2].Dx != 990.0 {
		t.Fatalf("expected overflow delta separate, got %+v", got[2])
	}
	if got[3].Kind != "relativeMove" || got[3].Modifiers == nil || *got[3].Modifiers != modB {
		t.Fatalf("expected modifier-changed delta separate, got %+v", got[3])
	}
}

func TestInputDispatcherScrollCoalescingAndFullQueueDrop(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	var mu sync.Mutex
	var got []InputMessage
	var firstOnce sync.Once
	d := NewInputDispatcher(func(msg InputMessage) {
		firstOnce.Do(func() {
			close(started)
			<-release
		})
		mu.Lock()
		got = append(got, msg)
		mu.Unlock()
	}, func() {}, nil)
	defer d.Close()

	k := uint16(0)
	d.Enqueue(InputMessage{V: 1, Seq: 1, Kind: "keyDown", KeyCode: &k})
	<-started

	x1, y1, x2 := 0.5, 0.5, 0.7
	dx1, dy1 := 0.0, 10.0
	dx2, dy2 := 0.0, 15.0
	modA := uint64(0x00020000)
	modB := uint64(0x00040000)

	// Matching scroll merges.
	d.Enqueue(InputMessage{V: 1, Seq: 2, Kind: "scroll", X: &x1, Y: &y1, Dx: &dx1, Dy: &dy1, Modifiers: &modA})
	d.Enqueue(InputMessage{V: 1, Seq: 3, Kind: "scroll", X: &x1, Y: &y1, Dx: &dx2, Dy: &dy2, Modifiers: &modA})
	// Different coordinate stays separate.
	d.Enqueue(InputMessage{V: 1, Seq: 4, Kind: "scroll", X: &x2, Y: &y1, Dx: &dx1, Dy: &dy1, Modifiers: &modA})
	// Different modifier stays separate.
	d.Enqueue(InputMessage{V: 1, Seq: 5, Kind: "scroll", X: &x2, Y: &y1, Dx: &dx1, Dy: &dy1, Modifiers: &modB})

	// Fill queue to maxInputQueue (256) with discrete keyUp events.
	for i := 3; i < maxInputQueue; i++ {
		if !d.Enqueue(InputMessage{V: 1, Seq: uint64(10 + i), Kind: "keyUp", KeyCode: &k}) {
			t.Fatalf("unexpected enqueue failure at i=%d", i)
		}
	}
	// Loss-tolerant motion/scroll return true (dropped) instead of failing the session.
	if !d.Enqueue(InputMessage{V: 1, Seq: 900, Kind: "move", X: &x1, Y: &y1}) {
		t.Fatal("expected full-queue move to drop safely returning true")
	}
	if !d.Enqueue(InputMessage{V: 1, Seq: 901, Kind: "relativeMove", Dx: &dx1, Dy: &dy1}) {
		t.Fatal("expected full-queue relativeMove to drop safely returning true")
	}
	if !d.Enqueue(InputMessage{V: 1, Seq: 902, Kind: "scroll", Dx: &dx1, Dy: &dy1}) {
		t.Fatal("expected full-queue scroll to drop safely returning true")
	}
	// Discrete key still returns false on full queue.
	if d.Enqueue(InputMessage{V: 1, Seq: 903, Kind: "keyDown", KeyCode: &k}) {
		t.Fatal("expected full-queue keyDown to return false")
	}
	close(release)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(got)
		mu.Unlock()
		if n >= 4 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	if got[1].Kind != "scroll" || *got[1].Dy != 25.0 {
		t.Fatalf("expected merged scroll dy=25, got %+v", got[1])
	}
	if got[2].Kind != "scroll" || *got[2].X != 0.7 || *got[2].Dy != 10.0 {
		t.Fatalf("expected coord-changed scroll separate, got %+v", got[2])
	}
	if got[3].Kind != "scroll" || got[3].Modifiers == nil || *got[3].Modifiers != modB {
		t.Fatalf("expected modifier-changed scroll separate, got %+v", got[3])
	}
}

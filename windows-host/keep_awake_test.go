package main

import (
	"sync"
	"testing"
)

func TestKeepAwakeDisabledDoesNothing(t *testing.T) {
	called := false
	k, err := startKeepAwake(false, func(flags uint32) uint32 {
		called = true
		return esContinuous
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if called {
		t.Fatal("setState called when keep-awake is disabled")
	}
	if k.Active() {
		t.Fatal("disabled KeepAwake reported active")
	}
	k.Release()
	if k.Active() {
		t.Fatal("disabled KeepAwake reported active after Release")
	}
}

func TestKeepAwakeNilPlatformFailsClosed(t *testing.T) {
	k, err := startKeepAwake(true, nil)
	if err == nil {
		t.Fatal("expected error when setState is nil")
	}
	if k.Active() {
		t.Fatal("KeepAwake reported active when platform hook is nil")
	}
	k.Release()
}

func TestKeepAwakeFailureDoesNotClaimActive(t *testing.T) {
	var calls []uint32
	k, err := startKeepAwake(true, func(flags uint32) uint32 {
		calls = append(calls, flags)
		return 0
	})
	if err == nil {
		t.Fatal("expected error when SetThreadExecutionState returns 0")
	}
	if k.Active() {
		t.Fatal("KeepAwake reported active after failure")
	}
	k.Release()
	if len(calls) != 1 || calls[0] != esKeepAwakeFlags {
		t.Fatalf("unexpected setState calls: %#x (want only %#x)", calls, esKeepAwakeFlags)
	}
}

func TestKeepAwakeSetsAndClearsExactFlags(t *testing.T) {
	var mu sync.Mutex
	var calls []uint32
	k, err := startKeepAwake(true, func(flags uint32) uint32 {
		mu.Lock()
		calls = append(calls, flags)
		mu.Unlock()
		return esContinuous
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !k.Active() {
		t.Fatal("KeepAwake did not report active after success")
	}

	mu.Lock()
	afterStart := append([]uint32(nil), calls...)
	mu.Unlock()
	if len(afterStart) != 1 || afterStart[0] != esKeepAwakeFlags {
		t.Fatalf("after start calls = %#x, want [%#x]", afterStart, esKeepAwakeFlags)
	}

	k.Release()
	if k.Active() {
		t.Fatal("KeepAwake still active after Release")
	}

	mu.Lock()
	afterRelease := append([]uint32(nil), calls...)
	mu.Unlock()
	if len(afterRelease) != 2 || afterRelease[0] != esKeepAwakeFlags || afterRelease[1] != esContinuous {
		t.Fatalf("after release calls = %#x, want [%#x %#x]", afterRelease, esKeepAwakeFlags, esContinuous)
	}
}

func TestKeepAwakeConcurrentReleaseIsIdempotent(t *testing.T) {
	var mu sync.Mutex
	var clears int
	k, err := startKeepAwake(true, func(flags uint32) uint32 {
		if flags == esContinuous {
			mu.Lock()
			clears++
			mu.Unlock()
		}
		return esContinuous
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}

	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			k.Release()
		}()
	}
	wg.Wait()

	mu.Lock()
	gotClears := clears
	mu.Unlock()
	if gotClears != 1 {
		t.Fatalf("clear called %d times, want 1", gotClears)
	}
	if k.Active() {
		t.Fatal("KeepAwake still active after concurrent Release")
	}
}

func TestNewPlatformKeepAwakeDisabled(t *testing.T) {
	k, err := newPlatformKeepAwake(false)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if k.Active() {
		t.Fatal("disabled platform KeepAwake reported active")
	}
	k.Release()
}

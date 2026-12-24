package main

import (
	"errors"
	"runtime"
	"sync"
	"sync/atomic"
)

const (
	esSystemRequired  uint32 = 0x00000001
	esDisplayRequired uint32 = 0x00000002
	esContinuous      uint32 = 0x80000000
	esKeepAwakeFlags  uint32 = esContinuous | esSystemRequired | esDisplayRequired
)

// KeepAwake holds a Windows execution-state request on a single OS-locked thread
// so acquire and clear always happen on the same Win32 thread.
type KeepAwake struct {
	active  atomic.Bool
	stop    chan struct{}
	done    chan struct{}
	relOnce sync.Once
}

func startKeepAwake(enabled bool, setState func(flags uint32) uint32) (*KeepAwake, error) {
	if !enabled {
		return &KeepAwake{}, nil
	}
	if setState == nil {
		return &KeepAwake{}, errors.New("keep-awake is only supported on Windows")
	}

	k := &KeepAwake{
		stop: make(chan struct{}),
		done: make(chan struct{}),
	}
	ready := make(chan error, 1)

	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		defer close(k.done)

		if setState(esKeepAwakeFlags) == 0 {
			ready <- errors.New("SetThreadExecutionState failed")
			return
		}
		ready <- nil
		<-k.stop
		_ = setState(esContinuous)
	}()

	if err := <-ready; err != nil {
		<-k.done
		return &KeepAwake{}, err
	}
	k.active.Store(true)
	return k, nil
}

func (k *KeepAwake) Active() bool {
	return k != nil && k.active.Load()
}

func (k *KeepAwake) Release() {
	if k == nil || k.stop == nil {
		return
	}
	k.relOnce.Do(func() {
		close(k.stop)
		<-k.done
		k.active.Store(false)
	})
}

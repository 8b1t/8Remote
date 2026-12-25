package main

import "sync"

const maxInputQueue = 256

type queuedInput struct {
	gen uint64
	msg InputMessage
}

// InputDispatcher decouples incoming input execution (e.g. Win32 SendInput) from
// HostChannel's read loop so decoded-frame ACKs are never stalled behind OS input calls.
type InputDispatcher struct {
	qMu        sync.Mutex
	cond       *sync.Cond
	applyMu    sync.Mutex
	queue      []queuedInput
	gen        uint64
	closed     bool
	applyFn    func(InputMessage)
	releaseFn  func()
	allowCheck func() bool
	wg         sync.WaitGroup
}

func NewInputDispatcher(applyFn func(InputMessage), releaseFn func(), allowCheck func() bool) *InputDispatcher {
	d := &InputDispatcher{
		queue:      make([]queuedInput, 0, maxInputQueue),
		applyFn:    applyFn,
		releaseFn:  releaseFn,
		allowCheck: allowCheck,
	}
	d.cond = sync.NewCond(&d.qMu)
	d.wg.Add(1)
	go d.worker()
	return d
}

func (d *InputDispatcher) worker() {
	defer d.wg.Done()
	for {
		d.qMu.Lock()
		for !d.closed && len(d.queue) == 0 {
			d.cond.Wait()
		}
		if d.closed {
			d.qMu.Unlock()
			return
		}
		item := d.queue[0]
		copy(d.queue, d.queue[1:])
		d.queue = d.queue[:len(d.queue)-1]
		d.qMu.Unlock()

		d.applyMu.Lock()
		d.qMu.Lock()
		stale := d.closed || item.gen != d.gen
		d.qMu.Unlock()
		if !stale {
			if item.msg.Kind == "releaseAll" {
				if d.releaseFn != nil {
					d.releaseFn()
				}
			} else if d.allowCheck == nil || d.allowCheck() {
				if d.applyFn != nil {
					d.applyFn(item.msg)
				}
			}
		}
		d.applyMu.Unlock()
	}
}

// Enqueue appends an input message without blocking on applyFn. Returns false if closed or full.
func (d *InputDispatcher) Enqueue(msg InputMessage) bool {
	d.qMu.Lock()
	defer d.qMu.Unlock()
	if d.closed {
		return false
	}
	if msg.Kind == "releaseAll" {
		d.gen++
		d.queue = d.queue[:0]
		d.queue = append(d.queue, queuedInput{gen: d.gen, msg: msg})
		d.cond.Signal()
		return true
	}
	if msg.Kind == "move" && len(d.queue) > 0 && d.queue[len(d.queue)-1].msg.Kind == "move" {
		d.queue[len(d.queue)-1] = queuedInput{gen: d.gen, msg: msg}
		return true
	}
	if msg.Kind == "relativeMove" && len(d.queue) > 0 {
		last := &d.queue[len(d.queue)-1].msg
		if last.Kind == "relativeMove" && sameModifiers(last.Modifiers, msg.Modifiers) &&
			last.Dx != nil && last.Dy != nil && msg.Dx != nil && msg.Dy != nil {
			sx := *last.Dx + *msg.Dx
			sy := *last.Dy + *msg.Dy
			if sx >= -1000 && sx <= 1000 && sy >= -1000 && sy <= 1000 {
				merged := msg
				merged.Dx = &sx
				merged.Dy = &sy
				d.queue[len(d.queue)-1] = queuedInput{gen: d.gen, msg: merged}
				return true
			}
		}
	}
	if msg.Kind == "scroll" && len(d.queue) > 0 {
		last := &d.queue[len(d.queue)-1].msg
		if last.Kind == "scroll" && sameModifiers(last.Modifiers, msg.Modifiers) &&
			sameFloatPtr(last.X, msg.X) && sameFloatPtr(last.Y, msg.Y) &&
			last.Dx != nil && last.Dy != nil && msg.Dx != nil && msg.Dy != nil {
			sx := *last.Dx + *msg.Dx
			sy := *last.Dy + *msg.Dy
			if sx >= -1000 && sx <= 1000 && sy >= -1000 && sy <= 1000 {
				merged := msg
				merged.Dx = &sx
				merged.Dy = &sy
				d.queue[len(d.queue)-1] = queuedInput{gen: d.gen, msg: merged}
				return true
			}
		}
	}
	if len(d.queue) >= maxInputQueue {
		if msg.Kind == "move" || msg.Kind == "relativeMove" || msg.Kind == "scroll" {
			return true
		}
		return false
	}
	d.queue = append(d.queue, queuedInput{gen: d.gen, msg: msg})
	d.cond.Signal()
	return true
}

func sameFloatPtr(a, b *float64) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

func sameModifiers(a, b *uint64) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

// ReleaseAll discards all pending queued inputs, waits for any in-flight event, and releases held inputs.
func (d *InputDispatcher) ReleaseAll() {
	d.qMu.Lock()
	d.gen++
	d.queue = d.queue[:0]
	d.qMu.Unlock()

	d.applyMu.Lock()
	if d.releaseFn != nil {
		d.releaseFn()
	}
	d.applyMu.Unlock()
}

// Close stops the worker, discards pending inputs, and releases any held inputs. Safe to call repeatedly.
func (d *InputDispatcher) Close() {
	d.qMu.Lock()
	if !d.closed {
		d.closed = true
		d.gen++
		d.queue = d.queue[:0]
		d.cond.Broadcast()
	}
	d.qMu.Unlock()

	d.wg.Wait()

	d.applyMu.Lock()
	if d.releaseFn != nil {
		d.releaseFn()
	}
	d.applyMu.Unlock()
}

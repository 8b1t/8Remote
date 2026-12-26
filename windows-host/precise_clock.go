package main

import "time"

// preciseNow is the clock for waits and measurements below a few milliseconds.
//
// On Windows time.Now only moves with the system timer interrupt, up to 1 ms apart even
// after timeBeginPeriod(1). A 180 µs pause measured with it lasts until the next tick, and a
// frame deadline is missed by as much as a whole tick. Readings are monotonic and may only be
// compared with each other, never with time.Now.
var preciseNow = systemPreciseNow

// pacingSpinMargin is how long before a frame deadline the timer gives way to spinning.
const pacingSpinMargin = 1500 * time.Microsecond

// preciseTime expresses preciseNow as a time.Time for code that keeps deadlines, such as
// framePacer. It is not a calendar time.
func preciseTime() time.Time { return time.Unix(0, 0).Add(preciseNow()) }

// spinUntil busy-waits until the precise clock reaches deadline. poll runs every 32 turns and
// ends the wait early by returning true.
func spinUntil(deadline time.Duration, poll func() bool) {
	for turn := 0; preciseNow() < deadline; turn++ {
		if poll != nil && turn%32 == 0 && poll() {
			return
		}
	}
}

// qpcDuration converts performance counter ticks without overflowing after a long uptime.
func qpcDuration(ticks, frequency int64) time.Duration {
	seconds, rest := ticks/frequency, ticks%frequency
	return time.Duration(seconds)*time.Second + time.Duration(rest*int64(time.Second)/frequency)
}

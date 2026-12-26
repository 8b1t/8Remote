package main

import (
	"os"
	"regexp"
	"testing"
	"time"
)

// fakePreciseClock moves a fixed step on every reading, so a wait that really
// follows the precise clock ends after a known number of readings.
func fakePreciseClock(t *testing.T, step time.Duration) (reads *int, now *time.Duration) {
	t.Helper()
	reads, now = new(int), new(time.Duration)
	original := preciseNow
	preciseNow = func() time.Duration {
		*reads++
		*now += step
		return *now
	}
	t.Cleanup(func() { preciseNow = original })
	return reads, now
}

func TestMicroPacingWaitsOnPreciseClock(t *testing.T) {
	reads, now := fakePreciseClock(t, 10*time.Microsecond)
	busyWaitMicro(180 * time.Microsecond)
	if *reads == 0 {
		t.Fatal("the pause between datagram batches ignored the precise clock")
	}
	if *now < 180*time.Microsecond || *now > 220*time.Microsecond {
		t.Fatalf("a 180 µs pause ended at %v on the precise clock", *now)
	}
}

func TestSpinUntilEndsAtDeadlineOrWhenInterrupted(t *testing.T) {
	_, now := fakePreciseClock(t, 5*time.Microsecond)
	spinUntil(1500*time.Microsecond, func() bool { return false })
	if *now < 1500*time.Microsecond || *now > 1510*time.Microsecond {
		t.Fatalf("spin ended at %v, want 1.5 ms", *now)
	}

	polls := 0
	start := *now
	spinUntil(start+10*time.Millisecond, func() bool { polls++; return polls == 3 })
	if polls != 3 || *now-start > time.Millisecond {
		t.Fatalf("an interrupted spin went on: polls=%d after %v", polls, *now-start)
	}
}

func TestPreciseTimeKeepsPacerDeadlinesExact(t *testing.T) {
	_, now := fakePreciseClock(t, 0)
	pacer := newFramePacer(120, 240, true)
	*now = 40 * time.Millisecond
	pacer.OnFrameCaptured(preciseTime())
	*now += 2 * time.Millisecond
	if want := time.Second/120 - 2*time.Millisecond; pacer.WaitDuration(preciseTime()) != want {
		t.Fatalf("wait = %v, want %v", pacer.WaitDuration(preciseTime()), want)
	}
}

func TestPreciseClockMovesBetweenTimerTicks(t *testing.T) {
	first := preciseNow()
	for end := time.Now().Add(time.Second); time.Now().Before(end); {
		if next := preciseNow(); next > first {
			if next-first > 200*time.Microsecond {
				t.Fatalf("the precise clock jumped by %v", next-first)
			}
			return
		}
	}
	t.Fatal("the precise clock stands still")
}

func TestQPCDurationIsExactWithoutOverflow(t *testing.T) {
	const day = 24 * time.Hour
	for _, c := range []struct {
		ticks, frequency int64
		want             time.Duration
	}{
		{1, 10_000_000, 100 * time.Nanosecond},
		{10_000_000, 10_000_000, time.Second},
		{int64(90*day/time.Second)*10_000_000 + 1, 10_000_000, 90*day + 100*time.Nanosecond},
		{int64(90*day/time.Second) * 3_579_545, 3_579_545, 90 * day},
		{int64(90*day/time.Second)*3_000_000_000 + 1_500_000_000, 3_000_000_000, 90*day + 500*time.Millisecond},
	} {
		if got := qpcDuration(c.ticks, c.frequency); got != c.want {
			t.Fatalf("qpcDuration(%d, %d) = %v, want %v", c.ticks, c.frequency, got, c.want)
		}
	}
}

// The capture loop only builds for Windows, so its use of the clock is checked in the source.
func TestWindowsPacingAndSendTimingUsePreciseClock(t *testing.T) {
	source, err := os.ReadFile("platform_windows.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, coarse := range []string{
		`pacer\.(WaitDuration|OnFrameCaptured)\(time\.Now\(\)\)`,
		`recordTxSend\(time\.Since`,
		`deadline := time\.Now\(\)\.Add\(d\)`,
	} {
		if found := regexp.MustCompile(coarse).FindAll(source, -1); len(found) > 0 {
			t.Errorf("%d use(s) of the coarse clock: %s", len(found), found[0])
		}
	}
}

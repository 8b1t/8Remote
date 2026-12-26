//go:build windows

package main

import (
	"testing"
	"time"
)

func TestPerformanceCounterIsUsed(t *testing.T) {
	if performanceRate <= 0 || performanceZero <= 0 {
		t.Fatalf("performance counter unavailable: rate=%d zero=%d", performanceRate, performanceZero)
	}
	start, wall := preciseNow(), time.Now()
	time.Sleep(200 * time.Millisecond)
	precise, coarse := preciseNow()-start, time.Since(wall)
	if diff := precise - coarse; diff < -20*time.Millisecond || diff > 20*time.Millisecond {
		t.Fatalf("precise clock says %v, system clock says %v", precise, coarse)
	}
}

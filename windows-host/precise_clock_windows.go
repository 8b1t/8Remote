//go:build windows

package main

import (
	"syscall"
	"time"
	"unsafe"
)

var (
	procQueryPerformanceCounter   = modKernel32.NewProc("QueryPerformanceCounter")
	procQueryPerformanceFrequency = modKernel32.NewProc("QueryPerformanceFrequency")

	preciseStart    = time.Now()
	performanceRate = performanceValue(procQueryPerformanceFrequency)
	performanceZero = performanceValue(procQueryPerformanceCounter)
)

func performanceValue(proc *syscall.LazyProc) int64 {
	if proc.Find() != nil {
		return 0
	}
	var value int64
	_, _, _ = syscall.SyscallN(proc.Addr(), uintptr(unsafe.Pointer(&value)))
	return value
}

func systemPreciseNow() time.Duration {
	if performanceRate <= 0 || performanceZero <= 0 {
		// Never the case on Windows 10 or 11, but a clock that stands still would hang the waits.
		return time.Since(preciseStart)
	}
	return qpcDuration(performanceValue(procQueryPerformanceCounter)-performanceZero, performanceRate)
}

//go:build !windows

package main

import "time"

var preciseStart = time.Now()

func systemPreciseNow() time.Duration { return time.Since(preciseStart) }

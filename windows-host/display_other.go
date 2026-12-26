//go:build !windows

package main

func EnumWindowsDisplays() []DisplayInfo { return nil }
func RestoreAnyMatchedDisplay()          {}

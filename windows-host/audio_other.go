//go:build !windows

package main

import (
	"errors"
	"sync"
)

func StartWASAPILoopback(_ <-chan struct{}, _ func() bool, _ func(uint32, []byte)) (*sync.WaitGroup, error) {
	return nil, errors.New("WASAPI loopback audio is only available on Windows")
}

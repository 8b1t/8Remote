//go:build !windows

package main

import "sync"

type memoryIdentityBackend struct {
	mu    sync.Mutex
	data  []byte
	found bool
}

func newPlatformIdentityBackend() identityBackend {
	return &memoryIdentityBackend{}
}

func (b *memoryIdentityBackend) Read() ([]byte, bool, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.found {
		return nil, false, nil
	}
	return append([]byte(nil), b.data...), true, nil
}

func (b *memoryIdentityBackend) Write(data []byte) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.data = append([]byte(nil), data...)
	b.found = true
	return nil
}

func (b *memoryIdentityBackend) Delete() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.data = nil
	b.found = false
	return nil
}

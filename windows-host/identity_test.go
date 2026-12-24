package main

import (
	"bytes"
	"sync"
	"testing"
)

type testIdentityStore struct {
	mu    sync.Mutex
	data  []byte
	found bool
}

func (s *testIdentityStore) Read() ([]byte, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.found {
		return nil, false, nil
	}
	return append([]byte(nil), s.data...), true, nil
}

func (s *testIdentityStore) Write(data []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.data = append([]byte(nil), data...)
	s.found = true
	return nil
}

func (s *testIdentityStore) Delete() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.data = nil
	s.found = false
	return nil
}

func TestConnectionInvitePersistRoundTripAndValidation(t *testing.T) {
	key, err := randomBytes(32)
	if err != nil {
		t.Fatal(err)
	}
	id := "12345678-ABCD-4EF0-9123-456789ABCDEF"
	inv := ConnectionInvite{
		Host:         "100.64.10.20",
		Port:         48732,
		Key:          key,
		PersistentID: id,
	}
	raw, err := inv.URL()
	if err != nil {
		t.Fatalf("URL() failed: %v", err)
	}
	parsed, err := ParseConnectionInvite(raw)
	if err != nil {
		t.Fatalf("ParseConnectionInvite() failed: %v", err)
	}
	if parsed.PersistentID != id || !bytes.Equal(parsed.Key, key) || parsed.Relay {
		t.Fatalf("round-trip mismatch: %+v", parsed)
	}

	// Lowercase and malformed UUIDs must be rejected (Apple checks canonical uppercase).
	for _, bad := range []string{
		"12345678-abcd-4ef0-9123-456789abcdef",
		"not-a-uuid",
		"12345678ABCD4EF09123456789ABCDEF",
	} {
		badInv := inv
		badInv.PersistentID = bad
		if _, err := badInv.URL(); err == nil {
			t.Fatalf("expected URL() to reject persist=%q", bad)
		}
		badURL := "eightremote://connect?v=1&host=100.64.10.20&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&persist=" + bad
		if _, err := ParseConnectionInvite(badURL); err == nil {
			t.Fatalf("expected ParseConnectionInvite() to reject persist=%q", bad)
		}
	}

	// Relay invites must forbid persist.
	relayInv := ConnectionInvite{
		Host:         "192.168.1.50",
		Port:         48731,
		Key:          key,
		Relay:        true,
		Room:         "AAAAAAAAAAAAAAAAAAAAAA",
		Ticket:       "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA",
		PersistentID: id,
	}
	if _, err := relayInv.URL(); err == nil {
		t.Fatal("expected relay URL() to forbid persist")
	}
	relayURL := "eightremote://connect?v=1&host=192.168.1.50&port=48731&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&relay=1&room=AAAAAAAAAAAAAAAAAAAAAA&ticket=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA&persist=" + id
	if _, err := ParseConnectionInvite(relayURL); err == nil {
		t.Fatal("expected ParseConnectionInvite() to forbid persist on relay")
	}
}

func TestHostIdentityManagerLifecycleAndConcurrency(t *testing.T) {
	store := &testIdentityStore{}
	mgr := NewHostIdentityManager(store)

	first, err := mgr.LoadOrCreate()
	if err != nil {
		t.Fatalf("LoadOrCreate #1 failed: %v", err)
	}
	if !isCanonicalUUID(first.ID) || len(first.Key) != 32 {
		t.Fatalf("invalid generated identity: id=%q keyLen=%d", first.ID, len(first.Key))
	}

	second, err := mgr.LoadOrCreate()
	if err != nil {
		t.Fatalf("LoadOrCreate #2 failed: %v", err)
	}
	if second.ID != first.ID || !bytes.Equal(second.Key, first.Key) {
		t.Fatalf("expected stable identity across LoadOrCreate calls")
	}

	// Concurrent reads must return the same identity without races.
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			got, err := mgr.LoadOrCreate()
			if err != nil || got.ID != first.ID || !bytes.Equal(got.Key, first.Key) {
				t.Errorf("concurrent LoadOrCreate mismatch: err=%v id=%q", err, got.ID)
			}
		}()
	}
	wg.Wait()

	// Reset must rotate both UUID and key atomically.
	rotated, err := mgr.Reset()
	if err != nil {
		t.Fatalf("Reset failed: %v", err)
	}
	if !isCanonicalUUID(rotated.ID) || len(rotated.Key) != 32 {
		t.Fatalf("invalid rotated identity: id=%q keyLen=%d", rotated.ID, len(rotated.Key))
	}
	if rotated.ID == first.ID || bytes.Equal(rotated.Key, first.Key) {
		t.Fatal("Reset did not rotate both UUID and key")
	}
	after, err := mgr.LoadOrCreate()
	if err != nil || after.ID != rotated.ID || !bytes.Equal(after.Key, rotated.Key) {
		t.Fatalf("identity did not persist rotated value: err=%v", err)
	}

	// Corrupt stored blob must fail closed rather than silently overwriting.
	_ = store.Write([]byte("{corrupt"))
	if _, err := mgr.LoadOrCreate(); err == nil {
		t.Fatal("expected LoadOrCreate to fail closed on corrupt blob")
	}
}

package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
)

const maxPersistedIdentityBytes = 4096

type PersistentHostIdentity struct {
	ID  string
	Key []byte
}

type persistedIdentityWire struct {
	ID  string `json:"id"`
	Key string `json:"key"`
}

type identityBackend interface {
	Read() (data []byte, found bool, err error)
	Write(data []byte) error
	Delete() error
}

func generatePersistentIdentity() (PersistentHostIdentity, error) {
	idRaw, err := randomBytes(16)
	if err != nil {
		return PersistentHostIdentity{}, err
	}
	var uuidBytes [16]byte
	copy(uuidBytes[:], idRaw)
	key, err := randomBytes(32)
	if err != nil {
		return PersistentHostIdentity{}, err
	}
	return PersistentHostIdentity{
		ID:  formatUUIDv4(uuidBytes),
		Key: key,
	}, nil
}

func encodePersistentIdentity(id PersistentHostIdentity) ([]byte, error) {
	if !isCanonicalUUID(id.ID) || len(id.Key) != 32 {
		return nil, errors.New("invalid persistent host identity")
	}
	wire := persistedIdentityWire{
		ID:  id.ID,
		Key: base64.RawURLEncoding.EncodeToString(id.Key),
	}
	data, err := json.Marshal(wire)
	if err != nil {
		return nil, err
	}
	if len(data) > maxPersistedIdentityBytes {
		return nil, errors.New("persistent identity exceeds size limit")
	}
	return data, nil
}

func decodePersistentIdentity(data []byte) (PersistentHostIdentity, error) {
	if len(data) == 0 || len(data) > maxPersistedIdentityBytes {
		return PersistentHostIdentity{}, errors.New("saved host pairing is invalid; use Reset Pairing")
	}
	var wire persistedIdentityWire
	if err := json.Unmarshal(data, &wire); err != nil {
		return PersistentHostIdentity{}, errors.New("saved host pairing could not be read; use Reset Pairing")
	}
	key, err := base64.RawURLEncoding.DecodeString(wire.Key)
	if err != nil || len(key) != 32 || !isCanonicalUUID(wire.ID) {
		return PersistentHostIdentity{}, errors.New("saved host pairing is invalid; use Reset Pairing")
	}
	return PersistentHostIdentity{
		ID:  wire.ID,
		Key: key,
	}, nil
}

type HostIdentityManager struct {
	mu      sync.Mutex
	backend identityBackend
}

func NewHostIdentityManager(backend identityBackend) *HostIdentityManager {
	return &HostIdentityManager{backend: backend}
}

func (m *HostIdentityManager) LoadOrCreate() (PersistentHostIdentity, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.backend == nil {
		return PersistentHostIdentity{}, errors.New("no secure credential store available")
	}
	data, found, err := m.backend.Read()
	if err != nil {
		return PersistentHostIdentity{}, fmt.Errorf("could not read saved host pairing: %w", err)
	}
	if found {
		return decodePersistentIdentity(data)
	}
	id, err := generatePersistentIdentity()
	if err != nil {
		return PersistentHostIdentity{}, err
	}
	encoded, err := encodePersistentIdentity(id)
	if err != nil {
		return PersistentHostIdentity{}, err
	}
	if err := m.backend.Write(encoded); err != nil {
		return PersistentHostIdentity{}, fmt.Errorf("could not save host pairing: %w", err)
	}
	return id, nil
}

func (m *HostIdentityManager) Reset() (PersistentHostIdentity, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.backend == nil {
		return PersistentHostIdentity{}, errors.New("no secure credential store available")
	}
	id, err := generatePersistentIdentity()
	if err != nil {
		return PersistentHostIdentity{}, err
	}
	encoded, err := encodePersistentIdentity(id)
	if err != nil {
		return PersistentHostIdentity{}, err
	}
	if err := m.backend.Write(encoded); err != nil {
		return PersistentHostIdentity{}, fmt.Errorf("could not rotate host pairing: %w", err)
	}
	return id, nil
}

var (
	defaultIdentityOnce sync.Once
	defaultIdentityMgr  *HostIdentityManager
)

func defaultHostIdentityManager() *HostIdentityManager {
	defaultIdentityOnce.Do(func() {
		defaultIdentityMgr = NewHostIdentityManager(newPlatformIdentityBackend())
	})
	return defaultIdentityMgr
}

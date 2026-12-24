//go:build windows

package main

import (
	"errors"
	"fmt"
	"runtime"
	"syscall"
	"unsafe"
)

var (
	modAdvapi32     = syscall.NewLazyDLL("advapi32.dll")
	procCredReadW   = modAdvapi32.NewProc("CredReadW")
	procCredWriteW  = modAdvapi32.NewProc("CredWriteW")
	procCredDeleteW = modAdvapi32.NewProc("CredDeleteW")
	procCredFree    = modAdvapi32.NewProc("CredFree")
)

const (
	credTypeGeneric         = 1
	credPersistLocalMachine = 2
	credMaxBlobBytes        = 2560
	winErrNotFound          = 1168

	credTargetName = "8Remote:host-identity.v1"
	credUserName   = "8RemoteHost"
)

// 80-byte CREDENTIALW on Win64.
type winCredentialW struct {
	Flags              uint32
	Type               uint32
	TargetName         *uint16
	Comment            *uint16
	LastWritten        [2]uint32
	CredentialBlobSize uint32
	CredentialBlob     *byte
	Persist            uint32
	AttributeCount     uint32
	Attributes         unsafe.Pointer
	TargetAlias        *uint16
	UserName           *uint16
}

// Compile-time check for exact Win64 ABI struct size.
var (
	_ [80 - unsafe.Sizeof(winCredentialW{})]byte
	_ [unsafe.Sizeof(winCredentialW{}) - 80]byte
)

type winCredBackend struct{}

func newPlatformIdentityBackend() identityBackend {
	return winCredBackend{}
}

func (winCredBackend) Read() ([]byte, bool, error) {
	if err := procCredReadW.Find(); err != nil {
		return nil, false, fmt.Errorf("Windows Credential Manager unavailable: %w", err)
	}
	target, err := syscall.UTF16PtrFromString(credTargetName)
	if err != nil {
		return nil, false, err
	}
	var cred *winCredentialW
	r, _, callErr := procCredReadW.Call(
		uintptr(unsafe.Pointer(target)),
		credTypeGeneric,
		0,
		uintptr(unsafe.Pointer(&cred)),
	)
	runtime.KeepAlive(target)
	if r == 0 {
		if errno, ok := callErr.(syscall.Errno); ok && errno == winErrNotFound {
			return nil, false, nil
		}
		return nil, false, fmt.Errorf("CredReadW failed: %w", callErr)
	}
	if cred == nil {
		return nil, false, errors.New("CredReadW returned nil credential")
	}
	defer procCredFree.Call(uintptr(unsafe.Pointer(cred)))

	if cred.CredentialBlobSize == 0 || cred.CredentialBlobSize > maxPersistedIdentityBytes || cred.CredentialBlob == nil {
		return nil, true, errors.New("saved Windows credential is empty or oversized")
	}
	out := make([]byte, int(cred.CredentialBlobSize))
	copy(out, unsafe.Slice(cred.CredentialBlob, int(cred.CredentialBlobSize)))
	return out, true, nil
}

func (winCredBackend) Write(data []byte) error {
	if err := procCredWriteW.Find(); err != nil {
		return fmt.Errorf("Windows Credential Manager unavailable: %w", err)
	}
	if len(data) == 0 || len(data) > credMaxBlobBytes {
		return errors.New("credential payload size out of bounds")
	}
	target, err := syscall.UTF16PtrFromString(credTargetName)
	if err != nil {
		return err
	}
	user, err := syscall.UTF16PtrFromString(credUserName)
	if err != nil {
		return err
	}
	cred := winCredentialW{
		Type:               credTypeGeneric,
		TargetName:         target,
		CredentialBlobSize: uint32(len(data)),
		CredentialBlob:     &data[0],
		Persist:            credPersistLocalMachine,
		UserName:           user,
	}
	r, _, callErr := procCredWriteW.Call(uintptr(unsafe.Pointer(&cred)), 0)
	runtime.KeepAlive(data)
	runtime.KeepAlive(target)
	runtime.KeepAlive(user)
	runtime.KeepAlive(&cred)
	if r == 0 {
		return fmt.Errorf("CredWriteW failed: %w", callErr)
	}
	return nil
}

func (winCredBackend) Delete() error {
	if err := procCredDeleteW.Find(); err != nil {
		return fmt.Errorf("Windows Credential Manager unavailable: %w", err)
	}
	target, err := syscall.UTF16PtrFromString(credTargetName)
	if err != nil {
		return err
	}
	r, _, callErr := procCredDeleteW.Call(uintptr(unsafe.Pointer(target)), credTypeGeneric, 0)
	runtime.KeepAlive(target)
	if r == 0 {
		if errno, ok := callErr.(syscall.Errno); ok && errno == winErrNotFound {
			return nil
		}
		return fmt.Errorf("CredDeleteW failed: %w", callErr)
	}
	return nil
}

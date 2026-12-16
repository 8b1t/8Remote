package main

import (
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"math"
)

const (
	viewerProofLabel    = "8Remote/v1/viewer\n"
	hostProofLabel      = "8Remote/v1/host\n"
	viewerDirectionInfo = "8Remote/v1/viewer-to-host"
	hostDirectionInfo   = "8Remote/v1/host-to-viewer"
)

type HandshakeMessage struct {
	V     int    `json:"v"`
	Role  string `json:"role"`
	Nonce []byte `json:"nonce"`
	Proof []byte `json:"proof"`
}

func randomBytes(n int) ([]byte, error) {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		return nil, err
	}
	return buf, nil
}

func hmacSHA256(key, data []byte) []byte {
	mac := hmac.New(sha256.New, key)
	_, _ = mac.Write(data)
	return mac.Sum(nil)
}

func VerifyViewerHello(hello HandshakeMessage, secret []byte) bool {
	if hello.V != 1 || hello.Role != "viewer" || len(hello.Nonce) != 32 || len(hello.Proof) != 32 || len(secret) != 32 {
		return false
	}
	input := make([]byte, 0, len(viewerProofLabel)+32)
	input = append(input, viewerProofLabel...)
	input = append(input, hello.Nonce...)
	expected := hmacSHA256(secret, input)
	return subtle.ConstantTimeCompare(hello.Proof, expected) == 1
}

func MakeViewerHello(secret, viewerNonce []byte) (HandshakeMessage, error) {
	if len(secret) != 32 || len(viewerNonce) != 32 {
		return HandshakeMessage{}, errors.New("invalid key material")
	}
	input := make([]byte, 0, len(viewerProofLabel)+32)
	input = append(input, viewerProofLabel...)
	input = append(input, viewerNonce...)
	return HandshakeMessage{
		V:     1,
		Role:  "viewer",
		Nonce: append([]byte(nil), viewerNonce...),
		Proof: hmacSHA256(secret, input),
	}, nil
}

func MakeHostResponse(secret, viewerNonce, hostNonce []byte) (HandshakeMessage, error) {
	if len(secret) != 32 || len(viewerNonce) != 32 || len(hostNonce) != 32 {
		return HandshakeMessage{}, errors.New("invalid key material")
	}
	input := make([]byte, 0, len(hostProofLabel)+64)
	input = append(input, hostProofLabel...)
	input = append(input, viewerNonce...)
	input = append(input, hostNonce...)
	return HandshakeMessage{
		V:     1,
		Role:  "host",
		Nonce: append([]byte(nil), hostNonce...),
		Proof: hmacSHA256(secret, input),
	}, nil
}

func VerifyHostResponse(resp HandshakeMessage, secret, viewerNonce []byte) bool {
	if resp.V != 1 || resp.Role != "host" || len(resp.Nonce) != 32 || len(resp.Proof) != 32 || len(secret) != 32 || len(viewerNonce) != 32 {
		return false
	}
	input := make([]byte, 0, len(hostProofLabel)+64)
	input = append(input, hostProofLabel...)
	input = append(input, viewerNonce...)
	input = append(input, resp.Nonce...)
	expected := hmacSHA256(secret, input)
	return subtle.ConstantTimeCompare(resp.Proof, expected) == 1
}

func DeriveDirectionKey(secret, viewerNonce, hostNonce []byte, direction string) ([]byte, error) {
	if len(secret) != 32 || len(viewerNonce) != 32 || len(hostNonce) != 32 {
		return nil, errors.New("invalid key material")
	}
	salt := make([]byte, 0, 64)
	salt = append(salt, viewerNonce...)
	salt = append(salt, hostNonce...)
	return hkdf.Key(sha256.New, secret, salt, direction, 32)
}

type CipherDirection struct {
	aead     *chacha20Poly1305
	context  []byte
	sequence uint64
}

func NewCipherDirection(key []byte, label string) (*CipherDirection, error) {
	aead, err := newChaCha20Poly1305(key)
	if err != nil {
		return nil, err
	}
	return &CipherDirection{
		aead:    aead,
		context: []byte(label),
	}, nil
}

func (d *CipherDirection) nextNonce() ([aeadNonceSize]byte, error) {
	var nonce [aeadNonceSize]byte
	if d.sequence == math.MaxUint64 {
		return nonce, errors.New("session sequence exhausted")
	}
	binary.BigEndian.PutUint64(nonce[4:], d.sequence)
	return nonce, nil
}

// Seal returns CryptoKit's combined sealed box format: nonce(12) || ciphertext || tag(16).
func (d *CipherDirection) Seal(plaintext []byte) ([]byte, error) {
	nonce, err := d.nextNonce()
	if err != nil {
		return nil, err
	}
	out := make([]byte, aeadNonceSize, aeadNonceSize+len(plaintext)+aeadTagSize)
	copy(out, nonce[:])
	out = d.aead.seal(out, nonce[:], plaintext, d.context)
	d.sequence++
	return out, nil
}

// Open verifies the exact expected 12-byte nonce prefix and decrypts CryptoKit's combined box.
func (d *CipherDirection) Open(combined []byte) ([]byte, error) {
	if len(combined) < aeadNonceSize+aeadTagSize {
		return nil, errors.New("encrypted frame is truncated")
	}
	nonce, err := d.nextNonce()
	if err != nil {
		return nil, err
	}
	if subtle.ConstantTimeCompare(combined[:aeadNonceSize], nonce[:]) != 1 {
		return nil, errors.New("out-of-order or replayed frame")
	}
	plaintext, err := d.aead.open(nil, nonce[:], combined[aeadNonceSize:], d.context)
	if err != nil {
		return nil, errors.New("encrypted frame authentication failed")
	}
	d.sequence++
	return plaintext, nil
}

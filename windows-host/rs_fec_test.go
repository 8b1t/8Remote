package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"math/rand"
	"testing"
)

func TestGF256AxiomsAndMulTable(t *testing.T) {
	for a := 0; a < 256; a++ {
		if a != 0 {
			inv := rsGFInv(byte(a))
			if got := rsGFMul(byte(a), inv); got != 1 {
				t.Fatalf("rsGFMul(%d, inv=%d) = %d, want 1", a, inv, got)
			}
		}
		for b := 0; b < 256; b++ {
			want := rsGFMul(byte(a), byte(b))
			if rsGFMulTable[a][b] != want {
				t.Fatalf("rsGFMulTable[%d][%d] = %d, want %d", a, b, rsGFMulTable[a][b], want)
			}
			if b != 0 && a != 0 {
				// Distributivity sanity check with c = a ^ b.
				c := byte(a ^ b)
				lhs := rsGFMul(byte(a), byte(b)^c)
				rhs := rsGFMul(byte(a), byte(b)) ^ rsGFMul(byte(a), c)
				if lhs != rhs {
					t.Fatalf("distributivity failed for %d, %d, %d", a, b, c)
				}
			}
		}
	}
}

func makeRSDataShards(payload []byte, shardLen int) [][]byte {
	k := (len(payload) + shardLen - 1) / shardLen
	out := make([][]byte, k)
	for i := 0; i < k; i++ {
		start := i * shardLen
		end := start + shardLen
		if end > len(payload) {
			end = len(payload)
		}
		s := make([]byte, end-start)
		copy(s, payload[start:end])
		out[i] = s
	}
	return out
}

func TestRSFECCrossLanguageVectorAndLogDigest(t *testing.T) {
	const shardLen = 1138
	payload := make([]byte, 5000)
	for i := range payload {
		payload[i] = byte((i*37 + 13) & 0xff)
	}
	data := makeRSDataShards(payload, shardLen)
	if len(data) != 5 {
		t.Fatalf("expected K=5, got %d", len(data))
	}
	parities, err := RSEncodeParity(data, 3, shardLen)
	if err != nil {
		t.Fatal(err)
	}
	h := sha256.New()
	for _, p := range parities {
		h.Write(p)
	}
	digest := hex.EncodeToString(h.Sum(nil))
	const wantDigest = "6905418bccd74b749bf2cab1bd6799cb43e584a0baabf68c526a1cfed756cd6a"
	if digest != wantDigest {
		t.Fatalf("RS_VECTOR_SHA256 = %s, want %s", digest, wantDigest)
	}

	// Recover dropping data shards 0, 2, and short trailing shard 4.
	shards := make([][]byte, len(data)+len(parities))
	copy(shards, data)
	copy(shards[len(data):], parities)
	shards[0] = nil
	shards[2] = nil
	shards[4] = nil

	got, err := RSDecode(shards, len(data), len(parities), shardLen, len(payload))
	if err != nil {
		t.Fatalf("RSDecode failed: %v", err)
	}
	if !bytes.Equal(got, payload) {
		t.Fatal("RS decoded payload mismatch")
	}
}

func TestRSFECBurstsKeyframesAndUnrecoverable(t *testing.T) {
	const shardLen = 1138

	// 28 data + 5 parity: drop 5 consecutive shards.
	p28 := make([]byte, 28*shardLen-211)
	for i := range p28 {
		p28[i] = byte((i*73 + 19) & 0xff)
	}
	d28 := makeRSDataShards(p28, shardLen)
	m28 := udpV2ParityCount(len(d28), false, false)
	if m28 != 5 {
		t.Fatalf("expected normal P-frame parity 5 for K=28, got %d", m28)
	}
	par28, err := RSEncodeParity(d28, m28, shardLen)
	if err != nil {
		t.Fatal(err)
	}
	shards28 := append(append([][]byte(nil), d28...), par28...)
	for i := 10; i < 15; i++ {
		shards28[i] = nil
	}
	got28, err := RSDecode(shards28, len(d28), m28, shardLen, len(p28))
	if err != nil || !bytes.Equal(got28, p28) {
		t.Fatalf("burst 5/28 recovery failed: err=%v", err)
	}

	// Unrecoverable when E > M (drop 6 data shards with 5 parity).
	shardsFail := append(append([][]byte(nil), d28...), par28...)
	for i := 0; i < 6; i++ {
		shardsFail[i] = nil
	}
	if _, err := RSDecode(shardsFail, len(d28), m28, shardLen, len(p28)); err == nil {
		t.Fatal("expected unrecoverable error when missing > parity")
	}

	// Keyframe K=60, M=17: drop 17 random data/parity shards across trials.
	p60 := make([]byte, 60*shardLen-555)
	for i := range p60 {
		p60[i] = byte((i*97 + 31) & 0xff)
	}
	d60 := makeRSDataShards(p60, shardLen)
	m60 := udpV2ParityCount(len(d60), true, false)
	if m60 != 17 {
		t.Fatalf("expected keyframe parity 17 for K=60, got %d", m60)
	}
	par60, err := RSEncodeParity(d60, m60, shardLen)
	if err != nil {
		t.Fatal(err)
	}
	rng := rand.New(rand.NewSource(42))
	for trial := 0; trial < 10; trial++ {
		shards := make([][]byte, 60+m60)
		for i := 0; i < 60; i++ {
			shards[i] = append([]byte(nil), d60[i]...)
		}
		for i := 0; i < m60; i++ {
			shards[60+i] = append([]byte(nil), par60[i]...)
		}
		perm := rng.Perm(60 + m60)
		for _, dropIdx := range perm[:m60] {
			shards[dropIdx] = nil
		}
		got, err := RSDecode(shards, 60, m60, shardLen, len(p60))
		if err != nil || !bytes.Equal(got, p60) {
			t.Fatalf("trial %d: keyframe 17/60 recovery failed: err=%v", trial, err)
		}
	}

	// Elevated loss parity check.
	if got := udpV2ParityCount(28, false, true); got != 7 {
		t.Fatalf("expected elevated parity 7 for K=28, got %d", got)
	}
	if got := udpV2ParityCount(1, false, false); got != 0 {
		t.Fatalf("expected parity 0 for K=1 normal P-frame, got %d", got)
	}
	if got := udpV2ParityCount(1, true, false); got != 1 {
		t.Fatalf("expected parity 1 for K=1 keyframe, got %d", got)
	}
	if got := udpV2ParityCount(RSMaxDataShards+1, true, true); got != 0 {
		t.Fatalf("expected parity 0 for oversized K, got %d", got)
	}
}

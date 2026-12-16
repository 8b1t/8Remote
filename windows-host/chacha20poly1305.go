package main

import (
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"math/bits"
)

const (
	aeadKeySize   = 32
	aeadNonceSize = 12
	aeadTagSize   = 16
)

var errOpenFailed = errors.New("chacha20poly1305: message authentication failed")

func chachaQuarterRound(s *[16]uint32, a, b, c, d int) {
	s[a] += s[b]
	s[d] = bits.RotateLeft32(s[d]^s[a], 16)
	s[c] += s[d]
	s[b] = bits.RotateLeft32(s[b]^s[c], 12)
	s[a] += s[b]
	s[d] = bits.RotateLeft32(s[d]^s[a], 8)
	s[c] += s[d]
	s[b] = bits.RotateLeft32(s[b]^s[c], 7)
}

func chachaBlock(key []byte, counter uint32, nonce []byte, out *[64]byte) {
	var init [16]uint32
	init[0] = 0x61707865
	init[1] = 0x3320646e
	init[2] = 0x79622d32
	init[3] = 0x6b206574
	for i := 0; i < 8; i++ {
		init[4+i] = binary.LittleEndian.Uint32(key[4*i:])
	}
	init[12] = counter
	init[13] = binary.LittleEndian.Uint32(nonce[0:])
	init[14] = binary.LittleEndian.Uint32(nonce[4:])
	init[15] = binary.LittleEndian.Uint32(nonce[8:])

	x := init
	for i := 0; i < 10; i++ {
		chachaQuarterRound(&x, 0, 4, 8, 12)
		chachaQuarterRound(&x, 1, 5, 9, 13)
		chachaQuarterRound(&x, 2, 6, 10, 14)
		chachaQuarterRound(&x, 3, 7, 11, 15)
		chachaQuarterRound(&x, 0, 5, 10, 15)
		chachaQuarterRound(&x, 1, 6, 11, 12)
		chachaQuarterRound(&x, 2, 7, 8, 13)
		chachaQuarterRound(&x, 3, 4, 9, 14)
	}
	for i := 0; i < 16; i++ {
		binary.LittleEndian.PutUint32(out[4*i:], x[i]+init[i])
	}
}

func chacha20XORKeyStream(dst, src, key, nonce []byte, counter uint32) {
	var block [64]byte
	for len(src) > 0 {
		chachaBlock(key, counter, nonce, &block)
		counter++
		n := len(src)
		if n > 64 {
			n = 64
		}
		for i := 0; i < n; i++ {
			dst[i] = src[i] ^ block[i]
		}
		dst = dst[n:]
		src = src[n:]
	}
}

// poly1305Sum computes a 16-byte RFC 8439 Poly1305 MAC over aad || pad16 || ct || pad16 || len64(aad) || len64(ct).
func poly1305AEADTag(otk []byte, aad, ct []byte) [aeadTagSize]byte {
	var t0, t1, t2 uint32
	var r0, r1, r2, r3, r4 uint64
	var s1, s2, s3, s4 uint64
	var h0, h1, h2, h3, h4 uint64

	t0 = binary.LittleEndian.Uint32(otk[0:4])
	t1 = binary.LittleEndian.Uint32(otk[4:8])
	t2 = binary.LittleEndian.Uint32(otk[8:12])
	t3 := binary.LittleEndian.Uint32(otk[12:16])

	// Clamp r per RFC 8439 section 2.5 and split into 26-bit limbs.
	u0 := t0 & 0x0fff_ffff
	u1 := ((t0 >> 28) | (t1 << 4)) & 0x0fff_fffc // note RFC clamp on bytes: r[3]&15, r[4]&252, etc.
	_ = u0
	_ = u1
	var rBytes [16]byte
	copy(rBytes[:], otk[:16])
	rBytes[3] &= 15
	rBytes[7] &= 15
	rBytes[11] &= 15
	rBytes[15] &= 15
	rBytes[4] &= 252
	rBytes[8] &= 252
	rBytes[12] &= 252

	a0 := binary.LittleEndian.Uint32(rBytes[0:4])
	a1 := binary.LittleEndian.Uint32(rBytes[4:8])
	a2 := binary.LittleEndian.Uint32(rBytes[8:12])
	a3 := binary.LittleEndian.Uint32(rBytes[12:16])

	r0 = uint64(a0 & 0x03ff_ffff)
	r1 = uint64(((a0 >> 26) | (a1 << 6)) & 0x03ff_ffff)
	r2 = uint64(((a1 >> 20) | (a2 << 12)) & 0x03ff_ffff)
	r3 = uint64(((a2 >> 14) | (a3 << 18)) & 0x03ff_ffff)
	r4 = uint64((a3 >> 8) & 0x03ff_ffff)

	s1 = r1 * 5
	s2 = r2 * 5
	s3 = r3 * 5
	s4 = r4 * 5
	_ = t2
	_ = t3

	processBlock := func(blk [16]byte, hibit uint64) {
		b0 := binary.LittleEndian.Uint32(blk[0:4])
		b1 := binary.LittleEndian.Uint32(blk[4:8])
		b2 := binary.LittleEndian.Uint32(blk[8:12])
		b3 := binary.LittleEndian.Uint32(blk[12:16])

		h0 += uint64(b0 & 0x03ff_ffff)
		h1 += uint64(((b0 >> 26) | (b1 << 6)) & 0x03ff_ffff)
		h2 += uint64(((b1 >> 20) | (b2 << 12)) & 0x03ff_ffff)
		h3 += uint64(((b2 >> 14) | (b3 << 18)) & 0x03ff_ffff)
		h4 += uint64(b3>>8) | (hibit << 24)

		d0 := h0*r0 + h1*s4 + h2*s3 + h3*s2 + h4*s1
		d1 := h0*r1 + h1*r0 + h2*s4 + h3*s3 + h4*s2
		d2 := h0*r2 + h1*r1 + h2*r0 + h3*s4 + h4*s3
		d3 := h0*r3 + h1*r2 + h2*r1 + h3*r0 + h4*s4
		d4 := h0*r4 + h1*r3 + h2*r2 + h3*r1 + h4*r0

		var c uint64
		c = d0 >> 26
		h0 = d0 & 0x03ff_ffff
		d1 += c
		c = d1 >> 26
		h1 = d1 & 0x03ff_ffff
		d2 += c
		c = d2 >> 26
		h2 = d2 & 0x03ff_ffff
		d3 += c
		c = d3 >> 26
		h3 = d3 & 0x03ff_ffff
		d4 += c
		c = d4 >> 26
		h4 = d4 & 0x03ff_ffff
		h0 += c * 5
		c = h0 >> 26
		h0 &= 0x03ff_ffff
		h1 += c
	}

	updatePadded := func(data []byte) {
		for len(data) >= 16 {
			var blk [16]byte
			copy(blk[:], data[:16])
			processBlock(blk, 1)
			data = data[16:]
		}
		if len(data) > 0 {
			var blk [16]byte
			copy(blk[:], data)
			processBlock(blk, 1)
		}
	}

	updatePadded(aad)
	updatePadded(ct)
	var lens [16]byte
	binary.LittleEndian.PutUint64(lens[0:8], uint64(len(aad)))
	binary.LittleEndian.PutUint64(lens[8:16], uint64(len(ct)))
	processBlock(lens, 1)

	// Final reduction mod 2^130 - 5.
	var c uint64
	c = h1 >> 26
	h1 &= 0x03ff_ffff
	h2 += c
	c = h2 >> 26
	h2 &= 0x03ff_ffff
	h3 += c
	c = h3 >> 26
	h3 &= 0x03ff_ffff
	h4 += c
	c = h4 >> 26
	h4 &= 0x03ff_ffff
	h0 += c * 5
	c = h0 >> 26
	h0 &= 0x03ff_ffff
	h1 += c

	// Compute h - (2^130 - 5) = h + 5 - 2^130
	g0 := h0 + 5
	c = g0 >> 26
	g0 &= 0x03ff_ffff
	g1 := h1 + c
	c = g1 >> 26
	g1 &= 0x03ff_ffff
	g2 := h2 + c
	c = g2 >> 26
	g2 &= 0x03ff_ffff
	g3 := h3 + c
	c = g3 >> 26
	g3 &= 0x03ff_ffff
	g4 := h4 + c - (1 << 26)

	// Select h if h < p (g4 bit 63 == 1), else g.
	mask := (g4 >> 63) - 1 // 0xfff... if g4 >= 0 (i.e. h >= p), 0 if h < p
	g0 &= mask
	g1 &= mask
	g2 &= mask
	g3 &= mask
	g4 &= mask
	invMask := ^mask
	h0 = (h0 & invMask) | g0
	h1 = (h1 & invMask) | g1
	h2 = (h2 & invMask) | g2
	h3 = (h3 & invMask) | g3
	h4 = (h4 & invMask) | g4

	// Pack 5x26-bit limbs back to 4x32-bit words and add s = otk[16:32].
	f0 := (h0 | (h1 << 26)) & 0xffff_ffff
	f1 := ((h1 >> 6) | (h2 << 20)) & 0xffff_ffff
	f2 := ((h2 >> 12) | (h3 << 14)) & 0xffff_ffff
	f3 := ((h3 >> 18) | (h4 << 8)) & 0xffff_ffff

	f0 += uint64(binary.LittleEndian.Uint32(otk[16:20]))
	f1 += (f0 >> 32) + uint64(binary.LittleEndian.Uint32(otk[20:24]))
	f2 += (f1 >> 32) + uint64(binary.LittleEndian.Uint32(otk[24:28]))
	f3 += (f2 >> 32) + uint64(binary.LittleEndian.Uint32(otk[28:32]))

	var tag [aeadTagSize]byte
	binary.LittleEndian.PutUint32(tag[0:4], uint32(f0))
	binary.LittleEndian.PutUint32(tag[4:8], uint32(f1))
	binary.LittleEndian.PutUint32(tag[8:12], uint32(f2))
	binary.LittleEndian.PutUint32(tag[12:16], uint32(f3))
	return tag
}

type chacha20Poly1305 struct {
	key [aeadKeySize]byte
}

func newChaCha20Poly1305(key []byte) (*chacha20Poly1305, error) {
	if len(key) != aeadKeySize {
		return nil, errors.New("chacha20poly1305: bad key length")
	}
	c := &chacha20Poly1305{}
	copy(c.key[:], key)
	return c, nil
}

// seal writes ciphertext || tag into a slice appended to dst.
func (c *chacha20Poly1305) seal(dst, nonce, plaintext, aad []byte) []byte {
	if len(nonce) != aeadNonceSize {
		panic("chacha20poly1305: bad nonce length")
	}
	var polyKey [64]byte
	chachaBlock(c.key[:], 0, nonce, &polyKey)

	ret, out := sliceForAppend(dst, len(plaintext)+aeadTagSize)
	ct := out[:len(plaintext)]
	chacha20XORKeyStream(ct, plaintext, c.key[:], nonce, 1)
	tag := poly1305AEADTag(polyKey[:32], aad, ct)
	copy(out[len(plaintext):], tag[:])
	return ret
}

func (c *chacha20Poly1305) open(dst, nonce, ciphertextWithTag, aad []byte) ([]byte, error) {
	if len(nonce) != aeadNonceSize {
		return nil, errors.New("chacha20poly1305: bad nonce length")
	}
	if len(ciphertextWithTag) < aeadTagSize {
		return nil, errOpenFailed
	}
	ctLen := len(ciphertextWithTag) - aeadTagSize
	ct := ciphertextWithTag[:ctLen]
	tag := ciphertextWithTag[ctLen:]

	var polyKey [64]byte
	chachaBlock(c.key[:], 0, nonce, &polyKey)
	expectedTag := poly1305AEADTag(polyKey[:32], aad, ct)
	if subtle.ConstantTimeCompare(tag, expectedTag[:]) != 1 {
		return nil, errOpenFailed
	}

	ret, out := sliceForAppend(dst, ctLen)
	chacha20XORKeyStream(out, ct, c.key[:], nonce, 1)
	return ret, nil
}

func sliceForAppend(in []byte, n int) (head, tail []byte) {
	if total := len(in) + n; cap(in) >= total {
		head = in[:total]
	} else {
		head = make([]byte, total)
		copy(head, in)
	}
	tail = head[len(in):]
	return head, tail
}

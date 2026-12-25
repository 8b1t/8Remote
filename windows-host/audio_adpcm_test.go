package main

import (
	"encoding/binary"
	"math"
	"testing"
)

func makeSinePCM(startFrame, frames int) []byte {
	pcm := make([]byte, frames*4)
	for i := 0; i < frames; i++ {
		t := float64(startFrame+i) / 48000.0
		l := int16(math.Round(16000.0 * math.Sin(2.0*math.Pi*440.0*t)))
		r := int16(math.Round(12000.0 * math.Sin(2.0*math.Pi*660.0*t)))
		off := i * 4
		binary.LittleEndian.PutUint16(pcm[off:off+2], uint16(l))
		binary.LittleEndian.PutUint16(pcm[off+2:off+4], uint16(r))
	}
	return pcm
}

func computeSNRDB(orig, decoded []byte) float64 {
	var sigPow, errPow float64
	for i := 0; i+1 < len(orig); i += 2 {
		a := float64(int16(binary.LittleEndian.Uint16(orig[i : i+2])))
		b := float64(int16(binary.LittleEndian.Uint16(decoded[i : i+2])))
		sigPow += a * a
		d := a - b
		errPow += d * d
	}
	if errPow == 0 {
		return 100.0
	}
	return 10.0 * math.Log10(sigPow/errPow)
}

func TestStereoIMAADPCMRoundTripAndPacketLoss(t *testing.T) {
	var enc StereoIMAADPCMEncoder

	// 1. 960-frame (20 ms) stereo sine wave compresses 3840 B -> 971 B with SNR > 25 dB.
	pcm1 := makeSinePCM(0, 960)
	b1, err := enc.Encode(1, pcm1)
	if err != nil {
		t.Fatalf("encode block 1: %v", err)
	}
	if len(b1) != 971 {
		t.Fatalf("block 1 len = %d, want 971", len(b1))
	}
	seq1, dec1, err := DecodeStereoIMAADPCM(b1)
	if err != nil || seq1 != 1 || len(dec1) != len(pcm1) {
		t.Fatalf("decode block 1: seq=%d len=%d err=%v", seq1, len(dec1), err)
	}
	if snr := computeSNRDB(pcm1, dec1); snr < 25.0 {
		t.Fatalf("block 1 SNR = %.2f dB, want >= 25.0 dB", snr)
	}

	// 2. Packet loss independence: encode block 2 & 3, drop block 2, decode block 3 directly.
	pcm2 := makeSinePCM(960, 960)
	if _, err := enc.Encode(2, pcm2); err != nil {
		t.Fatalf("encode block 2: %v", err)
	}
	pcm3 := makeSinePCM(1920, 960)
	b3, err := enc.Encode(3, pcm3)
	if err != nil {
		t.Fatalf("encode block 3: %v", err)
	}
	seq3, dec3, err := DecodeStereoIMAADPCM(b3)
	if err != nil || seq3 != 3 || len(dec3) != len(pcm3) {
		t.Fatalf("decode block 3: seq=%d len=%d err=%v", seq3, len(dec3), err)
	}
	if snr := computeSNRDB(pcm3, dec3); snr < 25.0 {
		t.Fatalf("block 3 SNR after dropping block 2 = %.2f dB, want >= 25.0 dB", snr)
	}

	// 3. Silence round-trip stays quiet (fresh encoder stays near zero; trailing silence after loud audio decays cleanly).
	var silentEnc StereoIMAADPCMEncoder
	silence := make([]byte, 960*4)
	bs0, err := silentEnc.Encode(1, silence)
	if err != nil {
		t.Fatalf("encode fresh silence: %v", err)
	}
	_, decS0, err := DecodeStereoIMAADPCM(bs0)
	if err != nil {
		t.Fatalf("decode fresh silence: %v", err)
	}
	for i := 0; i+1 < len(decS0); i += 2 {
		v := int16(binary.LittleEndian.Uint16(decS0[i : i+2]))
		if v > 2 || v < -2 {
			t.Fatalf("fresh silence sample %d = %d, expected near zero", i/2, v)
		}
	}
	bs, err := enc.Encode(4, silence)
	if err != nil {
		t.Fatalf("encode trailing silence: %v", err)
	}
	_, decS, err := DecodeStereoIMAADPCM(bs)
	if err != nil {
		t.Fatalf("decode trailing silence: %v", err)
	}
	for i := len(decS) - 200; i+1 < len(decS); i += 2 {
		v := int16(binary.LittleEndian.Uint16(decS[i : i+2]))
		if v > 2 || v < -2 {
			t.Fatalf("trailing silence tail sample %d = %d, expected settled near zero", i/2, v)
		}
	}
}

func TestStereoIMAADPCMBounds(t *testing.T) {
	var enc StereoIMAADPCMEncoder
	if _, err := enc.Encode(1, make([]byte, 0)); err == nil {
		t.Fatal("expected error for empty PCM")
	}
	if _, err := enc.Encode(1, make([]byte, 6)); err == nil {
		t.Fatal("expected error for unaligned PCM")
	}
	if _, err := enc.Encode(1, make([]byte, (imaADPCMMaxFrames+1)*4)); err == nil {
		t.Fatal("expected error for oversized PCM")
	}
	if _, _, err := DecodeStereoIMAADPCM(make([]byte, 11)); err == nil {
		t.Fatal("expected error for short block")
	}
	badIdx := make([]byte, 12)
	badIdx[6] = 89
	if _, _, err := DecodeStereoIMAADPCM(badIdx); err == nil {
		t.Fatal("expected error for idxL > 88")
	}
	badIdxR := make([]byte, 12)
	badIdxR[10] = 89
	if _, _, err := DecodeStereoIMAADPCM(badIdxR); err == nil {
		t.Fatal("expected error for idxR > 88")
	}
	badFlags := make([]byte, 12)
	badFlags[7] = 1
	if _, _, err := DecodeStereoIMAADPCM(badFlags); err == nil {
		t.Fatal("expected error for nonzero flags")
	}
	if _, _, err := DecodeStereoIMAADPCM(make([]byte, imaADPCMMaxBlock+1)); err == nil {
		t.Fatal("expected error for oversized block")
	}
}

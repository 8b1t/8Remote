package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func makeHEVCNAL(nalType byte, payload ...byte) []byte {
	out := make([]byte, 0, 4+2+len(payload))
	out = append(out, 0, 0, 0, 1, nalType<<1, 1)
	out = append(out, payload...)
	return out
}

func TestHEVCPackerDropsRASLAfterCRA(t *testing.T) {
	var packer HEVCPacker
	keySample := bytes.Join([][]byte{
		makeHEVCNAL(32, 0xaa), // VPS
		makeHEVCNAL(33, 0xbb), // SPS
		makeHEVCNAL(34, 0xcc), // PPS
		makeHEVCNAL(21, 0x01), // CRA_NUT
	}, nil)
	pkt, ok, err := packer.Pack(keySample, 1280, 720, 1000, true)
	if err != nil || !ok || !pkt.IsKeyframe || len(pkt.ParameterSets) != 3 {
		t.Fatalf("expected CRA keyframe with 3 param sets, got ok=%v key=%v sets=%d err=%v", ok, pkt.IsKeyframe, len(pkt.ParameterSets), err)
	}

	// RASL_N (8) and RASL_R (9) immediately following CRA must be skipped.
	for _, raslType := range []byte{8, 9} {
		_, ok, err := packer.Pack(makeHEVCNAL(raslType, 0x02), 1280, 720, 2000, false)
		if err != nil || ok {
			t.Fatalf("expected RASL type %d after CRA to be dropped, got ok=%v err=%v", raslType, ok, err)
		}
	}

	// First trailing slice clears skipRASL.
	pPkt, ok, err := packer.Pack(makeHEVCNAL(1, 0x03), 1280, 720, 3000, false)
	if err != nil || !ok || pPkt.IsKeyframe {
		t.Fatalf("expected trailing P-frame after CRA, got ok=%v key=%v err=%v", ok, pPkt.IsKeyframe, err)
	}

	// After normal slice, RASL is no longer suppressed.
	rPkt, ok, err := packer.Pack(makeHEVCNAL(9, 0x04), 1280, 720, 4000, false)
	if err != nil || !ok || rPkt.IsKeyframe {
		t.Fatalf("expected RASL after non-RASL slice to pass through, got ok=%v err=%v", ok, err)
	}
}

func TestHEVCPackerTreatsBLAAsIRAPKeyframeAndSkipsRASL(t *testing.T) {
	var packer HEVCPacker
	blaSample := bytes.Join([][]byte{
		makeHEVCNAL(32, 0x10),
		makeHEVCNAL(33, 0x20),
		makeHEVCNAL(34, 0x30),
		makeHEVCNAL(16, 0x40), // BLA_W_LP
	}, nil)
	pkt, ok, err := packer.Pack(blaSample, 1920, 1080, 500, false)
	if err != nil || !ok || !pkt.IsKeyframe || len(pkt.ParameterSets) != 3 {
		t.Fatalf("expected BLA_W_LP to be treated as keyframe, got ok=%v key=%v sets=%d err=%v", ok, pkt.IsKeyframe, len(pkt.ParameterSets), err)
	}
	if len(pkt.AVCC) < 6 || binary.BigEndian.Uint32(pkt.AVCC[:4]) != 3 {
		t.Fatalf("unexpected HVCC payload: %x", pkt.AVCC)
	}
	if _, ok, err := packer.Pack(makeHEVCNAL(8, 0x50), 1920, 1080, 600, false); err != nil || ok {
		t.Fatalf("expected RASL after BLA to be dropped, got ok=%v err=%v", ok, err)
	}
	// Closed-GOP IDR clears skipRASL directly.
	idrSample := makeHEVCNAL(19, 0x60)
	idrPkt, ok, err := packer.Pack(idrSample, 1920, 1080, 700, false)
	if err != nil || !ok || !idrPkt.IsKeyframe {
		t.Fatalf("expected IDR_W_RADL keyframe, got ok=%v key=%v err=%v", ok, idrPkt.IsKeyframe, err)
	}
	if _, ok, err := packer.Pack(makeHEVCNAL(8, 0x70), 1920, 1080, 800, false); err != nil || !ok {
		t.Fatalf("expected closed-GOP IDR to clear skipRASL, got ok=%v err=%v", ok, err)
	}
}

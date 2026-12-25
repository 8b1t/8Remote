package main

import (
	"bytes"
	"encoding/binary"
	"errors"
)

// H264Packer converts Media Foundation Annex-B H.264 bytestreams into 8Remote AVCC VideoPackets.
type H264Packer struct {
	sps     []byte
	pps     []byte
	needIDR bool
}

func splitAnnexBNALs(annexB []byte) [][]byte {
	var nals [][]byte
	n := len(annexB)
	i := 0
	nalStart := -1

	flush := func(end int) {
		if nalStart < 0 {
			return
		}
		for end > nalStart && annexB[end-1] == 0 {
			end--
		}
		if end > nalStart {
			nals = append(nals, annexB[nalStart:end])
		}
		nalStart = -1
	}

	for i < n {
		if i+2 < n && annexB[i] == 0 && annexB[i+1] == 0 {
			if annexB[i+2] == 1 {
				flush(i)
				i += 3
				nalStart = i
				continue
			}
			if i+3 < n && annexB[i+2] == 0 && annexB[i+3] == 1 {
				flush(i)
				i += 4
				nalStart = i
				continue
			}
		}
		i++
	}
	flush(n)
	return nals
}

func (p *H264Packer) Pack(annexB []byte, width, height uint16, timestampUs uint64, _ bool) (VideoPacket, bool, error) {
	nals := splitAnnexBNALs(annexB)
	if len(nals) == 0 {
		return VideoPacket{}, false, nil
	}

	var frameNALs [][]byte
	totalAVCC := 0
	hasIDR := false

	for _, nal := range nals {
		if len(nal) == 0 {
			continue
		}
		nalType := nal[0] & 0x1f
		switch nalType {
		case 7: // SPS
			if !bytes.Equal(p.sps, nal) {
				p.sps = append([]byte(nil), nal...)
				p.needIDR = true
			}
		case 8: // PPS
			if !bytes.Equal(p.pps, nal) {
				p.pps = append([]byte(nil), nal...)
				p.needIDR = true
			}
		case 5: // IDR slice
			hasIDR = true
			frameNALs = append(frameNALs, nal)
			totalAVCC += 4 + len(nal)
		case 1: // Non-IDR coded slice
			frameNALs = append(frameNALs, nal)
			totalAVCC += 4 + len(nal)
		default:
			// Skip non-VCL units (SEI 6, AUD 9, EOSeq 10, EOStream 11, Filler 12, etc.).
			continue
		}
	}

	if len(frameNALs) == 0 {
		return VideoPacket{}, false, nil
	}
	if len(p.sps) == 0 || len(p.pps) == 0 {
		return VideoPacket{}, false, errors.New("waiting for H.264 parameter sets (SPS/PPS)")
	}
	if p.needIDR && !hasIDR {
		return VideoPacket{}, false, errors.New("H.264 parameter sets updated; waiting for IDR keyframe")
	}
	if totalAVCC > MaxVideoPayloadBytes {
		return VideoPacket{}, false, errors.New("encoded H.264 frame exceeds max packet size")
	}

	avcc := make([]byte, 0, totalAVCC)
	for _, nal := range frameNALs {
		avcc = binary.BigEndian.AppendUint32(avcc, uint32(len(nal)))
		avcc = append(avcc, nal...)
	}

	isKeyframe := hasIDR
	var paramSets [][]byte
	if isKeyframe {
		p.needIDR = false
		paramSets = [][]byte{
			append([]byte(nil), p.sps...),
			append([]byte(nil), p.pps...),
		}
	}

	pkt := VideoPacket{
		TimestampUs:   timestampUs,
		Width:         width,
		Height:        height,
		IsKeyframe:    isKeyframe,
		ParameterSets: paramSets,
		AVCC:          avcc,
		Codec:         CodecH264,
	}
	return pkt, true, nil
}

// HEVCPacker converts Media Foundation Annex-B HEVC bytestreams into 8Remote HVCC VideoPackets.
type HEVCPacker struct {
	vps      []byte
	sps      []byte
	pps      []byte
	needIDR  bool
	skipRASL bool
}

func (p *HEVCPacker) Pack(annexB []byte, width, height uint16, timestampUs uint64, cleanPoint bool) (VideoPacket, bool, error) {
	nals := splitAnnexBNALs(annexB)
	if len(nals) == 0 {
		return VideoPacket{}, false, nil
	}

	var frameNALs [][]byte
	totalHVCC := 0
	hasIDR := false
	isOpenGOPIRAP := false
	hasNonRASLSlice := false

	for _, nal := range nals {
		if len(nal) < 2 {
			continue
		}
		nalType := (nal[0] >> 1) & 0x3f
		switch nalType {
		case 32: // VPS
			if !bytes.Equal(p.vps, nal) {
				p.vps = append([]byte(nil), nal...)
				p.needIDR = true
			}
		case 33: // SPS
			if !bytes.Equal(p.sps, nal) {
				p.sps = append([]byte(nil), nal...)
				p.needIDR = true
			}
		case 34: // PPS
			if !bytes.Equal(p.pps, nal) {
				p.pps = append([]byte(nil), nal...)
				p.needIDR = true
			}
		case 19, 20: // IDR_W_RADL, IDR_N_LP (closed-GOP)
			hasIDR = true
			isOpenGOPIRAP = false
			frameNALs = append(frameNALs, nal)
			totalHVCC += 4 + len(nal)
		case 16, 17, 18: // BLA_W_LP, BLA_W_RADL, BLA_N_LP (open-GOP IRAP)
			hasIDR = true
			isOpenGOPIRAP = true
			frameNALs = append(frameNALs, nal)
			totalHVCC += 4 + len(nal)
		case 21: // CRA_NUT (treat as open-GOP IRAP when clean point or awaiting initial keyframe)
			if p.needIDR || cleanPoint {
				hasIDR = true
				isOpenGOPIRAP = true
			}
			frameNALs = append(frameNALs, nal)
			totalHVCC += 4 + len(nal)
		case 8, 9: // RASL_N, RASL_R (undecodable leading pictures right after open-GOP IRAP)
			if p.skipRASL {
				continue
			}
			frameNALs = append(frameNALs, nal)
			totalHVCC += 4 + len(nal)
		case 0, 1, 2, 3, 4, 5, 6, 7: // Trail/TSA/STSA/RADL coded slices
			hasNonRASLSlice = true
			frameNALs = append(frameNALs, nal)
			totalHVCC += 4 + len(nal)
		default:
			continue
		}
	}

	if len(frameNALs) == 0 {
		return VideoPacket{}, false, nil
	}
	if len(p.vps) == 0 || len(p.sps) == 0 || len(p.pps) == 0 {
		return VideoPacket{}, false, errors.New("waiting for HEVC parameter sets (VPS/SPS/PPS)")
	}
	if p.needIDR && !hasIDR {
		return VideoPacket{}, false, errors.New("HEVC parameter sets updated; waiting for IDR keyframe")
	}
	if totalHVCC > MaxVideoPayloadBytes {
		return VideoPacket{}, false, errors.New("encoded HEVC frame exceeds max packet size")
	}

	hvcc := make([]byte, 0, totalHVCC)
	for _, nal := range frameNALs {
		hvcc = binary.BigEndian.AppendUint32(hvcc, uint32(len(nal)))
		hvcc = append(hvcc, nal...)
	}

	var paramSets [][]byte
	if hasIDR {
		p.needIDR = false
		p.skipRASL = isOpenGOPIRAP
		paramSets = [][]byte{
			append([]byte(nil), p.vps...),
			append([]byte(nil), p.sps...),
			append([]byte(nil), p.pps...),
		}
	} else if hasNonRASLSlice {
		p.skipRASL = false
	}

	return VideoPacket{
		TimestampUs:   timestampUs,
		Width:         width,
		Height:        height,
		IsKeyframe:    hasIDR,
		ParameterSets: paramSets,
		AVCC:          hvcc,
		Codec:         CodecHEVC,
	}, true, nil
}

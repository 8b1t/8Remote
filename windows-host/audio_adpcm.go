package main

import (
	"encoding/binary"
	"errors"
)

const (
	imaADPCMHeaderBytes = 12
	imaADPCMMaxFrames   = 1024
	imaADPCMMaxBlock    = imaADPCMHeaderBytes + imaADPCMMaxFrames - 1
)

var imaStepTable = [89]int{
	7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
	19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
	50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
	130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
	337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
	876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
	2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
	5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
	15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
}

var imaIndexTable = [16]int{
	-1, -1, -1, -1, 2, 4, 6, 8,
	-1, -1, -1, -1, 2, 4, 6, 8,
}

// StereoIMAADPCMEncoder encodes interleaved 48 kHz stereo PCM16LE frames into
// self-contained 4:1 IMA-ADPCM blocks (971 B per 20 ms / 960 frames).
// Not safe for concurrent use; confined to the single WASAPI loopback goroutine.
type StereoIMAADPCMEncoder struct {
	idxL int
	idxR int
}

func encodeIMASample(sample int, pred, idx *int) byte {
	diff := sample - *pred
	code := 0
	if diff < 0 {
		code = 8
		diff = -diff
	}
	step := imaStepTable[*idx]
	vpdiff := step >> 3
	if diff >= step {
		code |= 4
		diff -= step
		vpdiff += step
	}
	if diff >= step>>1 {
		code |= 2
		diff -= step >> 1
		vpdiff += step >> 1
	}
	if diff >= step>>2 {
		code |= 1
		vpdiff += step >> 2
	}
	if code&8 != 0 {
		*pred -= vpdiff
	} else {
		*pred += vpdiff
	}
	if *pred > 32767 {
		*pred = 32767
	} else if *pred < -32768 {
		*pred = -32768
	}
	*idx += imaIndexTable[code]
	if *idx < 0 {
		*idx = 0
	} else if *idx > 88 {
		*idx = 88
	}
	return byte(code)
}

func decodeIMASample(code byte, pred, idx *int) int16 {
	step := imaStepTable[*idx]
	vpdiff := step >> 3
	if code&4 != 0 {
		vpdiff += step
	}
	if code&2 != 0 {
		vpdiff += step >> 1
	}
	if code&1 != 0 {
		vpdiff += step >> 2
	}
	if code&8 != 0 {
		*pred -= vpdiff
	} else {
		*pred += vpdiff
	}
	if *pred > 32767 {
		*pred = 32767
	} else if *pred < -32768 {
		*pred = -32768
	}
	*idx += imaIndexTable[code&0x0f]
	if *idx < 0 {
		*idx = 0
	} else if *idx > 88 {
		*idx = 88
	}
	return int16(*pred)
}

func (e *StereoIMAADPCMEncoder) Encode(seq uint32, pcm []byte) ([]byte, error) {
	if len(pcm) < 4 || len(pcm)%4 != 0 || len(pcm)/4 > imaADPCMMaxFrames {
		return nil, errors.New("invalid stereo PCM length for IMA-ADPCM")
	}
	frames := len(pcm) / 4
	predL := int(int16(binary.LittleEndian.Uint16(pcm[0:2])))
	predR := int(int16(binary.LittleEndian.Uint16(pcm[2:4])))
	idxL := e.idxL
	idxR := e.idxR
	if idxL < 0 {
		idxL = 0
	} else if idxL > 88 {
		idxL = 88
	}
	if idxR < 0 {
		idxR = 0
	} else if idxR > 88 {
		idxR = 88
	}

	out := make([]byte, imaADPCMHeaderBytes+frames-1)
	binary.BigEndian.PutUint32(out[0:4], seq)
	binary.BigEndian.PutUint16(out[4:6], uint16(int16(predL)))
	out[6] = byte(idxL)
	out[7] = 0
	binary.BigEndian.PutUint16(out[8:10], uint16(int16(predR)))
	out[10] = byte(idxR)
	out[11] = 0

	for i := 1; i < frames; i++ {
		off := i * 4
		sL := int(int16(binary.LittleEndian.Uint16(pcm[off : off+2])))
		sR := int(int16(binary.LittleEndian.Uint16(pcm[off+2 : off+4])))
		codeL := encodeIMASample(sL, &predL, &idxL)
		codeR := encodeIMASample(sR, &predR, &idxR)
		out[imaADPCMHeaderBytes+i-1] = (codeR << 4) | (codeL & 0x0f)
	}
	e.idxL = idxL
	e.idxR = idxR
	return out, nil
}

func DecodeStereoIMAADPCM(block []byte) (seq uint32, pcm []byte, err error) {
	if len(block) < imaADPCMHeaderBytes || len(block) > imaADPCMMaxBlock {
		return 0, nil, errors.New("IMA-ADPCM block length out of bounds")
	}
	idxL := int(block[6])
	idxR := int(block[10])
	if idxL > 88 || idxR > 88 || block[7] != 0 || block[11] != 0 {
		return 0, nil, errors.New("invalid IMA-ADPCM header")
	}
	seq = binary.BigEndian.Uint32(block[0:4])
	predL := int(int16(binary.BigEndian.Uint16(block[4:6])))
	predR := int(int16(binary.BigEndian.Uint16(block[8:10])))

	frames := 1 + (len(block) - imaADPCMHeaderBytes)
	pcm = make([]byte, frames*4)
	binary.LittleEndian.PutUint16(pcm[0:2], uint16(int16(predL)))
	binary.LittleEndian.PutUint16(pcm[2:4], uint16(int16(predR)))

	for i := 1; i < frames; i++ {
		b := block[imaADPCMHeaderBytes+i-1]
		sL := decodeIMASample(b&0x0f, &predL, &idxL)
		sR := decodeIMASample((b>>4)&0x0f, &predR, &idxR)
		off := i * 4
		binary.LittleEndian.PutUint16(pcm[off:off+2], uint16(sL))
		binary.LittleEndian.PutUint16(pcm[off+2:off+4], uint16(sR))
	}
	return seq, pcm, nil
}

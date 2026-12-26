package main

const (
	minTightVBVBytes    = 32 * 1024
	minFallbackVBVBytes = 64 * 1024
	maxTightVBVBytes    = 512 * 1024
	maxFallbackVBVBytes = 1024 * 1024
)

func clampVBVBytes(v, minV, maxV int64) uint32 {
	if v < minV {
		v = minV
	}
	if v > maxV {
		v = maxV
	}
	return uint32(v)
}

// encoderVBVBufferLadder returns strictly increasing candidate HRD/VBV buffer
// sizes in bytes (for CODECAPI_AVEncCommonBufferSize on H.264/HEVC) starting
// from a tight ~1.5-frame low-delay cap so NVENC cannot hoard bits for 4x spikes.
func encoderVBVBufferLadder(bitrateBps, fps int) []uint32 {
	if bitrateBps <= 0 {
		bitrateBps = 12_000_000
	}
	if fps <= 0 {
		fps = 60
	}
	bytesPerSec := int64(bitrateBps) / 8
	tight := clampVBVBytes((bytesPerSec*3+int64(fps))/(int64(fps)*2), minTightVBVBytes, maxTightVBVBytes)
	medium := clampVBVBytes((bytesPerSec*3+int64(fps)/2)/int64(fps), minFallbackVBVBytes, maxTightVBVBytes)
	quarterSec := clampVBVBytes(bytesPerSec/4, minFallbackVBVBytes, maxFallbackVBVBytes)

	ladder := []uint32{tight}
	if medium > ladder[len(ladder)-1] {
		ladder = append(ladder, medium)
	}
	if quarterSec > ladder[len(ladder)-1] {
		ladder = append(ladder, quarterSec)
	}
	return ladder
}

// encoderGOPLadder returns descending GOP length candidates (frames) so MFTs
// that reject very long GOP intervals still receive an explicit bounded value.
func encoderGOPLadder(fps int) []uint32 {
	if fps <= 0 {
		fps = 60
	}
	return []uint32{uint32(fps * 300), uint32(fps * 60), uint32(fps * 10)}
}

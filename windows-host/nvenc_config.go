package main

const nvencDPBRefFrames = 4

type nvencRatePolicy struct {
	AverageBitRate        uint32
	MaxBitRate            uint32
	VbvBufferBits         uint32
	VbvInitialDelayBits   uint32
	LowDelayKeyFrameScale uint8
}

// computeNVENCRatePolicy computes strict CBR single-frame VBV parameters in NVENC units (bits).
func computeNVENCRatePolicy(bitrateBps, fps int) nvencRatePolicy {
	if fps <= 0 {
		fps = 60
	}
	if bitrateBps < 1_000_000 {
		bitrateBps = 1_000_000
	}
	frameBits := uint64(bitrateBps) / uint64(fps)
	vbvBits := (frameBits * 5) / 4
	if vbvBits < 256_000 {
		vbvBits = 256_000
	}
	if vbvBits > 1_600_000 {
		vbvBits = 1_600_000
	}
	scale := uint8(1)
	if bitrateBps <= 20_000_000 {
		scale = 2
	}
	return nvencRatePolicy{
		AverageBitRate:        uint32(bitrateBps),
		MaxBitRate:            uint32(bitrateBps),
		VbvBufferBits:         uint32(vbvBits),
		VbvInitialDelayBits:   uint32(vbvBits),
		LowDelayKeyFrameScale: scale,
	}
}

type rpiRefEntry struct {
	tsUs uint64
}

// rpiRefTracker tracks the bounded 4-frame DPB window for Reference Picture Invalidation.
type rpiRefTracker struct {
	gopID uint32
	ring  []rpiRefEntry
}

func (t *rpiRefTracker) RecordEncoded(tsUs uint64, isKeyframe bool) uint32 {
	if isKeyframe {
		t.gopID++
		if t.gopID == 0 {
			t.gopID = 1
		}
		t.ring = append(t.ring[:0], rpiRefEntry{tsUs: tsUs})
		return t.gopID
	}
	t.ring = append(t.ring, rpiRefEntry{tsUs: tsUs})
	if len(t.ring) > nvencDPBRefFrames {
		excess := len(t.ring) - nvencDPBRefFrames
		copy(t.ring, t.ring[excess:])
		t.ring = t.ring[:nvencDPBRefFrames]
	}
	return t.gopID
}

func (t *rpiRefTracker) CurrentGopID() uint32 {
	return t.gopID
}

// PlanInvalidation checks whether lastCleanTsUs is still inside the 4-frame DPB ring
// for lostFrameID's GOP and returns all subsequent frame timestamps to invalidate.
func (t *rpiRefTracker) PlanInvalidation(lastCleanTsUs, lostFrameID uint64) (invalidateTs []uint64, stale bool, ok bool) {
	lostGopID := uint32(lostFrameID >> 32)
	if lastCleanTsUs == 0 || lostGopID == 0 {
		return nil, false, false
	}
	if t.gopID > 0 && lostGopID < t.gopID {
		return nil, true, false
	}
	if lostGopID != t.gopID {
		return nil, false, false
	}
	found := -1
	for i, entry := range t.ring {
		if entry.tsUs == lastCleanTsUs {
			found = i
			break
		}
	}
	if found < 0 {
		return nil, false, false
	}
	out := make([]uint64, 0, len(t.ring)-found-1)
	for _, entry := range t.ring[found+1:] {
		if entry.tsUs > lastCleanTsUs {
			out = append(out, entry.tsUs)
		}
	}
	if len(out) == 0 {
		return nil, false, false
	}
	return out, false, true
}

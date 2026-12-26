package main

import (
	"sync"
	"time"
)

const (
	rtxCacheMaxFrames    = 16
	rtxCacheMaxAge       = 75 * time.Millisecond
	rtxCacheMaxBytes     = 4 * 1024 * 1024
	rtxMaxPerShard       = 2
	rtxMaxIndicesPerNACK = 32
)

type rtxShardSpec struct {
	index uint16
	data  []byte
}

type rtxCachedFrame struct {
	frameID     uint64
	gopID       uint32
	dataCount   uint16
	parityCount uint8
	flags       uint8
	totalBytes  uint32
	createdAt   time.Time
	shards      [][]byte
	rtxCounts   []uint8
	byteSize    int
}

// UDPRTXCache keeps a bounded ring of recent plaintext 8RDG v2 shards so
// authenticated UDP NACK requests can retransmit individual lost fragments
// in ~1 RTT without triggering a full IDR recovery spiral.
type UDPRTXCache struct {
	mu               sync.Mutex
	frames           []*rtxCachedFrame
	byID             map[uint64]*rtxCachedFrame
	totalStoredBytes int
}

func NewUDPRTXCache() *UDPRTXCache {
	return &UDPRTXCache{
		byID: make(map[uint64]*rtxCachedFrame, rtxCacheMaxFrames),
	}
}

func (c *UDPRTXCache) removeAtLocked(idx int) {
	f := c.frames[idx]
	delete(c.byID, f.frameID)
	c.totalStoredBytes -= f.byteSize
	if c.totalStoredBytes < 0 {
		c.totalStoredBytes = 0
	}
	copy(c.frames[idx:], c.frames[idx+1:])
	c.frames[len(c.frames)-1] = nil
	c.frames = c.frames[:len(c.frames)-1]
}

func (c *UDPRTXCache) evictExpiredLocked(now time.Time) {
	i := 0
	for i < len(c.frames) {
		if now.Sub(c.frames[i].createdAt) > rtxCacheMaxAge {
			c.removeAtLocked(i)
			continue
		}
		i++
	}
}

func (c *UDPRTXCache) Put(frameID uint64, gopID uint32, dataCount uint16, parityCount, flags uint8, totalBytes uint32, shards [][]byte, now time.Time) {
	if frameID == 0 || len(shards) == 0 {
		return
	}
	byteSize := 0
	copied := make([][]byte, len(shards))
	for i, s := range shards {
		cp := make([]byte, len(s))
		copy(cp, s)
		copied[i] = cp
		byteSize += len(cp)
	}
	if byteSize > rtxCacheMaxBytes {
		return
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	c.evictExpiredLocked(now)
	if _, exists := c.byID[frameID]; exists {
		for i, f := range c.frames {
			if f.frameID == frameID {
				c.removeAtLocked(i)
				break
			}
		}
	}
	for len(c.frames) >= rtxCacheMaxFrames || (len(c.frames) > 0 && c.totalStoredBytes+byteSize > rtxCacheMaxBytes) {
		c.removeAtLocked(0)
	}
	entry := &rtxCachedFrame{
		frameID:     frameID,
		gopID:       gopID,
		dataCount:   dataCount,
		parityCount: parityCount,
		flags:       flags,
		totalBytes:  totalBytes,
		createdAt:   now,
		shards:      copied,
		rtxCounts:   make([]uint8, len(copied)),
		byteSize:    byteSize,
	}
	c.frames = append(c.frames, entry)
	c.byID[frameID] = entry
	c.totalStoredBytes += byteSize
}

func (c *UDPRTXCache) PruneOldGOP(currentGopID uint32) {
	c.mu.Lock()
	defer c.mu.Unlock()
	i := 0
	for i < len(c.frames) {
		if c.frames[i].gopID < currentGopID {
			c.removeAtLocked(i)
			continue
		}
		i++
	}
}

func (c *UDPRTXCache) TakeForNACK(frameID uint64, currentGopID uint32, indices []uint16, now time.Time, maxBudgetBytes int) (out []rtxShardSpec, flags uint8, dataCount uint16, parityCount uint8, totalBytes uint32) {
	if frameID == 0 || len(indices) == 0 || maxBudgetBytes <= 0 {
		return nil, 0, 0, 0, 0
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.evictExpiredLocked(now)
	f, ok := c.byID[frameID]
	if !ok || now.Sub(f.createdAt) > rtxCacheMaxAge || f.gopID < currentGopID {
		return nil, 0, 0, 0, 0
	}

	limit := len(indices)
	if limit > rtxMaxIndicesPerNACK {
		limit = rtxMaxIndicesPerNACK
	}
	var seen [RSMaxTotalShards]bool
	used := 0
	for i := 0; i < limit; i++ {
		idx := int(indices[i])
		if idx < 0 || idx >= len(f.shards) || idx >= len(seen) || seen[idx] {
			continue
		}
		seen[idx] = true
		if f.rtxCounts[idx] >= rtxMaxPerShard {
			continue
		}
		part := f.shards[idx]
		if used+len(part) > maxBudgetBytes {
			break
		}
		cp := make([]byte, len(part))
		copy(cp, part)
		f.rtxCounts[idx]++
		used += len(part)
		out = append(out, rtxShardSpec{index: uint16(idx), data: cp})
	}
	if len(out) == 0 {
		return nil, 0, 0, 0, 0
	}
	return out, f.flags, f.dataCount, f.parityCount, f.totalBytes
}

func (c *UDPRTXCache) LenAndBytes() (int, int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.frames), c.totalStoredBytes
}

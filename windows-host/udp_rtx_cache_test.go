package main

import (
	"bytes"
	"sync"
	"testing"
	"time"
)

func TestUDPRTXCacheEvictionGOPAndCap(t *testing.T) {
	c := NewUDPRTXCache()
	now := time.Now()
	makeShards := func(n, sz int, fill byte) [][]byte {
		out := make([][]byte, n)
		for i := range out {
			out[i] = bytes.Repeat([]byte{fill + byte(i)}, sz)
		}
		return out
	}

	// Put 18 frames -> capped at rtxCacheMaxFrames (16).
	for i := uint64(1); i <= 18; i++ {
		c.Put(MakeUDPMediaFrameID(1, uint32(i)), 1, 2, 1, 0, 2000, makeShards(3, 1000, byte(i)), now)
	}
	count, totalBytes := c.LenAndBytes()
	if count != rtxCacheMaxFrames || totalBytes != rtxCacheMaxFrames*3000 {
		t.Fatalf("got count=%d bytes=%d, want %d/%d", count, totalBytes, rtxCacheMaxFrames, rtxCacheMaxFrames*3000)
	}
	// Frame 1 and 2 must be evicted.
	if got, _, _, _, _ := c.TakeForNACK(MakeUDPMediaFrameID(1, 1), 1, []uint16{0}, now, 10000); len(got) != 0 {
		t.Fatal("expected frame 1 to be evicted")
	}

	// Dedup + max-2-per-shard cap + budget cap.
	f3 := MakeUDPMediaFrameID(1, 3)
	got1, _, dc, pc, tb := c.TakeForNACK(f3, 1, []uint16{0, 0, 1, 99}, now, 2500)
	if len(got1) != 2 || dc != 2 || pc != 1 || tb != 2000 || got1[0].index != 0 || got1[1].index != 1 {
		t.Fatalf("unexpected first NACK take: len=%d dc=%d pc=%d tb=%d", len(got1), dc, pc, tb)
	}
	got2, _, _, _, _ := c.TakeForNACK(f3, 1, []uint16{0, 1}, now, 1500)
	if len(got2) != 1 || got2[0].index != 0 {
		t.Fatalf("expected budget cap to allow only shard 0, got %+v", got2)
	}
	got3, _, _, _, _ := c.TakeForNACK(f3, 1, []uint16{0, 1}, now, 5000)
	if len(got3) != 1 || got3[0].index != 1 {
		t.Fatalf("expected shard 0 exhausted (max 2) and shard 1 allowed, got %d", len(got3))
	}
	got4, _, _, _, _ := c.TakeForNACK(f3, 1, []uint16{0, 1}, now, 5000)
	if len(got4) != 0 {
		t.Fatalf("expected both shards exhausted after 2 RTX sends, got %d", len(got4))
	}

	// GOP pruning removes old GOP frames.
	c.Put(MakeUDPMediaFrameID(2, 0), 2, 2, 1, UDPMediaV2FlagKeyframe, 2000, makeShards(3, 1000, 0x40), now)
	c.PruneOldGOP(2)
	count, _ = c.LenAndBytes()
	if count != 1 {
		t.Fatalf("expected 1 frame after PruneOldGOP(2), got %d", count)
	}

	// Age expiry (>75 ms) drops frame.
	if got, _, _, _, _ := c.TakeForNACK(MakeUDPMediaFrameID(2, 0), 2, []uint16{0}, now.Add(rtxCacheMaxAge+time.Millisecond), 5000); len(got) != 0 {
		t.Fatal("expected expired frame to be rejected")
	}

	// Byte cap eviction.
	bigShards := makeShards(100, 1138, 0x10) // 113,800 B each; 40 frames > 4 MiB
	for i := uint64(1); i <= 40; i++ {
		c.Put(MakeUDPMediaFrameID(3, uint32(i)), 3, 80, 20, 0, 80*1138, bigShards, now)
	}
	_, totalBytes = c.LenAndBytes()
	if totalBytes > rtxCacheMaxBytes {
		t.Fatalf("byte cap exceeded: %d > %d", totalBytes, rtxCacheMaxBytes)
	}

	// Concurrent safety under -race.
	var wg sync.WaitGroup
	for g := 0; g < 4; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := uint32(1); i <= 50; i++ {
				fid := MakeUDPMediaFrameID(4, uint32(id)*100+i)
				c.Put(fid, 4, 2, 1, 0, 2000, makeShards(3, 1000, 0x20), now)
				_, _, _, _, _ = c.TakeForNACK(fid, 4, []uint16{0, 1}, now, 5000)
			}
		}(g)
	}
	wg.Wait()
}

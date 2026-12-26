package main

import (
	"math"
	"reflect"
	"testing"
)

func TestComputeNVENCRatePolicy(t *testing.T) {
	tests := []struct {
		name      string
		bps       int
		fps       int
		wantBR    uint32
		wantVBV   uint32
		wantScale uint8
	}{
		{name: "12Mbps 60fps", bps: 12_000_000, fps: 60, wantBR: 12_000_000, wantVBV: 256_000, wantScale: 2},
		{name: "18Mbps 60fps", bps: 18_000_000, fps: 60, wantBR: 18_000_000, wantVBV: 375_000, wantScale: 2},
		{name: "20Mbps 60fps", bps: 20_000_000, fps: 60, wantBR: 20_000_000, wantVBV: 416_666, wantScale: 2},
		{name: "24Mbps 60fps", bps: 24_000_000, fps: 60, wantBR: 24_000_000, wantVBV: 500_000, wantScale: 1},
		{name: "24Mbps 120fps", bps: 24_000_000, fps: 120, wantBR: 24_000_000, wantVBV: 256_000, wantScale: 1},
		{name: "low floor", bps: 100_000, fps: 0, wantBR: 1_000_000, wantVBV: 256_000, wantScale: 2},
		{name: "high cap", bps: 100_000_000, fps: 30, wantBR: 100_000_000, wantVBV: 1_600_000, wantScale: 1},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := computeNVENCRatePolicy(tc.bps, tc.fps)
			if got.AverageBitRate != tc.wantBR || got.MaxBitRate != tc.wantBR {
				t.Fatalf("bitrate got avg=%d max=%d want=%d", got.AverageBitRate, got.MaxBitRate, tc.wantBR)
			}
			if got.VbvBufferBits != tc.wantVBV || got.VbvInitialDelayBits != tc.wantVBV {
				t.Fatalf("vbv got size=%d init=%d want=%d", got.VbvBufferBits, got.VbvInitialDelayBits, tc.wantVBV)
			}
			if got.LowDelayKeyFrameScale != tc.wantScale {
				t.Fatalf("lowDelayKeyFrameScale got=%d want=%d", got.LowDelayKeyFrameScale, tc.wantScale)
			}
		})
	}
}

func TestRPIRefTracker(t *testing.T) {
	var tr rpiRefTracker

	if g := tr.RecordEncoded(100, true); g != 1 {
		t.Fatalf("expected gop 1, got %d", g)
	}
	if _, stale, ok := tr.PlanInvalidation(100, MakeUDPMediaFrameID(1, 1)); ok || stale {
		t.Fatalf("empty post-clean ring must fail closed, got stale=%v ok=%v", stale, ok)
	}

	tr.RecordEncoded(200, false)
	inv, stale, ok := tr.PlanInvalidation(100, MakeUDPMediaFrameID(1, 1))
	if !ok || stale || !reflect.DeepEqual(inv, []uint64{200}) {
		t.Fatalf("1-frame loss got inv=%v stale=%v ok=%v", inv, stale, ok)
	}

	tr.RecordEncoded(300, false)
	tr.RecordEncoded(400, false)
	inv, stale, ok = tr.PlanInvalidation(100, MakeUDPMediaFrameID(1, 2))
	if !ok || stale || !reflect.DeepEqual(inv, []uint64{200, 300, 400}) {
		t.Fatalf("3-frame loss got inv=%v stale=%v ok=%v", inv, stale, ok)
	}

	// Fifth frame evicts ts=100 from 4-frame DPB ring.
	tr.RecordEncoded(500, false)
	if _, stale, ok := tr.PlanInvalidation(100, MakeUDPMediaFrameID(1, 2)); ok || stale {
		t.Fatalf("evicted cleanTs must fail closed (stale=false, ok=false), got stale=%v ok=%v", stale, ok)
	}
	inv, stale, ok = tr.PlanInvalidation(200, MakeUDPMediaFrameID(1, 3))
	if !ok || stale || !reflect.DeepEqual(inv, []uint64{300, 400, 500}) {
		t.Fatalf("ring-boundary cleanTs=200 got inv=%v stale=%v ok=%v", inv, stale, ok)
	}

	// Zero / mismatched GOP checks.
	if _, stale, ok := tr.PlanInvalidation(0, MakeUDPMediaFrameID(1, 1)); ok || stale {
		t.Fatalf("zero cleanTs must fail closed")
	}
	if _, stale, ok := tr.PlanInvalidation(200, MakeUDPMediaFrameID(0, 1)); ok || stale {
		t.Fatalf("zero lostGop must fail closed")
	}
	if _, stale, ok := tr.PlanInvalidation(200, MakeUDPMediaFrameID(2, 1)); ok || stale {
		t.Fatalf("future lostGop must fail closed")
	}

	// New keyframe advances GOP and resets ring; older GOP RPI is stale.
	if g := tr.RecordEncoded(600, true); g != 2 || tr.CurrentGopID() != 2 {
		t.Fatalf("expected gop 2, got %d", g)
	}
	if _, stale, ok := tr.PlanInvalidation(200, MakeUDPMediaFrameID(1, 1)); ok || !stale {
		t.Fatalf("older GOP RPI must be marked stale, got stale=%v ok=%v", stale, ok)
	}
	if _, stale, ok := tr.PlanInvalidation(200, MakeUDPMediaFrameID(2, 1)); ok || stale {
		t.Fatalf("pre-keyframe cleanTs in new GOP must fail closed")
	}

	// Wrap-around skips GOP 0.
	tr.gopID = math.MaxUint32
	if g := tr.RecordEncoded(700, true); g != 1 {
		t.Fatalf("expected wrapped gop 1, got %d", g)
	}
}

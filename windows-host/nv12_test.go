package main

import (
	"bytes"
	"testing"
)

func scalarBGRAToNV12Ref(bgra []byte, srcW, srcH, srcStride int, dst []byte, dstW, dstH int) {
	uvBase := dstW * dstH
	if srcW == dstW && srcH == dstH {
		for y := 0; y < dstH; y += 2 {
			sRow0 := bgra[y*srcStride:]
			sRow1 := bgra[(y+1)*srcStride:]
			yRow0 := dst[y*dstW:]
			yRow1 := dst[(y+1)*dstW:]
			uvRow := dst[uvBase+(y>>1)*dstW:]
			for x := 0; x < dstW; x += 2 {
				o00 := x * 4
				b00, g00, r00 := int(sRow0[o00]), int(sRow0[o00+1]), int(sRow0[o00+2])
				b01, g01, r01 := int(sRow0[o00+4]), int(sRow0[o00+5]), int(sRow0[o00+6])
				b10, g10, r10 := int(sRow1[o00]), int(sRow1[o00+1]), int(sRow1[o00+2])
				b11, g11, r11 := int(sRow1[o00+4]), int(sRow1[o00+5]), int(sRow1[o00+6])

				yRow0[x] = clampByte(((47*r00 + 157*g00 + 16*b00 + 128) >> 8) + 16)
				yRow0[x+1] = clampByte(((47*r01 + 157*g01 + 16*b01 + 128) >> 8) + 16)
				yRow1[x] = clampByte(((47*r10 + 157*g10 + 16*b10 + 128) >> 8) + 16)
				yRow1[x+1] = clampByte(((47*r11 + 157*g11 + 16*b11 + 128) >> 8) + 16)

				rAvg := (r00 + r01 + r10 + r11 + 2) >> 2
				gAvg := (g00 + g01 + g10 + g11 + 2) >> 2
				bAvg := (b00 + b01 + b10 + b11 + 2) >> 2
				uvRow[x] = clampByte(((-26*rAvg - 87*gAvg + 112*bAvg + 128) >> 8) + 128)
				uvRow[x+1] = clampByte(((112*rAvg - 102*gAvg - 10*bAvg + 128) >> 8) + 128)
			}
		}
		return
	}

	xMap := make([]int, dstW)
	for x := 0; x < dstW; x++ {
		sx := (x * srcW) / dstW
		if sx >= srcW {
			sx = srcW - 1
		}
		xMap[x] = sx * 4
	}
	for y := 0; y < dstH; y++ {
		sy := (y * srcH) / dstH
		if sy >= srcH {
			sy = srcH - 1
		}
		sRow := bgra[sy*srcStride:]
		yRow := dst[y*dstW:]
		if y&1 == 0 {
			uvRow := dst[uvBase+(y>>1)*dstW:]
			for x := 0; x < dstW; x += 2 {
				o0 := xMap[x]
				b0, g0, r0 := int(sRow[o0]), int(sRow[o0+1]), int(sRow[o0+2])
				o1 := xMap[x+1]
				b1, g1, r1 := int(sRow[o1]), int(sRow[o1+1]), int(sRow[o1+2])

				yRow[x] = clampByte(((47*r0 + 157*g0 + 16*b0 + 128) >> 8) + 16)
				yRow[x+1] = clampByte(((47*r1 + 157*g1 + 16*b1 + 128) >> 8) + 16)
				rAvg := (r0 + r1 + 1) >> 1
				gAvg := (g0 + g1 + 1) >> 1
				bAvg := (b0 + b1 + 1) >> 1
				uvRow[x] = clampByte(((-26*rAvg - 87*gAvg + 112*bAvg + 128) >> 8) + 128)
				uvRow[x+1] = clampByte(((112*rAvg - 102*gAvg - 10*bAvg + 128) >> 8) + 128)
			}
		} else {
			for x := 0; x < dstW; x++ {
				o := xMap[x]
				b, g, r := int(sRow[o]), int(sRow[o+1]), int(sRow[o+2])
				yRow[x] = clampByte(((47*r + 157*g + 16*b + 128) >> 8) + 16)
			}
		}
	}
}

func makeTestBGRA(srcW, srcH, stride int) []byte {
	buf := make([]byte, srcH*stride)
	for y := 0; y < srcH; y++ {
		for x := 0; x < srcW; x++ {
			o := y*stride + x*4
			buf[o] = byte((x*7 + y*13) & 0xff)
			buf[o+1] = byte((x*11 + y*3 + 50) & 0xff)
			buf[o+2] = byte((x*5 + y*17 + 120) & 0xff)
			buf[o+3] = 0xff
		}
	}
	return buf
}

func TestNV12ParallelMatchesScalarReference(t *testing.T) {
	cases := []struct {
		name               string
		srcW, srcH, stride int
		dstW, dstH         int
	}{
		{name: "same-size-padded-stride", srcW: 256, srcH: 144, stride: 256*4 + 128, dstW: 256, dstH: 144},
		{name: "scale-3440x1440-to-2560x1070", srcW: 3440, srcH: 1440, stride: 3440*4 + 64, dstW: 2560, dstH: 1070},
		{name: "scale-640x360-to-320x180", srcW: 640, srcH: 360, stride: 640 * 4, dstW: 320, dstH: 180},
		{name: "scale-1920x1080-to-1280x720", srcW: 1920, srcH: 1080, stride: 1920*4 + 256, dstW: 1280, dstH: 720},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			bgra := makeTestBGRA(tc.srcW, tc.srcH, tc.stride)
			want := make([]byte, tc.dstW*tc.dstH*3/2)
			got := make([]byte, tc.dstW*tc.dstH*3/2)

			scalarBGRAToNV12Ref(bgra, tc.srcW, tc.srcH, tc.stride, want, tc.dstW, tc.dstH)
			conv := NewNV12Converter(tc.srcW, tc.srcH, tc.dstW, tc.dstH)
			conv.Convert(bgra, tc.stride, got)

			if !bytes.Equal(got, want) {
				for i := range want {
					if got[i] != want[i] {
						t.Fatalf("mismatch at byte %d: got %d want %d", i, got[i], want[i])
					}
				}
			}

			gotWrapper := make([]byte, tc.dstW*tc.dstH*3/2)
			BGRAToNV12Rec709(bgra, tc.srcW, tc.srcH, tc.stride, gotWrapper, tc.dstW, tc.dstH)
			if !bytes.Equal(gotWrapper, want) {
				t.Fatalf("BGRAToNV12Rec709 wrapper did not match scalar reference")
			}
		})
	}
}

func TestDrawNV12CursorBoundsSafe(t *testing.T) {
	const w, h = 64, 48
	nv12 := make([]byte, w*h*3/2)
	for i := range nv12 {
		nv12[i] = 100
	}

	// Completely off-screen and edge-clipping positions must never panic.
	positions := [][2]int{
		{-100, -100}, {-6, -9}, {0, 0}, {w - 4, h - 5}, {w, h}, {w + 50, h + 50},
	}
	for _, pos := range positions {
		DrawNV12Cursor(nv12, w, h, pos[0], pos[1])
	}

	// Verify cursor border/fill and neutral UV are written at (10, 10).
	clean := make([]byte, w*h*3/2)
	for i := range clean {
		clean[i] = 100
	}
	DrawNV12Cursor(clean, w, h, 10, 10)
	if got := clean[10*w+10]; got != 16 {
		t.Fatalf("expected border pixel Y=16 at (10,10), got %d", got)
	}
	if got := clean[12*w+11]; got != 235 {
		t.Fatalf("expected fill pixel Y=235 at (11,12), got %d", got)
	}
	uvBase := w * h
	uvIdx := uvBase + (10>>1)*w + (10 &^ 1)
	if clean[uvIdx] != 128 || clean[uvIdx+1] != 128 {
		t.Fatalf("expected neutral UV (128,128), got (%d,%d)", clean[uvIdx], clean[uvIdx+1])
	}

	// Short slice must be safely ignored.
	DrawNV12Cursor(nil, w, h, 0, 0)
	DrawNV12Cursor(make([]byte, 10), w, h, 0, 0)
}

func TestCursorSpansAndClipping(t *testing.T) {
	for _, scale := range []int{1, 2} {
		spans := buildArrowCursorSpans(scale)
		if len(spans) == 0 {
			t.Fatalf("buildArrowCursorSpans(%d) returned empty slice", scale)
		}
		for _, sp := range spans {
			wantLen := (sp.x1 - sp.x0) * 4
			if sp.x1 <= sp.x0 || len(sp.bgra) != wantLen {
				t.Fatalf("scale=%d invalid span %+v (len=%d want=%d)", scale, sp, len(sp.bgra), wantLen)
			}
		}
	}
	if len(buildArrowCursorSpans(2)) != 2*len(buildArrowCursorSpans(1)) {
		t.Fatal("expected scale=2 to double span count")
	}

	sp := bgraCursorSpan{
		dy:   2,
		x0:   1,
		x1:   5,
		bgra: []byte{0, 0, 0, 255, 10, 10, 10, 255, 20, 20, 20, 255, 30, 30, 30, 255},
	}
	l, top, r, bot, px, ok := clipCursorSpan(sp, 10, 20, 100, 100)
	if !ok || l != 11 || top != 22 || r != 15 || bot != 23 || len(px) != 16 {
		t.Fatalf("inside clip got ok=%v (%d,%d)-(%d,%d) len=%d", ok, l, top, r, bot, len(px))
	}
	// Left edge clip.
	l, top, r, bot, px, ok = clipCursorSpan(sp, -3, 20, 100, 100)
	if !ok || l != 0 || top != 22 || r != 2 || bot != 23 || len(px) != 8 || px[0] != 20 {
		t.Fatalf("left clip got ok=%v (%d,%d)-(%d,%d) len=%d px0=%v", ok, l, top, r, bot, len(px), px)
	}
	// Right edge clip.
	l, top, r, bot, px, ok = clipCursorSpan(sp, 97, 20, 100, 100)
	if !ok || l != 98 || top != 22 || r != 100 || bot != 23 || len(px) != 8 || px[4] != 10 {
		t.Fatalf("right clip got ok=%v (%d,%d)-(%d,%d) len=%d px=%v", ok, l, top, r, bot, len(px), px)
	}
	// Top/bottom/completely outside/invalid image dimensions.
	for _, tc := range [][4]int{{10, -3, 100, 100}, {10, 98, 100, 100}, {-20, 20, 100, 100}, {100, 20, 100, 100}, {10, 20, 0, 100}, {10, 20, 100, 0}} {
		if _, _, _, _, _, ok := clipCursorSpan(sp, tc[0], tc[1], tc[2], tc[3]); ok {
			t.Fatalf("expected clip out of bounds for %v", tc)
		}
	}
}

func BenchmarkBGRAToNV12_1440p(b *testing.B) {
	const w, h = 2560, 1440
	stride := w * 4
	bgra := makeTestBGRA(w, h, stride)
	dst := make([]byte, w*h*3/2)
	conv := NewNV12Converter(w, h, w, h)
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		conv.Convert(bgra, stride, dst)
	}
}

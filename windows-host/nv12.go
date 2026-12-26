package main

import (
	"runtime"
	"sync"
)

func OutputSize(srcW, srcH, maxW, maxH int) (int, int) {
	if srcW < 2 || srcH < 2 || maxW < 2 || maxH < 2 {
		return 0, 0
	}
	scaleW := float64(maxW) / float64(srcW)
	scaleH := float64(maxH) / float64(srcH)
	scale := scaleW
	if scaleH < scale {
		scale = scaleH
	}
	if scale > 1.0 {
		scale = 1.0
	}
	w := int(float64(srcW)*scale) / 2 * 2
	h := int(float64(srcH)*scale) / 2 * 2
	if w > maxW {
		w = maxW / 2 * 2
	}
	if h > maxH {
		h = maxH / 2 * 2
	}
	if w < 2 || h < 2 {
		return 0, 0
	}
	return w, h
}

// NV12Converter converts top-down 32-bit BGRA frames into packed Rec.709 video-range NV12
// using precomputed coordinate maps and multi-core horizontal banding with zero per-frame allocations.
type NV12Converter struct {
	srcW, srcH int
	dstW, dstH int
	sameSize   bool
	xMap       []int
	yMap       []int
	workers    int
}

func NewNV12Converter(srcW, srcH, dstW, dstH int) *NV12Converter {
	w := runtime.GOMAXPROCS(0)
	if w > 8 {
		w = 8
	}
	if w < 1 {
		w = 1
	}
	c := &NV12Converter{
		srcW:     srcW,
		srcH:     srcH,
		dstW:     dstW,
		dstH:     dstH,
		sameSize: srcW == dstW && srcH == dstH,
		workers:  w,
	}
	if !c.sameSize && srcW > 0 && srcH > 0 && dstW > 0 && dstH > 0 {
		c.xMap = make([]int, dstW)
		for x := 0; x < dstW; x++ {
			sx := (x * srcW) / dstW
			if sx >= srcW {
				sx = srcW - 1
			}
			c.xMap[x] = sx * 4
		}
		c.yMap = make([]int, dstH)
		for y := 0; y < dstH; y++ {
			sy := (y * srcH) / dstH
			if sy >= srcH {
				sy = srcH - 1
			}
			c.yMap[y] = sy
		}
	}
	return c
}

// Convert converts bgra (stride >= srcW*4) into dst (Y: dstW*dstH, UV: dstW*(dstH/2)).
func (c *NV12Converter) Convert(bgra []byte, srcStride int, dst []byte) {
	dstW := c.dstW &^ 1
	dstH := c.dstH &^ 1
	if c.srcW < 2 || c.srcH < 2 || dstW < 2 || dstH < 2 {
		return
	}
	rowBytes := c.srcW * 4
	if srcStride < rowBytes {
		return
	}
	if len(bgra) < (c.srcH-1)*srcStride+rowBytes {
		return
	}
	uvBase := dstW * dstH
	if len(dst) < uvBase+(dstH>>1)*dstW {
		return
	}

	workers := c.workers
	if workers > 1 && dstW*dstH >= 64*64 {
		pairs := dstH >> 1
		if workers > pairs {
			workers = pairs
		}
		pairsPerWorker := (pairs + workers - 1) / workers
		var wg sync.WaitGroup
		for i := 1; i < workers; i++ {
			yStart := (i * pairsPerWorker) << 1
			if yStart >= dstH {
				break
			}
			yEnd := ((i + 1) * pairsPerWorker) << 1
			if yEnd > dstH {
				yEnd = dstH
			}
			wg.Add(1)
			go func(ys, ye int) {
				defer wg.Done()
				c.convertBand(bgra, srcStride, dst, dstW, uvBase, ys, ye)
			}(yStart, yEnd)
		}
		yEnd0 := pairsPerWorker << 1
		if yEnd0 > dstH {
			yEnd0 = dstH
		}
		c.convertBand(bgra, srcStride, dst, dstW, uvBase, 0, yEnd0)
		wg.Wait()
		return
	}

	c.convertBand(bgra, srcStride, dst, dstW, uvBase, 0, dstH)
}

func (c *NV12Converter) convertBand(bgra []byte, srcStride int, dst []byte, dstW, uvBase, yStart, yEnd int) {
	// ITU-R BT.709 video-range fixed-point (scale 256):
	// Y  =  (( 47*R + 157*G +  16*B + 128) >> 8) + 16
	// Cb =  ((-26*R -  87*G + 112*B + 128) >> 8) + 128
	// Cr =  ((112*R - 102*G -  10*B + 128) >> 8) + 128
	if c.sameSize {
		rowBytes := dstW * 4
		for y := yStart; y < yEnd; y += 2 {
			off0 := y * srcStride
			off1 := (y + 1) * srcStride
			sRow0 := bgra[off0 : off0+rowBytes]
			sRow1 := bgra[off1 : off1+rowBytes]
			yRow0 := dst[y*dstW : (y+1)*dstW]
			yRow1 := dst[(y+1)*dstW : (y+2)*dstW]
			uvOff := uvBase + (y>>1)*dstW
			uvRow := dst[uvOff : uvOff+dstW]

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

	xMap := c.xMap[:dstW]
	yMap := c.yMap
	srcRowBytes := c.srcW * 4
	for y := yStart; y < yEnd; y++ {
		sy := yMap[y]
		sOff := sy * srcStride
		sRow := bgra[sOff : sOff+srcRowBytes]
		yRow := dst[y*dstW : (y+1)*dstW]
		if y&1 == 0 {
			uvOff := uvBase + (y>>1)*dstW
			uvRow := dst[uvOff : uvOff+dstW]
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

// BGRAToNV12Rec709 converts a top-down 32-bit BGRA bitmap (4 bytes/px, srcStride >= srcW*4)
// into a packed Rec.709 video-range NV12 frame (Y: dstW*dstH, UV: dstW*(dstH/2)).
func BGRAToNV12Rec709(bgra []byte, srcW, srcH, srcStride int, dst []byte, dstW, dstH int) {
	NewNV12Converter(srcW, srcH, dstW, dstH).Convert(bgra, srcStride, dst)
}

var nv12ArrowCursor = [18]string{
	"#           ",
	"##          ",
	"#.#         ",
	"#..#        ",
	"#...#       ",
	"#....#      ",
	"#.....#     ",
	"#......#    ",
	"#.......#   ",
	"#........#  ",
	"#.........# ",
	"#......#####",
	"#...#..#    ",
	"#..# #..#   ",
	"#.#  #..#   ",
	"##    #..#  ",
	"#     #..#  ",
	"       ##   ",
}

// DrawNV12Cursor composites a crisp 12x18 black-outlined white pointer directly into an NV12 frame.
func DrawNV12Cursor(nv12 []byte, w, h, x, y int) {
	if w < 2 || h < 2 {
		return
	}
	uvBase := w * h
	need := uvBase + (h>>1)*w
	if len(nv12) < need {
		return
	}
	for dy, row := range nv12ArrowCursor {
		py := y + dy
		if py < 0 || py >= h {
			continue
		}
		yOff := py * w
		uvRow := uvBase + (py>>1)*w
		for dx := 0; dx < len(row); dx++ {
			ch := row[dx]
			if ch == ' ' {
				continue
			}
			px := x + dx
			if px < 0 || px >= w {
				continue
			}
			if ch == '#' {
				nv12[yOff+px] = 16
			} else {
				nv12[yOff+px] = 235
			}
			uvCol := px &^ 1
			if uvRow+uvCol+1 < need {
				nv12[uvRow+uvCol] = 128
				nv12[uvRow+uvCol+1] = 128
			}
		}
	}
}

type bgraCursorSpan struct {
	dy   int
	x0   int
	x1   int
	bgra []byte
}

func buildArrowCursorSpans(scale int) []bgraCursorSpan {
	if scale < 1 {
		scale = 1
	}
	var spans []bgraCursorSpan
	for dy, row := range nv12ArrowCursor {
		for x := 0; x < len(row); {
			if row[x] == ' ' {
				x++
				continue
			}
			x0 := x
			for x < len(row) && row[x] != ' ' {
				x++
			}
			x1 := x
			buf := make([]byte, (x1-x0)*scale*4)
			off := 0
			for col := x0; col < x1; col++ {
				var c byte = 255
				if row[col] == '#' {
					c = 0
				}
				for s := 0; s < scale; s++ {
					buf[off] = c
					buf[off+1] = c
					buf[off+2] = c
					buf[off+3] = 255
					off += 4
				}
			}
			for sy := 0; sy < scale; sy++ {
				spans = append(spans, bgraCursorSpan{
					dy:   dy*scale + sy,
					x0:   x0 * scale,
					x1:   x1 * scale,
					bgra: buf,
				})
			}
		}
	}
	return spans
}

func clipCursorSpan(span bgraCursorSpan, px, py, imgW, imgH int) (left, top, right, bottom uint32, pixels []byte, ok bool) {
	if imgW <= 0 || imgH <= 0 || span.x1 <= span.x0 || len(span.bgra) != (span.x1-span.x0)*4 {
		return 0, 0, 0, 0, nil, false
	}
	y := py + span.dy
	if y < 0 || y >= imgH {
		return 0, 0, 0, 0, nil, false
	}
	l := px + span.x0
	r := px + span.x1
	skipLeft := 0
	if l < 0 {
		skipLeft = -l
		l = 0
	}
	if r > imgW {
		r = imgW
	}
	if r <= l {
		return 0, 0, 0, 0, nil, false
	}
	byteStart := skipLeft * 4
	byteEnd := byteStart + (r-l)*4
	if byteStart < 0 || byteEnd > len(span.bgra) {
		return 0, 0, 0, 0, nil, false
	}
	return uint32(l), uint32(y), uint32(r), uint32(y + 1), span.bgra[byteStart:byteEnd], true
}

func clampByte(v int) byte {
	if v < 0 {
		return 0
	}
	if v > 255 {
		return 255
	}
	return byte(v)
}

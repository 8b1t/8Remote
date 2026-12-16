package main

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

// BGRAToNV12Rec709 converts a top-down 32-bit BGRA bitmap (4 bytes/px, srcStride >= srcW*4)
// into a packed Rec.709 video-range NV12 frame (Y: dstW*dstH, UV: dstW*(dstH/2)).
func BGRAToNV12Rec709(bgra []byte, srcW, srcH, srcStride int, dst []byte, dstW, dstH int) {
	// ITU-R BT.709 video-range fixed-point (scale 256):
	// Y  =  (( 47*R + 157*G +  16*B + 128) >> 8) + 16
	// Cb =  ((-26*R -  87*G + 112*B + 128) >> 8) + 128
	// Cr =  ((112*R - 102*G -  10*B + 128) >> 8) + 128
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

func clampByte(v int) byte {
	if v < 0 {
		return 0
	}
	if v > 255 {
		return 255
	}
	return byte(v)
}

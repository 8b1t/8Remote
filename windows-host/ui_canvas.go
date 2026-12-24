package main

import (
	"bytes"
	"image"
	"image/png"
	"math"
)

type uiColor struct {
	R, G, B, A uint8
}

func rgb(r, g, b uint8) uiColor        { return uiColor{R: r, G: g, B: b, A: 255} }
func rgba(r, g, b, a uint8) uiColor    { return uiColor{R: r, G: g, B: b, A: a} }
func (c uiColor) colorRef() uint32     { return uint32(c.R) | uint32(c.G)<<8 | uint32(c.B)<<16 }
func (c uiColor) withAlpha(a uint8) uiColor { return uiColor{R: c.R, G: c.G, B: c.B, A: a} }

var (
	colCanvas        = rgb(13, 15, 19)    // #0D0F13
	colCard          = rgb(22, 24, 31)    // #16181F
	colCardBorder    = rgb(38, 42, 54)    // #262A36
	colInset         = rgb(28, 32, 43)    // #1C202B
	colInsetHover    = rgb(35, 40, 54)    // #232836
	colWell          = rgb(14, 16, 21)    // #0E1015
	colDivider       = rgb(35, 39, 51)    // #232733
	colAccent        = rgb(37, 99, 254)   // #2563FE
	colAccentHover   = rgb(59, 117, 255)  // #3B75FF
	colAccentDeep    = rgb(14, 52, 189)   // #0E34BD
	colAccentSoft    = rgba(37, 99, 254, 42)
	colAccentTint    = rgb(107, 158, 255) // #6B9EFF
	colLive          = rgb(34, 197, 94)   // #22C55E
	colLiveSoft      = rgba(34, 197, 94, 42)
	colAttention     = rgb(245, 158, 11)  // #F59E0B
	colAttentionSoft = rgba(245, 158, 11, 44)
	colTrackOff      = rgb(42, 48, 64)    // #2A3040
	colTrackOffHover = rgb(52, 59, 78)    // #343B4E
	colTextPrimary   = rgb(241, 245, 249) // #F1F5F9
	colTextSecondary = rgb(148, 163, 184) // #94A3B8
	colTextMuted     = rgb(100, 116, 139) // #64748B
	colStopBg        = rgb(32, 37, 49)    // #202531
	colStopBgHover   = rgb(42, 48, 63)    // #2A303F
	colStopBorder    = rgb(56, 63, 82)    // #383F52
	colEmblem        = rgb(44, 52, 70)    // #2C3446
	colWhite         = rgb(255, 255, 255)
	colBlack         = rgb(0, 0, 0)
)

type uiCanvas struct {
	W, H int
	Pix  []byte // top-down BGRA, stride W*4
}

func newUICanvas(w, h int) *uiCanvas {
	return &uiCanvas{W: w, H: h, Pix: make([]byte, w*h*4)}
}

func (c *uiCanvas) Clear(col uiColor) {
	b, g, r, a := col.B, col.G, col.R, col.A
	pix := c.Pix
	total := c.W * c.H * 4
	for i := 0; i < total; i += 4 {
		pix[i] = b
		pix[i+1] = g
		pix[i+2] = r
		pix[i+3] = a
	}
}

func (c *uiCanvas) blendPixel(x, y int, col uiColor, cov float64) {
	if x < 0 || y < 0 || x >= c.W || y >= c.H || cov <= 0 {
		return
	}
	if cov > 1 {
		cov = 1
	}
	sa := (float64(col.A) / 255.0) * cov
	if sa <= 0 {
		return
	}
	off := (y*c.W + x) * 4
	if sa >= 0.999 {
		c.Pix[off] = col.B
		c.Pix[off+1] = col.G
		c.Pix[off+2] = col.R
		c.Pix[off+3] = 255
		return
	}
	inv := 1.0 - sa
	c.Pix[off] = uint8(float64(col.B)*sa + float64(c.Pix[off])*inv + 0.5)
	c.Pix[off+1] = uint8(float64(col.G)*sa + float64(c.Pix[off+1])*inv + 0.5)
	c.Pix[off+2] = uint8(float64(col.R)*sa + float64(c.Pix[off+2])*inv + 0.5)
	c.Pix[off+3] = 255
}

func (c *uiCanvas) FillRect(x, y, w, h int, col uiColor) {
	if w <= 0 || h <= 0 {
		return
	}
	x0, y0 := max(0, x), max(0, y)
	x1, y1 := min(c.W, x+w), min(c.H, y+h)
	for py := y0; py < y1; py++ {
		if col.A == 255 {
			row := py * c.W * 4
			for px := x0; px < x1; px++ {
				off := row + px*4
				c.Pix[off] = col.B
				c.Pix[off+1] = col.G
				c.Pix[off+2] = col.R
				c.Pix[off+3] = 255
			}
		} else {
			for px := x0; px < x1; px++ {
				c.blendPixel(px, py, col, 1)
			}
		}
	}
}

func roundedRectSDF(px, py, cx, cy, halfW, halfH, r float64) float64 {
	dx := math.Abs(px-cx) - (halfW - r)
	dy := math.Abs(py-cy) - (halfH - r)
	ox, oy := math.Max(dx, 0), math.Max(dy, 0)
	outside := math.Hypot(ox, oy)
	inside := math.Min(math.Max(dx, dy), 0)
	return outside + inside - r
}

func lerpColor(a, b uiColor, t float64) uiColor {
	if t <= 0 {
		return a
	}
	if t >= 1 {
		return b
	}
	return uiColor{
		R: uint8(float64(a.R) + (float64(b.R)-float64(a.R))*t + 0.5),
		G: uint8(float64(a.G) + (float64(b.G)-float64(a.G))*t + 0.5),
		B: uint8(float64(a.B) + (float64(b.B)-float64(a.B))*t + 0.5),
		A: uint8(float64(a.A) + (float64(b.A)-float64(a.A))*t + 0.5),
	}
}

func clampRadius(w, h, r int) float64 {
	rf := float64(r)
	if rf < 0 {
		rf = 0
	}
	lim := math.Min(float64(w), float64(h)) * 0.5
	if rf > lim {
		rf = lim
	}
	return rf
}

func (c *uiCanvas) FillRoundedRect(x, y, w, h, r int, col uiColor) {
	c.FillRoundedRectGradientV(x, y, w, h, r, col, col)
}

func (c *uiCanvas) FillRoundedRectGradientV(x, y, w, h, r int, top, bottom uiColor) {
	if w <= 0 || h <= 0 {
		return
	}
	rf := clampRadius(w, h, r)
	cx := float64(x) + float64(w)*0.5
	cy := float64(y) + float64(h)*0.5
	hw := float64(w) * 0.5
	hh := float64(h) * 0.5
	x0, y0 := max(0, x-1), max(0, y-1)
	x1, y1 := min(c.W, x+w+1), min(c.H, y+h+1)
	isSolid := top == bottom
	for py := y0; py < y1; py++ {
		col := top
		if !isSolid && h > 1 {
			t := (float64(py) - float64(y)) / float64(h-1)
			col = lerpColor(top, bottom, t)
		}
		fy := float64(py) + 0.5
		for px := x0; px < x1; px++ {
			sdf := roundedRectSDF(float64(px)+0.5, fy, cx, cy, hw, hh, rf)
			if sdf <= -0.5 {
				c.blendPixel(px, py, col, 1)
			} else if sdf < 0.5 {
				c.blendPixel(px, py, col, 0.5-sdf)
			}
		}
	}
}

func (c *uiCanvas) StrokeRoundedRect(x, y, w, h, r int, col uiColor) {
	if w <= 0 || h <= 0 {
		return
	}
	rf := clampRadius(w, h, r)
	cx := float64(x) + float64(w)*0.5
	cy := float64(y) + float64(h)*0.5
	hw := float64(w) * 0.5
	hh := float64(h) * 0.5
	x0, y0 := max(0, x-1), max(0, y-1)
	x1, y1 := min(c.W, x+w+1), min(c.H, y+h+1)
	for py := y0; py < y1; py++ {
		fy := float64(py) + 0.5
		for px := x0; px < x1; px++ {
			sdf := roundedRectSDF(float64(px)+0.5, fy, cx, cy, hw, hh, rf)
			dist := math.Abs(sdf + 0.5)
			if dist < 1.0 {
				c.blendPixel(px, py, col, 1.0-dist)
			}
		}
	}
}

func (c *uiCanvas) FillCircle(cx, cy, radius float64, col uiColor) {
	x0 := max(0, int(math.Floor(cx-radius-1)))
	y0 := max(0, int(math.Floor(cy-radius-1)))
	x1 := min(c.W, int(math.Ceil(cx+radius+1)))
	y1 := min(c.H, int(math.Ceil(cy+radius+1)))
	for py := y0; py < y1; py++ {
		fy := float64(py) + 0.5
		for px := x0; px < x1; px++ {
			d := math.Hypot(float64(px)+0.5-cx, fy-cy) - radius
			if d <= -0.5 {
				c.blendPixel(px, py, col, 1)
			} else if d < 0.5 {
				c.blendPixel(px, py, col, 0.5-d)
			}
		}
	}
}

func (c *uiCanvas) StrokeCircle(cx, cy, radius, thickness float64, col uiColor) {
	half := thickness * 0.5
	x0 := max(0, int(math.Floor(cx-radius-half-1)))
	y0 := max(0, int(math.Floor(cy-radius-half-1)))
	x1 := min(c.W, int(math.Ceil(cx+radius+half+1)))
	y1 := min(c.H, int(math.Ceil(cy+radius+half+1)))
	for py := y0; py < y1; py++ {
		fy := float64(py) + 0.5
		for px := x0; px < x1; px++ {
			d := math.Abs(math.Hypot(float64(px)+0.5-cx, fy-cy)-radius) - half
			if d <= -0.5 {
				c.blendPixel(px, py, col, 1)
			} else if d < 0.5 {
				c.blendPixel(px, py, col, 0.5-d)
			}
		}
	}
}

func (c *uiCanvas) DrawStatusDot(cx, cy, size float64, phase HostPhase) {
	switch phase {
	case PhaseStreaming:
		c.FillCircle(cx, cy, size*0.5, colLiveSoft)
		c.FillCircle(cx, cy, size*0.24, colLive)
	case PhaseStarting, PhaseWaiting:
		c.FillCircle(cx, cy, size*0.5, colAccentSoft)
		c.FillCircle(cx, cy, size*0.24, colAccent)
	case PhaseError:
		c.FillCircle(cx, cy, size*0.5, colAttentionSoft)
		c.FillCircle(cx, cy, size*0.24, colAttention)
	default:
		c.StrokeCircle(cx, cy, size*0.28, math.Max(1.5, size*0.10), colTextMuted)
	}
}

// DrawBrandMark paints the 8Remote blue gradient rounded square and SDF-drawn white "8".
func (c *uiCanvas) DrawBrandMark(x, y, size int) {
	r := int(math.Round(float64(size) * 0.26))
	c.FillRoundedRectGradientV(x, y, size, size, r, colAccent, colAccentDeep)
	cx := float64(x) + float64(size)*0.5
	cy := float64(y) + float64(size)*0.5
	stroke := math.Max(1.8, float64(size)*0.115)
	topR := float64(size) * 0.14
	botR := float64(size) * 0.175
	c.StrokeCircle(cx, cy-botR*0.76, topR, stroke, colWhite)
	c.StrokeCircle(cx, cy+topR*0.92, botR, stroke, colWhite)
}

func (c *uiCanvas) DrawToggle(x, y, w, h int, on, hovered bool) {
	r := h / 2
	track := colTrackOff
	if on {
		track = colAccent
		if hovered {
			track = colAccentHover
		}
	} else if hovered {
		track = colTrackOffHover
	}
	c.FillRoundedRect(x, y, w, h, r, track)
	pad := math.Max(2.0, float64(h)*0.125)
	knobR := float64(h)*0.5 - pad
	kx := float64(x) + pad + knobR
	if on {
		kx = float64(x+w) - pad - knobR
	}
	ky := float64(y) + float64(h)*0.5
	c.FillCircle(kx, ky+1.0, knobR, rgba(0, 0, 0, 56))
	c.FillCircle(kx, ky, knobR, colWhite)
}

// DrawQRCard renders an integer-module-aligned black-on-white QR card with >= 4-module quiet zone.
func (c *uiCanvas) DrawQRCard(x, y, size int, matrix [][]bool) {
	r := max(6, size/16)
	c.FillRoundedRect(x, y, size, size, r, colWhite)
	n := len(matrix)
	if n == 0 {
		return
	}
	mod := size / (n + 8) // guarantees at least 4 modules of white quiet zone per side
	if mod < 1 {
		mod = 1
	}
	drawSize := n * mod
	ox := x + (size-drawSize)/2
	oy := y + (size-drawSize)/2
	for row := 0; row < n; row++ {
		for col := 0; col < n; col++ {
			if matrix[row][col] {
				c.FillRect(ox+col*mod, oy+row*mod, mod, mod, colBlack)
			}
		}
	}
}

// DrawPlaceholderQREmblem draws a calm geometric QR emblem for the idle right card.
func (c *uiCanvas) DrawPlaceholderQREmblem(cx, cy, size int) {
	cell := max(2, size/11)
	x0 := cx - size/2
	y0 := cy - size/2
	drawFinder := func(fx, fy int) {
		c.FillRoundedRect(fx, fy, cell*4, cell*4, max(2, cell/2), colEmblem)
		c.FillRoundedRect(fx+cell, fy+cell, cell*2, cell*2, max(1, cell/4), colWell)
	}
	drawFinder(x0, y0)
	drawFinder(x0+size-cell*4, y0)
	drawFinder(x0, y0+size-cell*4)
	// Subtle bottom-right dots matching the emblem rhythm.
	bx := x0 + size - cell*4
	by := y0 + size - cell*4
	c.FillRoundedRect(bx, by, cell*2-1, cell*2-1, max(1, cell/3), colEmblem)
	c.FillRoundedRect(bx+cell*2+1, by+cell*2+1, cell*2-1, cell*2-1, max(1, cell/3), colAccent.withAlpha(190))
	c.FillRoundedRect(bx+cell*2+1, by, cell*2-1, cell*2-1, max(1, cell/3), colEmblem.withAlpha(150))
}

func (c *uiCanvas) EncodePNG() ([]byte, error) {
	img := image.NewNRGBA(image.Rect(0, 0, c.W, c.H))
	for i := 0; i < len(c.Pix); i += 4 {
		img.Pix[i] = c.Pix[i+2]
		img.Pix[i+1] = c.Pix[i+1]
		img.Pix[i+2] = c.Pix[i]
		img.Pix[i+3] = c.Pix[i+3]
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

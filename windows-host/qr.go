package main

import (
	"errors"
	"strings"
)

// Pure-Go ISO/IEC 18004 QR Code encoder (Byte mode, Error Correction Level L, Versions 1..10).

type qrVersionSpec struct {
	version       int
	size          int
	totalBytes    int
	ecPerBlock    int
	group1Blocks  int
	group1Data    int
	group2Blocks  int
	group2Data    int
	alignCenters  []int
}

var qrVersionsL = []qrVersionSpec{
	{1, 21, 19, 7, 1, 19, 0, 0, nil},
	{2, 25, 34, 10, 1, 34, 0, 0, []int{6, 18}},
	{3, 29, 55, 15, 1, 55, 0, 0, []int{6, 22}},
	{4, 33, 80, 20, 1, 80, 0, 0, []int{6, 26}},
	{5, 37, 108, 26, 1, 108, 0, 0, []int{6, 30}},
	{6, 41, 136, 18, 2, 68, 0, 0, []int{6, 34}},
	{7, 45, 156, 20, 2, 78, 0, 0, []int{6, 22, 38}},
	{8, 49, 194, 24, 2, 97, 0, 0, []int{6, 24, 42}},
	{9, 53, 232, 30, 2, 116, 0, 0, []int{6, 26, 46}},
	{10, 57, 274, 18, 2, 68, 2, 69, []int{6, 28, 50}},
}

var (
	gfExp [512]byte
	gfLog [256]byte
)

func init() {
	x := 1
	for i := 0; i < 255; i++ {
		gfExp[i] = byte(x)
		gfLog[x] = byte(i)
		x <<= 1
		if x&0x100 != 0 {
			x ^= 0x11d
		}
	}
	for i := 255; i < 512; i++ {
		gfExp[i] = gfExp[i-255]
	}
}

func gfMul(a, b byte) byte {
	if a == 0 || b == 0 {
		return 0
	}
	return gfExp[int(gfLog[a])+int(gfLog[b])]
}

func rsGeneratorPoly(degree int) []byte {
	poly := []byte{1}
	for i := 0; i < degree; i++ {
		next := make([]byte, len(poly)+1)
		root := gfExp[i]
		for j, coef := range poly {
			next[j] ^= coef
			next[j+1] ^= gfMul(coef, root)
		}
		poly = next
	}
	return poly
}

func rsComputeEC(data []byte, ecLen int) []byte {
	gen := rsGeneratorPoly(ecLen)
	rem := make([]byte, ecLen)
	for _, b := range data {
		factor := b ^ rem[0]
		copy(rem, rem[1:])
		rem[ecLen-1] = 0
		for j := 0; j < ecLen; j++ {
			rem[j] ^= gfMul(gen[j+1], factor)
		}
	}
	return rem
}

func encodeQRMatrix(text string) ([][]bool, error) {
	payload := []byte(text)
	var spec *qrVersionSpec
	for i := range qrVersionsL {
		s := &qrVersionsL[i]
		charCountBits := 8
		if s.version >= 10 {
			charCountBits = 16
		}
		neededBits := 4 + charCountBits + len(payload)*8
		if neededBits <= s.totalBytes*8 {
			spec = s
			break
		}
	}
	if spec == nil {
		return nil, errors.New("invite too long for QR V1..V10")
	}

	bits := make([]byte, 0, spec.totalBytes*8)
	appendBits := func(val, count int) {
		for i := count - 1; i >= 0; i-- {
			bits = append(bits, byte((val>>i)&1))
		}
	}
	// Byte mode indicator (0100) + byte length + payload bytes + terminator + padding.
	appendBits(0b0100, 4)
	if spec.version >= 10 {
		appendBits(len(payload), 16)
	} else {
		appendBits(len(payload), 8)
	}
	for _, b := range payload {
		appendBits(int(b), 8)
	}
	capBits := spec.totalBytes * 8
	term := 4
	if capBits-len(bits) < term {
		term = capBits - len(bits)
	}
	appendBits(0, term)
	for len(bits)%8 != 0 {
		bits = append(bits, 0)
	}
	padBytes := []int{0xec, 0x11}
	for idx := 0; len(bits) < capBits; idx++ {
		appendBits(padBytes[idx&1], 8)
	}

	codewords := make([]byte, spec.totalBytes)
	for i := 0; i < spec.totalBytes; i++ {
		var v byte
		for b := 0; b < 8; b++ {
			v = (v << 1) | bits[i*8+b]
		}
		codewords[i] = v
	}

	// Split data codewords into RS blocks and interleave.
	var dataBlocks, ecBlocks [][]byte
	offset := 0
	for b := 0; b < spec.group1Blocks; b++ {
		blk := codewords[offset : offset+spec.group1Data]
		offset += spec.group1Data
		dataBlocks = append(dataBlocks, blk)
		ecBlocks = append(ecBlocks, rsComputeEC(blk, spec.ecPerBlock))
	}
	for b := 0; b < spec.group2Blocks; b++ {
		blk := codewords[offset : offset+spec.group2Data]
		offset += spec.group2Data
		dataBlocks = append(dataBlocks, blk)
		ecBlocks = append(ecBlocks, rsComputeEC(blk, spec.ecPerBlock))
	}

	streamBits := make([]byte, 0, (spec.totalBytes+spec.ecPerBlock*(spec.group1Blocks+spec.group2Blocks))*8)
	maxDataLen := spec.group1Data
	if spec.group2Data > maxDataLen {
		maxDataLen = spec.group2Data
	}
	for col := 0; col < maxDataLen; col++ {
		for _, blk := range dataBlocks {
			if col < len(blk) {
				for bit := 7; bit >= 0; bit-- {
					streamBits = append(streamBits, (blk[col]>>bit)&1)
				}
			}
		}
	}
	for col := 0; col < spec.ecPerBlock; col++ {
		for _, blk := range ecBlocks {
			for bit := 7; bit >= 0; bit-- {
				streamBits = append(streamBits, (blk[col]>>bit)&1)
			}
		}
	}

	n := spec.size
	modules := make([][]bool, n)
	reserved := make([][]bool, n)
	for i := 0; i < n; i++ {
		modules[i] = make([]bool, n)
		reserved[i] = make([]bool, n)
	}
	setFunc := func(r, c int, dark bool) {
		modules[r][c] = dark
		reserved[r][c] = true
	}

	drawFinder := func(r0, c0 int) {
		for dr := -1; dr <= 7; dr++ {
			for dc := -1; dc <= 7; dc++ {
				r, c := r0+dr, c0+dc
				if r < 0 || r >= n || c < 0 || c >= n {
					continue
				}
				dark := dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6 &&
					(dr == 0 || dr == 6 || dc == 0 || dc == 6 || (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4))
				setFunc(r, c, dark)
			}
		}
	}
	drawFinder(0, 0)
	drawFinder(0, n-7)
	drawFinder(n-7, 0)

	for i := 8; i < n-8; i++ {
		setFunc(6, i, i%2 == 0)
		setFunc(i, 6, i%2 == 0)
	}
	setFunc(n-8, 8, true) // Dark module

	for _, r0 := range spec.alignCenters {
		for _, c0 := range spec.alignCenters {
			if (r0 == 6 && c0 == 6) || (r0 == 6 && c0 == n-7) || (r0 == n-7 && c0 == 6) {
				continue
			}
			for dr := -2; dr <= 2; dr++ {
				for dc := -2; dc <= 2; dc++ {
					dark := dr == -2 || dr == 2 || dc == -2 || dc == 2 || (dr == 0 && dc == 0)
					setFunc(r0+dr, c0+dc, dark)
				}
			}
		}
	}

	// Reserve format info strips & optional V7+ version info blocks.
	for i := 0; i <= 8; i++ {
		if !reserved[8][i] {
			reserved[8][i] = true
		}
		if !reserved[i][8] {
			reserved[i][8] = true
		}
	}
	for i := 0; i < 8; i++ {
		reserved[8][n-1-i] = true
		if i < 7 {
			reserved[n-1-i][8] = true
		}
	}
	if spec.version >= 7 {
		vBits := bchVersionInfo(spec.version)
		for i := 0; i < 18; i++ {
			dark := ((vBits >> i) & 1) != 0
			r, c := i/3, n-11+(i%3)
			setFunc(r, c, dark)
			setFunc(c, r, dark)
		}
	}

	// Zigzag data placement.
	bitIdx := 0
	up := true
	for right := n - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		for step := 0; step < n; step++ {
			r := n - 1 - step
			if !up {
				r = step
			}
			for dx := 0; dx < 2; dx++ {
				c := right - dx
				if reserved[r][c] {
					continue
				}
				if bitIdx < len(streamBits) {
					modules[r][c] = streamBits[bitIdx] == 1
					bitIdx++
				}
			}
		}
		up = !up
	}

	bestMask := 0
	bestPenalty := 1 << 30
	for mask := 0; mask < 8; mask++ {
		cand := cloneMatrix(modules)
		applyMask(cand, reserved, mask)
		applyFormatBits(cand, mask)
		p := qrPenalty(cand)
		if p < bestPenalty {
			bestPenalty = p
			bestMask = mask
		}
	}
	applyMask(modules, reserved, bestMask)
	applyFormatBits(modules, bestMask)
	return modules, nil
}

func cloneMatrix(m [][]bool) [][]bool {
	out := make([][]bool, len(m))
	for i := range m {
		out[i] = append([]bool(nil), m[i]...)
	}
	return out
}

func applyMask(m, reserved [][]bool, mask int) {
	n := len(m)
	for r := 0; r < n; r++ {
		for c := 0; c < n; c++ {
			if reserved[r][c] {
				continue
			}
			var invert bool
			switch mask {
			case 0:
				invert = (r+c)%2 == 0
			case 1:
				invert = r%2 == 0
			case 2:
				invert = c%3 == 0
			case 3:
				invert = (r+c)%3 == 0
			case 4:
				invert = (r/2+c/3)%2 == 0
			case 5:
				invert = (r*c)%2+(r*c)%3 == 0
			case 6:
				invert = ((r*c)%2+(r*c)%3)%2 == 0
			case 7:
				invert = ((r+c)%2+(r*c)%3)%2 == 0
			}
			if invert {
				m[r][c] = !m[r][c]
			}
		}
	}
}

func applyFormatBits(m [][]bool, mask int) {
	// EC level L format indicator = 01.
	data := (0b01 << 3) | mask
	rem := data << 10
	for i := 14; i >= 10; i-- {
		if (rem>>i)&1 != 0 {
			rem ^= 0x537 << (i - 10)
		}
	}
	bits := ((data << 10) | rem) ^ 0x5412
	n := len(m)
	bit := func(pos int) bool { return ((bits >> pos) & 1) != 0 }
	// Copy 1 (around top-left finder): bits 14..9, 8, 7, 6, 5..0.
	for i := 0; i <= 5; i++ {
		m[8][i] = bit(14 - i)
	}
	m[8][7] = bit(8)
	m[8][8] = bit(7)
	m[7][8] = bit(6)
	for i := 0; i <= 5; i++ {
		m[5-i][8] = bit(5 - i)
	}
	// Copy 2 (bottom-left 7 bits 14..8; top-right 8 bits 7..0). (n-8, 8) stays dark.
	for i := 0; i < 7; i++ {
		m[n-1-i][8] = bit(14 - i)
	}
	for i := 0; i < 8; i++ {
		m[8][n-8+i] = bit(7 - i)
	}
}

func bchVersionInfo(version int) int {
	rem := version << 12
	for i := 17; i >= 12; i-- {
		if (rem>>i)&1 != 0 {
			rem ^= 0x1f25 << (i - 12)
		}
	}
	return (version << 12) | rem
}

func qrPenalty(m [][]bool) int {
	n := len(m)
	penalty := 0
	// Rule 1: runs of 5+ modules.
	for r := 0; r < n; r++ {
		runH, runV := 1, 1
		for c := 1; c < n; c++ {
			if m[r][c] == m[r][c-1] {
				runH++
				if runH == 5 {
					penalty += 3
				} else if runH > 5 {
					penalty++
				}
			} else {
				runH = 1
			}
			if m[c][r] == m[c-1][r] {
				runV++
				if runV == 5 {
					penalty += 3
				} else if runV > 5 {
					penalty++
				}
			} else {
				runV = 1
			}
		}
	}
	// Rule 2: 2x2 blocks.
	for r := 0; r < n-1; r++ {
		for c := 0; c < n-1; c++ {
			v := m[r][c]
			if m[r][c+1] == v && m[r+1][c] == v && m[r+1][c+1] == v {
				penalty += 3
			}
		}
	}
	return penalty
}

// RenderTerminalQR renders a scannable QR code with an ISO 4-module quiet zone using Unicode half blocks.
func RenderTerminalQR(text string) (string, error) {
	return renderTerminalQR(text, consoleSupportsANSI())
}

func renderTerminalQR(text string, useANSI bool) (string, error) {
	m, err := encodeQRMatrix(text)
	if err != nil {
		return "", err
	}
	n := len(m)
	quiet := 4
	total := n + quiet*2
	isDark := func(r, c int) bool {
		r -= quiet
		c -= quiet
		if r < 0 || r >= n || c < 0 || c >= n {
			return false
		}
		return m[r][c]
	}
	var sb strings.Builder
	for r := 0; r < total; r += 2 {
		if useANSI {
			// Black foreground on bright white background avoids dark line-spacing hairlines.
			sb.WriteString("\x1b[30;107m")
		}
		for c := 0; c < total; c++ {
			topDark := isDark(r, c)
			botDark := false
			if r+1 < total {
				botDark = isDark(r+1, c)
			}
			if useANSI {
				switch {
				case topDark && botDark:
					sb.WriteRune('█')
				case topDark && !botDark:
					sb.WriteRune('▀')
				case !topDark && botDark:
					sb.WriteRune('▄')
				default:
					sb.WriteRune(' ')
				}
			} else {
				switch {
				case !topDark && !botDark:
					sb.WriteRune('█')
				case !topDark && botDark:
					sb.WriteRune('▀')
				case topDark && !botDark:
					sb.WriteRune('▄')
				default:
					sb.WriteRune(' ')
				}
			}
		}
		if useANSI {
			sb.WriteString("\x1b[0m")
		}
		sb.WriteByte('\n')
	}
	return sb.String(), nil
}

package main

import "errors"

const (
	RSMaxDataShards  = 160
	RSMaxTotalShards = 255
)

var (
	rsGFExp      [512]byte
	rsGFLog      [256]byte
	rsGFMulTable [256][256]byte
)

func init() {
	// GF(2^8) with primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11d), generator 2.
	x := 1
	for i := 0; i < 255; i++ {
		rsGFExp[i] = byte(x)
		rsGFExp[i+255] = byte(x)
		rsGFLog[x] = byte(i)
		x <<= 1
		if x&0x100 != 0 {
			x ^= 0x11d
		}
	}
	for a := 0; a < 256; a++ {
		if a == 0 {
			continue
		}
		logA := int(rsGFLog[a])
		for b := 1; b < 256; b++ {
			rsGFMulTable[a][b] = rsGFExp[logA+int(rsGFLog[b])]
		}
	}
}

func rsGFMul(a, b byte) byte {
	if a == 0 || b == 0 {
		return 0
	}
	return rsGFExp[int(rsGFLog[a])+int(rsGFLog[b])]
}

func rsGFInv(a byte) byte {
	if a == 0 {
		panic("rsGFInv(0)")
	}
	return rsGFExp[255-int(rsGFLog[a])]
}

func gfMulXorSlice(dst, src []byte, coeff byte) {
	if coeff == 0 {
		return
	}
	if coeff == 1 {
		for i, b := range src {
			dst[i] ^= b
		}
		return
	}
	tbl := &rsGFMulTable[coeff]
	for i, b := range src {
		dst[i] ^= tbl[b]
	}
}

func rsCauchyCoeff(dataCount, parityRow, dataCol int) byte {
	return rsGFInv(byte(dataCount+parityRow) ^ byte(dataCol))
}

// RSEncodeParity generates parityCount systematic Cauchy Reed-Solomon parity shards
// of length shardLen over GF(2^8). Trailing bytes beyond a short last data shard are
// treated as zero.
func RSEncodeParity(dataShards [][]byte, parityCount, shardLen int) ([][]byte, error) {
	dataCount := len(dataShards)
	if dataCount < 1 || dataCount > RSMaxDataShards || parityCount < 1 || dataCount+parityCount > RSMaxTotalShards || shardLen <= 0 {
		return nil, errors.New("invalid RS-FEC encode parameters")
	}
	for c := 0; c < dataCount; c++ {
		if len(dataShards[c]) > shardLen {
			return nil, errors.New("RS-FEC data shard exceeds shardLen")
		}
	}
	parities := make([][]byte, parityCount)
	for r := 0; r < parityCount; r++ {
		p := make([]byte, shardLen)
		for c := 0; c < dataCount; c++ {
			if len(dataShards[c]) == 0 {
				continue
			}
			gfMulXorSlice(p, dataShards[c], rsCauchyCoeff(dataCount, r, c))
		}
		parities[r] = p
	}
	return parities, nil
}

func gfInvertMatrix(mat [][]byte) ([][]byte, error) {
	n := len(mat)
	work := make([][]byte, n)
	inv := make([][]byte, n)
	for i := 0; i < n; i++ {
		row := make([]byte, n)
		copy(row, mat[i])
		work[i] = row
		ir := make([]byte, n)
		ir[i] = 1
		inv[i] = ir
	}
	for col := 0; col < n; col++ {
		pivot := -1
		for r := col; r < n; r++ {
			if work[r][col] != 0 {
				pivot = r
				break
			}
		}
		if pivot < 0 {
			return nil, errors.New("singular RS-FEC matrix")
		}
		if pivot != col {
			work[col], work[pivot] = work[pivot], work[col]
			inv[col], inv[pivot] = inv[pivot], inv[col]
		}
		scale := rsGFInv(work[col][col])
		if scale != 1 {
			tbl := &rsGFMulTable[scale]
			for j := 0; j < n; j++ {
				work[col][j] = tbl[work[col][j]]
				inv[col][j] = tbl[inv[col][j]]
			}
		}
		for r := 0; r < n; r++ {
			if r == col {
				continue
			}
			factor := work[r][col]
			if factor == 0 {
				continue
			}
			gfMulXorSlice(work[r], work[col], factor)
			gfMulXorSlice(inv[r], inv[col], factor)
		}
	}
	return inv, nil
}

// RSDecode reconstructs missing data shards from any dataCount present shards
// (data + parity) and returns the assembled payload of length totalBytes.
func RSDecode(shards [][]byte, dataCount, parityCount, shardLen, totalBytes int) ([]byte, error) {
	totalShards := dataCount + parityCount
	if dataCount < 1 || dataCount > RSMaxDataShards || parityCount < 0 || totalShards > RSMaxTotalShards ||
		shardLen <= 0 || totalBytes <= 0 || totalBytes > dataCount*shardLen || len(shards) != totalShards {
		return nil, errors.New("invalid RS-FEC decode parameters")
	}

	var missing []int
	for c := 0; c < dataCount; c++ {
		if shards[c] == nil {
			missing = append(missing, c)
		} else if len(shards[c]) > shardLen {
			return nil, errors.New("RS-FEC data shard exceeds shardLen")
		}
	}

	if len(missing) > 0 {
		e := len(missing)
		usedParities := make([]int, 0, e)
		for r := 0; r < parityCount && len(usedParities) < e; r++ {
			p := shards[dataCount+r]
			if p != nil {
				if len(p) != shardLen {
					return nil, errors.New("RS-FEC parity shard has unexpected length")
				}
				usedParities = append(usedParities, r)
			}
		}
		if len(usedParities) < e {
			return nil, errors.New("insufficient RS-FEC shards to recover")
		}

		rhs := make([][]byte, e)
		mat := make([][]byte, e)
		for i, r := range usedParities {
			buf := make([]byte, shardLen)
			copy(buf, shards[dataCount+r])
			for c := 0; c < dataCount; c++ {
				if shards[c] != nil && len(shards[c]) > 0 {
					gfMulXorSlice(buf, shards[c], rsCauchyCoeff(dataCount, r, c))
				}
			}
			rhs[i] = buf
			row := make([]byte, e)
			for j, m := range missing {
				row[j] = rsCauchyCoeff(dataCount, r, m)
			}
			mat[i] = row
		}

		inv, err := gfInvertMatrix(mat)
		if err != nil {
			return nil, err
		}

		for i, m := range missing {
			rec := make([]byte, shardLen)
			for j := 0; j < e; j++ {
				gfMulXorSlice(rec, rhs[j], inv[i][j])
			}
			expectedSize := shardLen
			if rem := totalBytes - m*shardLen; rem < expectedSize {
				expectedSize = rem
			}
			if expectedSize < 0 {
				return nil, errors.New("invalid RS-FEC trailing shard size")
			}
			shards[m] = rec[:expectedSize]
		}
	}

	out := make([]byte, 0, totalBytes)
	for c := 0; c < dataCount; c++ {
		if shards[c] == nil {
			return nil, errors.New("missing RS-FEC data shard after decode")
		}
		out = append(out, shards[c]...)
	}
	if len(out) < totalBytes {
		return nil, errors.New("RS-FEC reconstructed payload shorter than expected")
	}
	return out[:totalBytes], nil
}

// udpV2ParityCount selects adaptive RS-FEC parity depth for 8RDG v2 frames.
func udpV2ParityCount(dataShards int, isKeyframe bool, elevatedLoss bool) int {
	if dataShards <= 0 || dataShards > RSMaxDataShards {
		return 0
	}
	var p int
	switch {
	case isKeyframe:
		if dataShards == 1 {
			p = 1
		} else if dataShards <= 3 {
			p = 2
		} else {
			p = (dataShards*28 + 99) / 100
			if p < 4 {
				p = 4
			}
			if p > 48 {
				p = 48
			}
		}
	case elevatedLoss:
		if dataShards == 1 {
			p = 1
		} else {
			p = (dataShards*25 + 99) / 100
			if p < 2 {
				p = 2
			}
			if p > 36 {
				p = 36
			}
		}
	default:
		if dataShards == 1 {
			p = 0
		} else if dataShards <= 3 {
			p = 1
		} else {
			p = (dataShards*15 + 99) / 100
			if p < 2 {
				p = 2
			}
			if p > 24 {
				p = 24
			}
		}
	}
	if dataShards+p > RSMaxTotalShards {
		p = RSMaxTotalShards - dataShards
	}
	return p
}

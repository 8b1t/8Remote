package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestQRFormatBitsAndDarkModule(t *testing.T) {
	direct := ConnectionInvite{
		Host: "192.168.1.50",
		Port: 48732,
		Key:  bytes.Repeat([]byte{0x2a}, 32),
	}
	directURL, err := direct.URL()
	if err != nil {
		t.Fatal(err)
	}
	relay := ConnectionInvite{
		Host:   "192.168.1.50",
		Port:   48731,
		Key:    bytes.Repeat([]byte{0x2a}, 32),
		Relay:  true,
		Room:   strings.Repeat("A", 22),
		Ticket: strings.Repeat("B", 42) + "A",
	}
	relayURL, err := relay.URL()
	if err != nil {
		t.Fatal(err)
	}

	for name, payload := range map[string]string{"direct": directURL, "relay": relayURL} {
		t.Run(name, func(t *testing.T) {
			m, err := encodeQRMatrix(payload)
			if err != nil {
				t.Fatal(err)
			}
			n := len(m)
			if !m[n-8][8] {
				t.Fatalf("fixed dark module at (%d, 8) is light", n-8)
			}
			// All three finder patterns must have dark 3x3 centers.
			for _, origin := range [][2]int{{2, 2}, {2, n - 5}, {n - 5, 2}} {
				for dr := 0; dr < 3; dr++ {
					for dc := 0; dc < 3; dc++ {
						if !m[origin[0]+dr][origin[1]+dc] {
							t.Fatalf("finder center (%d, %d) is light", origin[0]+dr, origin[1]+dc)
						}
					}
				}
			}
			// Both copies of all 15 format bits must match.
			for i := 0; i <= 5; i++ {
				if m[8][i] != m[n-1-i][8] {
					t.Fatalf("format bit %d mismatch: copy1=%v copy2=%v", 14-i, m[8][i], m[n-1-i][8])
				}
			}
			if m[8][7] != m[n-7][8] {
				t.Fatalf("format bit 8 mismatch: copy1=%v copy2=%v", m[8][7], m[n-7][8])
			}
			if m[8][8] != m[8][n-8] {
				t.Fatalf("format bit 7 mismatch: copy1=%v copy2=%v", m[8][8], m[8][n-8])
			}
			if m[7][8] != m[8][n-7] {
				t.Fatalf("format bit 6 mismatch: copy1=%v copy2=%v", m[7][8], m[8][n-7])
			}
			for i := 0; i <= 5; i++ {
				if m[5-i][8] != m[8][n-6+i] {
					t.Fatalf("format bit %d mismatch: copy1=%v copy2=%v", 5-i, m[5-i][8], m[8][n-6+i])
				}
			}
		})
	}
}

func TestQRVersion7AlignmentPatternsOnTimingLines(t *testing.T) {
	// 185-byte relay invite selects V8 (49x49) which has alignment centers at (6, 24) and (24, 6);
	// 150-byte payload selects V7 (45x45) with centers at (6, 22) and (22, 6).
	for _, tc := range []struct {
		name    string
		payload string
		centers []int
	}{
		{"V7", strings.Repeat("D", 150), []int{6, 22, 38}},
		{"V8", "eightremote://connect?v=1&host=192.168.1.50&port=48731&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo&relay=1&room=AAAAAAAAAAAAAAAAAAAAAA&ticket=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA", []int{6, 24, 42}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, err := encodeQRMatrix(tc.payload)
			if err != nil {
				t.Fatal(err)
			}
			n := len(m)
			mid := tc.centers[1]
			for _, pt := range [][2]int{{6, mid}, {mid, 6}} {
				r0, c0 := pt[0], pt[1]
				if !m[r0][c0] {
					t.Fatalf("alignment center (%d, %d) is light (size %dx%d)", r0, c0, n, n)
				}
				for dr := -2; dr <= 2; dr++ {
					for dc := -2; dc <= 2; dc++ {
						want := dr == -2 || dr == 2 || dc == -2 || dc == 2 || (dr == 0 && dc == 0)
						if m[r0+dr][c0+dc] != want {
							t.Fatalf("alignment (%d,%d) offset (%d,%d): got %v want %v", r0, c0, dr, dc, m[r0+dr][c0+dc], want)
						}
					}
				}
			}
		})
	}
}

func TestRenderTerminalQRQuietZoneAndANSI(t *testing.T) {
	payload := "eightremote://connect?v=1&host=192.168.1.50&port=48732&key=qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo"
	m, err := encodeQRMatrix(payload)
	if err != nil {
		t.Fatal(err)
	}
	n := len(m)
	wantSize := n + 8

	ansiOut, err := renderTerminalQR(payload, true)
	if err != nil {
		t.Fatal(err)
	}
	ansiGrid := decodeTerminalGrid(t, ansiOut, true)
	if len(ansiGrid) < wantSize || len(ansiGrid[0]) != wantSize {
		t.Fatalf("ansi grid size = %dx%d, want %d wide and >= %d tall", len(ansiGrid), len(ansiGrid[0]), wantSize, wantSize)
	}
	assertQuietZoneLight(t, ansiGrid, n, 4, "ANSI")

	plainOut, err := renderTerminalQR(payload, false)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(plainOut, "\x1b") {
		t.Fatal("plain terminal QR emitted ANSI escape sequence")
	}
	plainGrid := decodeTerminalGrid(t, plainOut, false)
	if len(plainGrid) < wantSize || len(plainGrid[0]) != wantSize {
		t.Fatalf("plain grid size = %dx%d, want %d wide and >= %d tall", len(plainGrid), len(plainGrid[0]), wantSize, wantSize)
	}
	assertQuietZoneLight(t, plainGrid, n, 4, "plain")
}

func decodeTerminalGrid(t *testing.T, rendered string, useANSI bool) [][]bool {
	t.Helper()
	var grid [][]bool
	lines := strings.Split(strings.TrimSuffix(rendered, "\n"), "\n")
	for i, line := range lines {
		if useANSI {
			if !strings.HasPrefix(line, "\x1b[30;107m") || !strings.HasSuffix(line, "\x1b[0m") {
				t.Fatalf("line %d missing expected ANSI black-on-bright-white wrappers", i)
			}
			line = strings.TrimSuffix(strings.TrimPrefix(line, "\x1b[30;107m"), "\x1b[0m")
		}
		var top, bot []bool
		for _, ch := range line {
			var tDark, bDark bool
			if useANSI {
				switch ch {
				case '█':
					tDark, bDark = true, true
				case '▀':
					tDark = true
				case '▄':
					bDark = true
				case ' ':
				default:
					t.Fatalf("unexpected ANSI QR rune %q", ch)
				}
			} else {
				switch ch {
				case '█':
				case '▀':
					bDark = true
				case '▄':
					tDark = true
				case ' ':
					tDark, bDark = true, true
				default:
					t.Fatalf("unexpected plain QR rune %q", ch)
				}
			}
			top = append(top, tDark)
			bot = append(bot, bDark)
		}
		grid = append(grid, top, bot)
	}
	return grid
}

func assertQuietZoneLight(t *testing.T, grid [][]bool, n, quiet int, label string) {
	t.Helper()
	size := n + quiet*2
	for r := 0; r < size; r++ {
		for c := 0; c < size; c++ {
			if r < quiet || r >= quiet+n || c < quiet || c >= quiet+n {
				if grid[r][c] {
					t.Fatalf("%s quiet zone pixel (%d, %d) is dark", label, r, c)
				}
			}
		}
	}
}

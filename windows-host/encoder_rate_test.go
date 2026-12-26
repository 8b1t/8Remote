package main

import (
	"reflect"
	"testing"
)

func TestEncoderVBVBufferLadder(t *testing.T) {
	cases := []struct {
		name    string
		bitrate int
		fps     int
		want    []uint32
	}{
		{
			name:    "12Mbps@60fps",
			bitrate: 12_000_000,
			fps:     60,
			want:    []uint32{37500, 75000, 375000},
		},
		{
			name:    "18Mbps@60fps",
			bitrate: 18_000_000,
			fps:     60,
			want:    []uint32{56250, 112500, 562500},
		},
		{
			name:    "6Mbps@60fps",
			bitrate: 6_000_000,
			fps:     60,
			want:    []uint32{32768, 65536, 187500},
		},
		{
			name:    "20Mbps@120fps",
			bitrate: 20_000_000,
			fps:     120,
			want:    []uint32{32768, 65536, 625000},
		},
		{
			name:    "veryLowBitrateClamp",
			bitrate: 500_000,
			fps:     120,
			want:    []uint32{32768, 65536},
		},
		{
			name:    "veryHighBitrateClamp",
			bitrate: 200_000_000,
			fps:     30,
			want:    []uint32{524288, 1048576},
		},
		{
			name:    "zeroSanitization",
			bitrate: 0,
			fps:     0,
			want:    []uint32{37500, 75000, 375000},
		},
		{
			name:    "negativeSanitization",
			bitrate: -5_000_000,
			fps:     -60,
			want:    []uint32{37500, 75000, 375000},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := encoderVBVBufferLadder(tc.bitrate, tc.fps)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("encoderVBVBufferLadder(%d, %d) = %v, want %v", tc.bitrate, tc.fps, got, tc.want)
			}
			for i := 1; i < len(got); i++ {
				if got[i] <= got[i-1] {
					t.Fatalf("ladder not strictly increasing: %v", got)
				}
			}
		})
	}
}

func TestEncoderGOPLadder(t *testing.T) {
	cases := []struct {
		fps  int
		want []uint32
	}{
		{30, []uint32{9000, 1800, 300}},
		{60, []uint32{18000, 3600, 600}},
		{120, []uint32{36000, 7200, 1200}},
		{0, []uint32{18000, 3600, 600}},
		{-1, []uint32{18000, 3600, 600}},
	}
	for _, tc := range cases {
		got := encoderGOPLadder(tc.fps)
		if !reflect.DeepEqual(got, tc.want) {
			t.Fatalf("encoderGOPLadder(%d) = %v, want %v", tc.fps, got, tc.want)
		}
	}
}

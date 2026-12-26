package main

import (
	"bytes"
	"net"
	"os"
	"regexp"
	"testing"
	"time"
)

func TestUDPMediaV2SealOpenReplayAndNACKCodec(t *testing.T) {
	secret := bytes.Repeat([]byte{0x71}, 32)
	sessionID := bytes.Repeat([]byte{0x42}, 16)
	sealer, err := NewUDPMediaSealer(secret, sessionID, UDPMediaDirHostToView)
	if err != nil {
		t.Fatal(err)
	}
	opener, err := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)
	if err != nil {
		t.Fatal(err)
	}

	payload := make([]byte, 20*UDPMediaV2PayloadBytes-300)
	for i := range payload {
		payload[i] = byte((i*29 + 11) & 0xff)
	}
	fid := MakeUDPMediaFrameID(3, 7)
	wires, plainShards, dataCount, err := sealer.SealV2(fid, payload, 4, 0)
	if err != nil {
		t.Fatal(err)
	}
	if dataCount != 20 || len(wires) != 24 || len(plainShards) != 24 {
		t.Fatalf("unexpected SealV2 shape: dc=%d wires=%d plain=%d", dataCount, len(wires), len(plainShards))
	}

	// Open with 4 consecutive dropped data shards and recover via RS-FEC.
	shards := make([][]byte, 24)
	for i, w := range wires {
		if i >= 5 && i <= 8 {
			continue
		}
		frag, err := opener.Open(w)
		if err != nil {
			t.Fatalf("open v2 shard %d failed: %v", i, err)
		}
		if frag.Version != 2 || frag.ParityCount != 4 || frag.Flags&UDPMediaV2FlagRSFEC == 0 {
			t.Fatalf("unexpected v2 metadata: %+v", frag)
		}
		shards[frag.Index] = frag.Payload
	}
	rebuilt, err := RSDecode(shards, 20, 4, UDPMediaV2PayloadBytes, len(payload))
	if err != nil || !bytes.Equal(rebuilt, payload) {
		t.Fatalf("v2 RS decode failed: err=%v", err)
	}

	// Replay and tamper checks must fail.
	if _, err := opener.Open(wires[0]); err == nil {
		t.Fatal("accepted replayed v2 datagram")
	}
	tampered := append([]byte(nil), wires[1]...)
	tampered[len(tampered)-1] ^= 0xff
	if _, err := opener.Open(tampered); err == nil {
		t.Fatal("accepted tampered v2 datagram")
	}

	// RTX single shard gets a fresh sequence nonce and passes replay ring.
	rtxWire, err := sealer.SealV2SingleShard(fid, 5, 20, 4, UDPMediaV2FlagRSFEC, uint32(len(payload)), plainShards[5])
	if err != nil {
		t.Fatal(err)
	}
	rtxFrag, err := opener.Open(rtxWire)
	if err != nil {
		t.Fatalf("RTX shard failed Open: %v", err)
	}
	if rtxFrag.Flags&UDPMediaV2FlagRTX == 0 || rtxFrag.Index != 5 || !bytes.Equal(rtxFrag.Payload, plainShards[5]) {
		t.Fatalf("unexpected RTX fragment: index=%d flags=%d", rtxFrag.Index, rtxFrag.Flags)
	}

	// NACK encode/decode validation.
	enc, err := EncodeUDPNACK(fid, []uint16{2, 5, 19})
	if err != nil {
		t.Fatal(err)
	}
	gotFID, gotIdx, ok := DecodeUDPNACK(enc)
	if !ok || gotFID != fid || len(gotIdx) != 3 || gotIdx[0] != 2 || gotIdx[2] != 19 {
		t.Fatalf("DecodeUDPNACK mismatch: ok=%v fid=%d idx=%v", ok, gotFID, gotIdx)
	}
	if _, _, ok := DecodeUDPNACK(enc[:len(enc)-1]); ok {
		t.Fatal("accepted truncated NACK")
	}
}

func TestUDPMediaV2LoopbackRSFECAndNACKRTX(t *testing.T) {
	secret := bytes.Repeat([]byte{0x61}, 32)
	sessionID := bytes.Repeat([]byte{0x88}, 16)
	confirmedCh := make(chan uint16, 1)

	sender, port, err := NewUDPMediaSender(secret, sessionID, net.ParseIP("127.0.0.1"), func(peerPort uint16) {
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	sender.EnableV2(UDPMediaV2CapAll)
	sender.SetTargetBitrate(18_000_000)

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}

	v2hSealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	h2vOpener, _ := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)

	probes, _ := v2hSealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if _, err := client.WriteToUDP(probes[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not confirm probe")
	}

	// Send oversized frame (>160 shards) -> signals tooLarge=true without error.
	huge := make([]byte, (RSMaxDataShards+1)*UDPMediaV2PayloadBytes)
	if dg, tooLarge, err := sender.SendFrameV2(1, 0, huge, true); err != nil || !tooLarge || dg != 0 {
		t.Fatalf("oversized frame got dg=%d tooLarge=%v err=%v", dg, tooLarge, err)
	}

	// Send a pure-UDP keyframe (K=20, M=6 -> 26 datagrams). Drop 8 shards (exceeds RS-FEC)
	// and rescue the remaining 2 missing data shards via authenticated UDP NACK/RTX.
	kfPayload := make([]byte, 20*UDPMediaV2PayloadBytes-123)
	for i := range kfPayload {
		kfPayload[i] = byte((i*41 + 5) & 0xff)
	}
	dg, tooLarge, err := sender.SendFrameV2(2, 0, kfPayload, true)
	if err != nil || tooLarge || dg != 26 {
		t.Fatalf("SendFrameV2 keyframe got dg=%d tooLarge=%v err=%v, want 26", dg, tooLarge, err)
	}

	shards := make([][]byte, 26)
	buf := make([]byte, UDPMediaMaxWireBytes)
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	for i := 0; i < dg; i++ {
		n, _, err := client.ReadFromUDP(buf)
		if err != nil {
			t.Fatalf("read keyframe shard %d: %v", i, err)
		}
		frag, err := h2vOpener.Open(buf[:n])
		if err != nil {
			t.Fatalf("open keyframe shard %d: %v", i, err)
		}
		if frag.Flags&UDPMediaV2FlagKeyframe == 0 {
			t.Fatal("missing keyframe flag on UDP keyframe shard")
		}
		// Simulate dropping 8 data shards (0..7).
		if frag.Index <= 7 {
			continue
		}
		shards[frag.Index] = frag.Payload
	}

	// Request 2 missing shards via UDP NACK so 20 total shards become available for RS-FEC!
	nackPayload, err := EncodeUDPNACK(MakeUDPMediaFrameID(2, 0), []uint16{0, 1})
	if err != nil {
		t.Fatal(err)
	}
	nackWires, err := v2hSealer.Seal(UDPMediaNACKFrameID, nackPayload, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := client.WriteToUDP(nackWires[0], target); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		n, _, err := client.ReadFromUDP(buf)
		if err != nil {
			t.Fatalf("read RTX shard %d: %v", i, err)
		}
		frag, err := h2vOpener.Open(buf[:n])
		if err != nil {
			t.Fatalf("open RTX shard %d: %v", i, err)
		}
		if frag.Flags&UDPMediaV2FlagRTX == 0 {
			t.Fatalf("expected RTX flag on retransmitted shard %d", frag.Index)
		}
		shards[frag.Index] = frag.Payload
	}
	got, err := RSDecode(shards, 20, 6, UDPMediaV2PayloadBytes, len(kfPayload))
	if err != nil || !bytes.Equal(got, kfPayload) {
		t.Fatalf("keyframe RS+RTX recovery failed: err=%v", err)
	}
	rtxSent, nackRecv := sender.DrainV2Stats()
	if rtxSent != 2 || nackRecv != 1 {
		t.Fatalf("expected rtxSent=2 nackRecv=1, got %d/%d", rtxSent, nackRecv)
	}
}

func TestOversizedFramesAreKeptOutOfTheUDPNumbering(t *testing.T) {
	const largest = RSMaxDataShards * UDPMediaV2PayloadBytes
	if !udpV2FrameFits(1) || !udpV2FrameFits(largest) || udpV2FrameFits(largest+1) || udpV2FrameFits(0) {
		t.Fatalf("wrong size limit: 1=%v largest=%v largest+1=%v 0=%v",
			udpV2FrameFits(1), udpV2FrameFits(largest), udpV2FrameFits(largest+1), udpV2FrameFits(0))
	}
	// The sending loop only builds for Windows. A frame that goes over TCP must not use up a
	// number: the viewer would wait for it, time out and ask for a whole new picture.
	source, err := os.ReadFile("platform_windows.go")
	if err != nil {
		t.Fatal(err)
	}
	if !regexp.MustCompile(`udpV2FrameFits\(len\(raw\)\)\) \{\s*pIndex\+\+`).Match(source) {
		t.Fatal("the P-frame number is taken before the frame is known to fit into UDP")
	}
}

func TestUDPV2MicroPacePlan(t *testing.T) {
	for _, n := range []int{12, 24} {
		if b, g := udpV2MicroPacePlan(n); b != n || g != 0 {
			t.Fatalf("plan(%d) = (%d, %v), want (%d, 0)", n, b, g, n)
		}
	}
	for _, n := range []int{28, 64} {
		if b, g := udpV2MicroPacePlan(n); b != 16 || g != 180*time.Microsecond {
			t.Fatalf("plan(%d) = (%d, %v), want (16, 180us)", n, b, g)
		}
	}
	for _, n := range []int{65, 96, 160, 200} {
		b, g := udpV2MicroPacePlan(n)
		sleeps := (n - 1) / b
		total := time.Duration(sleeps) * g
		if b < 16 || g <= 0 || total > 1800*time.Microsecond {
			t.Fatalf("plan(%d) = (batch=%d, gap=%v, total=%v) out of bounds", n, b, g, total)
		}
	}
}

func TestUDPV2ElevatedLossRequiresSustainedNACKs(t *testing.T) {
	secret := bytes.Repeat([]byte{0x31}, 32)
	sessionID := bytes.Repeat([]byte{0x44}, 16)
	confirmedCh := make(chan uint16, 1)

	sender, port, err := NewUDPMediaSender(secret, sessionID, net.ParseIP("127.0.0.1"), func(peerPort uint16) {
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	sender.EnableV2(UDPMediaV2CapAll)
	sender.SetTargetBitrate(18_000_000)

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}

	v2hSealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	probes, _ := v2hSealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if _, err := client.WriteToUDP(probes[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not confirm probe")
	}

	payload := bytes.Repeat([]byte{0x5a}, 6*UDPMediaV2PayloadBytes-17)
	for pIdx := uint32(1); pIdx <= 3; pIdx++ {
		if dg, tooLarge, err := sender.SendFrameV2(1, pIdx, payload, false); err != nil || tooLarge || dg < 6 {
			t.Fatalf("SendFrameV2(pIdx=%d) got dg=%d tooLarge=%v err=%v", pIdx, dg, tooLarge, err)
		}
	}
	sendNACK := func(pIdx uint32) {
		t.Helper()
		nb, err := EncodeUDPNACK(MakeUDPMediaFrameID(1, pIdx), []uint16{0})
		if err != nil {
			t.Fatal(err)
		}
		wires, err := v2hSealer.Seal(UDPMediaNACKFrameID, nb, false)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := client.WriteToUDP(wires[0], target); err != nil {
			t.Fatal(err)
		}
	}
	waitStats := func(wantNACK uint64) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if sender.nackRecv.Load() >= wantNACK && sender.rtxSent.Load() >= wantNACK {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for nack/rtx=%d (got nack=%d rtx=%d)", wantNACK, sender.nackRecv.Load(), sender.rtxSent.Load())
	}

	sendNACK(1)
	waitStats(1)
	sendNACK(2)
	waitStats(2)
	if sender.IsElevatedLoss(time.Now()) {
		t.Fatal("expected IsElevatedLoss=false after only 2 RTX-producing NACKs")
	}

	sendNACK(3)
	waitStats(3)
	if !sender.IsElevatedLoss(time.Now()) {
		t.Fatal("expected IsElevatedLoss=true after 3 RTX-producing NACKs within 1s")
	}
}

func TestUDPMediaV2RPICodecFlagAndLoopback(t *testing.T) {
	lostFID := MakeUDPMediaFrameID(4, 9)
	enc, err := EncodeUDPRPI(123456, lostFID)
	if err != nil {
		t.Fatal(err)
	}
	if len(enc) != 16 {
		t.Fatalf("expected 16-byte RPI payload, got %d", len(enc))
	}
	cleanTs, gotFID, ok := DecodeUDPRPI(enc)
	if !ok || cleanTs != 123456 || gotFID != lostFID {
		t.Fatalf("DecodeUDPRPI mismatch: ok=%v cleanTs=%d fid=%d", ok, cleanTs, gotFID)
	}
	for _, bad := range [][]byte{enc[:15], append(append([]byte(nil), enc...), 0), make([]byte, 16)} {
		if _, _, ok := DecodeUDPRPI(bad); ok {
			t.Fatalf("accepted malformed RPI payload len=%d", len(bad))
		}
	}
	if _, err := EncodeUDPRPI(0, lostFID); err == nil {
		t.Fatal("accepted zero cleanTs")
	}
	if _, err := EncodeUDPRPI(100, MakeUDPMediaFrameID(0, 1)); err == nil {
		t.Fatal("accepted zero GOP in lostFrameID")
	}

	secret := bytes.Repeat([]byte{0x55}, 32)
	sessionID := bytes.Repeat([]byte{0x99}, 16)
	confirmedCh := make(chan uint16, 1)
	rpiCh := make(chan [2]uint64, 2)

	sender, port, err := NewUDPMediaSender(secret, sessionID, net.ParseIP("127.0.0.1"), func(peerPort uint16) {
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	sender.SetRPIHandler(func(lastCleanTsUs, lostFrameID uint64) {
		rpiCh <- [2]uint64{lastCleanTsUs, lostFrameID}
	})
	// Start with CapRPI disabled to confirm fail-closed rejection.
	sender.EnableV2(UDPMediaV2CapBase)

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}

	v2hSealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	h2vOpener, _ := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)

	probes, _ := v2hSealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if _, err := client.WriteToUDP(probes[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not confirm probe")
	}

	rpiWires, err := v2hSealer.Seal(UDPMediaRPIFrameID, enc, false)
	if err != nil || len(rpiWires) != 1 {
		t.Fatalf("seal RPI failed: len=%d err=%v", len(rpiWires), err)
	}
	if _, err := client.WriteToUDP(rpiWires[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-rpiCh:
		t.Fatalf("expected RPI rejection when CapRPI disabled, got %v", got)
	case <-time.After(80 * time.Millisecond):
	}
	_, _, _, rejected := sender.Stats()
	if rejected == 0 {
		t.Fatal("expected rejectedProbes increment when CapRPI disabled")
	}

	// Enable CapRPI and verify accepted RPI + FlagRPI outbound seal/open round trip.
	sender.EnableV2(UDPMediaV2CapAll)
	rpiWires2, _ := v2hSealer.Seal(UDPMediaRPIFrameID, enc, false)
	if _, err := client.WriteToUDP(rpiWires2[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-rpiCh:
		if got[0] != 123456 || got[1] != lostFID {
			t.Fatalf("RPI handler got %v, want [123456 %d]", got, lostFID)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not deliver RPI when CapRPI enabled")
	}

	payload := bytes.Repeat([]byte{0xab}, 4*UDPMediaV2PayloadBytes-7)
	dg, tooLarge, err := sender.SendFrameV2WithFlags(4, 10, payload, false, UDPMediaV2FlagRPI)
	if err != nil || tooLarge || dg < 5 {
		t.Fatalf("SendFrameV2WithFlags(RPI) got dg=%d tooLarge=%v err=%v", dg, tooLarge, err)
	}
	buf := make([]byte, UDPMediaMaxWireBytes)
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err := client.ReadFromUDP(buf)
	if err != nil {
		t.Fatalf("read RPI P-frame shard: %v", err)
	}
	frag, err := h2vOpener.Open(buf[:n])
	if err != nil {
		t.Fatalf("open RPI P-frame shard: %v", err)
	}
	if frag.Flags&UDPMediaV2FlagRPI == 0 || frag.Flags&UDPMediaV2FlagRSFEC == 0 {
		t.Fatalf("expected FlagRPI|FlagRSFEC on outbound shard, got flags=0x%x", frag.Flags)
	}
}

func TestUDPMediaV2VSyncCodecAndLoopback(t *testing.T) {
	enc, err := EncodeUDPVSync(4166, 16667)
	if err != nil || len(enc) != 8 {
		t.Fatalf("EncodeUDPVSync = (len=%d, err=%v)", len(enc), err)
	}
	arr, per, ok := DecodeUDPVSync(enc)
	if !ok || arr != 4166 || per != 16667 {
		t.Fatalf("DecodeUDPVSync = (%d, %d, %v)", arr, per, ok)
	}
	for _, bad := range [][]byte{enc[:7], append(append([]byte(nil), enc...), 0)} {
		if _, _, ok := DecodeUDPVSync(bad); ok {
			t.Fatalf("accepted malformed VSync payload len=%d", len(bad))
		}
	}
	if _, err := EncodeUDPVSync(16667, 16667); err == nil {
		t.Fatal("accepted arrival >= period")
	}
	if _, err := EncodeUDPVSync(1000, 2999); err == nil {
		t.Fatal("accepted period < 3000")
	}
	if _, err := EncodeUDPVSync(1000, 50001); err == nil {
		t.Fatal("accepted period > 50000")
	}

	secret := bytes.Repeat([]byte{0x44}, 32)
	sessionID := bytes.Repeat([]byte{0x77}, 16)
	confirmedCh := make(chan uint16, 1)
	vsyncCh := make(chan [2]uint32, 2)

	sender, port, err := NewUDPMediaSender(secret, sessionID, net.ParseIP("127.0.0.1"), func(peerPort uint16) {
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	sender.SetVSyncHandler(func(arrivalToVsyncUs, periodUs uint32) {
		vsyncCh <- [2]uint32{arrivalToVsyncUs, periodUs}
	})
	// Disable CapVSyncLock initially to verify fail-closed rejection.
	sender.EnableV2(UDPMediaV2CapRSFEC | UDPMediaV2CapNACKRTX | UDPMediaV2CapUDPKeyframe)

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}

	v2hSealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	probes, _ := v2hSealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if _, err := client.WriteToUDP(probes[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not confirm probe")
	}

	w1, err := v2hSealer.Seal(UDPMediaVSyncFrameID, enc, false)
	if err != nil || len(w1) != 1 {
		t.Fatalf("seal VSync failed: %v", err)
	}
	if _, err := client.WriteToUDP(w1[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-vsyncCh:
		t.Fatalf("expected VSync rejection when cap off, got %v", got)
	case <-time.After(80 * time.Millisecond):
	}
	_, _, _, rej := sender.Stats()
	if rej == 0 {
		t.Fatal("expected rejectedProbes increment when CapVSyncLock disabled")
	}

	sender.EnableV2(UDPMediaV2CapAll)
	w2, _ := v2hSealer.Seal(UDPMediaVSyncFrameID, enc, false)
	if _, err := client.WriteToUDP(w2[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-vsyncCh:
		if got[0] != 4166 || got[1] != 16667 {
			t.Fatalf("VSync handler got %v, want [4166 16667]", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not deliver VSync hint when cap enabled")
	}
}

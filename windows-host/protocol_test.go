package main

import (
	"bytes"
	"encoding/hex"
	"sync"
	"testing"
	"time"
)

// RFC 8439 Section 2.8.2 test vector.
func TestRFC8439ChaCha20Poly1305(t *testing.T) {
	key, _ := hex.DecodeString("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
	nonce, _ := hex.DecodeString("070000004041424344454647")
	aad, _ := hex.DecodeString("50515253c0c1c2c3c4c5c6c7")
	pt := []byte("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.")
	wantCT, _ := hex.DecodeString(
		"d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6" +
			"3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36" +
			"92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc" +
			"3ff4def08e4b7a9de576d26586cec64b6116")
	wantTag, _ := hex.DecodeString("1ae10b594f09e26a7e902ecbd0600691")

	aead, err := newChaCha20Poly1305(key)
	if err != nil {
		t.Fatal(err)
	}
	sealed := aead.seal(nil, nonce, pt, aad)
	wantCombined := append(append([]byte{}, wantCT...), wantTag...)
	if !bytes.Equal(sealed, wantCombined) {
		t.Fatalf("seal mismatch:\n got %x\nwant %x", sealed, wantCombined)
	}
	opened, err := aead.open(nil, nonce, sealed, aad)
	if err != nil || !bytes.Equal(opened, pt) {
		t.Fatalf("open failed: err=%v pt=%q", err, opened)
	}

	tampered := append([]byte(nil), sealed...)
	tampered[len(tampered)-1] ^= 1
	if _, err := aead.open(nil, nonce, tampered, aad); err == nil {
		t.Fatal("accepted tampered ciphertext")
	}
}

func TestHandshakeAndCipherDirections(t *testing.T) {
	secret := bytes.Repeat([]byte{0x42}, 32)
	vNonce := bytes.Repeat([]byte{0x11}, 32)
	hNonce := bytes.Repeat([]byte{0x22}, 32)

	hello, err := MakeViewerHello(secret, vNonce)
	if err != nil || !VerifyViewerHello(hello, secret) {
		t.Fatalf("viewer hello verify failed: %v", err)
	}
	if VerifyViewerHello(hello, bytes.Repeat([]byte{0x43}, 32)) {
		t.Fatal("accepted wrong secret")
	}
	resp, err := MakeHostResponse(secret, vNonce, hNonce)
	if err != nil || !VerifyHostResponse(resp, secret, vNonce) {
		t.Fatalf("host response verify failed: %v", err)
	}

	k, err := DeriveDirectionKey(secret, vNonce, hNonce, hostDirectionInfo)
	if err != nil {
		t.Fatal(err)
	}
	sender, _ := NewCipherDirection(k, hostDirectionInfo)
	receiver, _ := NewCipherDirection(k, hostDirectionInfo)
	box1, _ := sender.Seal([]byte("frame-1"))
	box2, _ := sender.Seal([]byte("frame-2"))
	if _, err := receiver.Open(box2); err == nil {
		t.Fatal("accepted out-of-order nonce")
	}
	p1, err := receiver.Open(box1)
	if err != nil || string(p1) != "frame-1" {
		t.Fatalf("open 1 failed: %v", err)
	}
	if _, err := receiver.Open(box1); err == nil {
		t.Fatal("accepted replayed frame")
	}
	p2, err := receiver.Open(box2)
	if err != nil || string(p2) != "frame-2" {
		t.Fatalf("open 2 failed: %v", err)
	}
}

func TestVideoPacketAndAnnexBPacker(t *testing.T) {
	sps := []byte{0x67, 0x64, 0x00, 0x28}
	pps := []byte{0x68, 0xee, 0x3c, 0x80}
	aud := []byte{0x09, 0xf0}
	idr := []byte{0x65, 0x88, 0x84, 0x21}
	nonIDR := []byte{0x41, 0x9a, 0x01}

	stream1 := make([]byte, 0, 64)
	stream1 = append(stream1, 0, 0, 0, 1)
	stream1 = append(stream1, aud...)
	stream1 = append(stream1, 0, 0, 1)
	stream1 = append(stream1, sps...)
	stream1 = append(stream1, 0, 0, 0, 1)
	stream1 = append(stream1, pps...)
	stream1 = append(stream1, 0, 0, 0, 1)
	stream1 = append(stream1, idr...)

	var packer H264Packer
	pkt, ok, err := packer.Pack(stream1, 1920, 1080, 12345, false)
	if err != nil || !ok || !pkt.IsKeyframe || len(pkt.ParameterSets) != 2 {
		t.Fatalf("unexpected IDR pack result: ok=%v err=%v pkt=%+v", ok, err, pkt)
	}
	wire, err := pkt.Encode()
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := DecodeVideoPacket(wire)
	if err != nil || !decoded.IsKeyframe || decoded.TimestampUs != 12345 || len(decoded.ParameterSets) != 2 {
		t.Fatalf("decode failed: %v %+v", err, decoded)
	}

	stream2 := append([]byte{0, 0, 0, 1}, nonIDR...)
	pkt2, ok, err := packer.Pack(stream2, 1920, 1080, 29011, false)
	if err != nil || !ok || pkt2.IsKeyframe || len(pkt2.ParameterSets) != 0 {
		t.Fatalf("unexpected non-IDR pack result: ok=%v err=%v", ok, err)
	}
	wire2, _ := pkt2.Encode()
	if _, err := DecodeVideoPacket(append(wire2, 0)); err == nil {
		t.Fatal("accepted trailing bytes")
	}
}

func TestInputValidationAndCredits(t *testing.T) {
	x, y := 0.5, 0.25
	valid := InputMessage{V: 1, Seq: 1, Kind: "move", X: &x, Y: &y}
	if err := valid.Validate(); err != nil {
		t.Fatalf("rejected valid input: %v", err)
	}
	badCoord := 1.5
	if err := (InputMessage{V: 1, Seq: 2, Kind: "move", X: &badCoord, Y: &y}).Validate(); err == nil {
		t.Fatal("accepted out-of-range coordinate")
	}
	badMod := uint64(1)
	if err := (InputMessage{V: 1, Seq: 3, Kind: "releaseAll", Modifiers: &badMod}).Validate(); err == nil {
		t.Fatal("accepted invalid modifier mask")
	}
	dx, dy := -12.5, 8.25
	if err := (InputMessage{V: 1, Seq: 4, Kind: "relativeMove", Dx: &dx, Dy: &dy}).Validate(); err != nil {
		t.Fatalf("rejected valid relativeMove: %v", err)
	}
	if err := (InputMessage{V: 1, Seq: 5, Kind: "relativeMove", Dx: &dx}).Validate(); err == nil {
		t.Fatal("accepted relativeMove missing dy")
	}
	btn := 0
	if err := (InputMessage{V: 1, Seq: 6, Kind: "down", Button: &btn}).Validate(); err != nil {
		t.Fatalf("rejected coordinate-less down: %v", err)
	}
	if err := (InputMessage{V: 1, Seq: 7, Kind: "up", Button: &btn, X: &x}).Validate(); err == nil {
		t.Fatal("accepted half-specified up coordinates")
	}
	req := []byte{'8', 'R', 'R', 'M', 1, 1}
	if !IsRelativeMouseRequest(req) || IsRelativeMouseRequest(EncodeRelativeMouseAccepted()) {
		t.Fatal("8RRM request/accepted check mismatch")
	}

	w := NewCreditWindow(2)
	t0 := time.Now()
	if err := w.Sent(100, t0); err != nil {
		t.Fatal(err)
	}
	if err := w.Sent(200, t0.Add(time.Millisecond)); err != nil {
		t.Fatal(err)
	}
	if !w.IsFull() || w.Sent(300, t0.Add(2*time.Millisecond)) == nil {
		t.Fatal("credit window did not enforce max=2")
	}
	if _, err := w.Acknowledge(200, t0.Add(3*time.Millisecond)); err == nil {
		t.Fatal("accepted out-of-order ACK")
	}
	if _, err := w.Acknowledge(100, t0.Add(3*time.Millisecond)); err != nil {
		t.Fatal(err)
	}
}

func TestInvitesAndNV12AndQR(t *testing.T) {
	key := bytes.Repeat([]byte{0x7f}, 32)
	inv := ConnectionInvite{Host: "192.168.1.50", Port: 48732, Key: key}
	u, err := inv.URL()
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := ParseConnectionInvite(u)
	if err != nil || parsed.Host != inv.Host || parsed.Port != inv.Port || !bytes.Equal(parsed.Key, inv.Key) {
		t.Fatalf("invite round trip failed: %v %+v", err, parsed)
	}

	qr, err := RenderTerminalQR(u)
	if err != nil || len(qr) == 0 {
		t.Fatalf("QR render failed: %v", err)
	}

	// Verify Rec.709 black (16,128,128) and white (235,128,128) conversion.
	bgra := make([]byte, 4*4*4)
	for i := 0; i < 4*4; i++ {
		if i >= 8 {
			bgra[i*4+0] = 255
			bgra[i*4+1] = 255
			bgra[i*4+2] = 255
		}
		bgra[i*4+3] = 255
	}
	nv12 := make([]byte, 4*4*3/2)
	BGRAToNV12Rec709(bgra, 4, 4, 16, nv12, 4, 4)
	if nv12[0] != 16 || nv12[3*4] != 235 || nv12[16] != 128 || nv12[17] != 128 {
		t.Fatalf("unexpected Rec.709 NV12 values: topY=%d botY=%d Cb=%d Cr=%d", nv12[0], nv12[12], nv12[16], nv12[17])
	}
}

func TestVideoFeedbackGateBurstMonotonicAndOrdering(t *testing.T) {
	gate := NewVideoFeedbackGate(3)

	var (
		mu     sync.Mutex
		events []string
		sentTs []uint64
	)

	if err := gate.AcceptFeedback(func() error {
		mu.Lock()
		events = append(events, "accepted")
		mu.Unlock()
		return nil
	}); err != nil {
		t.Fatalf("AcceptFeedback failed: %v", err)
	}

	stopCh := make(chan struct{})
	defer close(stopCh)

	// Send 5 burst packets with duplicate/zero/decreasing timestamps across a 3-credit window.
	inputTs := []uint64{1000, 1000, 0, 500, 500}
	doneCh := make(chan error, 1)
	go func() {
		for _, ts := range inputTs {
			pkt := VideoPacket{
				TimestampUs: ts,
				Width:       320,
				Height:      180,
				IsKeyframe:  true,
				AVCC:        []byte{0, 0, 0, 2, 0x65, 0x88},
			}
			if err := gate.WaitAndSend(&pkt, stopCh, func(raw []byte) error {
				mu.Lock()
				events = append(events, "video")
				sentTs = append(sentTs, pkt.TimestampUs)
				mu.Unlock()
				return nil
			}); err != nil {
				doneCh <- err
				return
			}
		}
		doneCh <- nil
	}()

	// Wait until all 3 initial credit slots are occupied.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(sentTs)
		mu.Unlock()
		if n == 3 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	mu.Lock()
	if len(sentTs) != 3 || !gate.IsFull() {
		mu.Unlock()
		t.Fatalf("expected 3 in-flight frames holding credit window full, got %d", len(sentTs))
	}
	first3 := append([]uint64(nil), sentTs...)
	mu.Unlock()

	// Out-of-order ACK must fail closed.
	if err := gate.Acknowledge(first3[1], time.Now()); err == nil {
		t.Fatal("expected out-of-order ACK to fail closed")
	}

	// Acknowledge frames in order so burst frames 4 and 5 unblock and send.
	for i := 0; i < 3; i++ {
		if err := gate.Acknowledge(first3[i], time.Now()); err != nil {
			t.Fatalf("ack %d failed: %v", i, err)
		}
	}

	if err := <-doneCh; err != nil {
		t.Fatalf("burst WaitAndSend failed: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(events) != 6 || events[0] != "accepted" {
		t.Fatalf("expected FeedbackAccepted strictly before all video packets, got %v", events)
	}
	if len(sentTs) != 5 {
		t.Fatalf("expected 5 sent packets, got %d", len(sentTs))
	}
	for i := 1; i < len(sentTs); i++ {
		if sentTs[i] <= sentTs[i-1] {
			t.Fatalf("timestamps not strictly monotonic: %v", sentTs)
		}
	}

	// Verify watchdog timeout when credits stay full and ACKs stop arriving.
	timeoutGate := NewVideoFeedbackGate(2)
	timeoutGate.ackTimeout = 40 * time.Millisecond
	_ = timeoutGate.AcceptFeedback(func() error { return nil })
	for i := 0; i < 2; i++ {
		p := VideoPacket{
			TimestampUs: uint64(i + 1),
			Width:       320,
			Height:      180,
			IsKeyframe:  true,
			AVCC:        []byte{0, 0, 0, 2, 0x65, 0x88},
		}
		if err := timeoutGate.WaitAndSend(&p, stopCh, func([]byte) error { return nil }); err != nil {
			t.Fatalf("fill window %d failed: %v", i, err)
		}
	}
	p3 := VideoPacket{
		TimestampUs: 10,
		Width:       320,
		Height:      180,
		IsKeyframe:  true,
		AVCC:        []byte{0, 0, 0, 2, 0x65, 0x88},
	}
	if err := timeoutGate.WaitAndSend(&p3, stopCh, func([]byte) error { return nil }); err == nil {
		t.Fatal("expected ackTimeout error when window stayed full")
	}
}

func TestVideoFeedbackGateAckDoesNotBlockOnSlowSend(t *testing.T) {
	gate := NewVideoFeedbackGate(3)
	if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)

	inSend := make(chan struct{})
	releaseSend := make(chan struct{})
	sendDone := make(chan error, 1)

	pkt := VideoPacket{
		TimestampUs: 100,
		Width:       320,
		Height:      180,
		IsKeyframe:  true,
		AVCC:        []byte{0, 0, 0, 2, 0x65, 0x88},
	}
	go func() {
		sendDone <- gate.WaitAndSend(&pkt, stopCh, func([]byte) error {
			close(inSend)
			<-releaseSend
			return nil
		})
	}()

	<-inSend
	ackDone := make(chan error, 1)
	go func() {
		_ = gate.IsFull()
		ackDone <- gate.Acknowledge(100, time.Now())
	}()

	select {
	case err := <-ackDone:
		if err != nil {
			t.Fatalf("Acknowledge failed during slow send: %v", err)
		}
	case <-time.After(50 * time.Millisecond):
		close(releaseSend)
		t.Fatal("Acknowledge blocked on slow WaitAndSend socket write")
	}

	close(releaseSend)
	if err := <-sendDone; err != nil {
		t.Fatalf("WaitAndSend failed: %v", err)
	}
}

func TestH264PackerEdgeCases(t *testing.T) {
	sps := []byte{0x67, 0x64, 0x00, 0x28}
	pps1 := []byte{0x68, 0xee, 0x3c, 0x80}
	pps2 := []byte{0x68, 0xee, 0x3c, 0x81}
	sei := []byte{0x06, 0x05, 0x04, 0xde, 0xad, 0xbe, 0xef}
	eoseq := []byte{0x0a}
	eos := []byte{0x0b}
	idr := []byte{0x65, 0x88, 0x84, 0x21}
	nonIDR := []byte{0x41, 0x9a, 0x01}

	// Extra 0x00 before start codes (00 00 00 00 01) + SEI + IDR + trailing 0x00 at EOF.
	var frame1 []byte
	frame1 = append(frame1, 0, 0, 0, 0, 1)
	frame1 = append(frame1, sps...)
	frame1 = append(frame1, 0, 0, 0, 0, 1)
	frame1 = append(frame1, pps1...)
	frame1 = append(frame1, 0, 0, 0, 1)
	frame1 = append(frame1, sei...)
	frame1 = append(frame1, 0, 0, 0, 0, 1)
	frame1 = append(frame1, idr...)
	frame1 = append(frame1, 0, 0, 0)

	var packer H264Packer
	pkt1, ok, err := packer.Pack(frame1, 3440, 1440, 1000, false)
	if err != nil || !ok || !pkt1.IsKeyframe || len(pkt1.ParameterSets) != 2 {
		t.Fatalf("unexpected IDR edge pack result: ok=%v err=%v pkt=%+v", ok, err, pkt1)
	}
	wantAVCC1 := append([]byte{0, 0, 0, byte(len(idr))}, idr...)
	if !bytes.Equal(pkt1.AVCC, wantAVCC1) {
		t.Fatalf("expected only trimmed IDR in AVCC: got %x want %x", pkt1.AVCC, wantAVCC1)
	}
	if !bytes.Equal(pkt1.ParameterSets[0], sps) || !bytes.Equal(pkt1.ParameterSets[1], pps1) {
		t.Fatalf("parameter sets kept trailing zeros or mismatch: %+v", pkt1.ParameterSets)
	}

	// SEI-only / EOSeq / EOStream samples must be skipped cleanly with ok=false, err=nil.
	var nonVCLOnly []byte
	nonVCLOnly = append(nonVCLOnly, 0, 0, 0, 1)
	nonVCLOnly = append(nonVCLOnly, sei...)
	nonVCLOnly = append(nonVCLOnly, 0, 0, 0, 1)
	nonVCLOnly = append(nonVCLOnly, eoseq...)
	nonVCLOnly = append(nonVCLOnly, 0, 0, 0, 1)
	nonVCLOnly = append(nonVCLOnly, eos...)
	if _, ok, err := packer.Pack(nonVCLOnly, 3440, 1440, 2000, true); err != nil || ok {
		t.Fatalf("expected non-VCL-only sample skipped cleanly, got ok=%v err=%v", ok, err)
	}

	// mfCleanPoint=true on a non-IDR slice must NOT mark IsKeyframe=true.
	var nonIDRSample []byte
	nonIDRSample = append(nonIDRSample, 0, 0, 0, 1)
	nonIDRSample = append(nonIDRSample, sei...)
	nonIDRSample = append(nonIDRSample, 0, 0, 0, 1)
	nonIDRSample = append(nonIDRSample, nonIDR...)
	pkt2, ok, err := packer.Pack(nonIDRSample, 3440, 1440, 3000, true)
	if err != nil || !ok || pkt2.IsKeyframe || len(pkt2.ParameterSets) != 0 {
		t.Fatalf("non-IDR with mfCleanPoint must not be keyframe: ok=%v err=%v pkt=%+v", ok, err, pkt2)
	}
	wantAVCC2 := append([]byte{0, 0, 0, byte(len(nonIDR))}, nonIDR...)
	if !bytes.Equal(pkt2.AVCC, wantAVCC2) {
		t.Fatalf("expected SEI stripped leaving only nonIDR slice: got %x want %x", pkt2.AVCC, wantAVCC2)
	}

	// Mid-stream PPS change on a non-IDR slice must wait for an IDR keyframe instead of emitting stale slices.
	var ppsChangeNonIDR []byte
	ppsChangeNonIDR = append(ppsChangeNonIDR, 0, 0, 0, 1)
	ppsChangeNonIDR = append(ppsChangeNonIDR, pps2...)
	ppsChangeNonIDR = append(ppsChangeNonIDR, 0, 0, 0, 1)
	ppsChangeNonIDR = append(ppsChangeNonIDR, nonIDR...)
	if _, ok, err := packer.Pack(ppsChangeNonIDR, 3440, 1440, 4000, false); err == nil || ok {
		t.Fatalf("expected waiting-for-IDR error after mid-stream PPS change, got ok=%v err=%v", ok, err)
	}

	// Subsequent IDR emits with the updated PPS and clears needIDR.
	var recoveryIDR []byte
	recoveryIDR = append(recoveryIDR, 0, 0, 0, 1)
	recoveryIDR = append(recoveryIDR, idr...)
	pkt3, ok, err := packer.Pack(recoveryIDR, 3440, 1440, 5000, false)
	if err != nil || !ok || !pkt3.IsKeyframe || len(pkt3.ParameterSets) != 2 || !bytes.Equal(pkt3.ParameterSets[1], pps2) {
		t.Fatalf("expected IDR recovery with updated PPS: ok=%v err=%v pkt=%+v", ok, err, pkt3)
	}
	if _, ok, err := packer.Pack(append([]byte{0, 0, 0, 1}, nonIDR...), 3440, 1440, 6000, false); err != nil || !ok {
		t.Fatalf("expected normal non-IDR after IDR recovery, got ok=%v err=%v", ok, err)
	}
}

func TestHEVCPackerAndV18Protocols(t *testing.T) {
	vps := []byte{0x40, 0x01, 0x0c, 0x01}
	sps := []byte{0x42, 0x01, 0x01, 0x01}
	pps := []byte{0x44, 0x01, 0xc0, 0xf3}
	idr := []byte{0x26, 0x01, 0xaf, 0x01}   // type 19
	trail := []byte{0x02, 0x01, 0xd0, 0x02} // type 1

	var stream1 []byte
	for _, nal := range [][]byte{vps, sps, pps, idr} {
		stream1 = append(stream1, 0, 0, 0, 1)
		stream1 = append(stream1, nal...)
	}
	var packer HEVCPacker
	pkt1, ok, err := packer.Pack(stream1, 2360, 1532, 1000, false)
	if err != nil || !ok || !pkt1.IsKeyframe || pkt1.Codec != CodecHEVC || len(pkt1.ParameterSets) != 3 {
		t.Fatalf("unexpected HEVC IDR result: ok=%v err=%v pkt=%+v", ok, err, pkt1)
	}
	wire, err := pkt1.Encode()
	if err != nil {
		t.Fatal(err)
	}
	dec, err := DecodeVideoPacket(wire)
	if err != nil || dec.Codec != CodecHEVC || !dec.IsKeyframe || len(dec.ParameterSets) != 3 {
		t.Fatalf("HEVC decode mismatch: %v %+v", err, dec)
	}
	pkt2, ok, err := packer.Pack(append([]byte{0, 0, 0, 1}, trail...), 2360, 1532, 17000, false)
	if err != nil || !ok || pkt2.IsKeyframe || pkt2.Codec != CodecHEVC || len(pkt2.ParameterSets) != 0 {
		t.Fatalf("unexpected HEVC P-frame result: ok=%v err=%v", ok, err)
	}

	// CreditWindow AcknowledgeUpTo
	w := NewCreditWindow(4)
	t0 := time.Now()
	for i := uint64(1); i <= 3; i++ {
		if err := w.Sent(i*100, t0.Add(time.Duration(i)*time.Millisecond)); err != nil {
			t.Fatal(err)
		}
	}
	popped, _, err := w.AcknowledgeUpTo(200, t0.Add(10*time.Millisecond))
	if err != nil || popped != 2 || w.Count() != 1 {
		t.Fatalf("AcknowledgeUpTo mismatch: popped=%d count=%d err=%v", popped, w.Count(), err)
	}

	// 8RVC / 8RCU / 8RUD / 8RAU / 8RGP
	if !IsVideoCodecHEVCRequest([]byte{'8', 'R', 'V', 'C', 1, 1}) || IsVideoCodecHEVCRequest(EncodeVideoCodecHEVCAccepted()) {
		t.Fatal("8RVC mismatch")
	}
	cursorBytes, err := EncodeLocalCursorState(0.25, 0.75, CursorIBeam, true)
	if err != nil || len(cursorBytes) != 16 || !IsLocalCursorRequest([]byte{'8', 'R', 'C', 'U', 1, 1}) {
		t.Fatalf("8RCU mismatch: err=%v len=%d", err, len(cursorBytes))
	}
	offer, err := EncodeUDPMediaOffer(51234, bytes.Repeat([]byte{0x44}, 16))
	if err != nil || len(offer) != 24 || !IsUDPMediaRequest([]byte{'8', 'R', 'U', 'D', 1, 1}) {
		t.Fatalf("8RUD offer mismatch: err=%v len=%d", err, len(offer))
	}
	audioAck, err := EncodeAudioAccepted(48000, 2, 16)
	if err != nil || len(audioAck) != 12 || !IsAudioRequest([]byte{'8', 'R', 'A', 'U', 1, 1}) {
		t.Fatalf("8RAU mismatch: err=%v len=%d", err, len(audioAck))
	}
	if _, err := EncodeAudioPCM(1, make([]byte, 1920)); err != nil {
		t.Fatalf("8RAU PCM encode failed: %v", err)
	}
	if muted, ok := DecodeAudioMute([]byte{'8', 'R', 'A', 'U', 1, 4, 1}); !ok || !muted {
		t.Fatal("8RAU mute decode mismatch")
	}
	gpMsg := []byte{'8', 'R', 'G', 'P', 1, 3, 0, 0x10, 0x00, 255, 128, 0x40, 0x00, 0xc0, 0x00, 0x00, 0x01, 0xff, 0xff}
	st, ok := DecodeGamepadState(gpMsg)
	if !ok || st.Slot != 0 || st.Buttons != 0x1000 || st.LeftTrigger != 255 || st.RightTrigger != 128 || st.LX != 16384 || st.LY != -16384 || st.RX != 1 || st.RY != -1 {
		t.Fatalf("8RGP decode mismatch: ok=%v st=%+v", ok, st)
	}
	if !IsGamepadReleaseAll([]byte{'8', 'R', 'G', 'P', 1, 4}) || !IsGamepadRequest([]byte{'8', 'R', 'G', 'P', 1, 1}) {
		t.Fatal("8RGP request/release mismatch")
	}

	// VideoFeedbackGate loss-tolerant AcknowledgeUpTo + ResetForKeyframe
	gate := NewVideoFeedbackGate(2)
	gate.SetLossTolerant(true)
	if err := gate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	for i := uint64(1); i <= 2; i++ {
		p := VideoPacket{TimestampUs: i * 1000, Width: 320, Height: 180, IsKeyframe: i == 1, AVCC: []byte{0, 0, 0, 2, 0x65, 0x88}}
		if err := gate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	if !gate.IsFull() {
		t.Fatal("expected gate full after 2 frames")
	}
	if err := gate.Acknowledge(2000, time.Now()); err != nil {
		t.Fatalf("loss-tolerant AcknowledgeUpTo failed: %v", err)
	}
	if _, out, acked := gate.Stats(); out != 0 || acked != 2 {
		t.Fatalf("unexpected stats after AcknowledgeUpTo: out=%d acked=%d", out, acked)
	}
	for i := uint64(3); i <= 4; i++ {
		p := VideoPacket{TimestampUs: i * 1000, Width: 320, Height: 180, IsKeyframe: false, AVCC: []byte{0, 0, 0, 2, 0x41, 0x9a}}
		if err := gate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	if !gate.IsFull() {
		t.Fatal("expected gate full before ResetForKeyframe")
	}
	gate.ResetForKeyframe()
	if gate.IsFull() {
		t.Fatal("expected gate unlocked after ResetForKeyframe")
	}
	// Stale in-flight ACKs arriving after ResetForKeyframe must be ignored safely.
	if err := gate.Acknowledge(3000, time.Now()); err != nil {
		t.Fatalf("stale ACK after ResetForKeyframe failed: %v", err)
	}
	if err := gate.Acknowledge(4000, time.Now()); err != nil {
		t.Fatalf("stale ACK after ResetForKeyframe failed: %v", err)
	}
	// Future/forged ACKs must still fail closed.
	if err := gate.Acknowledge(999999, time.Now()); err == nil {
		t.Fatal("expected future ACK to fail closed in loss-tolerant mode")
	}
	// Cumulative ACK followed by duplicate/older ACK must be ignored cleanly.
	for i := uint64(5); i <= 6; i++ {
		p := VideoPacket{TimestampUs: i * 1000, Width: 320, Height: 180, IsKeyframe: false, AVCC: []byte{0, 0, 0, 2, 0x41, 0x9a}}
		if err := gate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	if err := gate.Acknowledge(6000, time.Now()); err != nil {
		t.Fatalf("cumulative ACK failed: %v", err)
	}
	if err := gate.Acknowledge(5000, time.Now()); err != nil {
		t.Fatalf("older duplicate ACK after cumulative ACK failed: %v", err)
	}
	// Strict TCP mode must continue rejecting out-of-order ACKs.
	strictGate := NewVideoFeedbackGate(2)
	if err := strictGate.AcceptFeedback(func() error { return nil }); err != nil {
		t.Fatal(err)
	}
	for i := uint64(1); i <= 2; i++ {
		p := VideoPacket{TimestampUs: i * 1000, Width: 320, Height: 180, IsKeyframe: i == 1, AVCC: []byte{0, 0, 0, 2, 0x65, 0x88}}
		if err := strictGate.WaitAndSendPacket(&p, stopCh, func([]byte, bool) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	if err := strictGate.Acknowledge(2000, time.Now()); err == nil {
		t.Fatal("expected strict TCP mode to reject out-of-order ACK")
	}
}

func TestHostTelemetryControlRoundTripAndBounds(t *testing.T) {
	if !IsHostTelemetryRequest([]byte{'8', 'R', 'T', 'M', 1, 1}) {
		t.Fatal("expected valid 8RTM request to match")
	}
	if IsHostTelemetryRequest([]byte{'8', 'R', 'T', 'M', 1, 2}) || IsHostTelemetryRequest([]byte{'8', 'R', 'T', 'M', 2, 1}) || IsHostTelemetryRequest([]byte{'8', 'R', 'T', 'M', 1, 1, 0}) {
		t.Fatal("accepted invalid 8RTM request")
	}

	sample := HostTelemetrySample{
		V:               1,
		Seq:             7,
		FPS:             59.8,
		CapAvgMs:        2.4,
		CapMaxMs:        8.1,
		EncAvgMs:        3.2,
		EncMaxMs:        7.5,
		SendMaxMs:       4.6,
		CreditWaitMaxMs: 12.3,
		HostGapMaxMs:    21.7,
		AckRttMs:        9.4,
		Out:             2,
		BrMbps:          12.0,
		UDP:             true,
		GPUPrio:         true,
		NoNew:           3,
		IDRSent:         1,
		IDRSkip:         2,
		UDPPkts:         140,
		UDPMaxDg:        18,
		MaxKB:           64,
		AllowIn:         true,
		KeysRx:          4,
		InErr:           1,
		DispHz:          60.0,
		VBlankLock:      true,
	}
	wire, err := EncodeHostTelemetrySample(sample)
	if err != nil {
		t.Fatalf("EncodeHostTelemetrySample failed: %v", err)
	}
	if len(wire) > MaxHostTelemetryBytes {
		t.Fatalf("encoded telemetry exceeded limit: %d", len(wire))
	}
	decoded, err := DecodeHostTelemetrySample(wire)
	if err != nil {
		t.Fatalf("DecodeHostTelemetrySample failed: %v", err)
	}
	if decoded != sample {
		t.Fatalf("telemetry round-trip mismatch:\n got %+v\nwant %+v", decoded, sample)
	}

	legacyWire := []byte(`8RTM` + "\x01\x02" + `{"v":1,"seq":1,"fps":60,"capAvgMs":1,"capMaxMs":2,"encAvgMs":1,"encMaxMs":2,"sendMaxMs":1,"creditWaitMaxMs":0,"hostGapMaxMs":16,"ackRttMs":5,"out":1,"brMbps":12,"udp":true,"gpuPrio":true,"noNew":0,"idrSent":0,"idrSkip":0,"udpPkts":10,"udpMaxDg":2,"maxKB":20}`)
	legacy, err := DecodeHostTelemetrySample(legacyWire)
	if err != nil {
		t.Fatalf("DecodeHostTelemetrySample legacy failed: %v", err)
	}
	if legacy.AllowIn || legacy.KeysRx != 0 || legacy.InErr != 0 || legacy.DispHz != 0 || legacy.VBlankLock {
		t.Fatalf("unexpected legacy defaults: %+v", legacy)
	}

	badVersion := sample
	badVersion.V = 2
	if _, err := EncodeHostTelemetrySample(badVersion); err == nil {
		t.Fatal("accepted invalid version on encode")
	}
	badMetric := sample
	badMetric.CapMaxMs = -1
	if _, err := EncodeHostTelemetrySample(badMetric); err == nil {
		t.Fatal("accepted negative metric on encode")
	}
	badHz := sample
	badHz.DispHz = -1
	if _, err := EncodeHostTelemetrySample(badHz); err == nil {
		t.Fatal("accepted negative dispHz on encode")
	}
	oversized := make([]byte, MaxHostTelemetryBytes+1)
	copy(oversized[:6], []byte{'8', 'R', 'T', 'M', 1, 2})
	if _, err := DecodeHostTelemetrySample(oversized); err == nil {
		t.Fatal("accepted oversized telemetry payload")
	}
	badWire := []byte{'8', 'R', 'T', 'M', 1, 2, '{', '"', 'v', '"', ':', '2', '}'}
	if _, err := DecodeHostTelemetrySample(badWire); err == nil {
		t.Fatal("accepted wrong version on decode")
	}
}

func TestDisplayProfileControlRoundTripAndBounds(t *testing.T) {
	req := []byte{'8', 'R', 'D', 'P', 1, 1, 0x09, 0x38, 0x06, 0x68, 0x00, 0x3C, 0x00, 0x01} // 2360x1640@60 flags=1
	prof, ok := DecodeDisplayProfile(req)
	if !ok || prof != (ViewerDisplayProfile{Width: 2360, Height: 1640, RefreshHz: 60, Flags: 1}) {
		t.Fatalf("DecodeDisplayProfile = (%+v, %v)", prof, ok)
	}
	acc := EncodeDisplayProfileAccepted()
	if string(acc) != "8RDP\x01\x02" {
		t.Fatalf("EncodeDisplayProfileAccepted = %q", acc)
	}
	if _, ok := DecodeDisplayProfile(req[:13]); ok {
		t.Fatal("accepted truncated 8RDP")
	}
	badW := append([]byte(nil), req...)
	badW[6], badW[7] = 0x00, 0x64 // 100 < 320
	if _, ok := DecodeDisplayProfile(badW); ok {
		t.Fatal("accepted width < 320")
	}
	badHz := append([]byte(nil), req...)
	badHz[10], badHz[11] = 0x01, 0x2C // 300 > 240
	if _, ok := DecodeDisplayProfile(badHz); ok {
		t.Fatal("accepted refreshHz > 240")
	}
}

func TestUDPMediaV2ControlAndTelemetry(t *testing.T) {
	req := []byte{'8', 'R', 'U', '2', 1, 1, 0x00, 0x1f}
	caps, ok := DecodeUDPMediaV2Request(req)
	if !ok || caps != UDPMediaV2CapAll {
		t.Fatalf("DecodeUDPMediaV2Request = (%x, %v)", caps, ok)
	}
	acc := EncodeUDPMediaV2Accepted(caps)
	if string(acc) != "8RU2\x01\x02\x00\x1f" {
		t.Fatalf("EncodeUDPMediaV2Accepted = %x", acc)
	}
	baseReq := []byte{'8', 'R', 'U', '2', 1, 1, 0x00, 0x17}
	if baseCaps, bok := DecodeUDPMediaV2Request(baseReq); !bok || baseCaps != UDPMediaV2CapBase {
		t.Fatalf("DecodeUDPMediaV2Request(base) = (%x, %v)", baseCaps, bok)
	}
	if _, ok := DecodeUDPMediaV2Request(req[:7]); ok {
		t.Fatal("accepted truncated 8RU2 request")
	}
	sample := HostTelemetrySample{
		V: 1, Seq: 5, FPS: 60, UDP: true, UDPV2: true, RtxSent: 3, EncDirect: true, NvencErr: "init:8", RpiSent: 2,
		VsyncAdjUs: -180, VsyncLock: true,
	}
	enc, err := EncodeHostTelemetrySample(sample)
	if err != nil {
		t.Fatal(err)
	}
	dec, err := DecodeHostTelemetrySample(enc)
	if err != nil || !dec.UDPV2 || dec.RtxSent != 3 || !dec.EncDirect || dec.NvencErr != "init:8" || dec.RpiSent != 2 || dec.VsyncAdjUs != -180 || !dec.VsyncLock {
		t.Fatalf("8RTM v2 round trip failed: %+v err=%v", dec, err)
	}
	bad := sample
	bad.VsyncAdjUs = 1001
	if _, err := EncodeHostTelemetrySample(bad); err == nil {
		t.Fatal("accepted out-of-range VsyncAdjUs")
	}
	for _, badErr := range []string{"bad/path", "has space", "012345678901234567890123456789012"} {
		badSample := sample
		badSample.NvencErr = badErr
		if _, err := EncodeHostTelemetrySample(badSample); err == nil {
			t.Fatalf("accepted invalid NvencErr %q", badErr)
		}
		badWire := []byte(`8RTM` + "\x01\x02" + `{"v":1,"seq":1,"nvencErr":"` + badErr + `"}`)
		if _, err := DecodeHostTelemetrySample(badWire); err == nil {
			t.Fatalf("decoded invalid NvencErr %q", badErr)
		}
	}
	// Verify CreditWindow accepts up to 8.
	w := NewCreditWindow(8)
	t0 := time.Now()
	for i := uint64(1); i <= 8; i++ {
		if err := w.Sent(i, t0.Add(time.Duration(i)*time.Millisecond)); err != nil {
			t.Fatalf("Sent(%d) failed with window 8: %v", i, err)
		}
	}
	if !w.IsFull() {
		t.Fatal("expected CreditWindow(8) full after 8 sends")
	}
}

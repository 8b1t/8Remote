package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestUDPMediaSealOpenAndReplay(t *testing.T) {
	secret := bytes.Repeat([]byte{0x33}, 32)
	sessionID := bytes.Repeat([]byte{0x9a}, 16)
	sealer, err := NewUDPMediaSealer(secret, sessionID, UDPMediaDirHostToView)
	if err != nil {
		t.Fatal(err)
	}
	opener, err := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)
	if err != nil {
		t.Fatal(err)
	}

	payload := bytes.Repeat([]byte{0x5a}, 3000) // 3 data shards + 1 XOR parity shard
	wires, err := sealer.Seal(MakeUDPMediaFrameID(2, 5), payload, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(wires) != 4 {
		t.Fatalf("expected 3 data + 1 parity datagram, got %d", len(wires))
	}

	// Open with shard 1 dropped and reconstruct via XOR parity.
	var shards = make(map[int][]byte)
	var parity []byte
	for _, i := range []int{0, 2, 3} {
		frag, err := opener.Open(wires[i])
		if err != nil {
			t.Fatalf("open shard %d failed: %v", i, err)
		}
		if frag.FrameID != MakeUDPMediaFrameID(2, 5) || frag.Count != 3 || frag.TotalBytes != len(payload) {
			t.Fatalf("unexpected frag metadata: %+v", frag)
		}
		if frag.Index == frag.Count {
			parity = frag.Payload
		} else {
			shards[frag.Index] = frag.Payload
		}
	}
	recovered := append([]byte(nil), parity...)
	xorInto(recovered, shards[0])
	xorInto(recovered, shards[2])
	shards[1] = recovered[:UDPMediaPayloadBytes]
	var rebuilt []byte
	for i := 0; i < 3; i++ {
		rebuilt = append(rebuilt, shards[i]...)
	}
	if !bytes.Equal(rebuilt, payload) {
		t.Fatal("XOR parity reconstruction mismatch")
	}

	// Replay and wrong-direction checks must fail.
	if _, err := opener.Open(wires[0]); err == nil {
		t.Fatal("accepted replayed datagram")
	}
	wrongDir, _ := NewUDPMediaOpener(secret, sessionID, UDPMediaDirViewToHost, true)
	if _, err := wrongDir.Open(wires[1]); err == nil {
		t.Fatal("accepted wrong-direction datagram")
	}
	tampered := append([]byte(nil), wires[1]...)
	tampered[len(tampered)-1] ^= 1
	if _, err := opener.Open(tampered); err == nil {
		t.Fatal("accepted tampered datagram")
	}
}

func TestUDPMediaSenderProbeAndSend(t *testing.T) {
	secret := bytes.Repeat([]byte{0x12}, 32)
	sessionID := bytes.Repeat([]byte{0xab}, 16)
	var mu sync.Mutex
	confirmedCh := make(chan uint16, 1)

	sender, port, err := NewUDPMediaSender(secret, sessionID, net.ParseIP("127.0.0.1"), func(peerPort uint16) {
		mu.Lock()
		defer mu.Unlock()
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	probeSealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	probes, err := probeSealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if err != nil || len(probes) != 1 {
		t.Fatalf("probe seal failed: %v %d", err, len(probes))
	}
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}
	if _, err := client.WriteToUDP(probes[0], target); err != nil {
		t.Fatal(err)
	}

	select {
	case peerPort := <-confirmedCh:
		if peerPort != uint16(client.LocalAddr().(*net.UDPAddr).Port) {
			t.Fatalf("unexpected confirmed peer port: %d", peerPort)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not confirm authenticated loopback probe")
	}

	raw := bytes.Repeat([]byte{0x77}, 1500)
	n, err := sender.SendPFrame(1, 1, raw)
	if err != nil || n != 3 {
		t.Fatalf("expected 3 datagrams (2 data + 1 parity), got n=%d err=%v", n, err)
	}
	opener, _ := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)
	buf := make([]byte, UDPMediaMaxWireBytes)
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	got := 0
	for i := 0; i < 3; i++ {
		readN, _, err := client.ReadFromUDP(buf)
		if err != nil {
			t.Fatalf("read datagram %d failed: %v", i, err)
		}
		if _, err := opener.Open(buf[:readN]); err != nil {
			t.Fatalf("open datagram %d failed: %v", i, err)
		}
		got++
	}
	if got != 3 {
		t.Fatalf("expected 3 verified datagrams, got %d", got)
	}

	// Verify paced multi-datagram (>6 shards) P-frame transmission and stride-4 interleaved FEC.
	largeRaw := bytes.Repeat([]byte{0x42}, 16*UDPMediaPayloadBytes-200) // 16 data + 4 parity = 20 datagrams
	largeN, err := sender.SendPFrame(1, 2, largeRaw)
	if err != nil || largeN != 20 {
		t.Fatalf("expected 20 datagrams (16 data + 4 parity), got n=%d err=%v", largeN, err)
	}
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	for i := 0; i < largeN; i++ {
		readN, _, err := client.ReadFromUDP(buf)
		if err != nil {
			t.Fatalf("read large datagram %d failed: %v", i, err)
		}
		if _, err := opener.Open(buf[:readN]); err != nil {
			t.Fatalf("open large datagram %d failed: %v", i, err)
		}
	}
}

func TestUDPMediaSenderPingEcho(t *testing.T) {
	secret := bytes.Repeat([]byte{0x44}, 32)
	sessionID := bytes.Repeat([]byte{0xcd}, 16)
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

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}

	sealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	opener, _ := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, false)

	tsPayload := make([]byte, 8)
	binary.BigEndian.PutUint64(tsPayload, 0x0123456789abcdef)

	// Ping before probe confirmation must be rejected with no echo.
	earlyPing, err := sealer.Seal(UDPMediaPingFrameID, tsPayload, false)
	if err != nil || len(earlyPing) != 1 {
		t.Fatalf("seal early ping: %v", err)
	}
	if _, err := client.WriteToUDP(earlyPing[0], target); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(1500 * time.Millisecond)
	for {
		_, _, _, rejected := sender.Stats()
		if rejected >= 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("expected pre-confirmation ping to be rejected")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Confirm peer with authenticated probe.
	probes, err := sealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if err != nil || len(probes) != 1 {
		t.Fatalf("seal probe: %v", err)
	}
	if _, err := client.WriteToUDP(probes[0], target); err != nil {
		t.Fatal(err)
	}
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("UDP sender did not confirm probe")
	}

	// Invalid ping length (4 bytes) after confirmation must be rejected.
	_, _, _, rejectedBefore := sender.Stats()
	badPing, err := sealer.Seal(UDPMediaPingFrameID, []byte{1, 2, 3, 4}, false)
	if err != nil || len(badPing) != 1 {
		t.Fatalf("seal bad ping: %v", err)
	}
	if _, err := client.WriteToUDP(badPing[0], target); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(1500 * time.Millisecond)
	for {
		_, _, _, rejected := sender.Stats()
		if rejected > rejectedBefore {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("expected invalid-length ping to be rejected")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Valid 8-byte ping after confirmation must be echoed identically.
	ping, err := sealer.Seal(UDPMediaPingFrameID, tsPayload, false)
	if err != nil || len(ping) != 1 {
		t.Fatalf("seal ping: %v", err)
	}
	if _, err := client.WriteToUDP(ping[0], target); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, UDPMediaMaxWireBytes)
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	readN, _, err := client.ReadFromUDP(buf)
	if err != nil {
		t.Fatalf("read ping echo: %v", err)
	}
	frag, err := opener.Open(buf[:readN])
	if err != nil {
		t.Fatalf("open ping echo: %v", err)
	}
	if frag.FrameID != UDPMediaPingFrameID || frag.Count != 1 || !bytes.Equal(frag.Payload, tsPayload) {
		t.Fatalf("unexpected echo fragment: %+v", frag)
	}
}

func TestUDPMediaSenderFixedPort(t *testing.T) {
	// Reserve and release a free local UDP port to test binding a specific non-zero port.
	probeSock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	wantPort := uint16(probeSock.LocalAddr().(*net.UDPAddr).Port)
	_ = probeSock.Close()

	secret := bytes.Repeat([]byte{0x55}, 32)
	sessionID := bytes.Repeat([]byte{0xef}, 16)
	confirmedCh := make(chan uint16, 1)

	sender, gotPort, err := NewUDPMediaSenderOnPort(secret, sessionID, net.ParseIP("127.0.0.1"), wantPort, func(peerPort uint16) {
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatalf("NewUDPMediaSenderOnPort(%d): %v", wantPort, err)
	}
	defer sender.Close()
	if gotPort != wantPort {
		t.Fatalf("bound port = %d, want %d", gotPort, wantPort)
	}

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	sealer, _ := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	probes, err := sealer.Seal(UDPMediaProbeFrameID, sessionID, false)
	if err != nil || len(probes) != 1 {
		t.Fatalf("seal probe: %v", err)
	}
	if _, err := client.WriteToUDP(probes[0], &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(gotPort)}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("fixed-port UDP sender did not confirm probe")
	}
	if n, err := sender.SendPFrame(1, 1, bytes.Repeat([]byte{0x99}, 1400)); err != nil || n != 3 {
		t.Fatalf("expected 3 datagrams on fixed port, got n=%d err=%v", n, err)
	}
}

type recordingWriter struct {
	writes [][]byte
}

func (r *recordingWriter) Write(p []byte) (int, error) {
	cp := append([]byte(nil), p...)
	r.writes = append(r.writes, cp)
	return len(p), nil
}

func TestWriteFramedSingleWrite(t *testing.T) {
	var rec recordingWriter
	payload := []byte("8Remote-single-write-check")
	if err := writeFramed(&rec, payload); err != nil {
		t.Fatalf("writeFramed failed: %v", err)
	}
	if len(rec.writes) != 1 {
		t.Fatalf("expected exactly 1 Write call, got %d", len(rec.writes))
	}
	got := rec.writes[0]
	if len(got) != 4+len(payload) {
		t.Fatalf("unexpected framed length: got %d want %d", len(got), 4+len(payload))
	}
	if n := int(binary.BigEndian.Uint32(got[:4])); n != len(payload) {
		t.Fatalf("unexpected length header: got %d want %d", n, len(payload))
	}
	if !bytes.Equal(got[4:], payload) {
		t.Fatalf("payload mismatch: got %q want %q", got[4:], payload)
	}
}

func TestUDPMediaRequestCooldown(t *testing.T) {
	var last time.Time
	base := time.Date(2026, 12, 25, 13, 0, 0, 0, time.UTC)

	if !allowUDPMediaRequest(&last, base) {
		t.Fatal("initial request must be allowed")
	}
	if allowUDPMediaRequest(&last, base.Add(time.Second)) {
		t.Fatal("duplicate request at +1s must be suppressed")
	}
	if allowUDPMediaRequest(&last, base.Add(udpMediaReqCooldown-time.Millisecond)) {
		t.Fatal("duplicate request just before cooldown must be suppressed")
	}
	if !allowUDPMediaRequest(&last, base.Add(udpMediaReqCooldown)) {
		t.Fatal("re-request at cooldown boundary must be allowed")
	}
	if allowUDPMediaRequest(&last, base.Add(udpMediaReqCooldown+500*time.Millisecond)) {
		t.Fatal("duplicate request within second cooldown window must be suppressed")
	}
	if !allowUDPMediaRequest(&last, base.Add(2*udpMediaReqCooldown)) {
		t.Fatal("re-request after second cooldown window must be allowed")
	}
}

func TestHostChannelUDPMediaRequestCooldown(t *testing.T) {
	hostConn, viewerConn := net.Pipe()
	defer viewerConn.Close()

	secret := bytes.Repeat([]byte{0x66}, 32)
	var reqCount atomic.Int32
	done := make(chan struct{})
	ch := NewHostChannel(hostConn, secret, SessionCallbacks{
		OnUDPMediaReq: func() {
			reqCount.Add(1)
		},
		OnDisconnect: func(string) {
			close(done)
		},
	})
	go ch.Run("")

	_ = viewerConn.SetDeadline(time.Now().Add(5 * time.Second))
	viewerNonce := bytes.Repeat([]byte{0x77}, 32)
	hello, err := MakeViewerHello(secret, viewerNonce)
	if err != nil {
		t.Fatal(err)
	}
	helloJSON, err := json.Marshal(hello)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeFramed(viewerConn, helloJSON); err != nil {
		t.Fatal(err)
	}
	respJSON, err := readFramed(viewerConn, MaxHandshakeBytes)
	if err != nil {
		t.Fatal(err)
	}
	var resp HandshakeMessage
	if err := json.Unmarshal(respJSON, &resp); err != nil || !VerifyHostResponse(resp, secret, viewerNonce) {
		t.Fatalf("host response verify failed: %v", err)
	}
	v2hKey, err := DeriveDirectionKey(secret, viewerNonce, resp.Nonce, viewerDirectionInfo)
	if err != nil {
		t.Fatal(err)
	}
	h2vKey, err := DeriveDirectionKey(secret, viewerNonce, resp.Nonce, hostDirectionInfo)
	if err != nil {
		t.Fatal(err)
	}
	send, err := NewCipherDirection(v2hKey, viewerDirectionInfo)
	if err != nil {
		t.Fatal(err)
	}
	recv, err := NewCipherDirection(h2vKey, hostDirectionInfo)
	if err != nil {
		t.Fatal(err)
	}

	sendMsg := func(msgType byte, body []byte) {
		t.Helper()
		payload, err := FrameMessage(msgType, body)
		if err != nil {
			t.Fatal(err)
		}
		box, err := send.Seal(payload)
		if err != nil {
			t.Fatal(err)
		}
		if err := writeFramed(viewerConn, box); err != nil {
			t.Fatal(err)
		}
	}

	sendMsg(MsgTypeReady, nil)
	udpReq := []byte{'8', 'R', 'U', 'D', 1, 1}
	sendMsg(MsgTypePing, udpReq)
	sendMsg(MsgTypePing, udpReq)

	// Wait for both echoed pongs so we know HostChannel processed both pings.
	for i := 0; i < 2; i++ {
		box, err := readFramed(viewerConn, MaxFrameBytes)
		if err != nil {
			t.Fatalf("read pong %d: %v", i+1, err)
		}
		plain, err := recv.Open(box)
		if err != nil {
			t.Fatalf("open pong %d: %v", i+1, err)
		}
		if len(plain) != 1+len(udpReq) || plain[0] != MsgTypePong || !bytes.Equal(plain[1:], udpReq) {
			t.Fatalf("unexpected pong %d: %x", i+1, plain)
		}
	}

	sendMsg(MsgTypeDisconnect, nil)
	<-done

	if got := reqCount.Load(); got != 1 {
		t.Fatalf("expected OnUDPMediaReq to fire once within cooldown, got %d", got)
	}
}

func TestUDPMediaAudioInputGamepadAndOptions(t *testing.T) {
	secret := bytes.Repeat([]byte{0x42}, 32)
	sessionID := bytes.Repeat([]byte{0x13}, 16)
	confirmedCh := make(chan uint16, 1)

	sender, port, err := NewUDPMediaSender(secret, sessionID, net.ParseIP("127.0.0.1"), func(peerPort uint16) {
		select {
		case confirmedCh <- peerPort:
		default:
		}
	})
	if err != nil {
		t.Fatalf("NewUDPMediaSender: %v", err)
	}
	defer sender.Close()

	var mu sync.Mutex
	var gotInputs []InputMessage
	var gotGamepads []GamepadState
	sender.SetInputHandlers(
		func(msg InputMessage) {
			mu.Lock()
			gotInputs = append(gotInputs, msg)
			mu.Unlock()
		},
		func(st GamepadState) {
			mu.Lock()
			gotGamepads = append(gotGamepads, st)
			mu.Unlock()
		},
	)

	client, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	hostAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)}

	sealer, err := NewUDPMediaSealer(secret, sessionID, UDPMediaDirViewToHost)
	if err != nil {
		t.Fatal(err)
	}
	opener, err := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)
	if err != nil {
		t.Fatal(err)
	}

	sendSealed := func(frameID uint64, payload []byte) {
		t.Helper()
		wires, err := sealer.Seal(frameID, payload, false)
		if err != nil || len(wires) != 1 {
			t.Fatalf("seal frame %d: %v (len=%d)", frameID, err, len(wires))
		}
		if _, err := client.WriteToUDP(wires[0], hostAddr); err != nil {
			t.Fatal(err)
		}
	}

	sendSealed(UDPMediaProbeFrameID, sessionID)
	select {
	case <-confirmedCh:
	case <-time.After(2 * time.Second):
		t.Fatal("sender did not confirm probe")
	}

	// 1. SendAudio sends single-datagram ADPCM block decodable by opener + DecodeStereoIMAADPCM.
	var enc StereoIMAADPCMEncoder
	pcm := makeSinePCM(0, 960)
	block, err := enc.Encode(7, pcm)
	if err != nil {
		t.Fatal(err)
	}
	if err := sender.SendAudio(block); err != nil {
		t.Fatalf("SendAudio failed: %v", err)
	}
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, UDPMediaMaxWireBytes+64)
	n, _, err := client.ReadFromUDP(buf)
	if err != nil {
		t.Fatalf("read audio datagram: %v", err)
	}
	frag, err := opener.Open(buf[:n])
	if err != nil {
		t.Fatalf("open audio datagram: %v", err)
	}
	if frag.FrameID != UDPMediaAudioFrameID || frag.Count != 1 || !bytes.Equal(frag.Payload, block) {
		t.Fatalf("unexpected audio fragment: frameID=%d count=%d len=%d", frag.FrameID, frag.Count, len(frag.Payload))
	}
	seq, decPCM, err := DecodeStereoIMAADPCM(frag.Payload)
	if err != nil || seq != 7 || len(decPCM) != len(pcm) {
		t.Fatalf("decode audio: seq=%d len=%d err=%v", seq, len(decPCM), err)
	}

	// 2. UDPMediaInputFrameID allows relativeMove, move (with stale drop), and scroll; rejects everything else.
	dx, dy := 5.0, -3.0
	x, y := 0.5, 0.5
	key := uint16(0)
	btn := 0
	text := "hi"
	mustJSON := func(m InputMessage) []byte {
		b, err := json.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "relativeMove", Seq: 1, Dx: &dx, Dy: &dy}))
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "move", Seq: 10, X: &x, Y: &y}))
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "move", Seq: 9, X: &x, Y: &y})) // stale
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "scroll", Seq: 11, Dx: &dx, Dy: &dy}))
	// Forbidden on UDP:
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "keyDown", Seq: 12, KeyCode: &key}))
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "down", Seq: 13, Button: &btn}))
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "up", Seq: 14, Button: &btn}))
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "text", Seq: 15, Text: &text}))
	sendSealed(UDPMediaInputFrameID, mustJSON(InputMessage{V: 1, Kind: "releaseAll", Seq: 16}))
	sendSealed(UDPMediaInputFrameID, []byte("{bad json"))

	// 3. UDPMediaGamepadFrameID delivers valid 8RGP state.
	gp := []byte{'8', 'R', 'G', 'P', 1, 3, 0, 0x10, 0x00, 0x20, 0x40, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08}
	sendSealed(UDPMediaGamepadFrameID, gp)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		nIn, nGP := len(gotInputs), len(gotGamepads)
		mu.Unlock()
		_, _, _, rej := sender.Stats()
		if nIn == 3 && nGP == 1 && rej >= 6 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(gotInputs) != 3 {
		t.Fatalf("expected 3 admitted UDP inputs, got %d: %+v", len(gotInputs), gotInputs)
	}
	if gotInputs[0].Kind != "relativeMove" || gotInputs[1].Kind != "move" || gotInputs[1].Seq != 10 || gotInputs[2].Kind != "scroll" {
		t.Fatalf("unexpected admitted UDP inputs: %+v", gotInputs)
	}
	if len(gotGamepads) != 1 || gotGamepads[0].Slot != 0 || gotGamepads[0].Buttons != 0x1000 {
		t.Fatalf("unexpected admitted UDP gamepad: %+v", gotGamepads)
	}
	if _, _, _, rej := sender.Stats(); rej != 6 {
		t.Fatalf("expected 6 rejected UDP inputs, got %d", rej)
	}

	// 4. SetOptions(false, true) disables XOR parity datagrams (2500 B -> 3 shards, no parity 4th).
	sender.SetOptions(false, true)
	nSent, err := sender.SendPFrame(1, 1, bytes.Repeat([]byte{0xab}, 2500))
	if err != nil || nSent != 3 {
		t.Fatalf("expected 3 datagrams without parity, got n=%d err=%v", nSent, err)
	}
}

func TestUDPPaceBatch(t *testing.T) {
	for _, n := range []int{0, 1, 5, 10} {
		batch, sleeps := udpPaceBatch(n)
		if sleeps != 0 || batch != n {
			t.Fatalf("udpPaceBatch(%d) = (%d, %d), want (%d, 0)", n, batch, sleeps, n)
		}
	}
	for _, n := range []int{11, 20, 30, 40} {
		batch, sleeps := udpPaceBatch(n)
		if batch != 10 || sleeps != 3 {
			t.Fatalf("udpPaceBatch(%d) = (%d, %d), want (10, 3)", n, batch, sleeps)
		}
	}
	for n := 41; n <= 56; n++ {
		batch, sleeps := udpPaceBatch(n)
		if sleeps != 3 || batch > 14 {
			t.Fatalf("udpPaceBatch(%d) = (batch=%d, sleeps=%d), want sleeps=3 batch<=14", n, batch, sleeps)
		}
	}
	for n := 57; n <= 70; n++ {
		batch, sleeps := udpPaceBatch(n)
		if sleeps != 4 || batch > 14 {
			t.Fatalf("udpPaceBatch(%d) = (batch=%d, sleeps=%d), want sleeps=4 batch<=14", n, batch, sleeps)
		}
	}
	for n := 71; n <= 200; n++ {
		batch, sleeps := udpPaceBatch(n)
		if sleeps != 5 {
			t.Fatalf("udpPaceBatch(%d) sleeps = %d, want 5", n, sleeps)
		}
		if n <= 90 && batch > 15 {
			t.Fatalf("udpPaceBatch(%d) batch = %d, want <=15", n, batch)
		}
	}
	for n := 11; n <= 200; n++ {
		batch, sleeps := udpPaceBatch(n)
		actualSleeps := 0
		for i := 0; i < n; i++ {
			if i > 0 && i%batch == 0 && actualSleeps < sleeps {
				actualSleeps++
			}
		}
		tail := n - actualSleeps*batch
		if tail <= 0 || tail > batch {
			t.Fatalf("udpPaceBatch(%d) = (batch=%d, sleeps=%d) left unbalanced tail=%d (actualSleeps=%d)",
				n, batch, sleeps, tail, actualSleeps)
		}
	}
}

func TestUDPMediaInterleavedFECBurstRecovery(t *testing.T) {
	secret := bytes.Repeat([]byte{0x24}, 32)
	sessionID := bytes.Repeat([]byte{0x68}, 16)
	sealer, err := NewUDPMediaSealer(secret, sessionID, UDPMediaDirHostToView)
	if err != nil {
		t.Fatal(err)
	}
	opener, err := NewUDPMediaOpener(secret, sessionID, UDPMediaDirHostToView, true)
	if err != nil {
		t.Fatal(err)
	}

	reconstruct := func(payload []byte, dropped map[int]bool, wantParity int) {
		t.Helper()
		count := (len(payload) + UDPMediaPayloadBytes - 1) / UDPMediaPayloadBytes
		wires, err := sealer.Seal(MakeUDPMediaFrameID(4, 9), payload, true)
		if err != nil {
			t.Fatal(err)
		}
		if len(wires) != count+wantParity {
			t.Fatalf("expected %d datagrams (%d data + %d parity), got %d", count+wantParity, count, wantParity, len(wires))
		}
		shards := make(map[int][]byte)
		parities := make(map[int][]byte)
		for i, w := range wires {
			if dropped[i] {
				continue
			}
			frag, err := opener.Open(w)
			if err != nil {
				t.Fatalf("open shard %d failed: %v", i, err)
			}
			if frag.Index >= frag.Count {
				parities[frag.Index-frag.Count] = frag.Payload
			} else {
				shards[frag.Index] = frag.Payload
			}
		}
		for g := 0; g < wantParity; g++ {
			var missing []int
			for idx := g; idx < count; idx += wantParity {
				if _, ok := shards[idx]; !ok {
					missing = append(missing, idx)
				}
			}
			if len(missing) == 1 {
				rec := append([]byte(nil), parities[g]...)
				for idx := g; idx < count; idx += wantParity {
					if idx != missing[0] {
						xorInto(rec, shards[idx])
					}
				}
				size := UDPMediaPayloadBytes
				if rem := len(payload) - missing[0]*UDPMediaPayloadBytes; rem < size {
					size = rem
				}
				shards[missing[0]] = rec[:size]
			}
		}
		var rebuilt []byte
		for i := 0; i < count; i++ {
			s, ok := shards[i]
			if !ok {
				t.Fatalf("shard %d was not recovered", i)
			}
			rebuilt = append(rebuilt, s...)
		}
		if !bytes.Equal(rebuilt, payload) {
			t.Fatalf("reconstructed payload mismatch for count=%d parity=%d", count, wantParity)
		}
	}

	// 6-shard stride-2: drop 2 consecutive shards (#2, #3).
	p6 := make([]byte, 6*UDPMediaPayloadBytes-111)
	for i := range p6 {
		p6[i] = byte((i*37 + 13) & 0xff)
	}
	reconstruct(p6, map[int]bool{2: true, 3: true}, 2)

	// 16-shard stride-4: drop 4 consecutive shards (#8, #9, #10, #11).
	p16 := make([]byte, 16*UDPMediaPayloadBytes-333)
	for i := range p16 {
		p16[i] = byte((i*53 + 7) & 0xff)
	}
	reconstruct(p16, map[int]bool{8: true, 9: true, 10: true, 11: true}, 4)

	// Out-of-range parity index (index == count + parityCount) must be rejected by Opener.
	badWire, err := sealer.Seal(MakeUDPMediaFrameID(5, 1), p6, true)
	if err != nil {
		t.Fatal(err)
	}
	// Mutate index header to 8 (count=6, parity=2 -> valid 0..7) and test rejection.
	fake := append([]byte(nil), badWire[6]...)
	fake[23] = 8
	if _, err := opener.Open(fake); err == nil {
		t.Fatal("accepted out-of-range parity shard index")
	}
}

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

	// Verify paced multi-datagram (>6 shards) P-frame transmission and verification.
	largeRaw := bytes.Repeat([]byte{0x42}, 16*UDPMediaPayloadBytes-200) // 16 data + 1 parity = 17 datagrams
	largeN, err := sender.SendPFrame(1, 2, largeRaw)
	if err != nil || largeN != 17 {
		t.Fatalf("expected 17 datagrams (16 data + 1 parity), got n=%d err=%v", largeN, err)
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

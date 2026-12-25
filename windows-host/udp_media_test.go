package main

import (
	"bytes"
	"encoding/binary"
	"net"
	"sync"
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

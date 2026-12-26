package main

import (
	"bytes"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

const (
	UDPMediaMaxWireBytes   = 1200
	UDPMediaMaxFrameBytes  = 2 * 1024 * 1024
	UDPMediaPayloadBytes   = 1140
	UDPMediaHeaderBytes    = 32
	UDPMediaReplayWindow   = 4096
	UDPMediaProbeFrameID   = uint64(1)
	UDPMediaPingFrameID    = uint64(2)
	UDPMediaAudioFrameID   = uint64(3)
	UDPMediaInputFrameID   = uint64(4)
	UDPMediaGamepadFrameID = uint64(5)
	UDPMediaAckFrameID     = uint64(6)
	UDPMediaNACKFrameID    = uint64(7)
	UDPMediaVSyncFrameID   = uint64(8)
	UDPMediaRPIFrameID     = uint64(9)
	UDPMediaDirHostToView  = uint8(1)
	UDPMediaDirViewToHost  = uint8(2)
)

var udpMediaMagic = [5]byte{0x38, 0x52, 0x44, 0x47, 1} // "8RDG", v1

func MakeUDPMediaFrameID(gopID, pIndex uint32) uint64 {
	return (uint64(gopID) << 32) | uint64(pIndex)
}

func deriveUDPMediaKey(secret, sessionID []byte, dir uint8) ([]byte, error) {
	if len(secret) != 32 || len(sessionID) != 16 {
		return nil, errors.New("invalid UDP media key material")
	}
	info := fmt.Sprintf("8Remote/UDPMedia/v1/%d", dir)
	return hkdf.Key(sha256.New, secret, sessionID, info, 32)
}

func xorInto(dst, src []byte) {
	for i := 0; i < len(src); i++ {
		dst[i] ^= src[i]
	}
}

// udpParityCount selects interleaved XOR FEC depth so Wi-Fi A-MPDU burst drops
// of 2-4 consecutive datagrams recover instantaneously without an IDR stall.
func udpParityCount(dataShards int) int {
	switch {
	case dataShards < 2:
		return 0
	case dataShards <= 3:
		return 1
	case dataShards <= 7:
		return 2
	default:
		return 4
	}
}

type UDPMediaSealer struct {
	mu        sync.Mutex
	aead      *chacha20Poly1305
	dir       uint8
	sequence  uint64
	exhausted bool
}

func NewUDPMediaSealer(secret, sessionID []byte, dir uint8) (*UDPMediaSealer, error) {
	key, err := deriveUDPMediaKey(secret, sessionID, dir)
	if err != nil {
		return nil, err
	}
	aead, err := newChaCha20Poly1305(key)
	if err != nil {
		return nil, err
	}
	return &UDPMediaSealer{aead: aead, dir: dir}, nil
}

func (s *UDPMediaSealer) Seal(frameID uint64, payload []byte, addParity bool) ([][]byte, error) {
	if frameID == 0 || len(payload) == 0 || len(payload) > UDPMediaMaxFrameBytes {
		return nil, errors.New("invalid UDP media frame")
	}
	count := (len(payload) + UDPMediaPayloadBytes - 1) / UDPMediaPayloadBytes
	parityCount := 0
	if addParity {
		parityCount = udpParityCount(count)
	}
	wireCount := count + parityCount

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.exhausted || uint64(wireCount-1) > math.MaxUint64-s.sequence {
		return nil, errors.New("UDP media sequence exhausted")
	}

	out := make([][]byte, 0, wireCount)
	var parities [][]byte
	if parityCount > 0 {
		parities = make([][]byte, parityCount)
		for g := 0; g < parityCount; g++ {
			parities[g] = make([]byte, UDPMediaPayloadBytes)
		}
	}
	var nonce [12]byte
	for idx := 0; idx < wireCount; idx++ {
		var part []byte
		if idx >= count {
			part = parities[idx-count]
		} else {
			start := idx * UDPMediaPayloadBytes
			end := start + UDPMediaPayloadBytes
			if end > len(payload) {
				end = len(payload)
			}
			part = payload[start:end]
			if parityCount > 0 {
				xorInto(parities[idx%parityCount], part)
			}
		}
		header := make([]byte, UDPMediaHeaderBytes)
		copy(header[0:5], udpMediaMagic[:])
		header[5] = s.dir
		binary.BigEndian.PutUint64(header[6:14], s.sequence)
		binary.BigEndian.PutUint64(header[14:22], frameID)
		binary.BigEndian.PutUint16(header[22:24], uint16(idx))
		binary.BigEndian.PutUint16(header[24:26], uint16(count))
		binary.BigEndian.PutUint32(header[26:30], uint32(len(payload)))
		binary.BigEndian.PutUint16(header[30:32], uint16(len(part)))

		binary.BigEndian.PutUint64(nonce[4:12], s.sequence)
		wire := make([]byte, UDPMediaHeaderBytes, UDPMediaHeaderBytes+len(part)+aeadTagSize)
		copy(wire, header)
		wire = s.aead.seal(wire, nonce[:], part, header)
		out = append(out, wire)
		if s.sequence == math.MaxUint64 {
			s.exhausted = true
		} else {
			s.sequence++
		}
	}
	return out, nil
}

type UDPMediaFragment struct {
	Seq         uint64
	FrameID     uint64
	Index       int
	Count       int
	TotalBytes  int
	Payload     []byte
	Version     uint8
	ParityCount int
	Flags       uint8
}

type UDPMediaOpener struct {
	mu            sync.Mutex
	aead          *chacha20Poly1305
	dir           uint8
	permitsParity bool
	hasHighest    bool
	highest       uint64
	seen          [UDPMediaReplayWindow]uint64
	seenValid     [UDPMediaReplayWindow]bool
}

func NewUDPMediaOpener(secret, sessionID []byte, dir uint8, permitsParity bool) (*UDPMediaOpener, error) {
	key, err := deriveUDPMediaKey(secret, sessionID, dir)
	if err != nil {
		return nil, err
	}
	aead, err := newChaCha20Poly1305(key)
	if err != nil {
		return nil, err
	}
	return &UDPMediaOpener{aead: aead, dir: dir, permitsParity: permitsParity}, nil
}

func (o *UDPMediaOpener) Open(wire []byte) (UDPMediaFragment, error) {
	if len(wire) < 6 || !bytes.Equal(wire[0:4], udpMediaMagic[0:4]) || wire[5] != o.dir {
		return UDPMediaFragment{}, errors.New("invalid UDP media datagram")
	}
	if wire[4] == 2 {
		return o.openV2(wire)
	}
	if wire[4] != 1 || len(wire) <= UDPMediaHeaderBytes+aeadTagSize || len(wire) > UDPMediaMaxWireBytes {
		return UDPMediaFragment{}, errors.New("invalid UDP media datagram")
	}
	seq := binary.BigEndian.Uint64(wire[6:14])
	frameID := binary.BigEndian.Uint64(wire[14:22])
	index := int(binary.BigEndian.Uint16(wire[22:24]))
	count := int(binary.BigEndian.Uint16(wire[24:26]))
	total := int(binary.BigEndian.Uint32(wire[26:30]))
	size := int(binary.BigEndian.Uint16(wire[30:32]))

	expectedCount := (total + UDPMediaPayloadBytes - 1) / UDPMediaPayloadBytes
	maxParity := 0
	if o.permitsParity {
		maxParity = udpParityCount(count)
	}
	expectedSize := UDPMediaPayloadBytes
	if index < count {
		rem := total - index*UDPMediaPayloadBytes
		if rem < expectedSize {
			expectedSize = rem
		}
	}
	if frameID == 0 || total <= 0 || total > UDPMediaMaxFrameBytes || count != expectedCount ||
		!(index < count || (maxParity > 0 && index >= count && index < count+maxParity)) ||
		size != expectedSize || len(wire) != UDPMediaHeaderBytes+size+aeadTagSize {
		return UDPMediaFragment{}, errors.New("invalid UDP media fragment header")
	}

	o.mu.Lock()
	defer o.mu.Unlock()
	if o.hasHighest && seq <= o.highest && o.highest-seq >= UDPMediaReplayWindow {
		return UDPMediaFragment{}, errors.New("replayed UDP media datagram")
	}
	slot := seq % UDPMediaReplayWindow
	if o.seenValid[slot] && o.seen[slot] == seq {
		return UDPMediaFragment{}, errors.New("duplicate UDP media datagram")
	}

	var nonce [12]byte
	binary.BigEndian.PutUint64(nonce[4:12], seq)
	payload, err := o.aead.open(nil, nonce[:], wire[UDPMediaHeaderBytes:], wire[:UDPMediaHeaderBytes])
	if err != nil {
		return UDPMediaFragment{}, errors.New("UDP media authentication failed")
	}
	if !o.hasHighest || seq > o.highest {
		o.highest = seq
		o.hasHighest = true
	}
	o.seen[slot] = seq
	o.seenValid[slot] = true
	return UDPMediaFragment{
		Seq:         seq,
		FrameID:     frameID,
		Index:       index,
		Count:       count,
		TotalBytes:  total,
		Payload:     payload,
		Version:     1,
		ParityCount: maxParity,
	}, nil
}

// UDPMediaSender binds an ephemeral UDP port for a direct authenticated session, verifies
// the viewer's authenticated probe originates from expectedPeerIP, and sends encrypted
// P-frames with optional single-shard XOR FEC parity.
type UDPMediaSender struct {
	conn           *net.UDPConn
	expectedPeerIP net.IP
	sessionID      []byte
	sealer         *UDPMediaSealer
	opener         *UDPMediaOpener
	onConfirmed    func(peerPort uint16)

	mu          sync.Mutex
	peerAddr    *net.UDPAddr
	confirmed   bool
	closed      bool
	addParity   bool
	paceBatches bool
	onInput      func(InputMessage)
	onGamepad    func(GamepadState)
	onDecodedAck func(uint64)
	onVSync      func(arrivalToVsyncUs, periodUs uint32)
	onRPI        func(lastCleanTsUs, lostFrameID uint64)

	// Confined to readLoop goroutine.
	lastMoveSeq    uint64
	lastGamepadSeq [4]uint64

	framesSent     atomic.Uint64
	datagramsSent  atomic.Uint64
	bytesSent      atomic.Uint64
	rejectedProbes atomic.Uint64

	v2Caps         atomic.Uint32
	rtxCache       *UDPRTXCache
	currentGopID   atomic.Uint32
	lastLossAtNs   atomic.Int64
	rtxBudgetMu         sync.Mutex
	rtxWindowStart      time.Time
	rtxWindowBytes      int
	nackLossWindowStart time.Time
	nackLossCount       int
	rtxBitrateBps       atomic.Int64
	rtxSent        atomic.Uint64
	nackRecv       atomic.Uint64
}

func NewUDPMediaSender(secret, sessionID []byte, expectedPeerIP net.IP, onConfirmed func(peerPort uint16)) (*UDPMediaSender, uint16, error) {
	return NewUDPMediaSenderOnPort(secret, sessionID, expectedPeerIP, 0, onConfirmed)
}

func NewUDPMediaSenderOnPort(secret, sessionID []byte, expectedPeerIP net.IP, bindPort uint16, onConfirmed func(peerPort uint16)) (*UDPMediaSender, uint16, error) {
	if expectedPeerIP == nil || len(sessionID) != 16 {
		return nil, 0, errors.New("invalid UDP sender parameters")
	}
	sealer, err := NewUDPMediaSealer(secret, sessionID, UDPMediaDirHostToView)
	if err != nil {
		return nil, 0, err
	}
	opener, err := NewUDPMediaOpener(secret, sessionID, UDPMediaDirViewToHost, false)
	if err != nil {
		return nil, 0, err
	}
	network := "udp"
	var bindIP net.IP
	if v4 := expectedPeerIP.To4(); v4 != nil {
		network = "udp4"
		bindIP = net.IPv4zero
		expectedPeerIP = v4
	} else {
		network = "udp6"
		bindIP = net.IPv6zero
	}
	conn, err := net.ListenUDP(network, &net.UDPAddr{IP: bindIP, Port: int(bindPort)})
	if err != nil {
		return nil, 0, err
	}
	_ = conn.SetWriteBuffer(1024 * 1024)
	_ = conn.SetReadBuffer(64 * 1024)

	port := uint16(conn.LocalAddr().(*net.UDPAddr).Port)
	s := &UDPMediaSender{
		conn:           conn,
		expectedPeerIP: append(net.IP(nil), expectedPeerIP...),
		sessionID:      append([]byte(nil), sessionID...),
		sealer:         sealer,
		opener:         opener,
		onConfirmed:    onConfirmed,
		addParity:      true,
		rtxCache:       NewUDPRTXCache(),
	}
	go s.readLoop()
	return s, port, nil
}

func (s *UDPMediaSender) SetOptions(addParity, paceBatches bool) {
	s.mu.Lock()
	s.addParity = addParity
	s.paceBatches = paceBatches
	s.mu.Unlock()
}

func (s *UDPMediaSender) SetInputHandlers(onInput func(InputMessage), onGamepad func(GamepadState)) {
	s.mu.Lock()
	s.onInput = onInput
	s.onGamepad = onGamepad
	s.mu.Unlock()
}

func (s *UDPMediaSender) SetAckHandler(onAck func(uint64)) {
	s.mu.Lock()
	s.onDecodedAck = onAck
	s.mu.Unlock()
}

func (s *UDPMediaSender) SetVSyncHandler(onVSync func(arrivalToVsyncUs, periodUs uint32)) {
	s.mu.Lock()
	s.onVSync = onVSync
	s.mu.Unlock()
}

func (s *UDPMediaSender) SetRPIHandler(onRPI func(lastCleanTsUs, lostFrameID uint64)) {
	s.mu.Lock()
	s.onRPI = onRPI
	s.mu.Unlock()
}

func (s *UDPMediaSender) SendAudio(adpcmBlock []byte) error {
	if len(adpcmBlock) < imaADPCMHeaderBytes || len(adpcmBlock) > UDPMediaPayloadBytes {
		return errors.New("invalid UDP audio block size")
	}
	s.mu.Lock()
	if s.closed || !s.confirmed || s.peerAddr == nil {
		s.mu.Unlock()
		return errors.New("UDP media path not confirmed")
	}
	target := s.peerAddr
	s.mu.Unlock()

	wires, err := s.sealer.Seal(UDPMediaAudioFrameID, adpcmBlock, false)
	if err != nil || len(wires) != 1 {
		if err == nil {
			err = errors.New("unexpected multi-datagram audio frame")
		}
		return err
	}
	n, err := s.conn.WriteToUDP(wires[0], target)
	if err != nil {
		return err
	}
	s.datagramsSent.Add(1)
	s.bytesSent.Add(uint64(n))
	return nil
}

func (s *UDPMediaSender) readLoop() {
	buf := make([]byte, UDPMediaMaxWireBytes+64)
	var lastDeadline time.Time
	for {
		now := time.Now()
		if lastDeadline.IsZero() || now.Sub(lastDeadline) >= 200*time.Millisecond {
			_ = s.conn.SetReadDeadline(now.Add(500 * time.Millisecond))
			lastDeadline = now
		}
		n, addr, err := s.conn.ReadFromUDP(buf)
		if err != nil {
			s.mu.Lock()
			closed := s.closed
			s.mu.Unlock()
			if closed {
				return
			}
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				lastDeadline = time.Time{}
				continue
			}
			return
		}
		if addr == nil || !addr.IP.Equal(s.expectedPeerIP) {
			s.rejectedProbes.Add(1)
			continue
		}
		frag, err := s.opener.Open(buf[:n])
		if err != nil {
			s.rejectedProbes.Add(1)
			continue
		}
		if frag.FrameID == UDPMediaProbeFrameID && frag.Count == 1 && bytes.Equal(frag.Payload, s.sessionID) {
			s.mu.Lock()
			if s.closed {
				s.mu.Unlock()
				return
			}
			firstConfirm := !s.confirmed
			s.confirmed = true
			addrCopy := *addr
			addrCopy.IP = append(net.IP(nil), addr.IP...)
			s.peerAddr = &addrCopy
			cb := s.onConfirmed
			s.mu.Unlock()
			if firstConfirm && cb != nil {
				cb(uint16(addr.Port))
			}
			continue
		}
		if frag.FrameID == UDPMediaPingFrameID && frag.Count == 1 && len(frag.Payload) == 8 {
			s.mu.Lock()
			ok := s.confirmed && !s.closed
			s.mu.Unlock()
			if !ok {
				s.rejectedProbes.Add(1)
				continue
			}
			if wires, serr := s.sealer.Seal(UDPMediaPingFrameID, frag.Payload, false); serr == nil && len(wires) == 1 {
				_, _ = s.conn.WriteToUDP(wires[0], addr)
			}
			continue
		}
		if frag.FrameID == UDPMediaInputFrameID && frag.Count == 1 && len(frag.Payload) <= MaxInputPayloadBytes {
			s.mu.Lock()
			ok := s.confirmed && !s.closed
			cb := s.onInput
			s.mu.Unlock()
			if !ok {
				s.rejectedProbes.Add(1)
				continue
			}
			var msg InputMessage
			if err := json.Unmarshal(frag.Payload, &msg); err != nil || msg.Validate() != nil {
				s.rejectedProbes.Add(1)
				continue
			}
			// Fail-closed whitelist: only high-frequency, loss-tolerant motion/scroll may use UDP.
			switch msg.Kind {
			case "relativeMove", "scroll":
			case "move":
				if msg.Seq <= s.lastMoveSeq {
					continue
				}
				s.lastMoveSeq = msg.Seq
			default:
				s.rejectedProbes.Add(1)
				continue
			}
			if cb != nil {
				cb(msg)
			}
			continue
		}
		if frag.FrameID == UDPMediaGamepadFrameID && frag.Count == 1 {
			s.mu.Lock()
			ok := s.confirmed && !s.closed
			cb := s.onGamepad
			s.mu.Unlock()
			if !ok {
				s.rejectedProbes.Add(1)
				continue
			}
			st, valid := DecodeGamepadState(frag.Payload)
			if !valid || st.Slot >= 4 {
				s.rejectedProbes.Add(1)
				continue
			}
			if frag.Seq <= s.lastGamepadSeq[st.Slot] {
				continue
			}
			s.lastGamepadSeq[st.Slot] = frag.Seq
			if cb != nil {
				cb(st)
			}
			continue
		}
		if frag.FrameID == UDPMediaAckFrameID && frag.Count == 1 && len(frag.Payload) == 8 {
			s.mu.Lock()
			ok := s.confirmed && !s.closed
			cb := s.onDecodedAck
			s.mu.Unlock()
			if !ok {
				s.rejectedProbes.Add(1)
				continue
			}
			ts := binary.BigEndian.Uint64(frag.Payload)
			if cb != nil {
				cb(ts)
			}
			continue
		}
		if frag.FrameID == UDPMediaNACKFrameID && frag.Count == 1 {
			s.handleNACK(frag.Payload, addr)
			continue
		}
		if frag.FrameID == UDPMediaVSyncFrameID && frag.Count == 1 {
			s.handleVSync(frag.Payload)
			continue
		}
		if frag.FrameID == UDPMediaRPIFrameID && frag.Count == 1 {
			s.handleRPI(frag.Payload)
			continue
		}
		s.rejectedProbes.Add(1)
	}
}

func (s *UDPMediaSender) IsConfirmed() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.confirmed && !s.closed
}

// udpPaceBatch spreads UDP P-frames across 1ms gaps (at least 10 datagrams/batch,
// keeping larger transient bursts at ~14-15 datagrams/batch across at most 5 sleeps)
// so trailing FEC shards arrive smoothly without overflowing Wi-Fi A-MPDU queues.
func udpPaceBatch(totalDatagrams int) (batchSize int, maxSleeps int) {
	const minBatch = 10
	const targetMaxBatch = 14
	const baseSleeps = 3
	const hardCapSleeps = 5
	if totalDatagrams <= minBatch {
		return totalDatagrams, 0
	}
	sleeps := baseSleeps
	if totalDatagrams > targetMaxBatch*(baseSleeps+1) {
		needed := (totalDatagrams+targetMaxBatch-1)/targetMaxBatch - 1
		if needed > hardCapSleeps {
			needed = hardCapSleeps
		}
		if needed > sleeps {
			sleeps = needed
		}
	}
	batch := (totalDatagrams + sleeps) / (sleeps + 1)
	if batch < minBatch {
		batch = minBatch
	}
	return batch, sleeps
}

func (s *UDPMediaSender) SendPFrame(gopID, pIndex uint32, rawPacket []byte) (int, error) {
	s.mu.Lock()
	if s.closed || !s.confirmed || s.peerAddr == nil {
		s.mu.Unlock()
		return 0, errors.New("UDP media path not confirmed")
	}
	target := s.peerAddr
	addParity := s.addParity
	paceBatches := s.paceBatches
	s.mu.Unlock()

	if gopID == 0 || pIndex == 0 {
		return 0, errors.New("invalid UDP P-frame coordinates")
	}
	wires, err := s.sealer.Seal(MakeUDPMediaFrameID(gopID, pIndex), rawPacket, addParity)
	if err != nil {
		return 0, err
	}
	batchSize, maxSleeps := udpPaceBatch(len(wires))
	sentBytes := uint64(0)
	sleeps := 0
	for i, w := range wires {
		if paceBatches && maxSleeps > 0 && i > 0 && i%batchSize == 0 && sleeps < maxSleeps {
			sleeps++
			time.Sleep(time.Millisecond)
		}
		n, err := s.conn.WriteToUDP(w, target)
		if err != nil {
			return 0, err
		}
		sentBytes += uint64(n)
	}
	s.framesSent.Add(1)
	s.datagramsSent.Add(uint64(len(wires)))
	s.bytesSent.Add(sentBytes)
	return len(wires), nil
}

func (s *UDPMediaSender) Stats() (frames, datagrams, bytesOut, rejected uint64) {
	return s.framesSent.Load(), s.datagramsSent.Load(), s.bytesSent.Load(), s.rejectedProbes.Load()
}

func (s *UDPMediaSender) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	s.confirmed = false
	s.mu.Unlock()
	_ = s.conn.Close()
}

package main

import (
	"encoding/binary"
	"errors"
	"math"
	"net"
	"time"
)

const (
	UDPMediaV2HeaderBytes  = 34
	UDPMediaV2PayloadBytes = 1138 // 34 + 1138 + 16 = 1188 <= 1200

	UDPMediaV2FlagKeyframe = uint8(1 << 0)
	UDPMediaV2FlagRTX      = uint8(1 << 1)
	UDPMediaV2FlagRSFEC    = uint8(1 << 2)
	UDPMediaV2FlagRPI      = uint8(1 << 3)

	UDPMediaV2CapRSFEC       = uint16(1 << 0)
	UDPMediaV2CapNACKRTX     = uint16(1 << 1)
	UDPMediaV2CapUDPKeyframe = uint16(1 << 2)
	UDPMediaV2CapRPI         = uint16(1 << 3)
	UDPMediaV2CapVSyncLock   = uint16(1 << 4)
	UDPMediaV2CapBase        = UDPMediaV2CapRSFEC | UDPMediaV2CapNACKRTX | UDPMediaV2CapUDPKeyframe | UDPMediaV2CapVSyncLock
	UDPMediaV2CapAll         = UDPMediaV2CapBase | UDPMediaV2CapRPI

	udpV2ElevatedLossWindow = 5 * time.Second
)

func EncodeUDPVSync(arrivalToVsyncUs, periodUs uint32) ([]byte, error) {
	if periodUs < vsyncMinPeriodUs || periodUs > vsyncMaxPeriodUs || arrivalToVsyncUs >= periodUs {
		return nil, errors.New("invalid UDP VSync hint parameters")
	}
	out := make([]byte, 8)
	binary.BigEndian.PutUint32(out[0:4], arrivalToVsyncUs)
	binary.BigEndian.PutUint32(out[4:8], periodUs)
	return out, nil
}

func DecodeUDPVSync(payload []byte) (arrivalToVsyncUs, periodUs uint32, ok bool) {
	if len(payload) != 8 {
		return 0, 0, false
	}
	arrivalToVsyncUs = binary.BigEndian.Uint32(payload[0:4])
	periodUs = binary.BigEndian.Uint32(payload[4:8])
	if periodUs < vsyncMinPeriodUs || periodUs > vsyncMaxPeriodUs || arrivalToVsyncUs >= periodUs {
		return 0, 0, false
	}
	return arrivalToVsyncUs, periodUs, true
}

func EncodeUDPRPI(lastCleanTsUs, lostFrameID uint64) ([]byte, error) {
	if lastCleanTsUs == 0 || lostFrameID == 0 || uint32(lostFrameID>>32) == 0 {
		return nil, errors.New("invalid UDP RPI parameters")
	}
	out := make([]byte, 16)
	binary.BigEndian.PutUint64(out[0:8], lastCleanTsUs)
	binary.BigEndian.PutUint64(out[8:16], lostFrameID)
	return out, nil
}

func DecodeUDPRPI(payload []byte) (lastCleanTsUs, lostFrameID uint64, ok bool) {
	if len(payload) != 16 {
		return 0, 0, false
	}
	lastCleanTsUs = binary.BigEndian.Uint64(payload[0:8])
	lostFrameID = binary.BigEndian.Uint64(payload[8:16])
	if lastCleanTsUs == 0 || lostFrameID == 0 || uint32(lostFrameID>>32) == 0 {
		return 0, 0, false
	}
	return lastCleanTsUs, lostFrameID, true
}

var udpMediaV2Magic = [5]byte{0x38, 0x52, 0x44, 0x47, 2} // "8RDG", v2

func EncodeUDPNACK(frameID uint64, missing []uint16) ([]byte, error) {
	if frameID == 0 || len(missing) == 0 || len(missing) > rtxMaxIndicesPerNACK {
		return nil, errors.New("invalid UDP NACK parameters")
	}
	out := make([]byte, 9+2*len(missing))
	binary.BigEndian.PutUint64(out[0:8], frameID)
	out[8] = uint8(len(missing))
	for i, idx := range missing {
		binary.BigEndian.PutUint16(out[9+2*i:11+2*i], idx)
	}
	return out, nil
}

func DecodeUDPNACK(payload []byte) (frameID uint64, missing []uint16, ok bool) {
	if len(payload) < 11 {
		return 0, nil, false
	}
	count := int(payload[8])
	if count < 1 || count > rtxMaxIndicesPerNACK || len(payload) != 9+2*count {
		return 0, nil, false
	}
	frameID = binary.BigEndian.Uint64(payload[0:8])
	if frameID == 0 {
		return 0, nil, false
	}
	missing = make([]uint16, count)
	for i := 0; i < count; i++ {
		missing[i] = binary.BigEndian.Uint16(payload[9+2*i : 11+2*i])
	}
	return frameID, missing, true
}

func (s *UDPMediaSealer) sealV2Locked(frameID uint64, index, dataCount uint16, parityCount, flags uint8, totalBytes uint32, part []byte) ([]byte, error) {
	if s.exhausted {
		return nil, errors.New("UDP media sequence exhausted")
	}
	seq := s.sequence
	if s.sequence == math.MaxUint64 {
		s.exhausted = true
	} else {
		s.sequence++
	}
	var header [UDPMediaV2HeaderBytes]byte
	copy(header[0:5], udpMediaV2Magic[:])
	header[5] = s.dir
	binary.BigEndian.PutUint64(header[6:14], seq)
	binary.BigEndian.PutUint64(header[14:22], frameID)
	binary.BigEndian.PutUint16(header[22:24], index)
	binary.BigEndian.PutUint16(header[24:26], dataCount)
	header[26] = parityCount
	header[27] = flags
	binary.BigEndian.PutUint32(header[28:32], totalBytes)
	binary.BigEndian.PutUint16(header[32:34], uint16(len(part)))

	var nonce [12]byte
	binary.BigEndian.PutUint64(nonce[4:12], seq)
	wire := make([]byte, UDPMediaV2HeaderBytes, UDPMediaV2HeaderBytes+len(part)+aeadTagSize)
	copy(wire, header[:])
	wire = s.aead.seal(wire, nonce[:], part, header[:])
	return wire, nil
}

// SealV2 fragments payload into dataCount shards of UDPMediaV2PayloadBytes, optionally
// appends parityCount systematic Cauchy GF(2^8) RS parity shards, and seals all datagrams
// using the 34-byte 8RDG v2 header. Returns plaintext shards for the bounded RTX cache.
func (s *UDPMediaSealer) SealV2(frameID uint64, payload []byte, parityCount int, flags uint8) (wires [][]byte, plainShards [][]byte, dataCount uint16, err error) {
	if frameID == 0 || len(payload) == 0 || len(payload) > UDPMediaMaxFrameBytes {
		return nil, nil, 0, errors.New("invalid UDP v2 media frame")
	}
	count := (len(payload) + UDPMediaV2PayloadBytes - 1) / UDPMediaV2PayloadBytes
	if count < 1 || count > RSMaxDataShards || parityCount < 0 || count+parityCount > RSMaxTotalShards {
		return nil, nil, 0, errors.New("invalid UDP v2 shard counts")
	}
	if parityCount > 0 {
		flags |= UDPMediaV2FlagRSFEC
	}

	dataShards := make([][]byte, count)
	for i := 0; i < count; i++ {
		start := i * UDPMediaV2PayloadBytes
		end := start + UDPMediaV2PayloadBytes
		if end > len(payload) {
			end = len(payload)
		}
		shard := make([]byte, end-start)
		copy(shard, payload[start:end])
		dataShards[i] = shard
	}
	var parities [][]byte
	if parityCount > 0 {
		parities, err = RSEncodeParity(dataShards, parityCount, UDPMediaV2PayloadBytes)
		if err != nil {
			return nil, nil, 0, err
		}
	}
	wireCount := count + parityCount
	plainShards = make([][]byte, 0, wireCount)
	plainShards = append(plainShards, dataShards...)
	plainShards = append(plainShards, parities...)

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.exhausted || uint64(wireCount-1) > math.MaxUint64-s.sequence {
		return nil, nil, 0, errors.New("UDP media sequence exhausted")
	}
	wires = make([][]byte, 0, wireCount)
	total := uint32(len(payload))
	dc := uint16(count)
	pc := uint8(parityCount)
	for idx := 0; idx < wireCount; idx++ {
		w, serr := s.sealV2Locked(frameID, uint16(idx), dc, pc, flags, total, plainShards[idx])
		if serr != nil {
			return nil, nil, 0, serr
		}
		wires = append(wires, w)
	}
	return wires, plainShards, dc, nil
}

// SealV2SingleShard seals an RTX retransmission shard with a fresh monotonic sequence nonce.
func (s *UDPMediaSealer) SealV2SingleShard(frameID uint64, index, dataCount uint16, parityCount, flags uint8, totalBytes uint32, part []byte) ([]byte, error) {
	if frameID == 0 || dataCount < 1 || int(dataCount) > RSMaxDataShards ||
		int(dataCount)+int(parityCount) > RSMaxTotalShards ||
		int(index) >= int(dataCount)+int(parityCount) ||
		len(part) == 0 || len(part) > UDPMediaV2PayloadBytes ||
		totalBytes == 0 || totalBytes > UDPMediaMaxFrameBytes {
		return nil, errors.New("invalid UDP v2 RTX shard")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.sealV2Locked(frameID, index, dataCount, parityCount, flags|UDPMediaV2FlagRTX, totalBytes, part)
}

func (o *UDPMediaOpener) openV2(wire []byte) (UDPMediaFragment, error) {
	if len(wire) <= UDPMediaV2HeaderBytes+aeadTagSize || len(wire) > UDPMediaMaxWireBytes {
		return UDPMediaFragment{}, errors.New("invalid UDP v2 datagram size")
	}
	seq := binary.BigEndian.Uint64(wire[6:14])
	frameID := binary.BigEndian.Uint64(wire[14:22])
	index := int(binary.BigEndian.Uint16(wire[22:24]))
	count := int(binary.BigEndian.Uint16(wire[24:26]))
	parityCount := int(wire[26])
	flags := wire[27]
	total := int(binary.BigEndian.Uint32(wire[28:32]))
	size := int(binary.BigEndian.Uint16(wire[32:34]))

	if count < 1 || count > RSMaxDataShards || count+parityCount > RSMaxTotalShards {
		return UDPMediaFragment{}, errors.New("invalid UDP v2 shard bounds")
	}
	if !o.permitsParity && parityCount > 0 {
		return UDPMediaFragment{}, errors.New("unexpected UDP v2 parity shard")
	}
	expectedCount := (total + UDPMediaV2PayloadBytes - 1) / UDPMediaV2PayloadBytes
	expectedSize := UDPMediaV2PayloadBytes
	if index < count {
		rem := total - index*UDPMediaV2PayloadBytes
		if rem < expectedSize {
			expectedSize = rem
		}
	}
	if frameID == 0 || total <= 0 || total > UDPMediaMaxFrameBytes ||
		count != expectedCount || index < 0 || index >= count+parityCount ||
		size != expectedSize || len(wire) != UDPMediaV2HeaderBytes+size+aeadTagSize {
		return UDPMediaFragment{}, errors.New("invalid UDP v2 fragment header")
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
	payload, err := o.aead.open(nil, nonce[:], wire[UDPMediaV2HeaderBytes:], wire[:UDPMediaV2HeaderBytes])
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
		Version:     2,
		ParityCount: parityCount,
		Flags:       flags,
	}, nil
}

// udpV2MicroPacePlan spreads large UDP v2 frames into compact sub-ms bursts
// while sending normal P-frames (<= 24 datagrams) unpaced and keeping total spread <= 1.8 ms.
func udpV2MicroPacePlan(totalDatagrams int) (batchSize int, gap time.Duration) {
	if totalDatagrams <= 24 {
		return totalDatagrams, 0
	}
	if totalDatagrams <= 64 {
		return 16, 180 * time.Microsecond
	}
	batch := 16
	gap = 180 * time.Microsecond
	maxBatches := int(1800*time.Microsecond/gap) + 1
	if (totalDatagrams+batch-1)/batch > maxBatches {
		batch = (totalDatagrams + maxBatches - 1) / maxBatches
	}
	return batch, gap
}

func busyWaitMicro(d time.Duration) {
	if d <= 0 {
		return
	}
	if d > 2*time.Millisecond {
		d = 2 * time.Millisecond
	}
	spinUntil(preciseNow()+d, nil)
}

func (s *UDPMediaSender) EnableV2(caps uint16) {
	s.v2Caps.Store(uint32(caps & UDPMediaV2CapAll))
}

func (s *UDPMediaSender) V2Caps() uint16 {
	return uint16(s.v2Caps.Load())
}

func (s *UDPMediaSender) SetTargetBitrate(bps int) {
	if bps > 0 {
		s.rtxBitrateBps.Store(int64(bps))
	}
}

func (s *UDPMediaSender) MarkLossEvent(now time.Time) {
	s.lastLossAtNs.Store(now.UnixNano())
}

func (s *UDPMediaSender) IsElevatedLoss(now time.Time) bool {
	last := s.lastLossAtNs.Load()
	if last == 0 {
		return false
	}
	return now.Sub(time.Unix(0, last)) < udpV2ElevatedLossWindow
}

func (s *UDPMediaSender) remainingRTXBudgetBytes(now time.Time) int {
	bps := s.rtxBitrateBps.Load()
	budget := int(bps / 32) // 25% of bitrate in bytes/sec
	if budget < 512*1024 {
		budget = 512 * 1024
	}
	s.rtxBudgetMu.Lock()
	defer s.rtxBudgetMu.Unlock()
	if s.rtxWindowStart.IsZero() || now.Sub(s.rtxWindowStart) >= time.Second {
		s.rtxWindowStart = now
		s.rtxWindowBytes = 0
	}
	rem := budget - s.rtxWindowBytes
	if rem < 0 {
		return 0
	}
	return rem
}

func (s *UDPMediaSender) consumeRTXBudgetBytes(n int) {
	if n <= 0 {
		return
	}
	s.rtxBudgetMu.Lock()
	s.rtxWindowBytes += n
	s.rtxBudgetMu.Unlock()
}

func (s *UDPMediaSender) handleNACK(payload []byte, addr *net.UDPAddr) {
	s.mu.Lock()
	ok := s.confirmed && !s.closed
	target := s.peerAddr
	s.mu.Unlock()
	if !ok || target == nil || (s.v2Caps.Load()&uint32(UDPMediaV2CapNACKRTX)) == 0 {
		s.rejectedProbes.Add(1)
		return
	}
	frameID, missing, valid := DecodeUDPNACK(payload)
	if !valid {
		s.rejectedProbes.Add(1)
		return
	}
	if addr != nil {
		target = addr
	}
	now := time.Now()
	s.nackRecv.Add(1)

	remBudget := s.remainingRTXBudgetBytes(now)
	if remBudget <= 0 || s.rtxCache == nil {
		return
	}
	specs, flags, dataCount, parityCount, totalBytes := s.rtxCache.TakeForNACK(
		frameID, s.currentGopID.Load(), missing, now, remBudget,
	)
	if len(specs) == 0 {
		return
	}
	sentBytes := 0
	sentCount := uint64(0)
	for _, spec := range specs {
		wire, err := s.sealer.SealV2SingleShard(frameID, spec.index, dataCount, parityCount, flags, totalBytes, spec.data)
		if err != nil {
			continue
		}
		n, werr := s.conn.WriteToUDP(wire, target)
		if werr != nil {
			break
		}
		sentBytes += n
		sentCount++
	}
	if sentCount > 0 {
		s.consumeRTXBudgetBytes(sentBytes)
		s.rtxSent.Add(sentCount)
		s.datagramsSent.Add(sentCount)
		s.bytesSent.Add(uint64(sentBytes))
		triggerElevated := false
		s.rtxBudgetMu.Lock()
		if s.nackLossWindowStart.IsZero() || now.Sub(s.nackLossWindowStart) >= time.Second {
			s.nackLossWindowStart = now
			s.nackLossCount = 0
		}
		s.nackLossCount++
		if s.nackLossCount >= 3 {
			triggerElevated = true
		}
		s.rtxBudgetMu.Unlock()
		if triggerElevated {
			s.MarkLossEvent(now)
		}
	}
}

func (s *UDPMediaSender) handleVSync(payload []byte) {
	s.mu.Lock()
	ok := s.confirmed && !s.closed
	cb := s.onVSync
	s.mu.Unlock()
	if !ok || (s.v2Caps.Load()&uint32(UDPMediaV2CapVSyncLock)) == 0 {
		s.rejectedProbes.Add(1)
		return
	}
	arrivalToVsyncUs, periodUs, valid := DecodeUDPVSync(payload)
	if !valid {
		s.rejectedProbes.Add(1)
		return
	}
	if cb != nil {
		cb(arrivalToVsyncUs, periodUs)
	}
}

func (s *UDPMediaSender) handleRPI(payload []byte) {
	s.mu.Lock()
	ok := s.confirmed && !s.closed
	cb := s.onRPI
	s.mu.Unlock()
	if !ok || (s.v2Caps.Load()&uint32(UDPMediaV2CapRPI)) == 0 {
		s.rejectedProbes.Add(1)
		return
	}
	lastCleanTsUs, lostFrameID, valid := DecodeUDPRPI(payload)
	if !valid {
		s.rejectedProbes.Add(1)
		return
	}
	s.MarkLossEvent(time.Now())
	if cb != nil {
		cb(lastCleanTsUs, lostFrameID)
	}
}

// udpV2FrameFits reports whether one encoded frame can travel as a single v2 frame.
func udpV2FrameFits(rawLen int) bool {
	return rawLen > 0 && rawLen <= RSMaxDataShards*UDPMediaV2PayloadBytes
}

func (s *UDPMediaSender) SendFrameV2(gopID, frameIndex uint32, rawPacket []byte, isKeyframe bool) (datagrams int, tooLarge bool, err error) {
	return s.SendFrameV2WithFlags(gopID, frameIndex, rawPacket, isKeyframe, 0)
}

func (s *UDPMediaSender) SendFrameV2WithFlags(gopID, frameIndex uint32, rawPacket []byte, isKeyframe bool, extraFlags uint8) (datagrams int, tooLarge bool, err error) {
	s.mu.Lock()
	if s.closed || !s.confirmed || s.peerAddr == nil {
		s.mu.Unlock()
		return 0, false, errors.New("UDP media path not confirmed")
	}
	target := s.peerAddr
	addParity := s.addParity
	paceBatches := s.paceBatches
	s.mu.Unlock()

	if gopID == 0 || (!isKeyframe && frameIndex == 0) || (isKeyframe && frameIndex != 0) {
		return 0, false, errors.New("invalid UDP v2 frame coordinates")
	}
	if !udpV2FrameFits(len(rawPacket)) {
		return 0, true, nil
	}
	k := (len(rawPacket) + UDPMediaV2PayloadBytes - 1) / UDPMediaV2PayloadBytes
	now := time.Now()
	s.currentGopID.Store(gopID)
	if isKeyframe && s.rtxCache != nil {
		s.rtxCache.PruneOldGOP(gopID)
	}

	caps := uint16(s.v2Caps.Load())
	isRPI := (extraFlags & UDPMediaV2FlagRPI) != 0
	parity := 0
	if addParity && (caps&UDPMediaV2CapRSFEC) != 0 {
		elevated := isRPI || s.IsElevatedLoss(now)
		parity = udpV2ParityCount(k, isKeyframe, elevated)
	}
	flags := extraFlags & UDPMediaV2FlagRPI
	if isKeyframe {
		flags |= UDPMediaV2FlagKeyframe
	}
	if parity > 0 {
		flags |= UDPMediaV2FlagRSFEC
	}
	frameID := MakeUDPMediaFrameID(gopID, frameIndex)
	wires, plainShards, dataCount, err := s.sealer.SealV2(frameID, rawPacket, parity, flags)
	if err != nil {
		return 0, false, err
	}
	if s.rtxCache != nil && (caps&UDPMediaV2CapNACKRTX) != 0 {
		s.rtxCache.Put(frameID, gopID, dataCount, uint8(parity), flags, uint32(len(rawPacket)), plainShards, now)
	}

	batchSize, gap := udpV2MicroPacePlan(len(wires))
	sentBytes := uint64(0)
	for i, w := range wires {
		if paceBatches && gap > 0 && i > 0 && i%batchSize == 0 {
			busyWaitMicro(gap)
		}
		n, werr := s.conn.WriteToUDP(w, target)
		if werr != nil {
			return 0, false, werr
		}
		sentBytes += uint64(n)
	}
	s.framesSent.Add(1)
	s.datagramsSent.Add(uint64(len(wires)))
	s.bytesSent.Add(sentBytes)
	return len(wires), false, nil
}

func (s *UDPMediaSender) DrainV2Stats() (rtxSent, nackRecv uint32) {
	return uint32(s.rtxSent.Swap(0)), uint32(s.nackRecv.Swap(0))
}

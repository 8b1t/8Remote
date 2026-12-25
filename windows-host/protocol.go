package main

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	MaxFrameBytes          = 8 * 1024 * 1024
	MaxHandshakeBytes      = 4096
	MaxVideoPayloadBytes   = MaxFrameBytes - 64
	MaxInputPayloadBytes   = 4096
	MaxStatusPayloadBytes  = 65536
	MaxControlPayloadBytes = 128

	MsgTypeVideo      byte = 1
	MsgTypeInput      byte = 2
	MsgTypeStatus     byte = 3
	MsgTypePing       byte = 4
	MsgTypePong       byte = 5
	MsgTypeReady      byte = 6
	MsgTypeDisconnect byte = 7
)

type VideoCodec uint8

const (
	CodecH264 VideoCodec = 0
	CodecHEVC VideoCodec = 1
)

type VideoPacket struct {
	TimestampUs   uint64
	Width         uint16
	Height        uint16
	IsKeyframe    bool
	ParameterSets [][]byte
	AVCC          []byte
	Codec         VideoCodec
}

func (p VideoPacket) Encode() ([]byte, error) {
	if p.Width == 0 || p.Height == 0 || p.Width > 8192 || p.Height > 8192 ||
		len(p.ParameterSets) > 4 || len(p.AVCC) == 0 || len(p.AVCC) > MaxVideoPayloadBytes {
		return nil, errors.New("invalid video packet")
	}
	total := 8 + 2 + 2 + 1 + 1 + 4 + len(p.AVCC)
	for _, set := range p.ParameterSets {
		if len(set) == 0 || len(set) > 65535 {
			return nil, errors.New("invalid video parameter set")
		}
		total += 2 + len(set)
	}
	if total > MaxVideoPayloadBytes {
		return nil, errors.New("video packet too large")
	}

	buf := make([]byte, 0, total)
	buf = binary.BigEndian.AppendUint64(buf, p.TimestampUs)
	buf = binary.BigEndian.AppendUint16(buf, p.Width)
	buf = binary.BigEndian.AppendUint16(buf, p.Height)
	var flags byte
	if p.IsKeyframe {
		flags |= 1
	}
	if p.Codec == CodecHEVC {
		flags |= 2
	}
	buf = append(buf, flags, byte(len(p.ParameterSets)))
	for _, set := range p.ParameterSets {
		buf = binary.BigEndian.AppendUint16(buf, uint16(len(set)))
		buf = append(buf, set...)
	}
	buf = binary.BigEndian.AppendUint32(buf, uint32(len(p.AVCC)))
	buf = append(buf, p.AVCC...)
	return buf, nil
}

func DecodeVideoPacket(data []byte) (VideoPacket, error) {
	if len(data) > MaxVideoPayloadBytes || len(data) < 18 {
		return VideoPacket{}, errors.New("invalid video packet size")
	}
	ts := binary.BigEndian.Uint64(data[0:8])
	w := binary.BigEndian.Uint16(data[8:10])
	h := binary.BigEndian.Uint16(data[10:12])
	flags := data[12]
	count := int(data[13])
	if flags > 3 || count > 4 || w == 0 || h == 0 || w > 8192 || h > 8192 {
		return VideoPacket{}, errors.New("invalid video header")
	}
	offset := 14
	sets := make([][]byte, 0, count)
	for i := 0; i < count; i++ {
		if offset+2 > len(data) {
			return VideoPacket{}, errors.New("truncated parameter set length")
		}
		n := int(binary.BigEndian.Uint16(data[offset : offset+2]))
		offset += 2
		if n == 0 || offset+n > len(data) {
			return VideoPacket{}, errors.New("invalid parameter set")
		}
		sets = append(sets, append([]byte(nil), data[offset:offset+n]...))
		offset += n
	}
	if offset+4 > len(data) {
		return VideoPacket{}, errors.New("truncated video frame length")
	}
	avccLen := int(binary.BigEndian.Uint32(data[offset : offset+4]))
	offset += 4
	if avccLen <= 0 || offset+avccLen != len(data) {
		return VideoPacket{}, errors.New("invalid video frame length")
	}
	avcc := data[offset:]
	nalOffset := 0
	for nalOffset < len(avcc) {
		if nalOffset+4 > len(avcc) {
			return VideoPacket{}, errors.New("truncated NAL header")
		}
		nalLen := int(binary.BigEndian.Uint32(avcc[nalOffset : nalOffset+4]))
		nalOffset += 4
		if nalLen <= 0 || nalOffset+nalLen > len(avcc) {
			return VideoPacket{}, errors.New("invalid NAL length")
		}
		nalOffset += nalLen
	}
	codec := CodecH264
	if (flags & 2) != 0 {
		codec = CodecHEVC
	}
	return VideoPacket{
		TimestampUs:   ts,
		Width:         w,
		Height:        h,
		IsKeyframe:    (flags & 1) != 0,
		ParameterSets: sets,
		AVCC:          append([]byte(nil), avcc...),
		Codec:         codec,
	}, nil
}

type VideoFeedbackKind uint8

const (
	FeedbackRequest  VideoFeedbackKind = 1
	FeedbackAccepted VideoFeedbackKind = 2
	FeedbackDecoded  VideoFeedbackKind = 3
)

var feedbackHeader = [5]byte{0x38, 0x52, 0x56, 0x46, 1} // "8RVF", v1

type VideoFeedback struct {
	Kind        VideoFeedbackKind
	TimestampUs uint64
}

func (f VideoFeedback) Encode() []byte {
	out := make([]byte, 0, 14)
	out = append(out, feedbackHeader[:]...)
	out = append(out, byte(f.Kind))
	if f.Kind == FeedbackDecoded {
		out = binary.BigEndian.AppendUint64(out, f.TimestampUs)
	}
	return out
}

func DecodeVideoFeedback(data []byte) (VideoFeedback, error) {
	if (len(data) != 6 && len(data) != 14) || !bytes.Equal(data[:5], feedbackHeader[:]) {
		return VideoFeedback{}, errors.New("invalid video feedback")
	}
	switch VideoFeedbackKind(data[5]) {
	case FeedbackRequest:
		if len(data) != 6 {
			return VideoFeedback{}, errors.New("invalid video feedback")
		}
		return VideoFeedback{Kind: FeedbackRequest}, nil
	case FeedbackAccepted:
		if len(data) != 6 {
			return VideoFeedback{}, errors.New("invalid video feedback")
		}
		return VideoFeedback{Kind: FeedbackAccepted}, nil
	case FeedbackDecoded:
		if len(data) != 14 {
			return VideoFeedback{}, errors.New("invalid video feedback")
		}
		return VideoFeedback{Kind: FeedbackDecoded, TimestampUs: binary.BigEndian.Uint64(data[6:14])}, nil
	default:
		return VideoFeedback{}, errors.New("invalid video feedback")
	}
}

type creditEntry struct {
	timestamp uint64
	sentAt    time.Time
}

type CreditWindow struct {
	maxCount      int
	outstanding   []creditEntry
	hasLast       bool
	lastTimestamp uint64
	lastSentAt    time.Time
}

func NewCreditWindow(maxCount int) *CreditWindow {
	if maxCount < 2 {
		maxCount = 2
	}
	if maxCount > 6 {
		maxCount = 6
	}
	return &CreditWindow{maxCount: maxCount}
}

func (w *CreditWindow) Count() int   { return len(w.outstanding) }
func (w *CreditWindow) IsFull() bool { return len(w.outstanding) >= w.maxCount }

func (w *CreditWindow) Sent(ts uint64, now time.Time) error {
	if w.IsFull() {
		return errors.New("video feedback window exceeded")
	}
	if w.hasLast && (ts <= w.lastTimestamp || now.Before(w.lastSentAt)) {
		return errors.New("non-monotonic video feedback timestamp")
	}
	w.outstanding = append(w.outstanding, creditEntry{timestamp: ts, sentAt: now})
	w.hasLast = true
	w.lastTimestamp = ts
	w.lastSentAt = now
	return nil
}

func (w *CreditWindow) Acknowledge(ts uint64, now time.Time) (time.Duration, error) {
	if len(w.outstanding) == 0 || w.outstanding[0].timestamp != ts || now.Before(w.outstanding[0].sentAt) {
		return 0, errors.New("unexpected video acknowledgment")
	}
	elapsed := now.Sub(w.outstanding[0].sentAt)
	w.outstanding = w.outstanding[1:]
	return elapsed, nil
}

func (w *CreditWindow) OldestAge(now time.Time) (time.Duration, bool) {
	if len(w.outstanding) == 0 {
		return 0, false
	}
	first := w.outstanding[0].sentAt
	if now.Before(first) {
		return 0, false
	}
	return now.Sub(first), true
}

type InputMessage struct {
	V         int      `json:"v"`
	Seq       uint64   `json:"seq"`
	Kind      string   `json:"kind"`
	X         *float64 `json:"x,omitempty"`
	Y         *float64 `json:"y,omitempty"`
	Button    *int     `json:"button,omitempty"`
	KeyCode   *uint16  `json:"keyCode,omitempty"`
	Text      *string  `json:"text,omitempty"`
	Dx        *float64 `json:"dx,omitempty"`
	Dy        *float64 `json:"dy,omitempty"`
	Modifiers *uint64  `json:"modifiers,omitempty"`
}

const relativeMouseHeader = "8RRM\x01"

// IsRelativeMouseRequest reports whether a ping payload requests relative mouse input (8RRM v1).
func IsRelativeMouseRequest(data []byte) bool {
	return len(data) == 6 && string(data[:5]) == relativeMouseHeader && data[5] == 1
}

// EncodeRelativeMouseAccepted returns the authenticated status payload confirming 8RRM v1 support.
func EncodeRelativeMouseAccepted() []byte {
	return []byte{'8', 'R', 'R', 'M', 1, 2}
}

func (m InputMessage) Validate() error {
	if m.V != 1 || m.Seq == 0 {
		return errors.New("invalid input version or sequence")
	}
	if m.Modifiers != nil && (*m.Modifiers & ^uint64(0x00FF0000)) != 0 {
		return errors.New("unsupported modifiers")
	}
	for _, p := range []*float64{m.X, m.Y} {
		if p != nil && (math.IsNaN(*p) || math.IsInf(*p, 0) || *p < 0 || *p > 1) {
			return errors.New("invalid pointer coordinate")
		}
	}
	if m.Button != nil && (*m.Button < 0 || *m.Button > 2) {
		return errors.New("invalid button")
	}
	if m.KeyCode != nil && *m.KeyCode > 127 {
		return errors.New("invalid key")
	}
	if m.Text != nil && (len(*m.Text) > 256 || !utf8.ValidString(*m.Text)) {
		return errors.New("invalid or oversized text")
	}
	for _, d := range []*float64{m.Dx, m.Dy} {
		if d != nil && (math.IsNaN(*d) || math.IsInf(*d, 0) || math.Abs(*d) > 1000) {
			return errors.New("invalid scroll")
		}
	}
	switch m.Kind {
	case "move":
		if m.X == nil || m.Y == nil {
			return errors.New("missing coordinates")
		}
	case "relativeMove":
		if m.Dx == nil || m.Dy == nil {
			return errors.New("missing relative move deltas")
		}
	case "down", "up":
		if m.Button == nil || ((m.X == nil) != (m.Y == nil)) {
			return errors.New("missing pointer fields")
		}
	case "scroll":
		if m.Dx == nil || m.Dy == nil {
			return errors.New("missing scroll fields")
		}
	case "keyDown", "keyUp":
		if m.KeyCode == nil {
			return errors.New("missing key")
		}
	case "text":
		if m.Text == nil || len(*m.Text) == 0 {
			return errors.New("missing text")
		}
	case "releaseAll":
	default:
		return errors.New("unknown input kind")
	}
	return nil
}

func isCanonicalUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i := 0; i < 36; i++ {
		c := s[i]
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return false
			}
		default:
			if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F')) {
				return false
			}
		}
	}
	return true
}

func formatUUIDv4(raw [16]byte) string {
	raw[6] = (raw[6] & 0x0f) | 0x40
	raw[8] = (raw[8] & 0x3f) | 0x80
	return fmt.Sprintf("%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
		raw[0], raw[1], raw[2], raw[3],
		raw[4], raw[5],
		raw[6], raw[7],
		raw[8], raw[9],
		raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
	)
}

type ConnectionInvite struct {
	Host         string
	Port         uint16
	Key          []byte
	Relay        bool
	Room         string
	Ticket       string
	PersistentID string
}

func (c ConnectionInvite) URL() (string, error) {
	if len(c.Host) == 0 || len(c.Host) > 253 || c.Port == 0 || len(c.Key) != 32 {
		return "", errors.New("invalid invite parameters")
	}
	for _, r := range c.Host {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return "", errors.New("invalid invite host")
		}
	}
	if c.PersistentID != "" {
		if c.Relay {
			return "", errors.New("persist forbidden in relay invite")
		}
		if !isCanonicalUUID(c.PersistentID) {
			return "", errors.New("invalid persistent host UUID")
		}
	}
	q := url.Values{}
	q.Set("v", "1")
	q.Set("host", c.Host)
	q.Set("port", strconv.Itoa(int(c.Port)))
	q.Set("key", base64.RawURLEncoding.EncodeToString(c.Key))
	if c.Relay {
		if len(c.Room) != 22 || len(c.Ticket) != 43 {
			return "", errors.New("invalid relay invite fields")
		}
		q.Set("relay", "1")
		q.Set("room", c.Room)
		q.Set("ticket", c.Ticket)
	}
	// Preserve canonical query ordering matching Apple's URLComponents order.
	parts := []string{
		"v=" + url.QueryEscape(q.Get("v")),
		"host=" + url.QueryEscape(q.Get("host")),
		"port=" + url.QueryEscape(q.Get("port")),
		"key=" + url.QueryEscape(q.Get("key")),
	}
	if c.Relay {
		parts = append(parts,
			"relay=1",
			"room="+url.QueryEscape(q.Get("room")),
			"ticket="+url.QueryEscape(q.Get("ticket")),
		)
	}
	if c.PersistentID != "" {
		parts = append(parts, "persist="+c.PersistentID)
	}
	return "eightremote://connect?" + strings.Join(parts, "&"), nil
}

func ParseConnectionInvite(raw string) (ConnectionInvite, error) {
	raw = strings.TrimSpace(raw)
	if len(raw) > 4096 {
		return ConnectionInvite{}, errors.New("invite too long")
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "eightremote" || u.Host != "connect" || u.User != nil || u.Fragment != "" || u.Path != "" {
		return ConnectionInvite{}, errors.New("invalid 8Remote invitation")
	}
	q, err := url.ParseQuery(u.RawQuery)
	if err != nil {
		return ConnectionInvite{}, errors.New("invalid invite query")
	}
	allowed := map[string]bool{
		"v": true, "host": true, "port": true, "key": true,
		"relay": true, "room": true, "ticket": true, "persist": true,
	}
	for k, vals := range q {
		if !allowed[k] || len(vals) != 1 {
			return ConnectionInvite{}, errors.New("invalid or repeated invitation field")
		}
	}
	if q.Get("v") != "1" {
		return ConnectionInvite{}, errors.New("unsupported invitation version")
	}
	host := q.Get("host")
	if len(host) == 0 || len(host) > 253 {
		return ConnectionInvite{}, errors.New("invalid invitation host")
	}
	port64, err := strconv.ParseUint(q.Get("port"), 10, 16)
	if err != nil || port64 == 0 {
		return ConnectionInvite{}, errors.New("invalid invitation port")
	}
	key, err := base64.RawURLEncoding.DecodeString(q.Get("key"))
	if err != nil || len(key) != 32 {
		return ConnectionInvite{}, errors.New("invalid invitation key")
	}
	relay := q.Get("relay") == "1"
	if q.Has("relay") && !relay {
		return ConnectionInvite{}, errors.New("unsupported relay mode")
	}
	var persistentID string
	if q.Has("persist") {
		if relay {
			return ConnectionInvite{}, errors.New("persist forbidden in relay invite")
		}
		p := q.Get("persist")
		if !isCanonicalUUID(p) {
			return ConnectionInvite{}, errors.New("invalid reusable host invitation")
		}
		persistentID = p
	}
	if relay {
		room, ticket := q.Get("room"), q.Get("ticket")
		roomRaw, err1 := base64.RawURLEncoding.DecodeString(room)
		ticketRaw, err2 := base64.RawURLEncoding.DecodeString(ticket)
		if err1 != nil || err2 != nil || len(room) != 22 || len(ticket) != 43 || len(roomRaw) != 16 || len(ticketRaw) != 32 {
			return ConnectionInvite{}, errors.New("relay invitation is incomplete")
		}
	} else if q.Has("room") || q.Has("ticket") {
		return ConnectionInvite{}, errors.New("unexpected relay fields")
	}
	return ConnectionInvite{
		Host:         host,
		Port:         uint16(port64),
		Key:          key,
		Relay:        relay,
		Room:         q.Get("room"),
		Ticket:       q.Get("ticket"),
		PersistentID: persistentID,
	}, nil
}

func FrameMessage(msgType byte, data []byte) ([]byte, error) {
	switch msgType {
	case MsgTypeVideo:
		if len(data) > MaxVideoPayloadBytes {
			return nil, fmt.Errorf("video payload too large: %d", len(data))
		}
	case MsgTypeInput:
		if len(data) > MaxInputPayloadBytes {
			return nil, fmt.Errorf("input payload too large: %d", len(data))
		}
	case MsgTypeStatus:
		if len(data) > MaxStatusPayloadBytes {
			return nil, fmt.Errorf("status payload too large: %d", len(data))
		}
	case MsgTypePing, MsgTypePong:
		if len(data) > MaxControlPayloadBytes {
			return nil, fmt.Errorf("control payload too large: %d", len(data))
		}
	case MsgTypeReady, MsgTypeDisconnect:
		if len(data) != 0 {
			return nil, errors.New("empty message expected")
		}
	default:
		return nil, fmt.Errorf("unknown message type %d", msgType)
	}
	out := make([]byte, 1+len(data))
	out[0] = msgType
	copy(out[1:], data)
	return out, nil
}

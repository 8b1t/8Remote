package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"time"
)

type SessionCallbacks struct {
	OnReady            func()
	OnRelayWait        func()
	OnInput            func(InputMessage)
	OnFeedbackReq      func()
	OnRelativeMouseReq func()
	OnDecodedACK       func(timestampUs uint64)
	OnDisconnect       func(reason string)
}

type HostChannel struct {
	conn   net.Conn
	secret []byte
	cb     SessionCallbacks

	writeMu  sync.Mutex
	sendDir  *CipherDirection
	closed   bool
	pongCh   chan []byte
	pongStop chan struct{}

	lastInputSeq uint64
}

func NewHostChannel(conn net.Conn, secret []byte, cb SessionCallbacks) *HostChannel {
	if tcp, ok := conn.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
	}
	return &HostChannel{
		conn:     conn,
		secret:   append([]byte(nil), secret...),
		cb:       cb,
		pongCh:   make(chan []byte, 4),
		pongStop: make(chan struct{}),
	}
}

func (c *HostChannel) Close(reason string) {
	c.writeMu.Lock()
	already := c.closed
	if !already {
		c.closed = true
		close(c.pongStop)
	}
	c.writeMu.Unlock()
	if already {
		return
	}
	_ = c.conn.Close()
	if c.cb.OnDisconnect != nil {
		c.cb.OnDisconnect(reason)
	}
}

func (c *HostChannel) SendMessage(msgType byte, data []byte) error {
	payload, err := FrameMessage(msgType, data)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed || c.sendDir == nil {
		return errors.New("channel closed or not ready")
	}
	box, err := c.sendDir.Seal(payload)
	if err != nil {
		return err
	}
	return withoutAddresses(writeFramed(c.conn, box))
}

// withoutAddresses drops both ends from a socket error, also one wrapped in another
// error. Go's net.OpError text names them, and the host logs a failed send, so the
// Viewer's address would reach the log. The operation and its cause stay.
func withoutAddresses(err error) error {
	var op *net.OpError
	if errors.As(err, &op) {
		return &net.OpError{Op: op.Op, Net: op.Net, Err: op.Err}
	}
	return err
}

func (c *HostChannel) Run(relayPrelude string) {
	if relayPrelude != "" {
		if err := c.negotiateRelay(relayPrelude); err != nil {
			c.Close("relay registration failed: " + err.Error())
			return
		}
	}

	_ = c.conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	helloBytes, err := readFramed(c.conn, MaxHandshakeBytes)
	if err != nil {
		c.Close("authentication timed out or failed")
		return
	}
	var hello HandshakeMessage
	if err := json.Unmarshal(helloBytes, &hello); err != nil || !VerifyViewerHello(hello, c.secret) {
		c.Close("authentication failed")
		return
	}
	hostNonce, err := randomBytes(32)
	if err != nil {
		c.Close("random generation failed")
		return
	}
	resp, err := MakeHostResponse(c.secret, hello.Nonce, hostNonce)
	if err != nil {
		c.Close("authentication failed")
		return
	}
	respBytes, err := json.Marshal(resp)
	if err != nil {
		c.Close("handshake encode failed")
		return
	}

	v2hKey, err := DeriveDirectionKey(c.secret, hello.Nonce, hostNonce, viewerDirectionInfo)
	if err != nil {
		c.Close("key derivation failed")
		return
	}
	h2vKey, err := DeriveDirectionKey(c.secret, hello.Nonce, hostNonce, hostDirectionInfo)
	if err != nil {
		c.Close("key derivation failed")
		return
	}
	recvDir, err := NewCipherDirection(v2hKey, viewerDirectionInfo)
	if err != nil {
		c.Close("cipher setup failed")
		return
	}
	sendDir, err := NewCipherDirection(h2vKey, hostDirectionInfo)
	if err != nil {
		c.Close("cipher setup failed")
		return
	}

	c.writeMu.Lock()
	c.sendDir = sendDir
	closed := c.closed
	c.writeMu.Unlock()
	if closed {
		return
	}
	if err := writeFramed(c.conn, respBytes); err != nil {
		c.Close("handshake send failed")
		return
	}

	var pongWG sync.WaitGroup
	pongWG.Add(1)
	go func() {
		defer pongWG.Done()
		for {
			select {
			case <-c.pongStop:
				return
			case body := <-c.pongCh:
				if err := c.SendMessage(MsgTypePong, body); err != nil {
					c.Close("pong send failed")
					return
				}
			}
		}
	}()
	defer func() {
		c.writeMu.Lock()
		if !c.closed {
			c.closed = true
			close(c.pongStop)
		}
		c.writeMu.Unlock()
		pongWG.Wait()
	}()

	readyReceived := false
	admittedRelativeMouseReq := false
	for {
		if !readyReceived {
			_ = c.conn.SetReadDeadline(time.Now().Add(8 * time.Second))
		} else {
			_ = c.conn.SetReadDeadline(time.Time{})
		}
		box, err := readFramed(c.conn, MaxFrameBytes)
		if err != nil {
			c.Close("connection closed")
			return
		}
		plain, err := recvDir.Open(box)
		if err != nil {
			c.Close("encrypted message rejected")
			return
		}
		if len(plain) == 0 {
			c.Close("empty message")
			return
		}
		msgType := plain[0]
		body := plain[1:]

		if !readyReceived && msgType != MsgTypeReady {
			c.Close("expected ready message before session traffic")
			return
		}

		switch msgType {
		case MsgTypeReady:
			if len(body) != 0 || readyReceived {
				c.Close("invalid ready message")
				return
			}
			readyReceived = true
			if c.cb.OnReady != nil {
				c.cb.OnReady()
			}
		case MsgTypePing:
			if len(body) > MaxControlPayloadBytes {
				c.Close("ping payload limit")
				return
			}
			if !admittedRelativeMouseReq && IsRelativeMouseRequest(body) && c.cb.OnRelativeMouseReq != nil {
				admittedRelativeMouseReq = true
				c.cb.OnRelativeMouseReq()
			}
			// Enqueue pong non-blockingly so TCP writes never stall decoded-ACK reads.
			cp := append([]byte(nil), body...)
			select {
			case c.pongCh <- cp:
			default:
				select {
				case <-c.pongCh:
				default:
				}
				select {
				case c.pongCh <- cp:
				default:
				}
			}
		case MsgTypePong:
			if len(body) > MaxControlPayloadBytes {
				c.Close("pong payload limit")
				return
			}
		case MsgTypeStatus:
			if len(body) > MaxStatusPayloadBytes {
				c.Close("status payload limit")
				return
			}
			if len(body) >= 5 && string(body[:5]) == "8RVF\x01" {
				fb, err := DecodeVideoFeedback(body)
				if err != nil {
					c.Close("invalid video feedback")
					return
				}
				switch fb.Kind {
				case FeedbackRequest:
					if c.cb.OnFeedbackReq != nil {
						c.cb.OnFeedbackReq()
					}
				case FeedbackDecoded:
					if c.cb.OnDecodedACK != nil {
						c.cb.OnDecodedACK(fb.TimestampUs)
					}
				default:
					c.Close("unexpected video feedback from viewer")
					return
				}
			}
		case MsgTypeInput:
			if len(body) > MaxInputPayloadBytes {
				c.Close("input payload limit")
				return
			}
			var msg InputMessage
			if err := json.Unmarshal(body, &msg); err != nil {
				c.Close("malformed input json")
				return
			}
			if err := msg.Validate(); err != nil || msg.Seq <= c.lastInputSeq {
				c.Close("rejected invalid or replayed input")
				return
			}
			c.lastInputSeq = msg.Seq
			if c.cb.OnInput != nil {
				c.cb.OnInput(msg)
			}
		case MsgTypeDisconnect:
			if len(body) != 0 {
				c.Close("invalid disconnect message")
				return
			}
			c.Close("peer disconnected")
			return
		case MsgTypeVideo:
			c.Close("unexpected viewer-to-host video")
			return
		default:
			c.Close("unknown message type")
			return
		}
	}
}

func (c *HostChannel) negotiateRelay(prelude string) error {
	_ = c.conn.SetDeadline(time.Now().Add(15 * time.Second))
	if _, err := io.WriteString(c.conn, prelude); err != nil {
		return err
	}
	reader := bufio.NewReaderSize(c.conn, 256)
	line, err := reader.ReadString('\n')
	if err != nil {
		return err
	}
	if strings.TrimSpace(line) == "WAIT" {
		if c.cb.OnRelayWait != nil {
			c.cb.OnRelayWait()
		}
		_ = c.conn.SetDeadline(time.Now().Add(5 * time.Minute))
		line, err = reader.ReadString('\n')
		if err != nil {
			return err
		}
	}
	_ = c.conn.SetDeadline(time.Time{})
	if strings.TrimSpace(line) != "OK" {
		return errors.New("relay rejected room")
	}
	return nil
}

func readFramed(r io.Reader, limit int) ([]byte, error) {
	var lenBuf [4]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return nil, err
	}
	length := binary.BigEndian.Uint32(lenBuf[:])
	if length == 0 || int(length) > limit {
		return nil, errors.New("frame length out of bounds")
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(r, payload); err != nil {
		return nil, err
	}
	return payload, nil
}

func writeFramed(w io.Writer, payload []byte) error {
	if len(payload) == 0 || len(payload) > MaxFrameBytes {
		return errors.New("outgoing frame length out of bounds")
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

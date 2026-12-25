package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// The literals of apple/Tests/PeerAddressPolicyProbe.swift, which tests the Mac host's
// HostPeerAddressPolicy. The Windows host must give the same answer for each.
var (
	privateSources = []string{
		"127.0.0.1", "10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.254",
		"192.168.0.1", "192.168.2.20", "100.64.0.1", "100.127.255.254", "169.254.10.10",
		"::1", "fc00::1", "fd7a:115c:a1e0::1", "fe80::1", "febf::1", "::ffff:192.168.1.5",
		"::ffff:100.100.1.1",
	}
	outsideSources = []string{
		"0.0.0.0", "1.1.1.1", "8.8.8.8", "11.0.0.1", "172.15.255.255", "172.32.0.1",
		"192.167.255.255", "192.169.0.1", "100.63.255.255", "100.128.0.0", "169.253.1.1",
		"169.255.1.1", "224.0.0.1", "255.255.255.255",
		"::", "2001:4860:4860::8888", "2a00::1", "fec0::1", "ff02::1", "::ffff:8.8.8.8",
		"64:ff9b::808:808", "2002:c0a8:101::1", "::192.168.1.5",
	}
)

func tcpSource(t *testing.T, literal string, port int) *net.TCPAddr {
	t.Helper()
	ip := net.ParseIP(literal)
	if ip == nil {
		t.Fatalf("fixture address does not parse: %s", literal)
	}
	return &net.TCPAddr{IP: ip, Port: port}
}

func TestPeerAddressPolicyMatchesMacHost(t *testing.T) {
	for _, literal := range privateSources {
		src := tcpSource(t, literal, 48732)
		if !allowsPeerAddress(src) {
			t.Errorf("refused a private source: %s", literal)
		}
		// A socket listening on IPv4 only gives an IPv4 peer in 4 bytes, a dual-stack one in 16.
		if v4 := src.IP.To4(); v4 != nil && !allowsPeerAddress(&net.TCPAddr{IP: v4, Port: 48732}) {
			t.Errorf("refused a private source given in 4 bytes: %s", literal)
		}
	}
	for _, literal := range outsideSources {
		src := tcpSource(t, literal, 48732)
		if allowsPeerAddress(src) {
			t.Errorf("allowed an outside source: %s", literal)
		}
		if v4 := src.IP.To4(); v4 != nil && allowsPeerAddress(&net.TCPAddr{IP: v4, Port: 48732}) {
			t.Errorf("allowed an outside source given in 4 bytes: %s", literal)
		}
	}
	// A link-local peer comes with its interface as the zone.
	if !allowsPeerAddress(&net.TCPAddr{IP: net.ParseIP("fe80::1"), Port: 48732, Zone: "eth0"}) {
		t.Error("refused a link-local source that has a zone")
	}
	// Anything that is not a TCP address with an IP is never a Viewer's source.
	notSources := map[string]net.Addr{
		"no address":             nil,
		"nil TCP address":        (*net.TCPAddr)(nil),
		"TCP address without IP": &net.TCPAddr{Port: 48732},
		"3-byte IP":              &net.TCPAddr{IP: net.IP{10, 0, 0}, Port: 48732},
		"socket name":            &net.UnixAddr{Name: "viewer", Net: "unix"},
	}
	for name, addr := range notSources {
		if allowsPeerAddress(addr) {
			t.Errorf("allowed %s", name)
		}
	}
}

// scriptedListener hands out its connections in order, then fails as a closed listener does.
type scriptedListener struct{ conns []net.Conn }

func (l *scriptedListener) Accept() (net.Conn, error) {
	if len(l.conns) == 0 {
		return nil, net.ErrClosed
	}
	conn := l.conns[0]
	l.conns = l.conns[1:]
	return conn, nil
}
func (l *scriptedListener) Close() error   { return nil }
func (l *scriptedListener) Addr() net.Addr { return &net.TCPAddr{IP: net.IPv4zero, Port: 48732} }

// sourceConn stands for a connection accepted from a chosen source address, which a test
// on this Mac cannot make for real. It counts reads and writes and records the close.
type sourceConn struct {
	remote net.Addr
	used   int
	closed bool
}

func (c *sourceConn) Read([]byte) (int, error)         { c.used++; return 0, io.EOF }
func (c *sourceConn) Write([]byte) (int, error)        { c.used++; return 0, io.ErrClosedPipe }
func (c *sourceConn) Close() error                     { c.closed = true; return nil }
func (c *sourceConn) LocalAddr() net.Addr              { return &net.TCPAddr{IP: net.IPv4zero, Port: 48732} }
func (c *sourceConn) RemoteAddr() net.Addr             { return c.remote }
func (c *sourceConn) SetDeadline(time.Time) error      { return nil }
func (c *sourceConn) SetReadDeadline(time.Time) error  { return nil }
func (c *sourceConn) SetWriteDeadline(time.Time) error { return nil }

// captureHostLog sends the host log to a new file for the rest of the test and returns
// a function that reads what has been written to it.
func captureHostLog(t *testing.T) func() string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "8RemoteHost.log")
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	hostLogMu.Lock()
	previous := hostLogFile
	hostLogFile = f
	hostLogMu.Unlock()
	t.Cleanup(func() {
		hostLogMu.Lock()
		hostLogFile = previous
		hostLogMu.Unlock()
		_ = f.Close()
	})
	return func() string {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
}

func TestDirectAcceptRefusesOutsideSourcesUnreadAndKeepsWaiting(t *testing.T) {
	readLog := captureHostLog(t)
	outside4 := &sourceConn{remote: tcpSource(t, "203.0.113.7", 61001)}
	outside6 := &sourceConn{remote: tcpSource(t, "2001:db8::7", 61002)}
	outsideMapped := &sourceConn{remote: tcpSource(t, "::ffff:198.51.100.9", 61003)}
	viewer := &sourceConn{remote: tcpSource(t, "192.168.1.5", 61004)}
	ln := &scriptedListener{conns: []net.Conn{outside4, outside6, outsideMapped, viewer}}

	conn, err := acceptPrivateViewer(ln)
	if err != nil {
		t.Fatalf("stopped waiting: %v", err)
	}
	if conn != viewer {
		t.Fatalf("handed the connection from %v to the handshake, want the one from the private source", conn.RemoteAddr())
	}
	for _, refused := range []*sourceConn{outside4, outside6, outsideMapped} {
		if !refused.closed || refused.used != 0 {
			t.Errorf("connection from %v: closed=%v, reads and writes=%d; want it closed with nothing read or written",
				refused.remote, refused.closed, refused.used)
		}
	}
	if viewer.closed || viewer.used != 0 {
		t.Errorf("private connection: closed=%v, reads and writes=%d; want it open and untouched for the handshake",
			viewer.closed, viewer.used)
	}

	log := strings.ToLower(readLog())
	if got := strings.Count(log, "refused"); got != 3 {
		t.Errorf("the log names %d refused connections, want 3:\n%s", got, log)
	}
	if got := strings.Count(log, "accepted"); got != 1 {
		t.Errorf("the log names %d accepted connections, want 1:\n%s", got, log)
	}
	for _, text := range []string{"203.0.113.7", "2001:db8::7", "198.51.100.9", "192.168.1.5", "6100"} {
		if strings.Contains(log, text) {
			t.Errorf("the log holds %q:\n%s", text, log)
		}
	}
}

// Anyone who can reach the port can cause refusals. They must not grow the log, which
// is appended to across sessions, without bound.
func TestRefusalsLogABoundedNumberOfLines(t *testing.T) {
	refusalLines := func(refusals int) int {
		readLog := captureHostLog(t)
		conns := make([]net.Conn, 0, refusals+1)
		for i := 0; i < refusals; i++ {
			conns = append(conns, &sourceConn{remote: tcpSource(t, "203.0.113.7", 1024+i)})
		}
		conns = append(conns, &sourceConn{remote: tcpSource(t, "10.0.0.2", 61005)})
		if _, err := acceptPrivateViewer(&scriptedListener{conns: conns}); err != nil {
			t.Fatalf("stopped waiting after %d refusals: %v", refusals, err)
		}
		return strings.Count(strings.ToLower(readLog()), "refused")
	}
	few, many := refusalLines(100), refusalLines(1000)
	if few == 0 || many != few {
		t.Fatalf("the log names %d refusals after 100 and %d after 1000; want the same bounded, non-zero count", few, many)
	}
}

func TestLoopbackViewerIsServedAndTheLogHoldsNoAddress(t *testing.T) {
	for _, loopback := range []struct{ name, listen string }{{"IPv4", "127.0.0.1:0"}, {"IPv6", "[::1]:0"}} {
		t.Run(loopback.name, func(t *testing.T) {
			ln, err := net.Listen("tcp", loopback.listen)
			if err != nil {
				t.Skipf("no %s loopback here: %v", loopback.name, err)
			}
			defer ln.Close()
			_ = ln.(*net.TCPListener).SetDeadline(time.Now().Add(5 * time.Second))
			readLog := captureHostLog(t)
			secret := bytes.Repeat([]byte{0x5a}, 32)

			viewerAddr := make(chan net.Addr, 1)
			viewerDone := make(chan error, 1)
			go func() { viewerDone <- runTestViewer(ln.Addr().String(), secret, viewerAddr) }()

			conn, err := acceptPrivateViewer(ln)
			if err != nil {
				t.Fatalf("no viewer accepted on loopback: %v", err)
			}
			serveConnection(HostConfig{}, conn, secret, "", NewWindowsInput(), nil)
			if err := <-viewerDone; err != nil {
				t.Fatalf("viewer: %v", err)
			}
			viewer := (<-viewerAddr).(*net.TCPAddr)

			log := readLog()
			if !strings.Contains(strings.ToLower(log), "authenticated") {
				t.Fatalf("the host never authenticated the viewer:\n%s", log)
			}
			for _, text := range []string{viewer.IP.String(), strconv.Itoa(viewer.Port)} {
				if strings.Contains(log, text) {
					t.Errorf("the log holds the viewer's %q:\n%s", text, log)
				}
			}
		})
	}
}

// A failed send to the Viewer is logged: "Send video frame error", "Failed to send 8RVF
// FeedbackAccepted" and the "Session closed" reason. Its error must name neither end.
func TestFailedSendNamesNeitherAddress(t *testing.T) {
	for _, loopback := range []struct{ name, listen string }{{"IPv4", "127.0.0.1:0"}, {"IPv6", "[::1]:0"}} {
		t.Run(loopback.name, func(t *testing.T) {
			ln, err := net.Listen("tcp", loopback.listen)
			if err != nil {
				t.Skipf("no %s loopback here: %v", loopback.name, err)
			}
			defer ln.Close()
			viewer, err := net.Dial("tcp", ln.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			host, err := ln.Accept()
			if err != nil {
				t.Fatal(err)
			}
			defer host.Close()
			ends := []*net.TCPAddr{viewer.LocalAddr().(*net.TCPAddr), host.LocalAddr().(*net.TCPAddr)}

			key := bytes.Repeat([]byte{0x24}, 32)
			ch := NewHostChannel(host, key, SessionCallbacks{})
			if ch.sendDir, err = NewCipherDirection(key, hostDirectionInfo); err != nil { // as after the handshake
				t.Fatal(err)
			}
			// The Viewer vanishes with a reset, as when its app is killed.
			_ = viewer.(*net.TCPConn).SetLinger(0)
			_ = viewer.Close()

			var sendErr error
			for deadline := time.Now().Add(2 * time.Second); sendErr == nil && time.Now().Before(deadline); {
				sendErr = ch.SendMessage(MsgTypePing, []byte("8Remote"))
				time.Sleep(time.Millisecond)
			}
			if sendErr == nil {
				t.Fatal("sending to a reset connection never failed")
			}
			text := sendErr.Error()
			for _, end := range ends {
				for _, part := range []string{end.IP.String(), strconv.Itoa(end.Port)} {
					if strings.Contains(text, part) {
						t.Errorf("the send error names %q: %s", part, text)
					}
				}
			}
			var op *net.OpError
			if !errors.As(sendErr, &op) || op.Err == nil || !strings.Contains(text, op.Err.Error()) {
				t.Errorf("the send error lost its cause: %s", text)
			}
		})
	}
}

// A send error that carries the socket error inside another one must lose the addresses too.
func TestWrappedSocketErrorLosesItsAddresses(t *testing.T) {
	socketErr := &net.OpError{Op: "write", Net: "tcp",
		Source: &net.TCPAddr{IP: net.ParseIP("192.0.2.10"), Port: 48732},
		Addr:   &net.TCPAddr{IP: net.ParseIP("192.0.2.20"), Port: 61010},
		Err:    errors.New("connection reset")}
	text := withoutAddresses(fmt.Errorf("frame header: %w", socketErr)).Error()
	for _, part := range []string{"192.0.2.", "48732", "61010"} {
		if strings.Contains(text, part) {
			t.Errorf("the error names %q: %s", part, text)
		}
	}
	if !strings.Contains(text, "connection reset") {
		t.Errorf("the error lost its cause: %s", text)
	}
}

func TestPublicAcceptAllowsPublicAndRefusesBannedOrThrottledWithoutLoggingIP(t *testing.T) {
	readLog := captureHostLog(t)
	guard := NewAuthRateLimiter()
	now := time.Now()
	bannedAddr := tcpSource(t, "203.0.113.50", 62001)
	for i := 0; i < authGuardMaxFailures; i++ {
		guard.RecordFailure(bannedAddr, now)
	}
	bannedConn := &sourceConn{remote: bannedAddr}
	allowedConn := &sourceConn{remote: tcpSource(t, "203.0.113.10", 62002)}
	ln := &scriptedListener{conns: []net.Conn{bannedConn, allowedConn}}

	conn, err := acceptPublicViewer(ln, guard)
	if err != nil {
		t.Fatalf("acceptPublicViewer stopped waiting: %v", err)
	}
	if conn != allowedConn {
		t.Fatalf("unexpected accepted connection: %v", conn.RemoteAddr())
	}
	if !bannedConn.closed || bannedConn.used != 0 {
		t.Fatalf("banned connection should be closed unread: closed=%v used=%d", bannedConn.closed, bannedConn.used)
	}
	if allowedConn.closed || allowedConn.used != 0 {
		t.Fatalf("allowed connection should remain open and unread")
	}

	// Verify refusal logs are bounded and contain no IP or port.
	conns := make([]net.Conn, 0, 51)
	for i := 0; i < 50; i++ {
		conns = append(conns, &sourceConn{remote: tcpSource(t, "203.0.113.50", 63000+i)})
	}
	conns = append(conns, &sourceConn{remote: tcpSource(t, "198.51.100.77", 64000)})
	if _, err := acceptPublicViewer(&scriptedListener{conns: conns}, guard); err != nil {
		t.Fatalf("acceptPublicViewer failed after refusals: %v", err)
	}
	log := readLog()
	if got := strings.Count(strings.ToLower(log), "refused"); got != maxLoggedRefusals+1 {
		t.Errorf("expected %d logged refusals across both waits, got %d:\n%s", maxLoggedRefusals+1, got, log)
	}
	for _, secretText := range []string{"203.0.113.50", "203.0.113.10", "198.51.100.77", "6200", "6300", "6400"} {
		if strings.Contains(log, secretText) {
			t.Errorf("public accept log leaked %q:\n%s", secretText, log)
		}
	}
}

// runTestViewer connects as a Viewer, completes the handshake, sends Ready and then
// Disconnect, and reads until the host closes the connection.
func runTestViewer(hostAddr string, secret []byte, localAddr chan<- net.Addr) error {
	conn, err := net.DialTimeout("tcp", hostAddr, 5*time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	localAddr <- conn.LocalAddr()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	viewerNonce := bytes.Repeat([]byte{0x31}, 32)
	hello, err := MakeViewerHello(secret, viewerNonce)
	if err != nil {
		return err
	}
	helloJSON, err := json.Marshal(hello)
	if err != nil {
		return err
	}
	if err := writeFramed(conn, helloJSON); err != nil {
		return err
	}
	respJSON, err := readFramed(conn, MaxHandshakeBytes)
	if err != nil {
		return fmt.Errorf("no host response: %w", err)
	}
	var resp HandshakeMessage
	if err := json.Unmarshal(respJSON, &resp); err != nil || !VerifyHostResponse(resp, secret, viewerNonce) {
		return fmt.Errorf("host response did not verify (%v)", err)
	}
	key, err := DeriveDirectionKey(secret, viewerNonce, resp.Nonce, viewerDirectionInfo)
	if err != nil {
		return err
	}
	send, err := NewCipherDirection(key, viewerDirectionInfo)
	if err != nil {
		return err
	}
	for _, msgType := range []byte{MsgTypeReady, MsgTypeDisconnect} {
		payload, err := FrameMessage(msgType, nil)
		if err != nil {
			return err
		}
		box, err := send.Seal(payload)
		if err != nil {
			return err
		}
		if err := writeFramed(conn, box); err != nil {
			return err
		}
	}
	_, _ = io.Copy(io.Discard, conn)
	return nil
}

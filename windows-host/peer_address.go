package main

import (
	"net"
	"net/netip"
	"time"
)

// allowsPeerAddress reports whether a Viewer may connect directly from addr. It is the
// Mac host's HostPeerAddressPolicy (apple/MacHost/HostSession.swift) in Go: only a
// private source passes, that is loopback, RFC 1918, 100.64.0.0/10 (the range Tailscale
// assigns), IPv4 link-local, IPv6 unique-local fc00::/7 or link-local fe80::/10, also
// when an allowed IPv4 address comes in its IPv4-mapped IPv6 form. Anything that is not
// a TCP address with an IP is refused.
func allowsPeerAddress(addr net.Addr) bool {
	tcp, ok := addr.(*net.TCPAddr)
	if !ok || tcp == nil {
		return false
	}
	ip, ok := netip.AddrFromSlice(tcp.IP)
	if !ok {
		return false
	}
	ip = ip.Unmap() // ::ffff:a.b.c.d is judged as a.b.c.d
	if ip.Is4() {
		b := ip.As4()
		switch b[0] {
		case 10, 127:
			return true
		case 100:
			return b[1] >= 64 && b[1] <= 127
		case 169:
			return b[1] == 254
		case 172:
			return b[1] >= 16 && b[1] <= 31
		case 192:
			return b[1] == 168
		}
		return false
	}
	b := ip.As16()
	switch {
	case b[0]&0xfe == 0xfc: // fc00::/7 unique local
		return true
	case b[0] == 0xfe && b[1]&0xc0 == 0x80: // fe80::/10 link-local
		return true
	}
	return b == netip.IPv6Loopback().As16() // ::1
}

// maxLoggedRefusals bounds the refusal lines of one wait: anyone who can reach the port
// can cause refusals, and the log file is appended to across sessions.
const maxLoggedRefusals = 10

// acceptPrivateViewer waits on the direct listener, which listens on all interfaces, for
// a connection from a private source. A connection from any other source is closed before
// the handshake reads a byte, and the wait goes on. The log says only that a connection
// was accepted or refused, never the address.
func acceptPrivateViewer(ln net.Listener) (net.Conn, error) {
	refused := 0
	for {
		conn, err := ln.Accept()
		if err != nil {
			return nil, err
		}
		if allowsPeerAddress(conn.RemoteAddr()) {
			hostLogf("Accepted a TCP connection from a private address")
			return conn, nil
		}
		_ = conn.Close()
		refused++
		switch {
		case refused < maxLoggedRefusals:
			hostLogf("Refused a TCP connection from a non-private address; still waiting")
		case refused == maxLoggedRefusals:
			hostLogf("Refused a TCP connection from a non-private address; still waiting, and further refusals are not logged")
		}
	}
}

// acceptPublicViewer waits on the direct listener when opt-in public direct access is
// enabled. Every incoming TCP connection is checked against guard before a byte of the
// handshake is read; throttled or banned sources are closed unread. Logs never record
// source IP addresses or ports.
func acceptPublicViewer(ln net.Listener, guard *AuthRateLimiter) (net.Conn, error) {
	refused := 0
	for {
		conn, err := ln.Accept()
		if err != nil {
			return nil, err
		}
		var allowed, banned bool
		if guard != nil {
			allowed, banned = guard.AllowAttempt(conn.RemoteAddr(), time.Now())
		} else {
			_, ok := normalizedSourceIP(conn.RemoteAddr())
			allowed = ok
		}
		if allowed {
			hostLogf("Accepted a TCP connection (public direct enabled)")
			return conn, nil
		}
		_ = conn.Close()
		refused++
		reason := "rate limit"
		if banned {
			reason = "temporary ban"
		}
		switch {
		case refused < maxLoggedRefusals:
			hostLogf("Refused a TCP connection (%s); still waiting", reason)
		case refused == maxLoggedRefusals:
			hostLogf("Refused a TCP connection (%s); still waiting, and further refusals are not logged", reason)
		}
	}
}

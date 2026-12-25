package main

import (
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"
)

const (
	defaultPublicUDPPort       = uint16(48733)
	authGuardAttemptWindow     = 60 * time.Second
	authGuardMaxAttemptsPerMin = 12
	authGuardFailWindow        = 5 * time.Minute
	authGuardMaxFailures       = 5
	authGuardBanDuration       = 15 * time.Minute
	maxTrackedIPs              = 1024
)

// normalizePublicHost validates a static public IPv4, IPv6 (optionally bracketed),
// or DNS hostname for opt-in direct public invitations. Rejects URL syntax, ports,
// zones, unspecified/multicast addresses, and malformed numeric strings.
func normalizePublicHost(raw string) (string, bool) {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 253 {
		return "", false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c <= 0x20 || c == 0x7f || c == '/' || c == '\\' || c == '?' || c == '#' || c == '@' || c == '%' {
			return "", false
		}
	}

	// Bracketed IPv6 literal, e.g. [2001:db8::1]
	if strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]") {
		inner := s[1 : len(s)-1]
		addr, err := netip.ParseAddr(inner)
		if err != nil || !addr.Is6() || addr.Zone() != "" {
			return "", false
		}
		addr = addr.Unmap()
		if addr.IsUnspecified() || addr.IsMulticast() {
			return "", false
		}
		return addr.String(), true
	}

	// Bare IPv4 or IPv6 literal.
	if addr, err := netip.ParseAddr(s); err == nil {
		if addr.Zone() != "" {
			return "", false
		}
		addr = addr.Unmap()
		if addr.IsUnspecified() || addr.IsMulticast() {
			return "", false
		}
		return addr.String(), true
	}

	// Reject any remaining ':' or brackets (e.g., host:port or malformed IPv6).
	if strings.ContainsAny(s, ":[]") {
		return "", false
	}

	// Validate DNS hostname. Allow one optional trailing dot.
	host := strings.TrimSuffix(s, ".")
	if host == "" || len(host) > 253 || strings.HasPrefix(host, ".") || strings.HasSuffix(host, ".") {
		return "", false
	}
	labels := strings.Split(host, ".")
	hasLetter := false
	for _, label := range labels {
		if len(label) == 0 || len(label) > 63 {
			return "", false
		}
		if label[0] == '-' || label[len(label)-1] == '-' {
			return "", false
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			switch {
			case c >= 'a' && c <= 'z':
				hasLetter = true
			case c >= 'A' && c <= 'Z':
				hasLetter = true
			case c >= '0' && c <= '9', c == '-':
			default:
				return "", false
			}
		}
	}
	if !hasLetter {
		return "", false
	}
	return strings.ToLower(host), true
}

// effectiveUDPPort returns the UDP media bind port. Private-only mode keeps 0 (ephemeral);
// opt-in public mode binds tcpPort+1 (default 48733) unless explicitly configured.
func effectiveUDPPort(allowPublic bool, tcpPort int, configuredUDPPort int) uint16 {
	if configuredUDPPort > 0 && configuredUDPPort <= 65535 {
		return uint16(configuredUDPPort)
	}
	if !allowPublic {
		return 0
	}
	if tcpPort > 0 && tcpPort < 65535 {
		return uint16(tcpPort + 1)
	}
	return defaultPublicUDPPort
}

type authIPState struct {
	attempts    []time.Time
	failures    []time.Time
	bannedUntil time.Time
	lastSeen    time.Time
}

// AuthRateLimiter enforces per-source connection rate limits and temporary bans after
// repeated authentication failures when opt-in public direct access is enabled.
// Map size is strictly bounded to maxTrackedIPs.
type AuthRateLimiter struct {
	mu      sync.Mutex
	entries map[netip.Addr]*authIPState
}

func NewAuthRateLimiter() *AuthRateLimiter {
	return &AuthRateLimiter{
		entries: make(map[netip.Addr]*authIPState),
	}
}

func normalizedSourceIP(addr net.Addr) (netip.Addr, bool) {
	tcp, ok := addr.(*net.TCPAddr)
	if !ok || tcp == nil {
		return netip.Addr{}, false
	}
	ip, ok := netip.AddrFromSlice(tcp.IP)
	if !ok {
		return netip.Addr{}, false
	}
	return ip.Unmap(), true
}

func pruneTimes(src []time.Time, cutoff, now time.Time) []time.Time {
	keep := src[:0]
	for _, t := range src {
		if !t.Before(cutoff) && !t.After(now) {
			keep = append(keep, t)
		}
	}
	return keep
}

func (l *AuthRateLimiter) evictIfFullLocked(now time.Time) {
	if len(l.entries) < maxTrackedIPs {
		return
	}
	attemptCutoff := now.Add(-authGuardAttemptWindow)
	failCutoff := now.Add(-authGuardFailWindow)
	for ip, st := range l.entries {
		st.attempts = pruneTimes(st.attempts, attemptCutoff, now)
		st.failures = pruneTimes(st.failures, failCutoff, now)
		if !now.Before(st.bannedUntil) && len(st.attempts) == 0 && len(st.failures) == 0 {
			delete(l.entries, ip)
		}
	}
	if len(l.entries) < maxTrackedIPs {
		return
	}
	var oldestIP netip.Addr
	var oldestSeen time.Time
	hasOldest := false
	for ip, st := range l.entries {
		if !hasOldest || st.lastSeen.Before(oldestSeen) {
			oldestIP = ip
			oldestSeen = st.lastSeen
			hasOldest = true
		}
	}
	if hasOldest {
		delete(l.entries, oldestIP)
	}
}

func (l *AuthRateLimiter) AllowAttempt(addr net.Addr, now time.Time) (allowed bool, banned bool) {
	ip, ok := normalizedSourceIP(addr)
	if !ok {
		return false, false
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	st, exists := l.entries[ip]
	if exists {
		if now.Before(st.bannedUntil) {
			st.lastSeen = now
			return false, true
		}
		st.attempts = pruneTimes(st.attempts, now.Add(-authGuardAttemptWindow), now)
		if len(st.attempts) >= authGuardMaxAttemptsPerMin {
			st.lastSeen = now
			return false, false
		}
	} else {
		l.evictIfFullLocked(now)
		st = &authIPState{}
		l.entries[ip] = st
	}
	st.attempts = append(st.attempts, now)
	st.lastSeen = now
	return true, false
}

func (l *AuthRateLimiter) RecordFailure(addr net.Addr, now time.Time) (newlyBanned bool) {
	ip, ok := normalizedSourceIP(addr)
	if !ok {
		return false
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	st, exists := l.entries[ip]
	if !exists {
		l.evictIfFullLocked(now)
		st = &authIPState{}
		l.entries[ip] = st
	}
	wasBanned := now.Before(st.bannedUntil)
	st.failures = pruneTimes(st.failures, now.Add(-authGuardFailWindow), now)
	st.failures = append(st.failures, now)
	st.lastSeen = now
	if len(st.failures) >= authGuardMaxFailures {
		st.bannedUntil = now.Add(authGuardBanDuration)
		st.failures = st.failures[:0]
		return !wasBanned
	}
	return false
}

func (l *AuthRateLimiter) RecordSuccess(addr net.Addr) {
	ip, ok := normalizedSourceIP(addr)
	if !ok {
		return
	}
	l.mu.Lock()
	delete(l.entries, ip)
	l.mu.Unlock()
}

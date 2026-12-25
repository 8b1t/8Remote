package main

import (
	"fmt"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestNormalizePublicHost(t *testing.T) {
	valid := map[string]string{
		"203.0.113.10":      "203.0.113.10",
		"  203.0.113.10  ":  "203.0.113.10",
		"192.168.1.5":       "192.168.1.5",
		"2001:db8::1":       "2001:db8::1",
		"[2001:db8::1]":     "2001:db8::1",
		"Home.Example.NET":  "home.example.net",
		"my-pc.ddns.net.":   "my-pc.ddns.net",
		"a.b":               "a.b",
	}
	for in, want := range valid {
		got, ok := normalizePublicHost(in)
		if !ok || got != want {
			t.Errorf("normalizePublicHost(%q) = (%q, %v), want (%q, true)", in, got, ok, want)
		}
	}

	invalid := []string{
		"",
		"   ",
		"0.0.0.0",
		"::",
		"224.0.0.1",
		"ff02::1",
		"999.1.1.1",
		"1.2.3.4:48732",
		"http://203.0.113.10",
		"203.0.113.10/path",
		"203.0.113.10?x=1",
		"203.0.113.10#frag",
		"user@203.0.113.10",
		"fe80::1%eth0",
		"bad host.example",
		"-bad.example.com",
		"bad-.example.com",
		"bad..example.com",
		".leading.example",
		strings.Repeat("a", 64) + ".example",
		strings.Repeat("a", 254),
	}
	for _, in := range invalid {
		if got, ok := normalizePublicHost(in); ok {
			t.Errorf("normalizePublicHost(%q) unexpectedly accepted as %q", in, got)
		}
	}
}

func TestEffectiveUDPPort(t *testing.T) {
	cases := []struct {
		allowPublic bool
		tcpPort     int
		configured  int
		want        uint16
	}{
		{false, 48732, 0, 0},
		{true, 48732, 0, 48733},
		{true, 50000, 0, 50001},
		{true, 65535, 0, 48733},
		{true, 0, 0, 48733},
		{false, 48732, 49000, 49000},
		{true, 48732, 49000, 49000},
	}
	for _, tc := range cases {
		if got := effectiveUDPPort(tc.allowPublic, tc.tcpPort, tc.configured); got != tc.want {
			t.Errorf("effectiveUDPPort(%v, %d, %d) = %d, want %d", tc.allowPublic, tc.tcpPort, tc.configured, got, tc.want)
		}
	}
}

func TestAuthRateLimiterThrottleBanAndMapping(t *testing.T) {
	limiter := NewAuthRateLimiter()
	t0 := time.Now()
	ip4 := &net.TCPAddr{IP: net.ParseIP("203.0.113.10").To4(), Port: 51000}
	ipMapped := &net.TCPAddr{IP: net.ParseIP("::ffff:203.0.113.10"), Port: 51001}

	// Non-TCP address must fail closed.
	if allowed, _ := limiter.AllowAttempt(&net.UnixAddr{Name: "x", Net: "unix"}, t0); allowed {
		t.Fatal("expected UnixAddr to be denied")
	}

	// First 12 attempts within 60s pass across IPv4 and IPv4-mapped IPv6 sharing one bucket.
	for i := 0; i < authGuardMaxAttemptsPerMin; i++ {
		src := ip4
		if i%2 == 1 {
			src = ipMapped
		}
		if allowed, banned := limiter.AllowAttempt(src, t0.Add(time.Duration(i)*time.Second)); !allowed || banned {
			t.Fatalf("attempt %d unexpectedly rejected: allowed=%v banned=%v", i, allowed, banned)
		}
	}
	if allowed, banned := limiter.AllowAttempt(ip4, t0.Add(20*time.Second)); allowed || banned {
		t.Fatalf("13th attempt within 60s should be throttled (allowed=false, banned=false), got allowed=%v banned=%v", allowed, banned)
	}
	// After 60s window expires, attempts resume.
	if allowed, banned := limiter.AllowAttempt(ip4, t0.Add(61*time.Second)); !allowed || banned {
		t.Fatalf("expected attempt allowed after 60s window, got allowed=%v banned=%v", allowed, banned)
	}

	// RecordSuccess clears state.
	limiter.RecordSuccess(ipMapped)
	for i := 0; i < 4; i++ {
		if limiter.RecordFailure(ip4, t0.Add(70*time.Second)) {
			t.Fatalf("should not ban on failure %d", i+1)
		}
	}
	limiter.RecordSuccess(ip4)
	for i := 0; i < 4; i++ {
		if limiter.RecordFailure(ip4, t0.Add(71*time.Second)) {
			t.Fatalf("should not ban after RecordSuccess reset on failure %d", i+1)
		}
	}
	// 5th failure triggers 15m ban.
	if !limiter.RecordFailure(ipMapped, t0.Add(72*time.Second)) {
		t.Fatal("expected 5th failure to trigger ban")
	}
	if allowed, banned := limiter.AllowAttempt(ip4, t0.Add(80*time.Second)); allowed || !banned {
		t.Fatalf("expected banned source rejected, got allowed=%v banned=%v", allowed, banned)
	}
	// Ban lifts after 15m.
	if allowed, banned := limiter.AllowAttempt(ip4, t0.Add(72*time.Second+authGuardBanDuration+time.Second)); !allowed || banned {
		t.Fatalf("expected ban to expire after 15m, got allowed=%v banned=%v", allowed, banned)
	}
}

func TestAuthRateLimiterBoundedCapacityAndConcurrency(t *testing.T) {
	limiter := NewAuthRateLimiter()
	t0 := time.Now()
	for i := 0; i < 1600; i++ {
		a := byte((i >> 8) & 0xff)
		b := byte(i & 0xff)
		addr := &net.TCPAddr{IP: net.IPv4(198, 51, a, b), Port: 50000}
		_, _ = limiter.AllowAttempt(addr, t0.Add(time.Duration(i)*time.Millisecond))
	}
	limiter.mu.Lock()
	n := len(limiter.entries)
	limiter.mu.Unlock()
	if n > maxTrackedIPs {
		t.Fatalf("tracked IP count %d exceeds bound %d", n, maxTrackedIPs)
	}

	var wg sync.WaitGroup
	for g := 0; g < 4; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 100; i++ {
				addr := &net.TCPAddr{IP: net.ParseIP(fmt.Sprintf("203.0.113.%d", (i+id*10)%250)), Port: 52000}
				now := t0.Add(time.Duration(i*10) * time.Millisecond)
				_, _ = limiter.AllowAttempt(addr, now)
				if i%3 == 0 {
					_ = limiter.RecordFailure(addr, now)
				} else if i%5 == 0 {
					limiter.RecordSuccess(addr)
				}
			}
		}(g)
	}
	wg.Wait()
}

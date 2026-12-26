package main

import (
	"fmt"
	"net"
	"strings"
	"sync"
	"sync/atomic"
)

type HostPhase int

const (
	PhaseIdle HostPhase = iota
	PhaseStarting
	PhaseWaiting
	PhaseStreaming
	PhaseError
)

const publicHostPlaceholder = "Not set — click Paste IP"

type HostStatusSnapshot struct {
	Phase            HostPhase
	Title            string
	Subtitle         string
	AddressLabel     string
	AddressValue     string
	CanSwitchAddress bool
	UseTailscale     bool
	AllowPublic      bool
	PublicHost       string
	TCPPort          int
	UDPPort          int
	RelayMode        bool
	Quality          string
	FPS              int
	Codec            string
	BitrateMbps      int
	AllowInput          bool
	KeepAwake           bool
	KeepAwakeActive     bool
	Reusable            bool
	LowPing             bool
	BitrateOverrideMbps int
	Displays            []DisplayInfo
	DisplayIndex        int
	MatchDisplay        bool
	PairingNotice       string
	InviteURL        string
	QRMatrix         [][]bool
	StreamWidth      int
	StreamHeight     int
	EncoderSummary   string
	FramesSent       uint64
	LogPath          string
	ErrorMessage     string
}

func (s HostStatusSnapshot) IsSharing() bool {
	return s.Phase == PhaseStarting || s.Phase == PhaseWaiting || s.Phase == PhaseStreaming
}

type HostController struct {
	mu          sync.Mutex
	baseCfg     HostConfig
	onChange    func()
	input       *WindowsInput
	awake       *KeepAwake
	identityMgr *HostIdentityManager
	savePrefs   bool
	allowInput  atomic.Bool
	runGen      uint64
	activeLn    net.Listener
	activeCh    *HostChannel
	activeDial  net.Conn

	lanIPs       []string
	tailscaleIPs []string
	useTailscale bool
	allowPublic  bool
	publicHost   string
	udpPort      int
	authGuard    *AuthRateLimiter
	explicitHost string

	snap HostStatusSnapshot
}

func normalizeQualityKey(q string) string {
	switch strings.ToLower(strings.TrimSpace(q)) {
	case "720p":
		return "720p"
	case "1080p", "balanced":
		return "1080p"
	case "1440p", "sharper":
		return "1440p"
	case "ipad":
		return "ipad"
	case "native", "4k":
		return "native"
	default:
		return "1080p"
	}
}

func normalizeCodecKey(codec string) string {
	switch strings.ToLower(strings.TrimSpace(codec)) {
	case "hevc", "h265", "h.265", "265":
		return "hevc"
	case "h264", "h.264", "264", "avc":
		return "h264"
	default:
		return "auto"
	}
}

func inferQualityKey(maxW, maxH int) string {
	switch {
	case maxW <= 1280 && maxH <= 720:
		return "720p"
	case maxW <= 1920 && maxH <= 1080:
		return "1080p"
	case maxW <= 2360 && maxH <= 1640:
		return "ipad"
	case maxW <= 2560 && maxH <= 1440:
		return "1440p"
	default:
		return "native"
	}
}

func NewHostController(cfg HostConfig, onChange func()) *HostController {
	lanIPs, tsIPs := detectLocalIPv4Candidates()
	qKey := inferQualityKey(cfg.MaxWidth, cfg.MaxHeight)
	codecKey := normalizeCodecKey(cfg.Codec)
	if cfg.ForceH264 {
		codecKey = "h264"
	}
	fps := cfg.FPS
	if fps != 30 && fps != 60 && fps != 120 {
		fps = 60
	}
	bitrateOverride := cfg.BitrateOverrideMbps
	if bitrateOverride != 0 && (bitrateOverride < 2 || bitrateOverride > 48) {
		bitrateOverride = 0
	}
	bitrate := cfg.Bitrate
	if bitrate <= 0 {
		_, _, bitrate, _ = effectiveTargetBitrate(qKey, fps, bitrateOverride, cfg.LowPing)
	}
	initPublicHost := strings.TrimSpace(cfg.PublicHost)
	if initPublicHost != "" {
		if norm, ok := normalizePublicHost(initPublicHost); ok {
			initPublicHost = norm
		} else {
			initPublicHost = ""
		}
	}
	initAllowPublic := cfg.AllowPublic && cfg.RelayAddress == ""
	initTCPPort := cfg.Port
	if initTCPPort <= 0 {
		initTCPPort = 48732
	}
	displays := EnumWindowsDisplays()
	dispIdx := cfg.DisplayIndex
	if dispIdx < 0 || (len(displays) > 0 && dispIdx >= len(displays)) {
		dispIdx = 0
	}
	c := &HostController{
		baseCfg:      cfg,
		onChange:     onChange,
		input:        NewWindowsInput(),
		identityMgr:  defaultHostIdentityManager(),
		lanIPs:       lanIPs,
		tailscaleIPs: tsIPs,
		useTailscale: len(tsIPs) > 0,
		allowPublic:  initAllowPublic,
		publicHost:   initPublicHost,
		udpPort:      cfg.UDPPort,
		authGuard:    NewAuthRateLimiter(),
		explicitHost: strings.TrimSpace(cfg.HostAddress),
		snap: HostStatusSnapshot{
			Phase:       PhaseIdle,
			Title:       "Ready to share",
			Subtitle:    "No peer connected",
			AllowPublic: initAllowPublic,
			PublicHost:  initPublicHost,
			TCPPort:     initTCPPort,
			UDPPort:     int(effectiveUDPPort(initAllowPublic, initTCPPort, cfg.UDPPort)),
			RelayMode:   cfg.RelayAddress != "",
			Quality:     qKey,
			FPS:         fps,
			Codec:       codecKey,
			BitrateMbps: bitrate / 1_000_000,
			AllowInput:          cfg.AllowInput,
			KeepAwake:           cfg.KeepAwake,
			Reusable:            cfg.Reusable && cfg.RelayAddress == "",
			LowPing:             cfg.LowPing,
			BitrateOverrideMbps: bitrateOverride,
			Displays:            displays,
			DisplayIndex:        dispIdx,
			MatchDisplay:        cfg.MatchDisplay,
			LogPath:             hostLogPath(),
		},
	}
	c.allowInput.Store(cfg.AllowInput)
	c.refreshAddressLocked()
	return c
}

func (c *HostController) Snapshot() HostStatusSnapshot {
	c.mu.Lock()
	defer c.mu.Unlock()
	cp := c.snap
	return cp
}

func (c *HostController) notify() {
	if c.onChange != nil {
		c.onChange()
	}
}

func (c *HostController) refreshAddressLocked() {
	displayTCPPort := c.baseCfg.Port
	if displayTCPPort <= 0 {
		displayTCPPort = 48732
	}
	c.snap.TCPPort = displayTCPPort
	if c.baseCfg.RelayAddress != "" {
		c.snap.RelayMode = true
		c.snap.AllowPublic = false
		c.snap.UDPPort = 0
		c.snap.AddressLabel = "Relay"
		c.snap.AddressValue = c.baseCfg.RelayAddress
		c.snap.CanSwitchAddress = false
		return
	}
	c.snap.RelayMode = false
	if c.allowPublic {
		c.snap.AllowPublic = true
		c.snap.PublicHost = c.publicHost
		c.snap.UDPPort = int(effectiveUDPPort(true, displayTCPPort, c.udpPort))
		c.snap.CanSwitchAddress = false
		c.snap.AddressLabel = "Public IP"
		switch {
		case c.publicHost != "":
			c.snap.AddressValue = c.publicHost
		case c.explicitHost != "":
			c.snap.AddressValue = c.explicitHost
		default:
			c.snap.AddressValue = publicHostPlaceholder
		}
		return
	}
	c.snap.AllowPublic = false
	c.snap.PublicHost = c.publicHost
	c.snap.UDPPort = c.udpPort
	if c.explicitHost != "" {
		c.snap.AddressLabel = "Address"
		c.snap.AddressValue = c.explicitHost
		c.snap.CanSwitchAddress = false
		return
	}
	c.snap.CanSwitchAddress = len(c.tailscaleIPs) > 0 && len(c.lanIPs) > 0
	if c.useTailscale && len(c.tailscaleIPs) > 0 {
		c.snap.UseTailscale = true
		c.snap.AddressLabel = "Tailscale"
		c.snap.AddressValue = c.tailscaleIPs[0]
		return
	}
	c.snap.UseTailscale = false
	if len(c.lanIPs) > 0 {
		c.snap.AddressLabel = "Local IP"
		c.snap.AddressValue = c.lanIPs[0]
		return
	}
	if len(c.tailscaleIPs) > 0 {
		c.snap.UseTailscale = true
		c.snap.AddressLabel = "Tailscale"
		c.snap.AddressValue = c.tailscaleIPs[0]
		return
	}
	c.snap.AddressLabel = "Local IP"
	c.snap.AddressValue = "127.0.0.1"
}

func (c *HostController) SetAllowInput(enabled bool) {
	c.allowInput.Store(enabled)
	if !enabled {
		c.input.ReleaseAll()
	}
	c.mu.Lock()
	c.snap.AllowInput = enabled
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) EnablePreferencesPersistence() {
	c.mu.Lock()
	c.savePrefs = true
	c.mu.Unlock()
}

func (c *HostController) persistPrefsLocked() {
	if !c.savePrefs {
		return
	}
	p := HostPreferences{
		Reusable:     c.snap.Reusable,
		KeepAwake:    c.snap.KeepAwake,
		AllowPublic:  c.allowPublic,
		PublicHost:   c.publicHost,
		UDPPort:      c.udpPort,
		Quality:      c.snap.Quality,
		FPS:          c.snap.FPS,
		Codec:        c.snap.Codec,
		LowPing:      c.snap.LowPing,
		BitrateMbps:  c.snap.BitrateOverrideMbps,
		DisplayIndex: c.snap.DisplayIndex,
		MatchDisplay: c.snap.MatchDisplay,
	}
	go SaveHostPreferences(p)
}

func (c *HostController) SetAllowPublic(enabled bool) {
	c.mu.Lock()
	if c.snap.IsSharing() || c.snap.RelayMode {
		c.mu.Unlock()
		return
	}
	c.allowPublic = enabled
	c.refreshAddressLocked()
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetPublicHost(raw string) bool {
	norm, ok := normalizePublicHost(raw)
	if !ok {
		return false
	}
	c.mu.Lock()
	if c.snap.IsSharing() || c.snap.RelayMode {
		c.mu.Unlock()
		return false
	}
	c.publicHost = norm
	c.allowPublic = true
	c.refreshAddressLocked()
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
	return true
}

func isReusableFatalReason(reason string) bool {
	lower := strings.ToLower(reason)
	for _, needle := range []string{
		"capture error",
		"encode error",
		"screen capture failed",
		"h.264 encoder failed",
		"video encoder failed",
		"internal panic",
		"rejected invalid or replayed input",
		"malformed input json",
		"input payload limit",
		"unexpected viewer-to-host video",
	} {
		if strings.Contains(lower, needle) {
			return true
		}
	}
	return false
}

func (c *HostController) SetReusable(enabled bool) {
	c.mu.Lock()
	if c.snap.IsSharing() || c.snap.RelayMode {
		c.mu.Unlock()
		return
	}
	c.snap.Reusable = enabled
	c.snap.PairingNotice = ""
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) ResetPairing() {
	c.Stop()
	c.mu.Lock()
	mgr := c.identityMgr
	c.mu.Unlock()
	if _, err := mgr.Reset(); err != nil {
		hostLogf("Failed to reset reusable pairing identity: %v", err)
		c.mu.Lock()
		c.snap.Phase = PhaseError
		c.snap.Title = "Pairing reset failed"
		c.snap.Subtitle = "Check Windows Credential Manager"
		c.snap.ErrorMessage = err.Error()
		c.mu.Unlock()
		c.notify()
		return
	}
	hostLogf("Reusable pairing identity rotated; previous saved viewers are revoked")
	c.mu.Lock()
	c.snap.Phase = PhaseIdle
	c.snap.Title = "Ready to share"
	c.snap.Subtitle = "Pairing reset · old saved viewers revoked"
	c.snap.PairingNotice = "Pairing reset"
	c.snap.ErrorMessage = ""
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetKeepAwake(enabled bool) {
	c.mu.Lock()
	c.snap.KeepAwake = enabled
	c.persistPrefsLocked()
	sharing := c.snap.IsSharing()
	prev := c.awake
	if !sharing {
		c.snap.KeepAwakeActive = false
		c.mu.Unlock()
		c.notify()
		return
	}
	if !enabled {
		c.awake = nil
		c.snap.KeepAwakeActive = false
		c.mu.Unlock()
		prev.Release()
		c.notify()
		return
	}
	if prev.Active() {
		c.mu.Unlock()
		c.notify()
		return
	}
	c.mu.Unlock()

	awake, err := newPlatformKeepAwake(true)
	if err != nil {
		hostLogf("Warning: could not enable keep-awake: %v", err)
	}
	c.mu.Lock()
	if !c.snap.IsSharing() || !c.snap.KeepAwake {
		c.mu.Unlock()
		awake.Release()
		c.notify()
		return
	}
	if c.awake != nil {
		old := c.awake
		c.awake = awake
		c.snap.KeepAwakeActive = awake.Active()
		c.mu.Unlock()
		old.Release()
	} else {
		c.awake = awake
		c.snap.KeepAwakeActive = awake.Active()
		c.mu.Unlock()
	}
	c.notify()
}

func (c *HostController) SetQuality(q string) {
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	qKey := normalizeQualityKey(q)
	_, _, br, err := effectiveTargetBitrate(qKey, c.snap.FPS, c.snap.BitrateOverrideMbps, c.snap.LowPing)
	if err != nil {
		c.mu.Unlock()
		return
	}
	c.snap.Quality = qKey
	c.snap.BitrateMbps = br / 1_000_000
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetFPS(fps int) {
	if fps != 30 && fps != 60 && fps != 120 {
		return
	}
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	_, _, br, err := effectiveTargetBitrate(c.snap.Quality, fps, c.snap.BitrateOverrideMbps, c.snap.LowPing)
	if err != nil {
		c.mu.Unlock()
		return
	}
	c.snap.FPS = fps
	c.snap.BitrateMbps = br / 1_000_000
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetLowPing(enabled bool) {
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	c.snap.LowPing = enabled
	if _, _, br, err := effectiveTargetBitrate(c.snap.Quality, c.snap.FPS, c.snap.BitrateOverrideMbps, enabled); err == nil {
		c.snap.BitrateMbps = br / 1_000_000
	}
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetMatchDisplay(enabled bool) {
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	c.snap.MatchDisplay = enabled
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) CycleDisplay() {
	displays := EnumWindowsDisplays()
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	c.snap.Displays = displays
	if len(displays) > 0 {
		c.snap.DisplayIndex = (c.snap.DisplayIndex + 1) % len(displays)
	} else {
		c.snap.DisplayIndex = 0
	}
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetBitrateMbps(mbps int) {
	if mbps != 0 && (mbps < 2 || mbps > 48) {
		return
	}
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	c.snap.BitrateOverrideMbps = mbps
	if _, _, br, err := effectiveTargetBitrate(c.snap.Quality, c.snap.FPS, mbps, c.snap.LowPing); err == nil {
		c.snap.BitrateMbps = br / 1_000_000
	}
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SetCodec(codec string) {
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	c.snap.Codec = normalizeCodecKey(codec)
	c.persistPrefsLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) SwitchAddressMode() {
	c.mu.Lock()
	if c.snap.IsSharing() || !c.snap.CanSwitchAddress {
		c.mu.Unlock()
		return
	}
	c.useTailscale = !c.useTailscale
	c.refreshAddressLocked()
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) Start() {
	displays := EnumWindowsDisplays()
	c.mu.Lock()
	if c.snap.IsSharing() {
		c.mu.Unlock()
		return
	}
	c.snap.Displays = displays
	if len(displays) > 0 && c.snap.DisplayIndex >= len(displays) {
		c.snap.DisplayIndex = 0
	}
	c.runGen++
	gen := c.runGen
	if c.explicitHost == "" && c.baseCfg.RelayAddress == "" {
		c.lanIPs, c.tailscaleIPs = detectLocalIPv4Candidates()
		c.refreshAddressLocked()
	}
	qKey := c.snap.Quality
	fps := c.snap.FPS
	wantAwake := c.snap.KeepAwake
	advertised := c.snap.AddressValue
	maxW, maxH, bitrate, err := effectiveTargetBitrate(qKey, fps, c.snap.BitrateOverrideMbps, c.snap.LowPing)
	if err != nil {
		c.snap.Phase = PhaseError
		c.snap.Title = "Invalid settings"
		c.snap.Subtitle = "Check quality and frame rate"
		c.snap.ErrorMessage = err.Error()
		c.mu.Unlock()
		c.notify()
		return
	}
	cfg := c.baseCfg
	cfg.MaxWidth = maxW
	cfg.MaxHeight = maxH
	cfg.Quality = qKey
	cfg.FPS = fps
	cfg.Codec = c.snap.Codec
	cfg.ForceH264 = (c.snap.Codec == "h264")
	cfg.LowPing = c.snap.LowPing
	cfg.BitrateOverrideMbps = c.snap.BitrateOverrideMbps
	cfg.DisplayIndex = c.snap.DisplayIndex
	cfg.MatchDisplay = c.snap.MatchDisplay
	cfg.Bitrate = bitrate
	cfg.AllowPublic = c.allowPublic && c.baseCfg.RelayAddress == ""
	cfg.UDPPort = c.udpPort
	if cfg.AllowPublic {
		candidate := c.publicHost
		if candidate == "" {
			candidate = c.explicitHost
		}
		norm, ok := normalizePublicHost(candidate)
		if !ok {
			c.snap.Phase = PhaseError
			c.snap.Title = "Public IP required"
			c.snap.Subtitle = "Paste your static public IP"
			c.snap.ErrorMessage = "Copy your static public IP and click Paste IP (or pass --host)."
			c.mu.Unlock()
			c.notify()
			return
		}
		advertised = norm
		cfg.PublicHost = norm
		cfg.AuthGuard = c.authGuard
	}
	cfg.HostAddress = advertised
	cfg.Reusable = c.snap.Reusable && c.baseCfg.RelayAddress == ""
	cfg.AllowInputCheck = func() bool { return c.allowInput.Load() }

	c.snap.Phase = PhaseStarting
	c.snap.Title = "Starting…"
	c.snap.Subtitle = "Preparing listener"
	c.snap.BitrateMbps = bitrate / 1_000_000
	c.snap.PairingNotice = ""
	c.snap.InviteURL = ""
	c.snap.QRMatrix = nil
	c.snap.StreamWidth = 0
	c.snap.StreamHeight = 0
	c.snap.EncoderSummary = ""
	c.snap.FramesSent = 0
	c.snap.ErrorMessage = ""
	c.snap.KeepAwakeActive = false
	c.mu.Unlock()
	c.notify()

	go c.runSession(gen, cfg, advertised, wantAwake)
}

func (c *HostController) runSession(gen uint64, cfg HostConfig, advertised string, wantAwake bool) {
	var awake *KeepAwake
	if wantAwake {
		var awakeErr error
		awake, awakeErr = newPlatformKeepAwake(true)
		if awakeErr != nil {
			hostLogf("Warning: could not enable keep-awake: %v", awakeErr)
		} else if awake.Active() {
			hostLogf("Keep awake enabled (preventing idle display and system sleep)")
		}
	}

	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		awake.Release()
		return
	}
	c.awake = awake
	c.snap.KeepAwakeActive = awake.Active()
	c.mu.Unlock()

	defer func() {
		c.input.ReleaseAll()
		c.mu.Lock()
		var toRelease *KeepAwake
		if c.runGen == gen {
			toRelease = c.awake
			c.awake = nil
			c.activeLn = nil
			c.activeDial = nil
			c.activeCh = nil
			c.snap.KeepAwakeActive = false
		}
		c.mu.Unlock()
		toRelease.Release()
	}()

	secret, err := randomBytes(32)
	if err != nil {
		c.finishError(gen, "Could not generate pairing key: "+err.Error())
		return
	}

	cfg.OnChannelReady = func(ch *HostChannel) {
		c.mu.Lock()
		if c.runGen != gen {
			c.mu.Unlock()
			ch.Close("stopped")
			return
		}
		c.activeCh = ch
		c.mu.Unlock()
	}
	cfg.OnStreamInfo = func(w, h int, encoderSummary string) {
		c.mu.Lock()
		if c.runGen != gen {
			c.mu.Unlock()
			return
		}
		c.snap.StreamWidth = w
		c.snap.StreamHeight = h
		c.snap.EncoderSummary = encoderSummary
		c.mu.Unlock()
		c.notify()
	}
	cfg.OnFramesSent = func(frames uint64) {
		c.mu.Lock()
		if c.runGen != gen {
			c.mu.Unlock()
			return
		}
		c.snap.FramesSent = frames
		c.mu.Unlock()
		c.notify()
	}

	if cfg.RelayAddress != "" {
		c.runRelaySession(gen, cfg, secret)
		return
	}
	c.runDirectSession(gen, cfg, secret, advertised)
}

func (c *HostController) runDirectSession(gen uint64, cfg HostConfig, secret []byte, advertised string) {
	var persistentID string
	if cfg.Reusable {
		id, err := c.identityMgr.LoadOrCreate()
		if err != nil {
			hostLogf("Failed to load reusable pairing identity: %v", err)
			c.finishError(gen, err.Error())
			return
		}
		persistentID = id.ID
		secret = id.Key
	}

	listenAddr := fmt.Sprintf("0.0.0.0:%d", cfg.Port)
	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		hostLogf("Failed to listen on %s: %v", listenAddr, err)
		c.finishError(gen, "Could not listen on port "+fmt.Sprint(cfg.Port))
		return
	}
	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		_ = ln.Close()
		return
	}
	c.activeLn = ln
	c.mu.Unlock()
	defer func() { _ = ln.Close() }()

	actualPort := ln.Addr().(*net.TCPAddr).Port
	cfg.Port = actualPort
	udpPort := effectiveUDPPort(cfg.AllowPublic, actualPort, cfg.UDPPort)
	inv := ConnectionInvite{Host: advertised, Port: uint16(actualPort), Key: secret, PersistentID: persistentID}
	invURL, err := inv.URL()
	if err != nil {
		c.finishError(gen, "Could not build invite URL")
		return
	}
	qrMatrix, err := encodeQRMatrix(invURL)
	if err != nil {
		hostLogf("QR encode error: %v", err)
	}
	subtitle := fmt.Sprintf("Port %d · Private addresses only", actualPort)
	if cfg.AllowPublic {
		if cfg.Reusable {
			subtitle = fmt.Sprintf("TCP %d · UDP %d · Reusable · Public", actualPort, udpPort)
		} else {
			subtitle = fmt.Sprintf("TCP %d · UDP %d · Public direct", actualPort, udpPort)
		}
	} else if cfg.Reusable {
		subtitle = fmt.Sprintf("Port %d · Reusable · Private only", actualPort)
	}
	hostLogf("GUI listening on 0.0.0.0:%d (quality=%dx%d fps=%d codec=%s bitrate=%dMbps keepAwake=%v reusable=%v allowPublic=%v udpPort=%d)",
		actualPort, cfg.MaxWidth, cfg.MaxHeight, cfg.FPS, cfg.Codec, cfg.Bitrate/1_000_000, c.Snapshot().KeepAwakeActive, cfg.Reusable, cfg.AllowPublic, udpPort)

	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		return
	}
	c.snap.Phase = PhaseWaiting
	c.snap.Title = "Waiting for viewer"
	c.snap.Subtitle = subtitle
	c.snap.TCPPort = actualPort
	c.snap.UDPPort = int(udpPort)
	c.snap.InviteURL = invURL
	c.snap.QRMatrix = qrMatrix
	c.mu.Unlock()
	c.notify()

	if !cfg.Reusable {
		if !cfg.AllowPublic {
			conn, err := acceptPrivateViewer(ln)
			if err != nil {
				c.mu.Lock()
				stopped := c.runGen != gen
				c.mu.Unlock()
				if stopped {
					return
				}
				c.finishError(gen, "Listener closed: "+err.Error())
				return
			}
			_ = ln.Close()
			c.mu.Lock()
			if c.runGen != gen {
				c.mu.Unlock()
				_ = conn.Close()
				return
			}
			c.activeLn = nil
			c.mu.Unlock()

			c.serveGUI(gen, cfg, conn, secret, "", nil, false, "", nil, "")
			return
		}
		var closeOnce sync.Once
		for {
			conn, err := acceptPublicViewer(ln, c.authGuard)
			if err != nil {
				c.mu.Lock()
				stopped := c.runGen != gen
				c.mu.Unlock()
				if stopped {
					return
				}
				c.finishError(gen, "Listener closed: "+err.Error())
				return
			}
			c.mu.Lock()
			if c.runGen != gen {
				c.mu.Unlock()
				_ = conn.Close()
				return
			}
			c.mu.Unlock()

			fatal := c.serveGUIWithListenerClose(gen, cfg, conn, secret, "", nil, false, invURL, qrMatrix, subtitle, func() {
				closeOnce.Do(func() {
					_ = ln.Close()
					c.mu.Lock()
					if c.runGen == gen {
						c.activeLn = nil
					}
					c.mu.Unlock()
				})
			})
			if fatal {
				return
			}
		}
	}

	var busy atomic.Bool
	connCh := make(chan net.Conn)
	acceptErrCh := make(chan error, 1)
	acceptDone := make(chan struct{})
	defer close(acceptDone)

	go func() {
		for {
			var conn net.Conn
			var err error
			if cfg.AllowPublic {
				conn, err = acceptPublicViewer(ln, c.authGuard)
			} else {
				conn, err = acceptPrivateViewer(ln)
			}
			if err != nil {
				acceptErrCh <- err
				return
			}
			if !busy.CompareAndSwap(false, true) {
				_ = conn.Close()
				continue
			}
			select {
			case connCh <- conn:
			case <-acceptDone:
				_ = conn.Close()
				return
			}
		}
	}()

	for {
		var conn net.Conn
		select {
		case err := <-acceptErrCh:
			c.mu.Lock()
			stopped := c.runGen != gen
			c.mu.Unlock()
			if stopped {
				return
			}
			c.finishError(gen, "Listener closed: "+err.Error())
			return
		case conn = <-connCh:
		}

		c.mu.Lock()
		stopped := c.runGen != gen
		c.mu.Unlock()
		if stopped {
			_ = conn.Close()
			return
		}

		fatal := c.serveGUI(gen, cfg, conn, secret, "", nil, true, invURL, qrMatrix, subtitle)
		busy.Store(false)
		if fatal {
			return
		}
		c.mu.Lock()
		stopped = c.runGen != gen
		c.mu.Unlock()
		if stopped {
			return
		}
		hostLogf("Viewer disconnected; reusable listener waiting for next connection")
	}
}

func (c *HostController) runRelaySession(gen uint64, cfg HostConfig, secret []byte) {
	roomRaw, err := randomBytes(16)
	if err != nil {
		c.finishError(gen, "Could not generate relay room")
		return
	}
	ticketRaw, err := randomBytes(32)
	if err != nil {
		c.finishError(gen, "Could not generate relay ticket")
		return
	}
	room := base64RawURL(roomRaw)
	ticket := base64RawURL(ticketRaw)
	relayHost, relayPortStr, err := net.SplitHostPort(cfg.RelayAddress)
	if err != nil {
		c.finishError(gen, "Invalid relay host:port")
		return
	}
	var relayPort uint16
	_, _ = fmt.Sscanf(relayPortStr, "%d", &relayPort)
	inv := ConnectionInvite{
		Host:   relayHost,
		Port:   relayPort,
		Key:    secret,
		Relay:  true,
		Room:   room,
		Ticket: ticket,
	}
	invURL, err := inv.URL()
	if err != nil {
		c.finishError(gen, "Could not build relay invite")
		return
	}
	qrMatrix, err := encodeQRMatrix(invURL)
	if err != nil {
		hostLogf("Relay QR encode error: %v", err)
	}

	conn, err := net.Dial("tcp", cfg.RelayAddress)
	if err != nil {
		hostLogf("Failed to connect to relay %s: %v", cfg.RelayAddress, err)
		c.finishError(gen, "Could not connect to relay")
		return
	}
	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		_ = conn.Close()
		return
	}
	c.activeDial = conn
	c.mu.Unlock()

	prelude := fmt.Sprintf("8REMOTE1 host %s %s\n", room, ticket)
	var shown bool
	c.serveGUI(gen, cfg, conn, secret, prelude, func() {
		if shown {
			return
		}
		shown = true
		c.mu.Lock()
		if c.runGen != gen {
			c.mu.Unlock()
			return
		}
		c.snap.Phase = PhaseWaiting
		c.snap.Title = "Waiting for viewer"
		c.snap.Subtitle = "Connected to relay"
		c.snap.InviteURL = invURL
		c.snap.QRMatrix = qrMatrix
		c.mu.Unlock()
		c.notify()
	}, false, "", nil, "")
}

func (c *HostController) serveGUI(gen uint64, cfg HostConfig, conn net.Conn, secret []byte, relayPrelude string, onRelayWait func(), reusable bool, waitInviteURL string, waitQR [][]bool, waitSubtitle string) bool {
	return c.serveGUIWithListenerClose(gen, cfg, conn, secret, relayPrelude, onRelayWait, reusable, waitInviteURL, waitQR, waitSubtitle, nil)
}

func (c *HostController) serveGUIWithListenerClose(gen uint64, cfg HostConfig, conn net.Conn, secret []byte, relayPrelude string, onRelayWait func(), reusable bool, waitInviteURL string, waitQR [][]bool, waitSubtitle string, onAuthenticated func()) bool {
	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		_ = conn.Close()
		return true
	}
	c.mu.Unlock()

	var closeReason string
	cfg.OnSessionReady = func() {
		if onAuthenticated != nil {
			onAuthenticated()
		}
		c.mu.Lock()
		if c.runGen != gen {
			c.mu.Unlock()
			return
		}
		c.snap.Phase = PhaseStreaming
		c.snap.Title = "Sharing your screen"
		c.snap.Subtitle = "1 viewer connected"
		c.snap.InviteURL = ""
		c.snap.QRMatrix = nil
		c.mu.Unlock()
		c.notify()
	}
	cfg.OnSessionClosed = func(reason string) {
		closeReason = reason
	}

	authenticated := serveConnectionWithAuth(cfg, conn, secret, relayPrelude, c.input, onRelayWait)
	c.input.ReleaseAll()

	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		return true
	}
	c.activeCh = nil
	c.activeDial = nil
	c.snap.StreamWidth = 0
	c.snap.StreamHeight = 0
	c.snap.EncoderSummary = ""
	c.snap.FramesSent = 0
	keepWaiting := reusable || (cfg.AllowPublic && !authenticated)
	fatal := !keepWaiting || isReusableFatalReason(closeReason)
	if keepWaiting && !fatal {
		if closeReason != "" {
			if reusable {
				hostLogf("Reusable session ended (%s)", closeReason)
			} else {
				hostLogf("Unauthenticated public attempt ended (%s); continuing to wait", closeReason)
			}
		}
		c.snap.Phase = PhaseWaiting
		c.snap.Title = "Waiting for viewer"
		c.snap.Subtitle = waitSubtitle
		c.snap.InviteURL = waitInviteURL
		c.snap.QRMatrix = waitQR
		c.snap.ErrorMessage = ""
		c.mu.Unlock()
		c.notify()
		return false
	}

	c.snap.InviteURL = ""
	c.snap.QRMatrix = nil
	if fatal && reusable {
		c.allowInput.Store(false)
		c.snap.AllowInput = false
	}
	lower := strings.ToLower(closeReason)
	if closeReason == "" || strings.Contains(lower, "peer disconnected") || strings.Contains(lower, "stopped") {
		c.snap.Phase = PhaseIdle
		c.snap.Title = "Ready to share"
		c.snap.Subtitle = "Session ended"
		c.snap.ErrorMessage = ""
	} else {
		c.snap.Phase = PhaseError
		c.snap.Title = "Session ended"
		c.snap.Subtitle = "Click Start Sharing to retry"
		c.snap.ErrorMessage = closeReason
	}
	c.mu.Unlock()
	c.notify()
	return true
}

func (c *HostController) finishError(gen uint64, msg string) {
	c.mu.Lock()
	if c.runGen != gen {
		c.mu.Unlock()
		return
	}
	c.snap.Phase = PhaseError
	c.snap.Title = "Sharing stopped"
	c.snap.Subtitle = "Check details on the right"
	c.snap.InviteURL = ""
	c.snap.QRMatrix = nil
	c.snap.ErrorMessage = msg
	c.mu.Unlock()
	c.notify()
}

func (c *HostController) Stop() {
	c.allowInput.Store(false)
	c.input.ReleaseAll()
	RestoreAnyMatchedDisplay()
	c.mu.Lock()
	c.runGen++
	ln := c.activeLn
	dial := c.activeDial
	ch := c.activeCh
	awake := c.awake
	c.activeLn = nil
	c.activeDial = nil
	c.activeCh = nil
	c.awake = nil
	c.snap.Phase = PhaseIdle
	c.snap.Title = "Ready to share"
	c.snap.Subtitle = "No peer connected"
	c.snap.AllowInput = false
	c.snap.InviteURL = ""
	c.snap.QRMatrix = nil
	c.snap.KeepAwakeActive = false
	c.snap.StreamWidth = 0
	c.snap.StreamHeight = 0
	c.snap.EncoderSummary = ""
	c.snap.FramesSent = 0
	c.snap.ErrorMessage = ""
	c.mu.Unlock()

	if ln != nil {
		_ = ln.Close()
	}
	if dial != nil {
		_ = dial.Close()
	}
	if ch != nil {
		ch.Close("stopped")
	}
	awake.Release()
	c.notify()
}

func (c *HostController) Shutdown() {
	c.Stop()
}

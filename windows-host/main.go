package main

import (
	"encoding/base64"
	"flag"
	"fmt"
	"net"
	"os"
	"os/signal"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type HostConfig struct {
	HostAddress        string
	Port               int
	UDPPort            int
	MaxWidth           int
	MaxHeight          int
	FPS                int
	Bitrate            int
	Profile            string
	Codec              string
	AllowInput         bool
	AllowPublic        bool
	PublicHost         string
	KeepAwake          bool
	Reusable           bool
	ForceSW            bool
	ForceGDI           bool
	ForceH264          bool
	ForceCPUNV12       bool
	NoNVENC            bool
	NoVSyncLock        bool
	AdaptiveBitrate    bool
	DisableUDP          bool
	DisableFEC          bool
	DisableAudio        bool
	LowPing             bool
	CreditWindow        int
	BitrateOverrideMbps int
	DisplayIndex        int
	MatchDisplay        bool
	Quality             string
	IsRelay             bool
	CLI                bool
	RelayAddress       string
	NoQR               bool
	NoPause            bool
	AuthGuard          *AuthRateLimiter
	SessionSecret      []byte
	TestSecretB64URL   string
	TestAnnexBPath     string
	TestWidth          int
	TestHeight         int
	TestReadyMarker    bool
	HookStreamControls func(onFeedbackReq func(), onDecodedACK func(uint64))
	HookV18Controls    func(h StreamV18Hooks)
	AllowInputCheck        func() bool
	InputTelemetrySnapshot func() (allowIn bool, keysRx uint32, inErr uint32)
	SetInputDisplayBounds  func(left, top, w, h int)
	OnStreamInfo           func(w, h int, encoderSummary string)
	OnFramesSent       func(frames uint64)
	OnChannelReady     func(ch *HostChannel)
	OnSessionReady     func()
	OnSessionClosed    func(reason string)
	OnUDPInput         func(InputMessage)
	OnUDPGamepad       func(GamepadState)
}

type StreamV18Hooks struct {
	OnHEVCReq        func()
	OnLocalCursorReq func()
	OnUDPMediaReq    func()
	OnUDPMediaV2Req  func(uint16)
	OnUDPInputReq    func()
	OnUDPKeyframeReq func()
	OnUDPDisable     func()
	OnAudioReq       func()
	OnAudioMute      func(bool)
	OnTelemetryReq   func()
	OnDisplayProfile func(ViewerDisplayProfile)
}

func base64RawURL(data []byte) string {
	return base64.RawURLEncoding.EncodeToString(data)
}

func presetDimensionsAndBitrate(quality string, fps int) (int, int, int, error) {
	var w, h, baseMbps int
	switch strings.ToLower(quality) {
	case "720p":
		w, h, baseMbps = 1280, 720, 4
	case "1080p", "balanced":
		w, h, baseMbps = 1920, 1080, 8
	case "1440p", "sharper":
		w, h, baseMbps = 2560, 1440, 12
	case "ipad":
		w, h, baseMbps = 2360, 1640, 16
	case "native", "4k":
		w, h, baseMbps = 3840, 2160, 24
	default:
		return 0, 0, 0, fmt.Errorf("unknown quality %q (use 720p, 1080p, 1440p, ipad, native)", quality)
	}
	if fps <= 60 {
		return w, h, baseMbps * 3 / 2 * 1_000_000, nil
	}
	return w, h, baseMbps * 2 * 1_000_000, nil
}

func effectiveTargetBitrate(quality string, fps int, overrideMbps int, lowPing bool) (int, int, int, error) {
	w, h, base, err := presetDimensionsAndBitrate(quality, fps)
	if err != nil {
		return 0, 0, 0, err
	}
	if overrideMbps >= 2 && overrideMbps <= 48 {
		return w, h, overrideMbps * 1_000_000, nil
	}
	if lowPing {
		br := base / 2
		if br < 3_000_000 {
			br = 3_000_000
		}
		return w, h, br, nil
	}
	return w, h, base, nil
}

func detectLocalIPv4Candidates() (lan []string, tailscale []string) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, nil
	}
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := ifc.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			ipNet, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			ip4 := ipNet.IP.To4()
			if ip4 == nil || ip4.IsLinkLocalUnicast() {
				continue
			}
			if ip4[0] == 100 && ip4[1] >= 64 && ip4[1] <= 127 {
				tailscale = append(tailscale, ip4.String())
			} else if ip4[0] == 10 || (ip4[0] == 172 && ip4[1] >= 16 && ip4[1] <= 31) || (ip4[0] == 192 && ip4[1] == 168) {
				lan = append(lan, ip4.String())
			}
		}
	}
	return lan, tailscale
}

func main() {
	hostFlag := flag.String("host", "", "Advertised IPv4/IPv6 host address for direct invites (auto-detected if empty)")
	portFlag := flag.Int("port", 48732, "TCP listen port (1..65535)")
	udpPortFlag := flag.Int("udp-port", 0, "Optional fixed UDP media port (1..65535; defaults to TCP+1 when --allow-public is set)")
	qualityFlag := flag.String("quality", "1080p", "Stream preset: 720p, 1080p, 1440p, ipad, native")
	fpsFlag := flag.Int("fps", 60, "Target frame rate: 30, 60, or 120")
	bitrateFlag := flag.Int("bitrate", 0, "Optional bitrate override in Mbps (2..48)")
	profileFlag := flag.String("profile", "high", "H.264 profile: high, main, or base")
	allowInputFlag := flag.Bool("allow-input", false, "Allow remote mouse/keyboard input from authenticated viewer")
	allowPublicFlag := flag.Bool("allow-public", false, "Allow direct connections from public IP addresses (rate-limited, opt-in)")
	keepAwakeFlag := flag.Bool("keep-awake", false, "Keep this PC and its display awake while sharing")
	reusableFlag := flag.Bool("reusable", false, "Use a reusable pairing identity stored in Windows Credential Manager so viewers can save this host")
	resetPairingFlag := flag.Bool("reset-pairing", false, "Rotate the saved reusable pairing identity and exit")
	swEncoderFlag := flag.Bool("sw-encoder", false, "Force software H.264 encoder instead of hardware MFT")
	gdiFlag := flag.Bool("gdi", false, "Force GDI BitBlt capture instead of DXGI Desktop Duplication")
	h264Flag := flag.Bool("h264", false, "Disable HEVC negotiation and force H.264 video")
	codecFlag := flag.String("codec", "auto", "Video codec preference: auto, hevc (h265), or h264")
	cpuNV12Flag := flag.Bool("cpu-nv12", false, "Disable D3D11 zero-copy GPU NV12 path and use CPU conversion")
	noNVENCFlag := flag.Bool("no-nvenc", false, "Disable direct NVIDIA NVENC SDK encoder and use Media Foundation MFT")
	noVSyncLockFlag := flag.Bool("no-vsync-lock", false, "Disable sender-side VSync phase lock PLL")
	adaptiveBitrateFlag := flag.Bool("adaptive-bitrate", false, "Enable experimental dynamic NVENC bitrate stepping on ACK RTT pressure (off by default)")
	noUDPFlag := flag.Bool("no-udp", false, "Disable hybrid UDP + XOR FEC P-frames and keep all video on TCP")
	noFECFlag := flag.Bool("no-fec", false, "Disable single-shard XOR FEC parity on UDP P-frames")
	lowPingFlag := flag.Bool("low-ping", false, "Enable Lowest Ping mode (50% auto bitrate, 2-frame window, UDP micro-pacing, FEC off)")
	creditWindowFlag := flag.Int("credit-window", 0, "Optional credit window override (1..8; 0 uses preset default)")
	displayFlag := flag.Int("display", 0, "Capture display index (0 = primary, 1+ = secondary or virtual display)")
	matchDisplayFlag := flag.Bool("match-display", false, "Temporarily match selected display refresh rate/mode to viewer (auto-restores)")
	noAudioFlag := flag.Bool("no-audio", false, "Disable WASAPI loopback PCM audio forwarding")
	cliFlag := flag.Bool("cli", false, "Run in console mode instead of the desktop window on Windows")
	relayFlag := flag.String("relay", "", "Optional 8Remote relay host:port instead of direct TCP listener")
	noQRFlag := flag.Bool("no-qr", false, "Do not print terminal QR code")
	noPauseFlag := flag.Bool("no-pause", false, "Exit immediately on disconnect or error without waiting for Enter")
	testSecretFlag := flag.String("test-secret", "", "")
	testAnnexBFlag := flag.String("test-annexb", "", "")
	testSizeFlag := flag.String("test-size", "320x180", "")
	flag.Parse()

	explicitFlags := make(map[string]bool)
	flag.Visit(func(f *flag.Flag) {
		explicitFlags[f.Name] = true
	})

	isCLI := *cliFlag || *testAnnexBFlag != "" || *testSecretFlag != "" || *resetPairingFlag
	if isCLI {
		preparePlatformConsole()
	}

	if *resetPairingFlag {
		if _, err := defaultHostIdentityManager().Reset(); err != nil {
			fmt.Fprintln(os.Stderr, "Error resetting pairing:", err)
			os.Exit(1)
		}
		fmt.Println("Reusable pairing identity rotated; previous saved viewers are revoked.")
		return
	}

	initHostLog(*testAnnexBFlag == "")
	defer closeHostLog()

	if *portFlag < 1 || *portFlag > 65535 {
		fmt.Fprintln(os.Stderr, "Error: --port must be 1..65535")
		os.Exit(2)
	}
	if *udpPortFlag < 0 || *udpPortFlag > 65535 {
		fmt.Fprintln(os.Stderr, "Error: --udp-port must be 0..65535")
		os.Exit(2)
	}
	if *fpsFlag != 30 && *fpsFlag != 60 && *fpsFlag != 120 {
		fmt.Fprintln(os.Stderr, "Error: --fps must be 30, 60, or 120")
		os.Exit(2)
	}
	if *creditWindowFlag < 0 || *creditWindowFlag > 8 {
		fmt.Fprintln(os.Stderr, "Error: --credit-window must be 0..8")
		os.Exit(2)
	}
	if *displayFlag < 0 || *displayFlag > 15 {
		fmt.Fprintln(os.Stderr, "Error: --display must be 0..15")
		os.Exit(2)
	}
	if *bitrateFlag != 0 && (*bitrateFlag < 2 || *bitrateFlag > 48) {
		fmt.Fprintln(os.Stderr, "Error: --bitrate must be 2..48 Mbps")
		os.Exit(2)
	}
	maxW, maxH, bitrate, err := effectiveTargetBitrate(*qualityFlag, *fpsFlag, *bitrateFlag, *lowPingFlag)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Error:", err)
		os.Exit(2)
	}
	prof := strings.ToLower(strings.TrimSpace(*profileFlag))
	switch prof {
	case "high", "main", "base", "baseline":
		if prof == "baseline" {
			prof = "base"
		}
	default:
		fmt.Fprintf(os.Stderr, "Error: unsupported --profile %q (use high, main, or base)\n", *profileFlag)
		os.Exit(2)
	}

	rawCodec := strings.ToLower(strings.TrimSpace(*codecFlag))
	switch rawCodec {
	case "auto", "hevc", "h265", "h.265", "265", "h264", "h.264", "264":
	default:
		fmt.Fprintf(os.Stderr, "Error: unsupported --codec %q (use auto, hevc/h265, or h264)\n", *codecFlag)
		os.Exit(2)
	}
	codec := normalizeCodecKey(rawCodec)
	if *h264Flag {
		codec = "h264"
	}

	var testW, testH int
	_, _ = fmt.Sscanf(*testSizeFlag, "%dx%d", &testW, &testH)

	var secret []byte
	if *testSecretFlag != "" {
		secret, err = base64.RawURLEncoding.DecodeString(*testSecretFlag)
		if err != nil || len(secret) != 32 {
			fmt.Fprintln(os.Stderr, "Error: invalid --test-secret")
			os.Exit(2)
		}
	} else {
		secret, err = randomBytes(32)
		if err != nil {
			fmt.Fprintln(os.Stderr, "Error generating session key:", err)
			os.Exit(1)
		}
	}

	publicHost := ""
	if *allowPublicFlag && strings.TrimSpace(*hostFlag) != "" {
		norm, ok := normalizePublicHost(*hostFlag)
		if !ok {
			fmt.Fprintln(os.Stderr, "Error: invalid public --host value")
			os.Exit(2)
		}
		publicHost = norm
	}

	cfg := HostConfig{
		HostAddress:    strings.TrimSpace(*hostFlag),
		Port:           *portFlag,
		UDPPort:        *udpPortFlag,
		MaxWidth:       maxW,
		MaxHeight:      maxH,
		FPS:            *fpsFlag,
		Bitrate:        bitrate,
		Profile:        prof,
		Codec:          codec,
		AllowInput:     *allowInputFlag,
		AllowPublic:    *allowPublicFlag && strings.TrimSpace(*relayFlag) == "",
		PublicHost:     publicHost,
		KeepAwake:      *keepAwakeFlag,
		Reusable:       *reusableFlag && strings.TrimSpace(*relayFlag) == "",
		ForceSW:        *swEncoderFlag,
		ForceGDI:       *gdiFlag,
		ForceH264:      codec == "h264",
		ForceCPUNV12:    *cpuNV12Flag,
		NoNVENC:         *noNVENCFlag,
		NoVSyncLock:     *noVSyncLockFlag,
		AdaptiveBitrate:     *adaptiveBitrateFlag,
		DisableUDP:          *noUDPFlag,
		DisableFEC:          *noFECFlag,
		DisableAudio:        *noAudioFlag,
		LowPing:             *lowPingFlag,
		CreditWindow:        *creditWindowFlag,
		BitrateOverrideMbps: *bitrateFlag,
		DisplayIndex:        *displayFlag,
		MatchDisplay:        *matchDisplayFlag,
		Quality:             normalizeQualityKey(*qualityFlag),
		IsRelay:             strings.TrimSpace(*relayFlag) != "",
		CLI:            isCLI,
		RelayAddress:   strings.TrimSpace(*relayFlag),
		NoQR:           *noQRFlag,
		NoPause:        *noPauseFlag,
		TestAnnexBPath: *testAnnexBFlag,
		TestWidth:      testW,
		TestHeight:     testH,
	}

	if !isCLI {
		prefs := LoadHostPreferences()
		if !explicitFlags["reusable"] && cfg.RelayAddress == "" {
			cfg.Reusable = prefs.Reusable
		}
		if !explicitFlags["allow-public"] && cfg.RelayAddress == "" {
			cfg.AllowPublic = prefs.AllowPublic
		}
		if prefs.PublicHost != "" && !explicitFlags["host"] {
			cfg.PublicHost = prefs.PublicHost
		}
		if !explicitFlags["udp-port"] && prefs.UDPPort > 0 {
			cfg.UDPPort = prefs.UDPPort
		}
		if !explicitFlags["keep-awake"] {
			cfg.KeepAwake = prefs.KeepAwake
		}
		if !explicitFlags["low-ping"] {
			cfg.LowPing = prefs.LowPing
		}
		if !explicitFlags["display"] && prefs.DisplayIndex >= 0 && prefs.DisplayIndex < 16 {
			cfg.DisplayIndex = prefs.DisplayIndex
		}
		if !explicitFlags["match-display"] {
			cfg.MatchDisplay = prefs.MatchDisplay
		}
		if !explicitFlags["bitrate"] && prefs.BitrateMbps >= 2 && prefs.BitrateMbps <= 48 {
			cfg.BitrateOverrideMbps = prefs.BitrateMbps
		}
		if !explicitFlags["quality"] && prefs.Quality != "" {
			if qw, qh, _, qerr := presetDimensionsAndBitrate(prefs.Quality, cfg.FPS); qerr == nil {
				cfg.MaxWidth, cfg.MaxHeight = qw, qh
				cfg.Quality = normalizeQualityKey(prefs.Quality)
			}
		}
		if !explicitFlags["fps"] && (prefs.FPS == 30 || prefs.FPS == 60 || prefs.FPS == 120) {
			cfg.FPS = prefs.FPS
		}
		if qw, qh, qbr, qerr := effectiveTargetBitrate(inferQualityKey(cfg.MaxWidth, cfg.MaxHeight), cfg.FPS, cfg.BitrateOverrideMbps, cfg.LowPing); qerr == nil {
			cfg.MaxWidth, cfg.MaxHeight, cfg.Bitrate = qw, qh, qbr
		}
		if !explicitFlags["codec"] && !explicitFlags["h264"] && prefs.Codec != "" {
			cfg.Codec = normalizeCodecKey(prefs.Codec)
			cfg.ForceH264 = (cfg.Codec == "h264")
		}
	}

	defer func() {
		if r := recover(); r != nil {
			hostLogf("FATAL PANIC: %v\n%s", r, string(debug.Stack()))
			os.Exit(1)
		}
	}()

	if !isCLI && runPlatformUI(cfg) {
		return
	}
	if !isCLI {
		preparePlatformConsole()
	}

	input := NewWindowsInput()
	defer input.ReleaseAll()

	awake, awakeErr := newPlatformKeepAwake(cfg.KeepAwake)
	defer awake.Release()
	if awakeErr != nil {
		hostLogf("Warning: could not enable keep-awake: %v", awakeErr)
	} else if awake.Active() {
		hostLogf("Keep awake enabled (preventing idle display and system sleep)")
	}

	defer func() {
		if r := recover(); r != nil {
			hostLogf("FATAL PANIC: %v\n%s", r, string(debug.Stack()))
			input.ReleaseAll()
			awake.Release()
			pauseBeforeExitOnWindows(cfg)
			os.Exit(1)
		}
	}()

	hostLogf("Config: quality=%s max=%dx%d fps=%d codec=%s bitrate=%dMbps profile=%s allowInput=%v keepAwake=%v reusable=%v forceSW=%v forceGDI=%v port=%d",
		*qualityFlag, cfg.MaxWidth, cfg.MaxHeight, cfg.FPS, cfg.Codec, cfg.Bitrate/1_000_000, cfg.Profile, cfg.AllowInput, awake.Active(), cfg.Reusable, cfg.ForceSW, cfg.ForceGDI, cfg.Port)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)

	if cfg.RelayAddress != "" {
		runRelayHost(cfg, secret, input, awake, sigCh)
		return
	}
	runDirectHost(cfg, secret, input, awake, sigCh)
}

func printInvite(inviteURL string, allowInput bool, keepAwake bool, reusable bool, allowPublic bool, tcpPort int, udpPort uint16, noQR bool) {
	access := "Private only"
	if allowPublic {
		access = fmt.Sprintf("PUBLIC DIRECT (TCP %d / UDP %d, rate-limited)", tcpPort, udpPort)
	}
	fmt.Println("================================================================")
	fmt.Printf("  8Remote Host (Windows) | Remote input: %s | Keep awake: %s | Pairing: %s | Access: %s\n",
		map[bool]string{true: "ENABLED", false: "OFF (view-only)"}[allowInput],
		map[bool]string{true: "ON", false: "OFF"}[keepAwake],
		map[bool]string{true: "REUSABLE (saveable in Viewer)", false: "One-time"}[reusable],
		access)
	fmt.Println("================================================================")
	if !noQR {
		if qr, err := RenderTerminalQR(inviteURL); err == nil {
			fmt.Println("Scan with 8Remote on iPad/iPhone -> Add Host -> Scan QR:")
			fmt.Print(qr)
		}
	}
	fmt.Println("Invite URL:")
	fmt.Println(inviteURL)
	fmt.Println("Waiting for authenticated viewer... (Press Ctrl+C to stop)")
}

func runDirectHost(cfg HostConfig, secret []byte, input *WindowsInput, awake *KeepAwake, sigCh <-chan os.Signal) {
	var persistentID string
	if cfg.Reusable {
		id, err := defaultHostIdentityManager().LoadOrCreate()
		if err != nil {
			hostLogf("Failed to load reusable pairing identity: %v", err)
			awake.Release()
			pauseBeforeExitOnWindows(cfg)
			os.Exit(1)
		}
		persistentID = id.ID
		secret = id.Key
	}

	listenAddr := fmt.Sprintf("0.0.0.0:%d", cfg.Port)
	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		hostLogf("Failed to listen on %s: %v", listenAddr, err)
		awake.Release()
		pauseBeforeExitOnWindows(cfg)
		os.Exit(1)
	}
	defer ln.Close()

	actualPort := ln.Addr().(*net.TCPAddr).Port
	cfg.Port = actualPort
	udpPort := effectiveUDPPort(cfg.AllowPublic, actualPort, cfg.UDPPort)
	advertised := cfg.HostAddress
	lanIPs, tsIPs := detectLocalIPv4Candidates()
	if cfg.AllowPublic {
		if advertised == "" {
			advertised = cfg.PublicHost
		}
		if norm, ok := normalizePublicHost(advertised); ok {
			advertised = norm
			cfg.PublicHost = norm
		} else {
			hostLogf("Error: --allow-public requires a valid static public IP or hostname via --host")
			awake.Release()
			pauseBeforeExitOnWindows(cfg)
			os.Exit(2)
		}
		cfg.AuthGuard = NewAuthRateLimiter()
		hostLogf("Listening on 0.0.0.0:%d (public direct enabled, udpPort=%d, rate-limited)", actualPort, udpPort)
	} else {
		if advertised == "" {
			switch {
			case len(tsIPs) > 0:
				advertised = tsIPs[0]
			case len(lanIPs) > 0:
				advertised = lanIPs[0]
			default:
				advertised = "127.0.0.1"
			}
		}
		if len(lanIPs) > 0 || len(tsIPs) > 0 {
			hostLogf("Detected addresses | LAN: %v | Tailscale: %v | listening on 0.0.0.0:%d", lanIPs, tsIPs, actualPort)
		} else {
			hostLogf("Listening on 0.0.0.0:%d (advertised=%s)", actualPort, advertised)
		}
	}
	inv := ConnectionInvite{Host: advertised, Port: uint16(actualPort), Key: secret, PersistentID: persistentID}
	invURL, err := inv.URL()
	if err != nil {
		hostLogf("Invite build error: %v", err)
		awake.Release()
		pauseBeforeExitOnWindows(cfg)
		os.Exit(1)
	}
	printInvite(invURL, cfg.AllowInput, awake.Active(), cfg.Reusable, cfg.AllowPublic, actualPort, udpPort, cfg.NoQR)

	go func() {
		<-sigCh
		hostLogf("Stopping host on interrupt and releasing any held inputs...")
		RestoreAnyMatchedDisplay()
		input.ReleaseAll()
		awake.Release()
		_ = ln.Close()
		os.Exit(0)
	}()

	if !cfg.Reusable {
		if !cfg.AllowPublic {
			conn, err := acceptPrivateViewer(ln)
			if err != nil {
				hostLogf("Accept failed: %v", err)
				awake.Release()
				pauseBeforeExitOnWindows(cfg)
				return
			}
			_ = ln.Close() // Accept one viewer for this single-use invite.
			serveConnection(cfg, conn, secret, "", input, nil)
			awake.Release()
			pauseBeforeExitOnWindows(cfg)
			return
		}
		var closeOnce sync.Once
		for {
			conn, err := acceptPublicViewer(ln, cfg.AuthGuard)
			if err != nil {
				hostLogf("Accept failed: %v", err)
				break
			}
			cfgCopy := cfg
			origReady := cfg.OnSessionReady
			cfgCopy.OnSessionReady = func() {
				closeOnce.Do(func() { _ = ln.Close() })
				if origReady != nil {
					origReady()
				}
			}
			if serveConnectionWithAuth(cfgCopy, conn, secret, "", input, nil) {
				break
			}
			input.ReleaseAll()
		}
		awake.Release()
		pauseBeforeExitOnWindows(cfg)
		return
	}

	for {
		var conn net.Conn
		if cfg.AllowPublic {
			conn, err = acceptPublicViewer(ln, cfg.AuthGuard)
		} else {
			conn, err = acceptPrivateViewer(ln)
		}
		if err != nil {
			hostLogf("Accept failed: %v", err)
			break
		}
		var closeReason string
		cfgCopy := cfg
		origClosed := cfg.OnSessionClosed
		cfgCopy.OnSessionClosed = func(reason string) {
			closeReason = reason
			if origClosed != nil {
				origClosed(reason)
			}
		}
		serveConnection(cfgCopy, conn, secret, "", input, nil)
		input.ReleaseAll()
		if isReusableFatalReason(closeReason) {
			hostLogf("Stopping reusable host after fatal error: %s", closeReason)
			break
		}
		hostLogf("Viewer disconnected; reusable listener waiting for next connection")
	}
	awake.Release()
	pauseBeforeExitOnWindows(cfg)
}

func runRelayHost(cfg HostConfig, secret []byte, input *WindowsInput, awake *KeepAwake, sigCh <-chan os.Signal) {
	roomRaw, err := randomBytes(16)
	if err != nil {
		awake.Release()
		os.Exit(1)
	}
	ticketRaw, err := randomBytes(32)
	if err != nil {
		awake.Release()
		os.Exit(1)
	}
	room := base64.RawURLEncoding.EncodeToString(roomRaw)
	ticket := base64.RawURLEncoding.EncodeToString(ticketRaw)
	relayHost, relayPortStr, err := net.SplitHostPort(cfg.RelayAddress)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Invalid --relay host:port:", err)
		awake.Release()
		os.Exit(2)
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
		hostLogf("Relay invite error: %v", err)
		awake.Release()
		pauseBeforeExitOnWindows(cfg)
		os.Exit(1)
	}

	conn, err := net.Dial("tcp", cfg.RelayAddress)
	if err != nil {
		hostLogf("Failed to connect to relay %s: %v", cfg.RelayAddress, err)
		awake.Release()
		pauseBeforeExitOnWindows(cfg)
		os.Exit(1)
	}
	go func() {
		<-sigCh
		hostLogf("Stopping relay host on interrupt and releasing inputs...")
		RestoreAnyMatchedDisplay()
		input.ReleaseAll()
		awake.Release()
		_ = conn.Close()
		os.Exit(0)
	}()

	hostLogf("Connecting to relay %s...", cfg.RelayAddress)
	prelude := fmt.Sprintf("8REMOTE1 host %s %s\n", room, ticket)
	var printed bool
	serveConnection(cfg, conn, secret, prelude, input, func() {
		if !printed {
			printed = true
			printInvite(invURL, cfg.AllowInput, awake.Active(), false, false, int(relayPort), 0, cfg.NoQR)
		}
	})
	awake.Release()
	pauseBeforeExitOnWindows(cfg)
}

func serveConnection(cfg HostConfig, conn net.Conn, secret []byte, relayPrelude string, input *WindowsInput, onRelayWait func()) {
	_ = serveConnectionWithAuth(cfg, conn, secret, relayPrelude, input, onRelayWait)
}

func serveConnectionWithAuth(cfg HostConfig, conn net.Conn, secret []byte, relayPrelude string, input *WindowsInput, onRelayWait func()) bool {
	var authenticated atomic.Bool
	stopStream := make(chan struct{})
	var stopOnce sync.Once
	var mu sync.Mutex
	var loggedFirstKeyInput atomic.Bool
	var loggedFirstRelMouse atomic.Bool
	var scrollLogCount atomic.Int32
	var loggedInputDisabled atomic.Bool
	var onFeedbackReq func()
	var onDecodedACK func(uint64)
	var fbRequested bool
	var v18 StreamV18Hooks
	var hevcReq, cursorReq, udpReq, udpV2Req, udpInputReq, audioReq, telemetryReq bool
	var udpV2Caps uint16
	var displayProfile ViewerDisplayProfile
	var hasDisplayProfile bool

	cfgCopy := cfg
	cfgCopy.IsRelay = relayPrelude != ""
	cfgCopy.SessionSecret = append([]byte(nil), secret...)
	if input != nil {
		cfgCopy.SetInputDisplayBounds = input.SetDisplayBounds
		defer input.ResetDisplayBounds()
	}
	cfgCopy.HookStreamControls = func(req func(), ack func(uint64)) {
		mu.Lock()
		onFeedbackReq = req
		onDecodedACK = ack
		pendingReq := fbRequested
		mu.Unlock()
		if pendingReq && req != nil {
			req()
		}
	}
	cfgCopy.HookV18Controls = func(h StreamV18Hooks) {
		mu.Lock()
		v18 = h
		pHEVC, pCur, pUDP, pUDPV2, pUDPV2Caps, pUDPIn, pAud, pTele := hevcReq, cursorReq, udpReq, udpV2Req, udpV2Caps, udpInputReq, audioReq, telemetryReq
		pProf, pHasProf := displayProfile, hasDisplayProfile
		mu.Unlock()
		if pHasProf && h.OnDisplayProfile != nil {
			h.OnDisplayProfile(pProf)
		}
		if pHEVC && h.OnHEVCReq != nil {
			h.OnHEVCReq()
		}
		if pCur && h.OnLocalCursorReq != nil {
			h.OnLocalCursorReq()
		}
		if pUDPV2 && h.OnUDPMediaV2Req != nil {
			h.OnUDPMediaV2Req(pUDPV2Caps)
		}
		if pUDP && h.OnUDPMediaReq != nil {
			h.OnUDPMediaReq()
		}
		if pUDPIn && h.OnUDPInputReq != nil {
			h.OnUDPInputReq()
		}
		if pAud && h.OnAudioReq != nil {
			h.OnAudioReq()
		}
		if pTele && h.OnTelemetryReq != nil {
			h.OnTelemetryReq()
		}
	}

	allowCheck := func() bool {
		if cfg.AllowInputCheck != nil {
			return cfg.AllowInputCheck()
		}
		return cfg.AllowInput
	}
	var keysRxCount atomic.Uint64
	var inTeleMu sync.Mutex
	var prevKeysRx uint64
	var prevInErr uint64
	if input != nil {
		prevInErr = input.SendInputErrors()
	}
	cfgCopy.InputTelemetrySnapshot = func() (bool, uint32, uint32) {
		inTeleMu.Lock()
		defer inTeleMu.Unlock()
		curKeys := keysRxCount.Load()
		dKeys := curKeys - prevKeysRx
		prevKeysRx = curKeys
		var curErr uint64
		if input != nil {
			curErr = input.SendInputErrors()
		}
		dErr := curErr - prevInErr
		prevInErr = curErr
		return allowCheck(), uint32(dKeys), uint32(dErr)
	}
	dispatcher := NewInputDispatcher(input.Apply, input.ReleaseAll, allowCheck)
	defer dispatcher.Close()

	gamepad := OpenViGEmGamepad()
	defer gamepad.Close()

	cfgCopy.OnUDPInput = func(msg InputMessage) {
		if msg.Kind == "keyDown" || msg.Kind == "keyUp" || msg.Kind == "text" {
			keysRxCount.Add(1)
		}
		if !allowCheck() {
			return
		}
		_ = dispatcher.Enqueue(msg)
	}
	cfgCopy.OnUDPGamepad = func(st GamepadState) {
		if !allowCheck() {
			return
		}
		_ = gamepad.Apply(st)
	}

	var ch *HostChannel
	ch = NewHostChannel(conn, secret, SessionCallbacks{
		OnRelayWait: onRelayWait,
		OnReady: func() {
			authenticated.Store(true)
			if cfg.AuthGuard != nil {
				cfg.AuthGuard.RecordSuccess(conn.RemoteAddr())
			}
			hostLogf("Viewer authenticated")
			if cfg.OnSessionReady != nil {
				cfg.OnSessionReady()
			}
			go runLiveStreamLoop(cfgCopy, ch, stopStream)
		},
		OnFeedbackReq: func() {
			mu.Lock()
			fbRequested = true
			fn := onFeedbackReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnRelativeMouseReq: func() {
			go func() {
				_ = ch.SendMessage(MsgTypeStatus, EncodeRelativeMouseAccepted())
			}()
		},
		OnVideoCodecHEVCReq: func() {
			mu.Lock()
			hevcReq = true
			fn := v18.OnHEVCReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnLocalCursorReq: func() {
			mu.Lock()
			cursorReq = true
			fn := v18.OnLocalCursorReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnUDPMediaReq: func() {
			mu.Lock()
			udpReq = true
			fn := v18.OnUDPMediaReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnUDPMediaV2Req: func(caps uint16) {
			mu.Lock()
			udpV2Req = true
			udpV2Caps = caps
			fn := v18.OnUDPMediaV2Req
			mu.Unlock()
			if fn != nil {
				fn(caps)
			}
		},
		OnUDPInputReq: func() {
			mu.Lock()
			udpInputReq = true
			fn := v18.OnUDPInputReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnUDPKeyframeReq: func() {
			mu.Lock()
			fn := v18.OnUDPKeyframeReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnUDPDisable: func() {
			mu.Lock()
			fn := v18.OnUDPDisable
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnAudioReq: func() {
			mu.Lock()
			audioReq = true
			fn := v18.OnAudioReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnAudioMute: func(muted bool) {
			mu.Lock()
			fn := v18.OnAudioMute
			mu.Unlock()
			if fn != nil {
				fn(muted)
			}
		},
		OnGamepadReq: func() {
			ready := gamepad.Ready()
			go func() {
				_ = ch.SendMessage(MsgTypeStatus, EncodeGamepadAccepted(ready))
			}()
			hostLogf("8RGP gamepad negotiated (ViGEmBus ready=%v)", ready)
		},
		OnGamepadState: func(st GamepadState) {
			if !allowCheck() {
				return
			}
			_ = gamepad.Apply(st)
		},
		OnGamepadReleaseAll: func() {
			gamepad.ReleaseAll()
		},
		OnTelemetryReq: func() {
			mu.Lock()
			telemetryReq = true
			fn := v18.OnTelemetryReq
			mu.Unlock()
			if fn != nil {
				fn()
			}
		},
		OnDisplayProfile: func(prof ViewerDisplayProfile) {
			mu.Lock()
			displayProfile = prof
			hasDisplayProfile = true
			fn := v18.OnDisplayProfile
			mu.Unlock()
			if fn != nil {
				fn(prof)
			}
		},
		OnDecodedACK: func(ts uint64) {
			mu.Lock()
			fn := onDecodedACK
			mu.Unlock()
			if fn != nil {
				fn(ts)
			}
		},
		OnInput: func(msg InputMessage) {
			if msg.Kind == "keyDown" || msg.Kind == "keyUp" || msg.Kind == "text" {
				keysRxCount.Add(1)
			}
			if !allowCheck() {
				if (msg.Kind == "keyDown" || msg.Kind == "text") && !loggedInputDisabled.Swap(true) {
					hostLogf("Keyboard input ignored because Allow remote input is OFF")
				}
				return
			}
			if (msg.Kind == "keyDown" || msg.Kind == "text") && !loggedFirstKeyInput.Swap(true) {
				hostLogf("First keyboard input accepted (kind=%s)", msg.Kind)
			}
			if msg.Kind == "relativeMove" && msg.Dx != nil && msg.Dy != nil && !loggedFirstRelMouse.Swap(true) {
				hostLogf("First relative mouse input accepted (dx=%.1f dy=%.1f)", *msg.Dx, *msg.Dy)
			}
			if msg.Kind == "scroll" && msg.Dx != nil && msg.Dy != nil {
				if n := scrollLogCount.Add(1); n <= 5 {
					hostLogf("Scroll input #%d accepted (dx=%.1f dy=%.1f rel=%v)", n, *msg.Dx, *msg.Dy, msg.X == nil)
				}
			}
			if !dispatcher.Enqueue(msg) {
				ch.Close("input queue overflow")
			}
		},
		OnDisconnect: func(reason string) {
			dispatcher.ReleaseAll()
			gamepad.ReleaseAll()
			stopOnce.Do(func() { close(stopStream) })
			hostLogf("Session closed: %s", reason)
			if cfg.OnSessionClosed != nil {
				cfg.OnSessionClosed(reason)
			}
		},
	})
	if cfg.AllowPublic {
		ch.SetHandshakeTimeout(4 * time.Second)
	}
	if cfg.OnChannelReady != nil {
		cfg.OnChannelReady(ch)
	}
	ch.Run(relayPrelude)
	authed := authenticated.Load()
	if !authed && cfg.AuthGuard != nil {
		if cfg.AuthGuard.RecordFailure(conn.RemoteAddr(), time.Now()) {
			hostLogf("Temporarily blocked a source for 15m after repeated authentication failures")
		}
	}
	return authed
}

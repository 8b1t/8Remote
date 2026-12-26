//go:build windows

package main

import (
	"bufio"
	"errors"
	"fmt"
	"math"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

var (
	modKernel32                 = syscall.NewLazyDLL("kernel32.dll")
	modWinmm                    = syscall.NewLazyDLL("winmm.dll")
	procGetStdHandle            = modKernel32.NewProc("GetStdHandle")
	procGetConsoleMode          = modKernel32.NewProc("GetConsoleMode")
	procSetConsoleMode          = modKernel32.NewProc("SetConsoleMode")
	procSetConsoleOutputCP      = modKernel32.NewProc("SetConsoleOutputCP")
	procSetThreadExecutionState = modKernel32.NewProc("SetThreadExecutionState")
	procAttachConsole           = modKernel32.NewProc("AttachConsole")
	procGetCurrentProcess       = modKernel32.NewProc("GetCurrentProcess")
	procGetCurrentThread        = modKernel32.NewProc("GetCurrentThread")
	procSetPriorityClass        = modKernel32.NewProc("SetPriorityClass")
	procSetThreadPriority       = modKernel32.NewProc("SetThreadPriority")
	procSetProcessInformation   = modKernel32.NewProc("SetProcessInformation")
	procTimeBeginPeriod         = modWinmm.NewProc("timeBeginPeriod")
	procTimeEndPeriod           = modWinmm.NewProc("timeEndPeriod")
	consoleANSI                 bool
)

const (
	normalPriorityClass                         = 0x00000020
	aboveNormalPriorityClass                    = 0x00008000
	threadPriorityNormal                        = 0
	threadPriorityAboveNormal                   = 1
	threadPriorityHighest                       = 2
	processPowerThrottlingClass                 = 4
	processPowerThrottlingCurrentVersion        = 1
	processPowerThrottlingExecutionSpeed        = 0x1
	processPowerThrottlingIgnoreTimerResolution = 0x4
)

func raiseCurrentThreadPriority(priority int32) func() {
	var hThread uintptr
	if procGetCurrentThread.Find() == nil {
		hThread, _, _ = procGetCurrentThread.Call()
	}
	if hThread == 0 || procSetThreadPriority.Find() != nil {
		return func() {}
	}
	r, _, _ := procSetThreadPriority.Call(hThread, uintptr(priority))
	if r == 0 {
		return func() {}
	}
	return func() {
		_, _, _ = procSetThreadPriority.Call(hThread, threadPriorityNormal)
	}
}

type processPowerThrottlingState struct {
	Version     uint32
	ControlMask uint32
	StateMask   uint32
}

var _ [12]byte = [unsafe.Sizeof(processPowerThrottlingState{})]byte{}

func enterStreamingPriority() func() {
	var hProc, hThread uintptr
	var processAboveNormal, threadHighest, powerDisabled, timerDisabled bool

	if procGetCurrentProcess.Find() == nil {
		hProc, _, _ = procGetCurrentProcess.Call()
	}
	if procGetCurrentThread.Find() == nil {
		hThread, _, _ = procGetCurrentThread.Call()
	}
	if hProc != 0 && procSetPriorityClass.Find() == nil {
		r, _, _ := procSetPriorityClass.Call(hProc, aboveNormalPriorityClass)
		processAboveNormal = r != 0
	}
	if hThread != 0 && procSetThreadPriority.Find() == nil {
		r, _, _ := procSetThreadPriority.Call(hThread, threadPriorityHighest)
		threadHighest = r != 0
	}
	if hProc != 0 && procSetProcessInformation.Find() == nil {
		state := processPowerThrottlingState{
			Version:     processPowerThrottlingCurrentVersion,
			ControlMask: processPowerThrottlingExecutionSpeed | processPowerThrottlingIgnoreTimerResolution,
			StateMask:   0,
		}
		r, _, _ := procSetProcessInformation.Call(
			hProc,
			processPowerThrottlingClass,
			uintptr(unsafe.Pointer(&state)),
			unsafe.Sizeof(state),
		)
		runtime.KeepAlive(state)
		if r != 0 {
			powerDisabled = true
			timerDisabled = true
		} else {
			fallback := processPowerThrottlingState{
				Version:     processPowerThrottlingCurrentVersion,
				ControlMask: processPowerThrottlingExecutionSpeed,
				StateMask:   0,
			}
			r2, _, _ := procSetProcessInformation.Call(
				hProc,
				processPowerThrottlingClass,
				uintptr(unsafe.Pointer(&fallback)),
				unsafe.Sizeof(fallback),
			)
			runtime.KeepAlive(fallback)
			if r2 != 0 {
				powerDisabled = true
			}
		}
	}

	hostLogf("Windows streaming priority active: processAboveNormal=%v threadHighest=%v powerThrottlingDisabled=%v timerThrottlingDisabled=%v",
		processAboveNormal, threadHighest, powerDisabled, timerDisabled)

	return func() {
		if hThread != 0 && threadHighest && procSetThreadPriority.Find() == nil {
			_, _, _ = procSetThreadPriority.Call(hThread, threadPriorityNormal)
		}
		if hProc != 0 && processAboveNormal && procSetPriorityClass.Find() == nil {
			_, _, _ = procSetPriorityClass.Call(hProc, normalPriorityClass)
		}
		if hProc != 0 && (powerDisabled || timerDisabled) && procSetProcessInformation.Find() == nil {
			reset := processPowerThrottlingState{
				Version:     processPowerThrottlingCurrentVersion,
				ControlMask: 0,
				StateMask:   0,
			}
			_, _, _ = procSetProcessInformation.Call(
				hProc,
				processPowerThrottlingClass,
				uintptr(unsafe.Pointer(&reset)),
				unsafe.Sizeof(reset),
			)
			runtime.KeepAlive(reset)
		}
	}
}

func stopAndDrainTimer(t *time.Timer) {
	if !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
}

func consoleSupportsANSI() bool { return consoleANSI }

func newPlatformKeepAwake(enabled bool) (*KeepAwake, error) {
	return startKeepAwake(enabled, func(flags uint32) uint32 {
		if procSetThreadExecutionState.Find() != nil {
			return 0
		}
		r, _, _ := procSetThreadExecutionState.Call(uintptr(flags))
		return uint32(r)
	})
}

func preparePlatformConsole() {
	EnablePerMonitorDPIAwareness()
	// With -H=windowsgui, attach to the parent shell console when invoked with --cli.
	const stdOutputHandle = ^uintptr(10) // STD_OUTPUT_HANDLE = -11
	h, _, _ := procGetStdHandle.Call(stdOutputHandle)
	if h == 0 || h == ^uintptr(0) {
		const attachParentProcess = ^uintptr(0) // (DWORD)-1
		if procAttachConsole.Find() == nil {
			r, _, _ := procAttachConsole.Call(attachParentProcess)
			if r != 0 {
				h, _, _ = procGetStdHandle.Call(stdOutputHandle)
				if conOut, err := os.OpenFile("CONOUT$", os.O_WRONLY, 0); err == nil {
					os.Stdout = conOut
					os.Stderr = conOut
				}
				if conIn, err := os.OpenFile("CONIN$", os.O_RDONLY, 0); err == nil {
					os.Stdin = conIn
				}
			}
		}
	}
	_, _, _ = procSetConsoleOutputCP.Call(65001) // UTF-8 for QR blocks
	if h != 0 && h != ^uintptr(0) {
		var mode uint32
		r, _, _ := procGetConsoleMode.Call(h, uintptr(unsafe.Pointer(&mode)))
		if r != 0 {
			r2, _, _ := procSetConsoleMode.Call(h, uintptr(mode|0x0004)) // ENABLE_VIRTUAL_TERMINAL_PROCESSING
			if r2 != 0 {
				consoleANSI = true
			}
		}
	}
}

func pauseBeforeExitOnWindows(cfg HostConfig) {
	if cfg.NoPause || cfg.TestAnnexBPath != "" {
		return
	}
	if logPath := hostLogPath(); logPath != "" {
		fmt.Printf("Session log saved to: %s\n", logPath)
	}
	fmt.Print("Press Enter to exit...")
	_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
}

func streamMinInterval(fps int) time.Duration {
	switch {
	case fps >= 120:
		return time.Second / 124
	case fps >= 60:
		return time.Second / 61
	default:
		return time.Second / 31
	}
}

func runLiveStreamLoop(cfg HostConfig, ch *HostChannel, stopCh <-chan struct{}) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	restorePriority := enterStreamingPriority()
	defer restorePriority()

	if procTimeBeginPeriod.Find() == nil {
		_, _, _ = procTimeBeginPeriod.Call(1)
		defer func() {
			if procTimeEndPeriod.Find() == nil {
				_, _, _ = procTimeEndPeriod.Call(1)
			}
		}()
	}

	defer func() {
		if r := recover(); r != nil {
			hostLogf("PANIC in stream loop: %v\n%s", r, string(debug.Stack()))
			ch.Close(fmt.Sprintf("internal panic: %v", r))
		}
	}()

	// Register display restore BEFORE capturer close so LIFO closes DXGI first, then restores mode.
	var restoreDisplay func()
	defer func() {
		if restoreDisplay != nil {
			restoreDisplay()
		}
	}()

	var capturer DesktopCapturer
	var dxgiCap *DXGICapturer
	var isDXGI bool
	var srcW, srcH, w, h int
	var capMu sync.Mutex
	defer func() {
		capMu.Lock()
		c := capturer
		capturer = nil
		dxgiCap = nil
		isDXGI = false
		capMu.Unlock()
		if c != nil {
			c.Close()
		}
	}()

	// Priority control channel for one-shot replies (8RVC/8RCU accepted/8RUD/8RAU accepted)
	// separate from the droppable streaming side-channel (cursor updates & 100 Hz PCM audio).
	ctrlCh := make(chan []byte, 64)
	sideCh := make(chan []byte, 32)
	sendControl := func(payload []byte) {
		select {
		case ctrlCh <- payload:
		case <-stopCh:
		}
	}
	enqueueSide := func(payload []byte) {
		select {
		case sideCh <- payload:
		default:
			select {
			case <-sideCh:
			default:
			}
			select {
			case sideCh <- payload:
			default:
			}
		}
	}
	var sideWG sync.WaitGroup
	sideWG.Add(1)
	go func() {
		defer sideWG.Done()
		for {
			select {
			case <-stopCh:
				return
			case payload := <-ctrlCh:
				if err := ch.SendMessage(MsgTypeStatus, payload); err != nil {
					return
				}
			default:
				select {
				case <-stopCh:
					return
				case payload := <-ctrlCh:
					if err := ch.SendMessage(MsgTypeStatus, payload); err != nil {
						return
					}
				case payload := <-sideCh:
					if err := ch.SendMessage(MsgTypeStatus, payload); err != nil {
						return
					}
				}
			}
		}
	}()
	defer func() {
		sideWG.Wait()
	}()

	var wantHEVC, wantCursor, cursorAcceptedSent, wantUDP, wantUDPInput, wantAudio, wantTelemetry atomic.Bool
	hevcArrivedCh := make(chan struct{}, 1)
	var profileMu sync.Mutex
	var viewerProfile ViewerDisplayProfile
	var hasViewerProfile bool
	var audioMuted atomic.Bool
	var audioAccepted atomic.Bool
	var firstKeyframeSent atomic.Bool
	var forceKeyPending atomic.Bool
	var encMu sync.Mutex
	var enc VideoEncoder
	var udpSenderMu sync.Mutex
	var udpSender *UDPMediaSender
	var udpReady atomic.Bool
	var udpEnabled atomic.Bool
	var requestedV2Caps atomic.Uint32
	var udpV2Caps atomic.Uint32
	var udpAckedCount atomic.Uint64
	var udpPeerPort atomic.Uint32
	var needRecoveryIDR atomic.Bool
	type rpiRequest struct {
		lastCleanTsUs uint64
		lostFrameID   uint64
	}
	var rpiReqMu sync.Mutex
	var pendingRPI *rpiRequest
	var vsyncPLLMu sync.Mutex
	var vsyncPLL *VSyncPLL
	keyframeWakeCh := make(chan struct{}, 1)
	wakeForKeyframe := func() {
		select {
		case keyframeWakeCh <- struct{}{}:
		default:
		}
	}
	syncUDPV2Caps := func(forceSend bool) {
		req := uint16(requestedV2Caps.Load())
		if req == 0 {
			return
		}
		encMu.Lock()
		rpiOK := enc != nil && enc.SupportsRPI()
		encMu.Unlock()
		accepted := req & UDPMediaV2CapBase
		if cfg.NoVSyncLock {
			accepted &^= UDPMediaV2CapVSyncLock
		}
		if rpiOK && (req&UDPMediaV2CapRPI) != 0 {
			accepted |= UDPMediaV2CapRPI
		}
		prev := uint16(udpV2Caps.Swap(uint32(accepted)))
		udpSenderMu.Lock()
		s := udpSender
		udpSenderMu.Unlock()
		if s != nil {
			s.EnableV2(accepted)
		}
		if forceSend || prev != accepted {
			sendControl(EncodeUDPMediaV2Accepted(accepted))
			hostLogf("8RU2 Transport v2 negotiated (caps=0x%x: rsFEC=%v nackRTX=%v udpKF=%v rpi=%v vsync=%v)",
				accepted,
				accepted&UDPMediaV2CapRSFEC != 0,
				accepted&UDPMediaV2CapNACKRTX != 0,
				accepted&UDPMediaV2CapUDPKeyframe != 0,
				accepted&UDPMediaV2CapRPI != 0,
				accepted&UDPMediaV2CapVSyncLock != 0)
		}
	}
	var audioStarted atomic.Bool
	var audioWG *sync.WaitGroup
	var startAudioOnce sync.Once
	var audioMu sync.Mutex
	var adpcmEnc StereoIMAADPCMEncoder

	startAudioIfWanted := func() {
		if cfg.DisableAudio {
			return
		}
		startAudioOnce.Do(func() {
			wg, aerr := StartWASAPILoopback(stopCh, audioMuted.Load, func(seq uint32, pcm []byte) {
				if !audioAccepted.Load() {
					return
				}
				if wantUDPInput.Load() {
					if adpcmBlock, aerr := adpcmEnc.Encode(seq, pcm); aerr == nil {
						if udpEnabled.Load() {
							udpSenderMu.Lock()
							s := udpSender
							udpSenderMu.Unlock()
							if s != nil && s.IsConfirmed() {
								if err := s.SendAudio(adpcmBlock); err == nil {
									return
								}
							}
						}
						if pkt, perr := EncodeAudioADPCM(adpcmBlock); perr == nil {
							enqueueSide(pkt)
						}
						return
					}
				}
				if pkt, perr := EncodeAudioPCM(seq, pcm); perr == nil {
					enqueueSide(pkt)
				}
			})
			if aerr != nil {
				hostLogf("WASAPI loopback audio unavailable: %v", aerr)
				return
			}
			audioMu.Lock()
			audioWG = wg
			audioMu.Unlock()
			audioStarted.Store(true)
			if acc, err := EncodeAudioAccepted(48000, 2, 16); err == nil {
				sendControl(acc)
			}
			audioAccepted.Store(true)
			hostLogf("8RAU WASAPI loopback audio active (48 kHz Stereo PCM16)")
		})
	}
	defer func() {
		audioMu.Lock()
		wg := audioWG
		audioMu.Unlock()
		if wg != nil {
			wg.Wait()
		}
	}()

	creditWindow := 4
	if cfg.CreditWindow >= 1 && cfg.CreditWindow <= 8 {
		creditWindow = cfg.CreditWindow
	} else if cfg.LowPing {
		if cfg.FPS > 60 {
			creditWindow = 4
		} else {
			creditWindow = 3
		}
	} else if cfg.FPS > 60 {
		creditWindow = 5
	}
	useFEC := !cfg.DisableFEC
	paceBatches := true
	hostLogf("Low-ping options: lowPing=%v fec=%v paceBatches=%v creditWindow=%d", cfg.LowPing, useFEC, paceBatches, creditWindow)
	gate := NewVideoFeedbackGate(creditWindow)
	abr := NewAdaptiveBitrateController(cfg.Bitrate)

	disableUDP := func(closeSender bool) {
		udpSenderMu.Lock()
		udpReady.Store(false)
		udpEnabled.Store(false)
		needRecoveryIDR.Store(true)
		forceKeyPending.Store(true)
		wakeForKeyframe()
		gate.DisableLossTolerant()
		var s *UDPMediaSender
		if closeSender && udpSender != nil {
			s = udpSender
			udpSender = nil
		}
		udpSenderMu.Unlock()
		if s != nil {
			s.Close()
		}
		sendControl(EncodeUDPMediaDisable())
		hostLogf("8RUD switched back to reliable TCP video (waiting for recovery IDR)")
	}

	setupUDPOffer := func() {
		if cfg.DisableUDP || cfg.IsRelay || len(cfg.SessionSecret) != 32 {
			return
		}
		peerIP := ch.RemoteIP()
		if peerIP == nil {
			return
		}
		udpSenderMu.Lock()
		if udpSender != nil {
			udpSenderMu.Unlock()
			return
		}
		sessID, err := randomBytes(16)
		if err != nil {
			udpSenderMu.Unlock()
			return
		}
		desiredPort := effectiveUDPPort(cfg.AllowPublic, cfg.Port, cfg.UDPPort)
		if desiredPort == 0 && cfg.Port > 0 && cfg.Port < 65535 {
			desiredPort = uint16(cfg.Port + 1)
		}
		sender, port, err := NewUDPMediaSenderOnPort(cfg.SessionSecret, sessID, peerIP, desiredPort, func(peerPort uint16) {
			udpPeerPort.Store(uint32(peerPort))
			udpReady.Store(true)
			forceKeyPending.Store(true)
			hostLogf("8RUD probe confirmed (peerPort=%d); activating on next TCP IDR keyframe", peerPort)
		})
		if err != nil && desiredPort > 0 {
			hostLogf("Fixed UDP port %d unavailable (%v); falling back to ephemeral port", desiredPort, err)
			sender, port, err = NewUDPMediaSenderOnPort(cfg.SessionSecret, sessID, peerIP, 0, func(peerPort uint16) {
				udpPeerPort.Store(uint32(peerPort))
				udpReady.Store(true)
				forceKeyPending.Store(true)
				hostLogf("8RUD probe confirmed (peerPort=%d); activating on next TCP IDR keyframe", peerPort)
			})
		}
		if err != nil {
			udpSenderMu.Unlock()
			hostLogf("UDP media listener unavailable (%v); keeping TCP video", err)
			return
		}
		sender.SetOptions(useFEC, paceBatches)
		sender.SetTargetBitrate(cfg.Bitrate)
		if caps := uint16(udpV2Caps.Load()); caps != 0 {
			sender.EnableV2(caps)
		}
		sender.SetInputHandlers(cfg.OnUDPInput, cfg.OnUDPGamepad)
		sender.SetAckHandler(func(ts uint64) {
			if !udpEnabled.Load() {
				return
			}
			now := time.Now()
			if elapsed, ok := gate.AcknowledgeUDPWithRTT(ts, now); ok {
				udpAckedCount.Add(1)
				abr.ObserveAckRTT(elapsed, now)
			}
		})
		sender.SetRPIHandler(func(lastCleanTsUs, lostFrameID uint64) {
			if !udpEnabled.Load() {
				return
			}
			rpiReqMu.Lock()
			pendingRPI = &rpiRequest{lastCleanTsUs: lastCleanTsUs, lostFrameID: lostFrameID}
			rpiReqMu.Unlock()
			wakeForKeyframe()
		})
		sender.SetVSyncHandler(func(arrivalToVsyncUs, periodUs uint32) {
			if !udpEnabled.Load() {
				return
			}
			vsyncPLLMu.Lock()
			pll := vsyncPLL
			vsyncPLLMu.Unlock()
			if pll != nil {
				pll.Observe(arrivalToVsyncUs, periodUs, time.Now())
			}
		})
		hostLogf("8RUD UDP media listener bound on port %d (fec=%v pace=%v)", port, useFEC, paceBatches)
		udpSender = sender
		udpSenderMu.Unlock()
		if offer, oerr := EncodeUDPMediaOffer(port, sessID); oerr == nil {
			sendControl(offer)
		}
	}
	defer func() {
		udpSenderMu.Lock()
		s := udpSender
		udpSender = nil
		udpSenderMu.Unlock()
		if s != nil {
			s.Close()
		}
	}()

	attachLocalCursor := func(d *DXGICapturer) {
		if d == nil {
			return
		}
		d.SetLocalCursorMode(true)
		d.SetOnCursorUpdate(func(x, y float32, kind LocalCursorKind, visible bool, priority bool) {
			if msg, err := EncodeLocalCursorState(x, y, kind, visible); err == nil {
				if priority {
					sendControl(msg)
					hostLogf("Windows cursor state: visible=%v", visible)
				} else {
					enqueueSide(msg)
				}
			}
		})
		if cursorAcceptedSent.CompareAndSwap(false, true) {
			sendControl(EncodeLocalCursorAccepted())
			hostLogf("8RCU local cursor accepted (zero-latency overlay active)")
		}
		d.EmitCursorNow()
	}

	if cfg.HookV18Controls != nil {
		cfg.HookV18Controls(StreamV18Hooks{
			OnHEVCReq: func() {
				wantHEVC.Store(true)
				select {
				case hevcArrivedCh <- struct{}{}:
				default:
				}
			},
			OnLocalCursorReq: func() {
				wantCursor.Store(true)
				capMu.Lock()
				d := dxgiCap
				ok := isDXGI
				capMu.Unlock()
				if ok && d != nil {
					attachLocalCursor(d)
				}
			},
			OnUDPMediaReq: func() {
				wantUDP.Store(true)
				if firstKeyframeSent.Load() {
					setupUDPOffer()
				}
			},
			OnUDPMediaV2Req: func(caps uint16) {
				requestedV2Caps.Store(uint32(caps & UDPMediaV2CapAll))
				if (caps&UDPMediaV2CapAll) != 0 && cfg.CreditWindow == 0 {
					if cfg.FPS > 60 {
						gate.SetMaxWindow(8)
					} else {
						gate.SetMaxWindow(6)
					}
				}
				syncUDPV2Caps(true)
			},
			OnUDPInputReq: func() {
				wantUDPInput.Store(true)
				sendControl(EncodeUDPInputAccepted())
				hostLogf("8RUI low-latency UDP input + IMA-ADPCM audio active")
			},
			OnUDPKeyframeReq: func() {
				udpSenderMu.Lock()
				if udpSender != nil {
					udpSender.MarkLossEvent(time.Now())
				}
				udpSenderMu.Unlock()
				abr.ObserveUDPKeyframeRequest(time.Now())
				needRecoveryIDR.Store(true)
				forceKeyPending.Store(true)
				wakeForKeyframe()
				gate.ResetForKeyframe()
			},
			OnUDPDisable: func() {
				disableUDP(true)
			},
			OnAudioReq: func() {
				wantAudio.Store(true)
				if firstKeyframeSent.Load() {
					startAudioIfWanted()
				}
			},
			OnAudioMute: func(muted bool) {
				audioMuted.Store(muted)
			},
			OnTelemetryReq: func() {
				wantTelemetry.Store(true)
			},
			OnDisplayProfile: func(prof ViewerDisplayProfile) {
				profileMu.Lock()
				viewerProfile = prof
				hasViewerProfile = true
				profileMu.Unlock()
				sendControl(EncodeDisplayProfileAccepted())
				hostLogf("8RDP viewer display profile: %dx%d @ %dHz", prof.Width, prof.Height, prof.RefreshHz)
			},
		})
	}

	codecMode := normalizeCodecKey(cfg.Codec)
	if cfg.ForceH264 {
		codecMode = "h264"
	}
	if !waitCapPings(stopCh, hevcArrivedCh, &wantHEVC, codecMode, cfg.ForceSW) {
		return
	}

	profileMu.Lock()
	profCopy, hasProfCopy := viewerProfile, hasViewerProfile
	profileMu.Unlock()
	effectiveFPS := effectiveStreamFPS(cfg.FPS, cfg.MatchDisplay, profCopy, hasProfCopy)
	effectiveMaxW, effectiveMaxH := effectiveCaptureBounds(cfg.Quality, cfg.MaxWidth, cfg.MaxHeight, profCopy, hasProfCopy)

	if cfg.MatchDisplay {
		displays := EnumWindowsDisplays()
		if len(displays) > 0 {
			pick := cfg.DisplayIndex
			if pick < 0 || pick >= len(displays) {
				pick = 0
			}
			disp := displays[pick]
			allowResChange := normalizeQualityKey(cfg.Quality) == "ipad" && hasProfCopy
			var appliedMode DisplayMode
			var changed bool
			restoreDisplay, appliedMode, changed = applyTemporaryDisplayMode(
				disp.DeviceName, int(profCopy.Width), int(profCopy.Height), effectiveFPS, allowResChange,
			)
			if changed {
				hostLogf("Matched display %s -> %dx%d @ %dHz (auto-restores on disconnect)",
					disp.DeviceName, appliedMode.Width, appliedMode.Height, appliedMode.RefreshHz)
				tSettle := time.NewTimer(150 * time.Millisecond)
				select {
				case <-stopCh:
					stopAndDrainTimer(tSettle)
					return
				case <-tSettle.C:
				}
			}
		}
	}

	newCap, capInitErr := NewBestCapturerForDisplay(cfg.DisplayIndex, effectiveMaxW, effectiveMaxH, cfg.ForceGDI)
	if capInitErr != nil {
		hostLogf("Screen capture init failed: %v", capInitErr)
		ch.Close("screen capture failed: " + capInitErr.Error())
		return
	}
	newSrcW, newSrcH := newCap.SourceSize()
	newW, newH := newCap.Size()
	newDXGI, newIsDXGI := newCap.(*DXGICapturer)
	capMu.Lock()
	capturer = newCap
	dxgiCap = newDXGI
	isDXGI = newIsDXGI
	capMu.Unlock()
	srcW, srcH = newSrcW, newSrcH
	w, h = newW, newH
	displayHz := 0.0
	if isDXGI && dxgiCap != nil {
		displayHz = dxgiCap.DisplayHz()
		if cfg.SetInputDisplayBounds != nil {
			ox, oy := dxgiCap.DesktopOrigin()
			cfg.SetInputDisplayBounds(ox, oy, srcW, srcH)
			defer cfg.SetInputDisplayBounds(0, 0, 0, 0)
		}
	}
	pacer := newFramePacer(effectiveFPS, displayHz, isDXGI)
	pll := NewVSyncPLL(effectiveFPS, !cfg.NoVSyncLock)
	vsyncPLLMu.Lock()
	vsyncPLL = pll
	vsyncPLLMu.Unlock()
	hostLogf("Frame pacing: display=%.2fHz target=%dfps vblankLocked=%v vsyncPLL=%v (capture max=%dx%d)",
		displayHz, effectiveFPS, pacer.VBlankLocked(), !cfg.NoVSyncLock, effectiveMaxW, effectiveMaxH)

	strictHEVC := false
	var nvencFallbackCode string
	buildEncoderForCapturer := func(d *DXGICapturer, dxgiOK bool, outW, outH, targetBitrate int, allowHEVC, allowDirectNVENC bool) (VideoEncoder, bool, error) {
		var dxgiMgr unsafe.Pointer
		gpuZC := false
		if dxgiOK && d != nil && !cfg.ForceCPUNV12 && !cfg.ForceSW {
			if mgr, gerr := d.EnableGPUZeroCopy(effectiveFPS); gerr == nil && mgr != nil {
				dxgiMgr = mgr
				gpuZC = true
			} else if gerr != nil {
				hostLogf("D3D11 GPU zero-copy NV12 unavailable (%v); using CPU NV12", gerr)
			}
		}
		tryHEVC := allowHEVC && codecMode != "h264" && !cfg.ForceSW
		if allowDirectNVENC {
			switch {
			case cfg.NoNVENC:
				nvencFallbackCode = "disabled"
			case cfg.ForceSW:
				nvencFallbackCode = "sw"
			case cfg.ForceCPUNV12:
				nvencFallbackCode = "cpu-nv12"
			case !gpuZC:
				nvencFallbackCode = "no-gpu-zc"
			case dxgiOK && d != nil:
				if ring, rok := d.NV12RingTextures(); rok && len(ring) > 0 && d.D3D11Device() != nil {
					nvCodec := CodecH264
					nvLabel := "NVENC Direct H.264"
					if tryHEVC {
						nvCodec = CodecHEVC
						nvLabel = "NVENC Direct HEVC"
					}
					if nvEnc, nverr := NewNVENCEncoder(d.D3D11Device(), ring, outW, outH, effectiveFPS, targetBitrate, nvCodec, cfg.Profile); nverr == nil {
						nvencFallbackCode = ""
						hostLogf("Selected encoder path: %s", nvLabel)
						return nvEnc, true, nil
					} else {
						nvencFallbackCode = nvencErrorCode(nverr)
						hostLogf("Direct NVENC (%s) unavailable (%v); falling back to Media Foundation MFT", nvLabel, nverr)
					}
				} else {
					nvencFallbackCode = "no-ring"
				}
			}
		}
		type encAttempt struct {
			codec VideoCodec
			mgr   unsafe.Pointer
			sw    bool
			label string
		}
		var attempts []encAttempt
		if tryHEVC {
			if gpuZC {
				attempts = append(attempts, encAttempt{CodecHEVC, dxgiMgr, false, "GPU zero-copy HW HEVC"})
			}
			attempts = append(attempts, encAttempt{CodecHEVC, nil, false, "CPU NV12 HW HEVC"})
		}
		if gpuZC {
			attempts = append(attempts, encAttempt{CodecH264, dxgiMgr, false, "GPU zero-copy HW H.264"})
		}
		attempts = append(attempts, encAttempt{CodecH264, nil, cfg.ForceSW, "CPU NV12 H.264"})

		var initErr error
		for _, att := range attempts {
			candidate, cerr := NewMFEncoder(outW, outH, effectiveFPS, targetBitrate, att.codec, cfg.Profile, att.mgr, att.sw, strictHEVC)
			if cerr == nil {
				if att.mgr == nil && dxgiOK && d != nil {
					d.DisableGPUZeroCopy()
					gpuZC = false
				}
				hostLogf("Selected encoder path: %s", att.label)
				return candidate, gpuZC, nil
			}
			hostLogf("Encoder attempt %q failed: %v", att.label, cerr)
			initErr = cerr
		}
		return nil, false, initErr
	}

	if codecMode == "hevc" && !wantHEVC.Load() {
		hostLogf("Codec preference is HEVC (H.265), but viewer did not advertise HEVC support (8RVC); falling back to H.264")
	} else if codecMode == "hevc" && cfg.ForceSW {
		hostLogf("Codec preference is HEVC (H.265), but --sw-encoder is enabled; falling back to software H.264")
	}
	var useGPUZeroCopy bool
	var initErr error
	enc, useGPUZeroCopy, initErr = buildEncoderForCapturer(dxgiCap, isDXGI, w, h, cfg.Bitrate, wantHEVC.Load(), true)
	if enc == nil {
		hostLogf("Video encoder init failed: %v", initErr)
		ch.Close("video encoder failed: " + initErr.Error())
		return
	}
	syncUDPV2Caps(false)
	defer func() {
		encMu.Lock()
		e := enc
		enc = nil
		encMu.Unlock()
		if e != nil {
			e.Close()
		}
	}()

	if enc.Codec() == CodecHEVC {
		sendControl(EncodeVideoCodecHEVCAccepted())
	}

	if wantCursor.Load() && isDXGI {
		attachLocalCursor(dxgiCap)
	}

	hostLogf("Screen capture ready (%s): %dx%d -> %dx%d", capturer.BackendName(), srcW, srcH, w, h)
	streamInfo := enc.ShortSummary() + " · " + capturer.BackendName()
	hostLogf("Video encoder ready: %s | capture=%s | streaming %dx%d @ %d fps (%d Mbps)",
		enc.Summary(), capturer.BackendName(), w, h, effectiveFPS, cfg.Bitrate/1_000_000)
	if cfg.OnStreamInfo != nil {
		cfg.OnStreamInfo(w, h, streamInfo)
	}
	enc.ForceKeyframe()

	if cfg.HookStreamControls != nil {
		cfg.HookStreamControls(
			func() {
				if err := gate.AcceptFeedback(func() error {
					return ch.SendMessage(MsgTypeStatus, VideoFeedback{Kind: FeedbackAccepted}.Encode())
				}); err != nil {
					hostLogf("Failed to send 8RVF FeedbackAccepted: %v", err)
					ch.Close("video feedback handshake failed")
					return
				}
				hostLogf("8RVF video feedback accepted (%d-frame credit window active)", creditWindow)
			},
			func(ts uint64) {
				now := time.Now()
				elapsed, hasSample, err := gate.AcknowledgeWithRTT(ts, now)
				if err != nil {
					hostLogf("Invalid decoded video ACK (ts=%d): %v", ts, err)
					ch.Close("invalid decoded video acknowledgement")
					return
				}
				if hasSample {
					abr.ObserveAckRTT(elapsed, now)
				}
			},
		)
	}

	type hostTxWindowStats struct {
		sendMaxNs     int64
		idrSent       uint32
		idrSkip       uint32
		udpPkts       uint32
		udpMaxDg      uint32
		maxFrameBytes uint32
	}
	var txStatsMu sync.Mutex
	var txStats hostTxWindowStats
	recordTxSend := func(d time.Duration, rawLen int, isKeyframe bool, udpDgrams int) {
		ns := d.Nanoseconds()
		txStatsMu.Lock()
		if ns > txStats.sendMaxNs {
			txStats.sendMaxNs = ns
		}
		if uint32(rawLen) > txStats.maxFrameBytes {
			txStats.maxFrameBytes = uint32(rawLen)
		}
		if isKeyframe {
			txStats.idrSent++
		}
		if udpDgrams > 0 {
			txStats.udpPkts += uint32(udpDgrams)
			if uint32(udpDgrams) > txStats.udpMaxDg {
				txStats.udpMaxDg = uint32(udpDgrams)
			}
		}
		txStatsMu.Unlock()
	}

	type encodedFrameBatch struct {
		pkts        []VideoPacket
		rpiRecovery bool
	}
	errUDPFallback := errors.New("udp send failed")
	sendCh := make(chan encodedFrameBatch, 1)
	sendErrCh := make(chan error, 1)
	var senderWG sync.WaitGroup
	senderWG.Add(1)
	go func() {
		defer senderWG.Done()
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		restoreSenderPrio := raiseCurrentThreadPriority(threadPriorityAboveNormal)
		defer restoreSenderPrio()
		var framesSent uint64
		var gopID uint32
		var pIndex uint32
		var loggedFirstFrame bool
		var lastGUIUpdate time.Time
		var recoverySkipped int
		defer func() {
			hostLogf("Stream sender exiting (framesSent=%d)", framesSent)
		}()
		for {
			select {
			case <-stopCh:
				return
			case batch, ok := <-sendCh:
				if !ok {
					return
				}
				pkts := batch.pkts
				for i := range pkts {
					pkt := pkts[i]
					extraFlags := uint8(0)
					if batch.rpiRecovery && i == 0 && !pkt.IsKeyframe {
						extraFlags = UDPMediaV2FlagRPI
					}
					if pkt.IsKeyframe {
						recoverySkipped = 0
					} else if needRecoveryIDR.Load() {
						recoverySkipped++
						if recoverySkipped == 2 || recoverySkipped == 5 {
							forceKeyPending.Store(true)
							wakeForKeyframe()
						}
						if recoverySkipped <= 12 {
							txStatsMu.Lock()
							txStats.idrSkip++
							txStatsMu.Unlock()
							continue
						}
						needRecoveryIDR.Store(false)
						recoverySkipped = 0
					}
					var sentOverTCP bool
					if err := gate.WaitAndSendPacket(&pkt, stopCh, func(raw []byte, isKeyframe bool) error {
						if isKeyframe {
							gopID++
							if gopID == 0 {
								gopID = 1
							}
							pIndex = 0
							needRecoveryIDR.Store(false)
							if udpEnabled.Load() && (uint16(udpV2Caps.Load())&UDPMediaV2CapUDPKeyframe) != 0 {
								udpSenderMu.Lock()
								s := udpSender
								udpSenderMu.Unlock()
								if s != nil && s.IsConfirmed() {
									tTx := preciseNow()
									dg, tooLarge, uerr := s.SendFrameV2(gopID, 0, raw, true)
									if uerr == nil && !tooLarge {
										sentOverTCP = false
										recordTxSend(preciseNow()-tTx, len(raw), true, dg)
										return nil
									}
									if uerr != nil {
										return errUDPFallback
									}
								}
							}
							sentOverTCP = true
							tTx := preciseNow()
							if err := ch.SendMessage(MsgTypeVideo, raw); err != nil {
								return err
							}
							recordTxSend(preciseNow()-tTx, len(raw), true, 0)
							var activeMsg []byte
							activated := false
							udpSenderMu.Lock()
							if udpReady.Load() && !udpEnabled.Load() && udpSender != nil && udpSender.IsConfirmed() {
								udpEnabled.Store(true)
								gate.SetLossTolerant(true)
								if msg, aerr := EncodeUDPMediaActive(uint16(udpPeerPort.Load())); aerr == nil {
									activeMsg = msg
								}
								activated = true
							}
							udpSenderMu.Unlock()
							if activated {
								if activeMsg != nil {
									sendControl(activeMsg)
								}
								if udpV2Caps.Load() != 0 {
									hostLogf("8RU2 Transport v2 active on GOP %d (RS-FEC + NACK/RTX + UDP IDR)", gopID)
								} else {
									hostLogf("8RUD hybrid UDP + XOR FEC path active on GOP %d (TCP keyframes, UDP P-frames)", gopID)
								}
							}
							return nil
						}
						if udpEnabled.Load() && gopID > 0 {
							udpSenderMu.Lock()
							s := udpSender
							udpSenderMu.Unlock()
							// An oversized frame goes over TCP below without using up a number, otherwise
							// the viewer waits for a UDP frame that never comes.
							if s != nil && s.IsConfirmed() && (udpV2Caps.Load() == 0 || udpV2FrameFits(len(raw))) {
								pIndex++
								if pIndex == 0 {
									pIndex = 1
								}
								if udpV2Caps.Load() != 0 {
									tTx := preciseNow()
									dg, tooLarge, uerr := s.SendFrameV2WithFlags(gopID, pIndex, raw, false, extraFlags)
									if uerr == nil && !tooLarge {
										recordTxSend(preciseNow()-tTx, len(raw), false, dg)
										return nil
									}
									if uerr != nil {
										return errUDPFallback
									}
								} else {
									tTx := preciseNow()
									if dg, uerr := s.SendPFrame(gopID, pIndex, raw); uerr == nil {
										recordTxSend(preciseNow()-tTx, len(raw), false, dg)
										return nil
									}
									// Return sentinel so disableUDP(true) runs outside gate.sendMu (no deadlock).
									return errUDPFallback
								}
							}
						}
						sentOverTCP = true
						tTx := preciseNow()
						if err := ch.SendMessage(MsgTypeVideo, raw); err != nil {
							return err
						}
						recordTxSend(preciseNow()-tTx, len(raw), false, 0)
						return nil
					}); err != nil {
						if errors.Is(err, errUDPFallback) {
							disableUDP(true)
							continue
						}
						select {
						case sendErrCh <- fmt.Errorf("send video frame error (ts=%d framesSent=%d): %w", pkt.TimestampUs, framesSent, err):
						default:
						}
						return
					}
					if sentOverTCP && udpEnabled.Load() && len(pkt.AVCC) > 24_000 {
						// Brief drain after a large TCP frame (wakes immediately on viewer ACK, ~9-12 ms on LAN)
						// so the next UDP P-frame does not overtake it or collide with it in the Wi-Fi AP queue.
						gate.WaitForEmpty(14*time.Millisecond, stopCh)
					}
					select {
					case <-stopCh:
						return
					default:
					}
					framesSent++
					now := time.Now()
					if !loggedFirstFrame {
						loggedFirstFrame = true
						firstKeyframeSent.Store(true)
						paramLens := make([]int, len(pkt.ParameterSets))
						for pi, ps := range pkt.ParameterSets {
							paramLens[pi] = len(ps)
						}
						hostLogf("First video frame sent: codec=%d %dx%d key=%v bytes=%d paramSets=%d paramLens=%v ts=%d",
							pkt.Codec, pkt.Width, pkt.Height, pkt.IsKeyframe, len(pkt.AVCC), len(pkt.ParameterSets), paramLens, pkt.TimestampUs)
						if wantUDP.Load() {
							setupUDPOffer()
						}
						if wantAudio.Load() {
							startAudioIfWanted()
						}
						if cfg.OnFramesSent != nil {
							lastGUIUpdate = now
							cfg.OnFramesSent(framesSent)
						}
					} else if cfg.OnFramesSent != nil && now.Sub(lastGUIUpdate) >= time.Second {
						lastGUIUpdate = now
						cfg.OnFramesSent(framesSent)
					}
				}
			}
		}
	}()
	defer func() {
		close(sendCh)
		senderWG.Wait()
	}()

	durationUs := uint64((time.Second / time.Duration(effectiveFPS)) / time.Microsecond)
	started := time.Now()
	var lastTs uint64
	var framesEncoded uint64
	var gotFirstPacket bool
	var statFrames uint64
	var statCapNs int64
	var statNV12Ns int64
	var statEncNs int64
	appliedBitrate := cfg.Bitrate
	abrSupported := cfg.AdaptiveBitrate
	lastHealthLog := time.Now()
	lastTelemetryEmit := time.Now()
	var teleSeq uint32
	var winFrames uint64
	var winCapNs, winCapMaxNs, winEncNs, winEncMaxNs, winCreditWaitMaxNs int64
	var winHostGapMaxUs uint64
	var winNoNew uint32
	var winRPISent uint32
	var rpiTracker rpiRefTracker
	var creditWaitStarted time.Time
	var prevEncodedTsUs uint64
	var lastUDPStallRecovery time.Time
	var lastObservedUDPAcked uint64
	var consecutiveUDPStalls int

	loopTimer := time.NewTimer(time.Hour)
	stopAndDrainTimer(loopTimer)
	defer loopTimer.Stop()

	waitBriefly := func(d time.Duration) bool {
		if d <= 0 {
			return true
		}
		stopAndDrainTimer(loopTimer)
		loopTimer.Reset(d)
		select {
		case <-stopCh:
			stopAndDrainTimer(loopTimer)
			return false
		case err := <-sendErrCh:
			stopAndDrainTimer(loopTimer)
			hostLogf("%v", err)
			ch.Close(err.Error())
			return false
		case <-loopTimer.C:
			return true
		}
	}

	waitForCredit := func(wakeCh <-chan struct{}) bool {
		stopAndDrainTimer(loopTimer)
		loopTimer.Reset(16 * time.Millisecond)
		select {
		case <-stopCh:
			stopAndDrainTimer(loopTimer)
			return false
		case err := <-sendErrCh:
			stopAndDrainTimer(loopTimer)
			hostLogf("%v", err)
			ch.Close(err.Error())
			return false
		case <-wakeCh:
			stopAndDrainTimer(loopTimer)
			return true
		case <-loopTimer.C:
			return true
		}
	}

	// waitPacing returns false when the session is over. A keyframe request ends the wait early.
	waitPacing := func(d time.Duration) bool {
		if d <= 0 {
			return true
		}
		deadline := preciseNow() + d
		if sleep := d - pacingSpinMargin; sleep > 0 {
			stopAndDrainTimer(loopTimer)
			loopTimer.Reset(sleep)
			select {
			case <-stopCh:
				stopAndDrainTimer(loopTimer)
				return false
			case err := <-sendErrCh:
				stopAndDrainTimer(loopTimer)
				hostLogf("%v", err)
				ch.Close(err.Error())
				return false
			case <-keyframeWakeCh:
				stopAndDrainTimer(loopTimer)
				return true
			case <-loopTimer.C:
			}
		}
		running := true
		spinUntil(deadline, func() bool {
			select {
			case <-stopCh:
				running = false
				return true
			case err := <-sendErrCh:
				hostLogf("%v", err)
				ch.Close(err.Error())
				running = false
				return true
			case <-keyframeWakeCh:
				return true
			default:
				return false
			}
		})
		return running
	}

	recoveryBudget := newPipelineRecoveryBudget(3, 10*time.Second)
	reinitPipeline := func(reason string) bool {
		hostLogf("Seamlessly reinitializing capture/encoder (%s) without disconnecting", reason)
		encMu.Lock()
		oldEnc := enc
		enc = nil
		encMu.Unlock()
		if oldEnc != nil {
			oldEnc.Close()
		}
		capMu.Lock()
		oldCap := capturer
		capturer = nil
		dxgiCap = nil
		isDXGI = false
		capMu.Unlock()
		if oldCap != nil {
			oldCap.Close()
		}
		useGPUZeroCopy = false

		if !waitBriefly(150 * time.Millisecond) {
			return false
		}
		targetBitrate := appliedBitrate
		if targetBitrate <= 0 {
			targetBitrate = cfg.Bitrate
		}
		for attempt := 1; attempt <= 8; attempt++ {
			newCap, cerr := NewBestCapturerForDisplay(cfg.DisplayIndex, effectiveMaxW, effectiveMaxH, cfg.ForceGDI)
			if cerr == nil {
				newSrcW, newSrcH := newCap.SourceSize()
				newW, newH := newCap.Size()
				newDXGI, newIsDXGI := newCap.(*DXGICapturer)
				newEnc, newGPUZC, eerr := buildEncoderForCapturer(newDXGI, newIsDXGI, newW, newH, targetBitrate, wantHEVC.Load(), true)
				if eerr == nil && newEnc != nil {
					capMu.Lock()
					capturer = newCap
					dxgiCap = newDXGI
					isDXGI = newIsDXGI
					capMu.Unlock()
					encMu.Lock()
					enc = newEnc
					encMu.Unlock()
					useGPUZeroCopy = newGPUZC
					srcW, srcH = newSrcW, newSrcH
					w, h = newW, newH
					appliedBitrate = targetBitrate
					abrSupported = cfg.AdaptiveBitrate
					rpiTracker = rpiRefTracker{}
					rpiReqMu.Lock()
					pendingRPI = nil
					rpiReqMu.Unlock()
					syncUDPV2Caps(false)
					if newIsDXGI && newDXGI != nil {
						displayHz = newDXGI.DisplayHz()
						if cfg.SetInputDisplayBounds != nil {
							ox, oy := newDXGI.DesktopOrigin()
							cfg.SetInputDisplayBounds(ox, oy, newSrcW, newSrcH)
						}
					} else {
						displayHz = 0
					}
					pacer = newFramePacer(effectiveFPS, displayHz, newIsDXGI)
					pacer.Reset()
					pll.Reset()
					if wantCursor.Load() && newIsDXGI {
						attachLocalCursor(newDXGI)
					}
					streamInfo = newEnc.ShortSummary() + " · " + newCap.BackendName()
					hostLogf("Pipeline recovered (%s): %dx%d -> %dx%d | %s", reason, srcW, srcH, w, h, streamInfo)
					if cfg.OnStreamInfo != nil {
						cfg.OnStreamInfo(w, h, streamInfo)
					}
					needRecoveryIDR.Store(true)
					forceKeyPending.Store(true)
					newEnc.ForceKeyframe()
					gate.ResetForKeyframe()
					return true
				}
				hostLogf("Pipeline reinit attempt %d/8 encoder init failed: %v", attempt, eerr)
				newCap.Close()
			} else {
				hostLogf("Pipeline reinit attempt %d/8 capture init failed: %v", attempt, cerr)
			}
			if attempt < 8 && !waitBriefly(200*time.Millisecond) {
				return false
			}
		}
		return false
	}

	for {
		select {
		case <-stopCh:
			hostLogf("Stream loop stopping cleanly (framesEncoded=%d)", framesEncoded)
			return
		case err := <-sendErrCh:
			hostLogf("%v", err)
			ch.Close(err.Error())
			return
		default:
		}

		now := time.Now()
		currentUDPAcked := udpAckedCount.Load()
		if currentUDPAcked > lastObservedUDPAcked {
			lastObservedUDPAcked = currentUDPAcked
			consecutiveUDPStalls = 0
		}
		if udpEnabled.Load() {
			if oldest, ok := gate.OldestAge(now); ok && oldest >= 400*time.Millisecond &&
				(lastUDPStallRecovery.IsZero() || now.Sub(lastUDPStallRecovery) >= 400*time.Millisecond) {
				lastUDPStallRecovery = now
				consecutiveUDPStalls++
				if consecutiveUDPStalls >= 4 {
					hostLogf("8RUD stalled repeatedly (%d recoveries); falling back to reliable TCP video", consecutiveUDPStalls)
					consecutiveUDPStalls = 0
					disableUDP(true)
				} else {
					hostLogf("8RUD credit stall recovery #%d (oldest=%v); forcing TCP IDR keyframe", consecutiveUDPStalls, oldest.Round(time.Millisecond))
					needRecoveryIDR.Store(true)
					forceKeyPending.Store(true)
					wakeForKeyframe()
					gate.ResetForKeyframe()
				}
			}
		}
		if gate.OldestExpired(now) {
			hostLogf("Viewer ACK watchdog expired after 14s (framesEncoded=%d)", framesEncoded)
			ch.Close("viewer stopped acknowledging video")
			return
		}

		if now.Sub(lastHealthLog) >= 5*time.Second {
			fb, out, acked := gate.Stats()
			elapsed := now.Sub(lastHealthLog).Seconds()
			fps := 0.0
			if elapsed > 0 {
				fps = float64(statFrames) / elapsed
			}
			avgCapMs, avgNV12Ms, avgEncMs := 0.0, 0.0, 0.0
			if statFrames > 0 {
				inv := 1.0 / (float64(statFrames) * 1e6)
				avgCapMs = float64(statCapNs) * inv
				avgNV12Ms = float64(statNV12Ns) * inv
				avgEncMs = float64(statEncNs) * inv
			}
			_, _, _, lastAckRttMs, _, _ := abr.Snapshot()
			hostLogf("Stream status: fps=%.1f framesEncoded=%d cap=%.2fms nv12=%.2fms enc=%.2fms acked=%d outstanding=%d feedbackActive=%v udp=%v audio=%v backend=%s ackRtt=%.1fms bitrate=%.1fMbps",
				fps, framesEncoded, avgCapMs, avgNV12Ms, avgEncMs, acked, out, fb, udpEnabled.Load(), audioStarted.Load(), capturer.BackendName(), lastAckRttMs, float64(appliedBitrate)/1_000_000.0)
			statFrames, statCapNs, statNV12Ns, statEncNs = 0, 0, 0, 0
			lastHealthLog = now
		}

		if wantTelemetry.Load() && now.Sub(lastTelemetryEmit) >= time.Second {
			elapsed := now.Sub(lastTelemetryEmit).Seconds()
			lastTelemetryEmit = now
			_, out, _ := gate.Stats()
			_, _, _, lastAckRttMs, _, _ := abr.Snapshot()
			cwMaxNs := winCreditWaitMaxNs
			if !creditWaitStarted.IsZero() {
				if cur := now.Sub(creditWaitStarted).Nanoseconds(); cur > cwMaxNs {
					cwMaxNs = cur
				}
			}
			txStatsMu.Lock()
			tx := txStats
			txStats = hostTxWindowStats{}
			txStatsMu.Unlock()
			capMu.Lock()
			gpuPrio := isDXGI && dxgiCap != nil && dxgiCap.GPUPriorityRaised()
			capMu.Unlock()

			round1 := func(v float64) float64 { return math.Round(v*10) / 10 }
			fps := 0.0
			if elapsed > 0 {
				fps = float64(winFrames) / elapsed
			}
			capAvgMs, encAvgMs := 0.0, 0.0
			if winFrames > 0 {
				inv := 1.0 / (float64(winFrames) * 1e6)
				capAvgMs = float64(winCapNs) * inv
				encAvgMs = float64(winEncNs) * inv
			}
			allowIn := cfg.AllowInput
			var keysRx, inErr uint32
			if cfg.InputTelemetrySnapshot != nil {
				allowIn, keysRx, inErr = cfg.InputTelemetrySnapshot()
			}
			var rtxSent uint32
			udpSenderMu.Lock()
			if udpSender != nil {
				rtxSent, _ = udpSender.DrainV2Stats()
			}
			udpSenderMu.Unlock()
			encMu.Lock()
			encDirect := enc != nil && enc.IsDirectNVENC()
			encMu.Unlock()
			var nvencErr string
			if !encDirect && nvencFallbackCode != "" {
				nvencErr = nvencFallbackCode
			}
			var vsyncAdjUs int32
			var vsyncLock bool
			if !pacer.VBlankLocked() {
				_, vsyncAdjUs, vsyncLock = pll.Adjustment(now)
			}
			teleSeq++
			sample := HostTelemetrySample{
				V:               1,
				Seq:             teleSeq,
				FPS:             round1(fps),
				CapAvgMs:        round1(capAvgMs),
				CapMaxMs:        round1(float64(winCapMaxNs) / 1e6),
				EncAvgMs:        round1(encAvgMs),
				EncMaxMs:        round1(float64(winEncMaxNs) / 1e6),
				SendMaxMs:       round1(float64(tx.sendMaxNs) / 1e6),
				CreditWaitMaxMs: round1(float64(cwMaxNs) / 1e6),
				HostGapMaxMs:    round1(float64(winHostGapMaxUs) / 1e3),
				AckRttMs:        round1(lastAckRttMs),
				Out:             out,
				BrMbps:          round1(float64(appliedBitrate) / 1_000_000.0),
				UDP:             udpEnabled.Load(),
				GPUPrio:         gpuPrio,
				NoNew:           winNoNew,
				IDRSent:         tx.idrSent,
				IDRSkip:         tx.idrSkip,
				UDPPkts:         tx.udpPkts,
				UDPMaxDg:        tx.udpMaxDg,
				MaxKB:           (tx.maxFrameBytes + 1023) / 1024,
				AllowIn:         allowIn,
				KeysRx:          keysRx,
				InErr:           inErr,
				DispHz:          round1(displayHz),
				VBlankLock:      pacer.VBlankLocked(),
				UDPV2:           udpEnabled.Load() && udpV2Caps.Load() != 0,
				RtxSent:         rtxSent,
				EncDirect:       encDirect,
				NvencErr:        nvencErr,
				RpiSent:         winRPISent,
				VsyncAdjUs:      vsyncAdjUs,
				VsyncLock:       vsyncLock,
			}
			winFrames, winCapNs, winCapMaxNs, winEncNs, winEncMaxNs, winCreditWaitMaxNs, winHostGapMaxUs, winNoNew, winRPISent = 0, 0, 0, 0, 0, 0, 0, 0, 0
			if payload, terr := EncodeHostTelemetrySample(sample); terr == nil {
				enqueueSide(payload)
			}
		}

		// Drop only unencoded frames when credits or the 1-slot sender handoff are full.
		if full, wakeCh := gate.IsFullAndWakeCh(); full {
			if creditWaitStarted.IsZero() {
				creditWaitStarted = now
			}
			if !waitForCredit(wakeCh) {
				return
			}
			continue
		}
		if !creditWaitStarted.IsZero() {
			if cw := now.Sub(creditWaitStarted).Nanoseconds(); cw > winCreditWaitMaxNs {
				winCreditWaitMaxNs = cw
			}
			creditWaitStarted = time.Time{}
		}
		if len(sendCh) >= cap(sendCh) {
			if !waitBriefly(time.Millisecond) {
				return
			}
			continue
		}

		if !pacer.VBlankLocked() {
			adj, _, _ := pll.Adjustment(time.Now())
			pacer.SetPhaseOffset(adj)
		} else {
			pacer.SetPhaseOffset(0)
		}
		if rem := pacer.WaitDuration(preciseTime()); rem > 0 {
			if !waitPacing(rem) {
				return
			}
		}

		iterStart := time.Now()
		tsUs := uint64(iterStart.Sub(started).Microseconds())
		if tsUs <= lastTs {
			tsUs = lastTs + 1
		}
		lastTs = tsUs

		if abrSupported {
			if desired := abr.CurrentBitrate(); desired != appliedBitrate {
				if enc.SetBitrate(desired) {
					_, tier, maxTier, lastRtt, ema, _ := abr.Snapshot()
					hostLogf("Adaptive bitrate: %.1f Mbps -> %.1f Mbps (tier %d/%d, ackRtt=%.1fms ema=%.1fms)",
						float64(appliedBitrate)/1_000_000.0, float64(desired)/1_000_000.0, tier, maxTier, lastRtt, ema)
					appliedBitrate = desired
					udpSenderMu.Lock()
					if udpSender != nil {
						udpSender.SetTargetBitrate(desired)
					}
					udpSenderMu.Unlock()
				} else {
					abrSupported = false
					hostLogf("Adaptive bitrate disabled: encoder rejected dynamic bitrate update")
				}
			}
		}

		var pkts []VideoPacket
		var capNs, nv12Ns, encNs int64
		var err error
		var frameIsRPIRecovery bool
		var rpiReq *rpiRequest
		rpiReqMu.Lock()
		if pendingRPI != nil {
			rpiReq = pendingRPI
			pendingRPI = nil
		}
		rpiReqMu.Unlock()
		if rpiReq != nil && !forceKeyPending.Load() && !needRecoveryIDR.Load() {
			invalTs, stale, ok := rpiTracker.PlanInvalidation(rpiReq.lastCleanTsUs, rpiReq.lostFrameID)
			if stale {
				// Older GOP already retired; ignore cleanly without forcing a redundant IDR.
			} else if ok && enc.SupportsRPI() {
				if ierr := enc.InvalidateRefFrames(invalTs); ierr == nil {
					frameIsRPIRecovery = true
					winRPISent++
					hostLogf("8RU2 RPI invalidated %d ref frame(s) after cleanTs=%d (no IDR)", len(invalTs), rpiReq.lastCleanTsUs)
				} else {
					hostLogf("8RU2 RPI invalidate failed (%v); failing closed to IDR", ierr)
					needRecoveryIDR.Store(true)
					forceKeyPending.Store(true)
					gate.ResetForKeyframe()
				}
			} else {
				needRecoveryIDR.Store(true)
				forceKeyPending.Store(true)
				gate.ResetForKeyframe()
			}
		}
		forceFrame := !gotFirstPacket || forceKeyPending.Load() || needRecoveryIDR.Load() || frameIsRPIRecovery
		capTimeoutMs := uint32(16)
		if effectiveFPS > 60 {
			capTimeoutMs = 8
		}
		if gotFirstPacket && (forceKeyPending.Load() || needRecoveryIDR.Load() || frameIsRPIRecovery) {
			capTimeoutMs = 2
		}
		if useGPUZeroCopy && isDXGI && enc.IsDirectNVENC() {
			slot, cns, cerr := dxgiCap.CaptureNextNV12Slot(capTimeoutMs, forceFrame)
			if cerr != nil {
				if cerr == errNoNewFrame {
					winNoNew++
					if time.Since(iterStart) < 2*time.Millisecond {
						if !waitBriefly(time.Millisecond) {
							return
						}
					}
					continue
				}
				if errors.Is(cerr, errCaptureRecovering) {
					if !waitBriefly(25 * time.Millisecond) {
						return
					}
					continue
				}
				if errors.Is(cerr, errDisplayModeChanged) {
					if reinitPipeline(cerr.Error()) {
						continue
					}
					hostLogf("Capture error (NVENC): %v", cerr)
					ch.Close("capture error: " + cerr.Error())
					return
				}
				if gotFirstPacket && recoveryBudget.Allow(time.Now()) {
					if reinitPipeline("capture error: " + cerr.Error()) {
						continue
					}
				}
				hostLogf("Capture error (NVENC): %v", cerr)
				ch.Close("capture error: " + cerr.Error())
				return
			}
			capNs = cns
			pacer.OnFrameCaptured(preciseTime())
			if forceKeyPending.Swap(false) {
				enc.ForceKeyframe()
			}
			tEnc := time.Now()
			pkts, err = enc.EncodeNV12Slot(slot, tsUs, durationUs)
			encNs = time.Since(tEnc).Nanoseconds()
			if err != nil && !gotFirstPacket {
				firstFrameErr := nvencErrorCode(err)
				hostLogf("Direct NVENC failed before first frame (%v); falling back to Media Foundation MFT", err)
				encMu.Lock()
				enc.Close()
				enc = nil
				encMu.Unlock()
				dxgiCap.DisableGPUZeroCopy()
				useGPUZeroCopy = false
				newEnc, newGPUZC, nerr := buildEncoderForCapturer(dxgiCap, isDXGI, w, h, cfg.Bitrate, wantHEVC.Load(), false)
				nvencFallbackCode = firstFrameErr
				if nerr != nil || newEnc == nil {
					hostLogf("MFT fallback encoder init failed: %v", nerr)
					ch.Close("video encoder failed: " + fmt.Sprint(nerr))
					return
				}
				encMu.Lock()
				enc = newEnc
				encMu.Unlock()
				useGPUZeroCopy = newGPUZC
				appliedBitrate = cfg.Bitrate
				abrSupported = cfg.AdaptiveBitrate
				syncUDPV2Caps(false)
				streamInfo = enc.ShortSummary() + " · " + capturer.BackendName()
				if cfg.OnStreamInfo != nil {
					cfg.OnStreamInfo(w, h, streamInfo)
				}
				enc.ForceKeyframe()
				continue
			}
		} else if useGPUZeroCopy && isDXGI && enc.IsZeroCopyGPU() {
			sample, cns, cerr := dxgiCap.CaptureNextGPU(capTimeoutMs, forceFrame, tsUs, durationUs)
			if cerr != nil {
				if cerr == errNoNewFrame {
					winNoNew++
					if time.Since(iterStart) < 2*time.Millisecond {
						if !waitBriefly(time.Millisecond) {
							return
						}
					}
					continue
				}
				if errors.Is(cerr, errCaptureRecovering) {
					if !waitBriefly(25 * time.Millisecond) {
						return
					}
					continue
				}
				if errors.Is(cerr, errDisplayModeChanged) {
					if reinitPipeline(cerr.Error()) {
						continue
					}
					hostLogf("Capture error (GPU): %v", cerr)
					ch.Close("capture error: " + cerr.Error())
					return
				}
				if gotFirstPacket && recoveryBudget.Allow(time.Now()) {
					if reinitPipeline("capture error: " + cerr.Error()) {
						continue
					}
				}
				hostLogf("Capture error (GPU): %v", cerr)
				ch.Close("capture error: " + cerr.Error())
				return
			}
			capNs = cns
			pacer.OnFrameCaptured(preciseTime())
			if forceKeyPending.Swap(false) {
				enc.ForceKeyframe()
			}
			tEnc := time.Now()
			pkts, err = enc.EncodeSample(sample, tsUs, durationUs)
			comRelease(sample)
			encNs = time.Since(tEnc).Nanoseconds()
			if err != nil && !gotFirstPacket {
				failedHEVC := enc.Codec() == CodecHEVC
				encMu.Lock()
				enc.Close()
				enc = nil
				encMu.Unlock()
				dxgiCap.DisableGPUZeroCopy()
				useGPUZeroCopy = false
				var newEnc *MFH264Encoder
				var nerr error
				if failedHEVC {
					hostLogf("GPU zero-copy HEVC encoder failed before first frame (%v); trying CPU NV12 HW HEVC", err)
					newEnc, nerr = NewMFEncoder(w, h, effectiveFPS, cfg.Bitrate, CodecHEVC, cfg.Profile, nil, false, strictHEVC)
					if nerr != nil {
						hostLogf("CPU NV12 HW HEVC fallback failed (%v); falling back to CPU NV12 H.264", nerr)
						newEnc, nerr = NewMFH264EncoderWithOptions(w, h, effectiveFPS, cfg.Bitrate, cfg.Profile, false)
					}
				} else {
					hostLogf("GPU zero-copy encoder failed before first frame (%v); falling back to CPU NV12 H.264", err)
					newEnc, nerr = NewMFH264EncoderWithOptions(w, h, effectiveFPS, cfg.Bitrate, cfg.Profile, false)
				}
				if nerr != nil {
					hostLogf("CPU NV12 fallback encoder init failed: %v", nerr)
					ch.Close("video encoder failed: " + nerr.Error())
					return
				}
				encMu.Lock()
				enc = newEnc
				encMu.Unlock()
				appliedBitrate = cfg.Bitrate
				abrSupported = cfg.AdaptiveBitrate
				syncUDPV2Caps(false)
				streamInfo = enc.ShortSummary() + " · " + capturer.BackendName()
				if cfg.OnStreamInfo != nil {
					cfg.OnStreamInfo(w, h, streamInfo)
				}
				enc.ForceKeyframe()
				continue
			}
		} else {
			var nv12 []byte
			nv12, capNs, nv12Ns, err = capturer.CaptureNext(capTimeoutMs, forceFrame)
			if err != nil {
				if err == errNoNewFrame {
					winNoNew++
					if time.Since(iterStart) < 2*time.Millisecond {
						if !waitBriefly(time.Millisecond) {
							return
						}
					}
					continue
				}
				if errors.Is(err, errCaptureRecovering) {
					if !waitBriefly(25 * time.Millisecond) {
						return
					}
					continue
				}
				if errors.Is(err, errDisplayModeChanged) {
					if reinitPipeline(err.Error()) {
						continue
					}
					hostLogf("Capture error: %v", err)
					ch.Close("capture error: " + err.Error())
					return
				}
				if gotFirstPacket && recoveryBudget.Allow(time.Now()) {
					if reinitPipeline("capture error: " + err.Error()) {
						continue
					}
				}
				hostLogf("Capture error: %v", err)
				ch.Close("capture error: " + err.Error())
				return
			}
			pacer.OnFrameCaptured(preciseTime())
			if forceKeyPending.Swap(false) {
				enc.ForceKeyframe()
			}

			tEnc := time.Now()
			pkts, err = enc.Encode(nv12, tsUs, durationUs)
			if err != nil && !gotFirstPacket {
				if mf, ok := enc.(*MFH264Encoder); ok && mf.isHardware {
					hostLogf("Hardware encoder failed before first frame (%v); falling back to software CMSH264EncoderMFT", err)
					encMu.Lock()
					enc.Close()
					enc = nil
					encMu.Unlock()
					newEnc, nerr := NewMFH264EncoderWithOptions(w, h, effectiveFPS, cfg.Bitrate, cfg.Profile, true)
					if nerr != nil {
						hostLogf("Software fallback encoder init failed: %v", nerr)
						ch.Close("H.264 encoder failed: " + nerr.Error())
						return
					}
					encMu.Lock()
					enc = newEnc
					encMu.Unlock()
					appliedBitrate = cfg.Bitrate
					abrSupported = cfg.AdaptiveBitrate
					syncUDPV2Caps(false)
					streamInfo = enc.ShortSummary() + " · " + capturer.BackendName()
					if cfg.OnStreamInfo != nil {
						cfg.OnStreamInfo(w, h, streamInfo)
					}
					enc.ForceKeyframe()
					tEnc = time.Now()
					pkts, err = enc.Encode(nv12, tsUs, durationUs)
				}
			}
			encNs = time.Since(tEnc).Nanoseconds()
		}
		if err != nil {
			if gotFirstPacket && recoveryBudget.Allow(time.Now()) {
				if reinitPipeline("encode error: " + err.Error()) {
					continue
				}
			}
			hostLogf("Encode error: %v", err)
			ch.Close("encode error: " + err.Error())
			return
		}
		framesEncoded++
		statFrames++
		statCapNs += capNs
		statNV12Ns += nv12Ns
		statEncNs += encNs
		winFrames++
		winCapNs += capNs
		if capNs > winCapMaxNs {
			winCapMaxNs = capNs
		}
		winEncNs += encNs
		if encNs > winEncMaxNs {
			winEncMaxNs = encNs
		}
		if prevEncodedTsUs > 0 && tsUs > prevEncodedTsUs {
			gapUs := tsUs - prevEncodedTsUs
			if gapUs > winHostGapMaxUs {
				winHostGapMaxUs = gapUs
			}
			pll.ObserveFrameInterval(time.Duration(gapUs)*time.Microsecond, time.Now())
		}
		prevEncodedTsUs = tsUs

		if len(pkts) == 0 {
			continue
		}
		gotFirstPacket = true
		for i := range pkts {
			rpiTracker.RecordEncoded(pkts[i].TimestampUs, pkts[i].IsKeyframe)
		}

		// Never drop encoded dependent P-frames once fed to the encoder.
		select {
		case sendCh <- encodedFrameBatch{pkts: pkts, rpiRecovery: frameIsRPIRecovery}:
		case <-stopCh:
			hostLogf("Stream loop stopping cleanly (framesEncoded=%d)", framesEncoded)
			return
		case err := <-sendErrCh:
			hostLogf("%v", err)
			ch.Close(err.Error())
			return
		}
	}
}

func waitCapPings(stopCh <-chan struct{}, hevcArrivedCh <-chan struct{}, wantHEVC *atomic.Bool, codecMode string, forceSW bool) bool {
	if codecMode == "h264" || forceSW {
		t := time.NewTimer(50 * time.Millisecond)
		defer t.Stop()
		select {
		case <-stopCh:
			return false
		case <-t.C:
			return true
		}
	}
	if wantHEVC.Load() {
		return true
	}
	t := time.NewTimer(200 * time.Millisecond)
	defer t.Stop()
	select {
	case <-stopCh:
		return false
	case <-hevcArrivedCh:
		return true
	case <-t.C:
		return true
	}
}

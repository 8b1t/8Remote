//go:build windows

package main

import (
	"bufio"
	"fmt"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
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
	procTimeBeginPeriod         = modWinmm.NewProc("timeBeginPeriod")
	procTimeEndPeriod           = modWinmm.NewProc("timeEndPeriod")
	consoleANSI                 bool
)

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

	capturer, err := NewBestCapturer(cfg.MaxWidth, cfg.MaxHeight, cfg.ForceGDI)
	if err != nil {
		hostLogf("Screen capture init failed: %v", err)
		ch.Close("screen capture failed: " + err.Error())
		return
	}
	defer capturer.Close()

	srcW, srcH := capturer.SourceSize()
	w, h := capturer.Size()
	hostLogf("Screen capture ready (%s): %dx%d -> %dx%d", capturer.BackendName(), srcW, srcH, w, h)

	enc, err := NewMFH264EncoderWithOptions(w, h, cfg.FPS, cfg.Bitrate, cfg.Profile, cfg.ForceSW)
	if err != nil {
		hostLogf("Media Foundation H.264 encoder init failed: %v", err)
		ch.Close("H.264 encoder failed: " + err.Error())
		return
	}
	defer func() {
		if enc != nil {
			enc.Close()
		}
	}()

	streamInfo := capturer.BackendName() + " · " + enc.ShortSummary()
	hostLogf("Media Foundation H.264 encoder ready: %s | capture=%s | streaming %dx%d @ %d fps (%d Mbps)",
		enc.Summary(), capturer.BackendName(), w, h, cfg.FPS, cfg.Bitrate/1_000_000)
	if cfg.OnStreamInfo != nil {
		cfg.OnStreamInfo(w, h, streamInfo)
	}
	enc.ForceKeyframe()

	creditWindow := 3
	if cfg.FPS > 60 {
		creditWindow = 4
	}
	gate := NewVideoFeedbackGate(creditWindow)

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
				if err := gate.Acknowledge(ts, time.Now()); err != nil {
					hostLogf("Invalid decoded video ACK (ts=%d): %v", ts, err)
					ch.Close("invalid decoded video acknowledgement")
				}
			},
		)
	}

	sendCh := make(chan []VideoPacket, 1)
	sendErrCh := make(chan error, 1)
	var senderWG sync.WaitGroup
	senderWG.Add(1)
	go func() {
		defer senderWG.Done()
		var framesSent uint64
		var loggedFirstFrame bool
		var lastGUIUpdate time.Time
		defer func() {
			hostLogf("Stream sender exiting (framesSent=%d)", framesSent)
		}()
		for {
			select {
			case <-stopCh:
				return
			case pkts, ok := <-sendCh:
				if !ok {
					return
				}
				for i := range pkts {
					pkt := pkts[i]
					if err := gate.WaitAndSend(&pkt, stopCh, func(raw []byte) error {
						return ch.SendMessage(MsgTypeVideo, raw)
					}); err != nil {
						select {
						case sendErrCh <- fmt.Errorf("send video frame error (ts=%d framesSent=%d): %w", pkt.TimestampUs, framesSent, err):
						default:
						}
						return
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
						hostLogf("First H.264 frame sent: %dx%d key=%v avcc=%d B paramSets=%d ts=%d",
							pkt.Width, pkt.Height, pkt.IsKeyframe, len(pkt.AVCC), len(pkt.ParameterSets), pkt.TimestampUs)
						if cfg.OnFramesSent != nil {
							lastGUIUpdate = now
							cfg.OnFramesSent(framesSent)
						}
					} else if cfg.OnFramesSent != nil && now.Sub(lastGUIUpdate) >= 250*time.Millisecond {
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

	minInterval := streamMinInterval(cfg.FPS)
	durationUs := uint64((time.Second / time.Duration(cfg.FPS)) / time.Microsecond)
	started := time.Now()
	var lastTs uint64
	var lastFrameStart time.Time
	var framesEncoded uint64
	var gotFirstPacket bool
	var statFrames uint64
	var statCapNs int64
	var statNV12Ns int64
	var statEncNs int64
	lastHealthLog := time.Now()

	waitBriefly := func(d time.Duration) bool {
		timer := time.NewTimer(d)
		defer timer.Stop()
		select {
		case <-stopCh:
			return false
		case err := <-sendErrCh:
			hostLogf("%v", err)
			ch.Close(err.Error())
			return false
		case <-timer.C:
			return true
		}
	}

	waitForCredit := func() bool {
		timer := time.NewTimer(16 * time.Millisecond)
		defer timer.Stop()
		select {
		case <-stopCh:
			return false
		case err := <-sendErrCh:
			hostLogf("%v", err)
			ch.Close(err.Error())
			return false
		case <-gate.WakeCh():
			return true
		case <-timer.C:
			return true
		}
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
		if gate.OldestExpired(now) {
			hostLogf("Viewer ACK watchdog expired after 3s (framesEncoded=%d)", framesEncoded)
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
			hostLogf("Stream status: fps=%.1f framesEncoded=%d cap=%.2fms nv12=%.2fms enc=%.2fms acked=%d outstanding=%d feedbackActive=%v backend=%s",
				fps, framesEncoded, avgCapMs, avgNV12Ms, avgEncMs, acked, out, fb, capturer.BackendName())
			statFrames, statCapNs, statNV12Ns, statEncNs = 0, 0, 0, 0
			lastHealthLog = now
		}

		// Drop only unencoded frames when credits or the 1-slot sender handoff are full.
		if gate.IsFull() {
			if !waitForCredit() {
				return
			}
			continue
		}
		if len(sendCh) >= cap(sendCh) {
			if !waitBriefly(time.Millisecond) {
				return
			}
			continue
		}

		if !lastFrameStart.IsZero() {
			if rem := minInterval - time.Since(lastFrameStart); rem > 0 {
				if !waitBriefly(rem) {
					return
				}
			}
		}

		iterStart := time.Now()
		nv12, capNs, nv12Ns, err := capturer.CaptureNext(16, !gotFirstPacket)
		if err != nil {
			if err == errNoNewFrame {
				if time.Since(iterStart) < 2*time.Millisecond {
					if !waitBriefly(4 * time.Millisecond) {
						return
					}
				}
				continue
			}
			hostLogf("Capture error: %v", err)
			ch.Close("capture error: " + err.Error())
			return
		}
		lastFrameStart = iterStart

		tsUs := uint64(iterStart.Sub(started).Microseconds())
		if tsUs <= lastTs {
			tsUs = lastTs + 1
		}
		lastTs = tsUs

		tEnc := time.Now()
		pkts, err := enc.Encode(nv12, tsUs, durationUs)
		if err != nil && framesEncoded == 0 && enc.isHardware {
			hostLogf("Hardware encoder failed on first frame (%v); falling back to software CMSH264EncoderMFT", err)
			enc.Close()
			enc = nil
			enc, err = NewMFH264EncoderWithOptions(w, h, cfg.FPS, cfg.Bitrate, cfg.Profile, true)
			if err != nil {
				hostLogf("Software fallback encoder init failed: %v", err)
				ch.Close("H.264 encoder failed: " + err.Error())
				return
			}
			streamInfo = capturer.BackendName() + " · " + enc.ShortSummary()
			if cfg.OnStreamInfo != nil {
				cfg.OnStreamInfo(w, h, streamInfo)
			}
			enc.ForceKeyframe()
			tEnc = time.Now()
			pkts, err = enc.Encode(nv12, tsUs, durationUs)
		}
		encNs := time.Since(tEnc).Nanoseconds()
		if err != nil {
			hostLogf("Encode error: %v", err)
			ch.Close("encode error: " + err.Error())
			return
		}
		framesEncoded++
		statFrames++
		statCapNs += capNs
		statNV12Ns += nv12Ns
		statEncNs += encNs

		if len(pkts) == 0 {
			continue
		}
		gotFirstPacket = true

		// Never drop encoded dependent P-frames once fed to the encoder.
		select {
		case sendCh <- pkts:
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

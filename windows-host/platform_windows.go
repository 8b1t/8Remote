//go:build windows

package main

import (
	"bufio"
	"fmt"
	"os"
	"runtime"
	"runtime/debug"
	"syscall"
	"time"
	"unsafe"
)

var (
	modKernel32            = syscall.NewLazyDLL("kernel32.dll")
	procGetStdHandle       = modKernel32.NewProc("GetStdHandle")
	procGetConsoleMode     = modKernel32.NewProc("GetConsoleMode")
	procSetConsoleMode          = modKernel32.NewProc("SetConsoleMode")
	procSetConsoleOutputCP      = modKernel32.NewProc("SetConsoleOutputCP")
	procSetThreadExecutionState = modKernel32.NewProc("SetThreadExecutionState")
	procAttachConsole           = modKernel32.NewProc("AttachConsole")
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

func runLiveStreamLoop(cfg HostConfig, ch *HostChannel, stopCh <-chan struct{}) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	defer func() {
		if r := recover(); r != nil {
			hostLogf("PANIC in stream loop: %v\n%s", r, string(debug.Stack()))
			ch.Close(fmt.Sprintf("internal panic: %v", r))
		}
	}()

	capturer, err := NewScreenCapturer(cfg.MaxWidth, cfg.MaxHeight)
	if err != nil {
		hostLogf("Screen capture init failed: %v", err)
		ch.Close("screen capture failed: " + err.Error())
		return
	}
	defer capturer.Close()

	srcW, srcH := capturer.SourceSize()
	w, h := capturer.Size()
	hostLogf("Screen capture ready: %dx%d -> %dx%d", srcW, srcH, w, h)

	enc, err := NewMFH264Encoder(w, h, cfg.FPS, cfg.Bitrate, cfg.Profile)
	if err != nil {
		hostLogf("Media Foundation H.264 encoder init failed: %v", err)
		ch.Close("H.264 encoder failed: " + err.Error())
		return
	}
	defer enc.Close()

	hostLogf("Media Foundation H.264 encoder ready: %s | streaming %dx%d @ %d fps (%d Mbps)",
		enc.Summary(), w, h, cfg.FPS, cfg.Bitrate/1_000_000)
	if cfg.OnStreamInfo != nil {
		cfg.OnStreamInfo(w, h, enc.Summary())
	}
	enc.ForceKeyframe()

	gate := NewVideoFeedbackGate(3)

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
				hostLogf("8RVF video feedback accepted (3-frame credit window active)")
			},
			func(ts uint64) {
				if err := gate.Acknowledge(ts, time.Now()); err != nil {
					hostLogf("Invalid decoded video ACK (ts=%d): %v", ts, err)
					ch.Close("invalid decoded video acknowledgement")
				}
			},
		)
	}

	interval := time.Second / time.Duration(cfg.FPS)
	durationUs := uint64(interval / time.Microsecond)
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	started := time.Now()
	var lastTs uint64
	var framesSent uint64
	var loggedFirstFrame bool
	lastHealthLog := time.Now()
	var lastGUIUpdate time.Time

	for {
		select {
		case <-stopCh:
			hostLogf("Stream loop stopping cleanly (framesSent=%d)", framesSent)
			return
		case now := <-ticker.C:
			if gate.OldestExpired(now) {
				hostLogf("Viewer ACK watchdog expired after 3s (framesSent=%d)", framesSent)
				ch.Close("viewer stopped acknowledging video")
				return
			}
			if gate.IsFull() {
				continue
			}

			nv12, err := capturer.CaptureNV12()
			if err != nil {
				hostLogf("Capture error: %v", err)
				ch.Close("capture error: " + err.Error())
				return
			}
			tsUs := uint64(now.Sub(started).Microseconds())
			if tsUs <= lastTs {
				tsUs = lastTs + 1
			}
			lastTs = tsUs

			pkts, err := enc.Encode(nv12, tsUs, durationUs)
			if err != nil {
				hostLogf("Encode error: %v", err)
				ch.Close("encode error: " + err.Error())
				return
			}
			for i := range pkts {
				pkt := pkts[i]
				if err := gate.WaitAndSend(&pkt, stopCh, func(raw []byte) error {
					return ch.SendMessage(MsgTypeVideo, raw)
				}); err != nil {
					hostLogf("Send video frame error (ts=%d framesSent=%d): %v", pkt.TimestampUs, framesSent, err)
					ch.Close(err.Error())
					return
				}
				select {
				case <-stopCh:
					return
				default:
				}
				framesSent++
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

			if now.Sub(lastHealthLog) >= 5*time.Second {
				fb, out, acked := gate.Stats()
				hostLogf("Stream status: framesSent=%d acked=%d outstanding=%d feedbackActive=%v",
					framesSent, acked, out, fb)
				lastHealthLog = now
			}
		}
	}
}

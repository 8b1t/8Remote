//go:build !windows

package main

import (
	"fmt"
	"os"
	"time"
)

type WindowsInput struct{}

func NewWindowsInput() *WindowsInput { return &WindowsInput{} }
func (w *WindowsInput) Apply(InputMessage) {}
func (w *WindowsInput) ReleaseAll()                          {}
func (w *WindowsInput) SetDisplayBounds(left, top, width, height int) {}
func (w *WindowsInput) ResetDisplayBounds()                  {}
func (w *WindowsInput) SendInputErrors() uint64              { return 0 }

func preparePlatformConsole()           {}
func pauseBeforeExitOnWindows(HostConfig) {}

func consoleSupportsANSI() bool {
	fi, err := os.Stdout.Stat()
	return err == nil && (fi.Mode()&os.ModeCharDevice) != 0
}

func newPlatformKeepAwake(enabled bool) (*KeepAwake, error) {
	return startKeepAwake(enabled, nil)
}

// Non-Windows fallback streams an external Annex-B H.264 fixture (--test-annexb) for live Go<->Swift CI interop on macOS.
func runLiveStreamLoop(cfg HostConfig, ch *HostChannel, stopCh <-chan struct{}) {
	gate := NewVideoFeedbackGate(3)
	if cfg.HookStreamControls != nil {
		cfg.HookStreamControls(
			func() {
				if err := gate.AcceptFeedback(func() error {
					return ch.SendMessage(MsgTypeStatus, VideoFeedback{Kind: FeedbackAccepted}.Encode())
				}); err != nil {
					ch.Close("video feedback handshake failed")
				}
			},
			func(ts uint64) {
				if err := gate.Acknowledge(ts, time.Now()); err != nil {
					ch.Close("invalid decoded video acknowledgement")
				}
			},
		)
	}
	if cfg.TestAnnexBPath == "" {
		<-stopCh
		return
	}
	raw, err := os.ReadFile(cfg.TestAnnexBPath)
	if err != nil {
		ch.Close("could not read test Annex-B stream: " + err.Error())
		return
	}
	var packer H264Packer
	tsUs := uint64(100_000)
	pkt, ok, err := packer.Pack(raw, uint16(cfg.TestWidth), uint16(cfg.TestHeight), tsUs, true)
	if err != nil || !ok {
		ch.Close(fmt.Sprintf("could not pack test Annex-B: ok=%v err=%v", ok, err))
		return
	}
	if err := gate.WaitAndSend(&pkt, stopCh, func(wire []byte) error {
		return ch.SendMessage(MsgTypeVideo, wire)
	}); err != nil {
		ch.Close(err.Error())
		return
	}
	select {
	case <-stopCh:
	case <-time.After(15 * time.Second):
	}
}

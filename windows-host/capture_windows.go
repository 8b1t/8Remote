//go:build windows

package main

import (
	"errors"
	"fmt"
	"syscall"
	"time"
	"unsafe"
)

var (
	errNoNewFrame         = errors.New("no new desktop frame")
	errDisplayModeChanged = errors.New("display mode changed")
	errCaptureRecovering  = errors.New("capture recovering")
)

type DesktopCapturer interface {
	Size() (int, int)
	SourceSize() (int, int)
	BackendName() string
	CaptureNext(timeoutMs uint32, forceFrame bool) (nv12 []byte, captureNs int64, nv12Ns int64, err error)
	Close()
}

var (
	modUser32 = syscall.NewLazyDLL("user32.dll")
	modGdi32  = syscall.NewLazyDLL("gdi32.dll")

	procSetProcessDpiAwarenessContext = modUser32.NewProc("SetProcessDpiAwarenessContext")
	procSetProcessDPIAware            = modUser32.NewProc("SetProcessDPIAware")
	procGetSystemMetrics              = modUser32.NewProc("GetSystemMetrics")
	procGetDC                         = modUser32.NewProc("GetDC")
	procReleaseDC                     = modUser32.NewProc("ReleaseDC")

	procCreateCompatibleDC = modGdi32.NewProc("CreateCompatibleDC")
	procDeleteDC           = modGdi32.NewProc("DeleteDC")
	procCreateDIBSection   = modGdi32.NewProc("CreateDIBSection")
	procSelectObject       = modGdi32.NewProc("SelectObject")
	procDeleteObject       = modGdi32.NewProc("DeleteObject")
	procBitBlt             = modGdi32.NewProc("BitBlt")
)

const (
	smCxScreen = 0
	smCyScreen = 1

	dibRGBColors = 0
	biRGB        = 0
	srcCopy      = 0x00CC0020
	captureBlt   = 0x40000000
)

type bitmapInfoHeader struct {
	biSize          uint32
	biWidth         int32
	biHeight        int32
	biPlanes        uint16
	biBitCount      uint16
	biCompression   uint32
	biSizeImage     uint32
	biXPelsPerMeter int32
	biYPelsPerMeter int32
	biClrUsed       uint32
	biClrImportant  uint32
}

type bitmapInfo struct {
	bmiHeader bitmapInfoHeader
	bmiColors [1]uint32
}

func EnablePerMonitorDPIAwareness() {
	// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (DPI_AWARENESS_CONTEXT)-4
	const perMonitorAwareV2 = ^uintptr(3)
	if procSetProcessDpiAwarenessContext.Find() == nil {
		r, _, _ := procSetProcessDpiAwarenessContext.Call(perMonitorAwareV2)
		if r != 0 {
			return
		}
	}
	if procSetProcessDPIAware.Find() == nil {
		_, _, _ = procSetProcessDPIAware.Call()
	}
}

func PrimaryScreenSize() (int, int) {
	w, _, _ := procGetSystemMetrics.Call(smCxScreen)
	h, _, _ := procGetSystemMetrics.Call(smCyScreen)
	return int(w), int(h)
}

type ScreenCapturer struct {
	srcW, srcH int
	dstW, dstH int
	screenDC   uintptr
	memDC      uintptr
	bitmap     uintptr
	oldObj     uintptr
	bits       unsafe.Pointer
	bgraLen int
	conv    *NV12Converter
	nv12Buf []byte
}

func NewScreenCapturer(maxW, maxH int) (*ScreenCapturer, error) {
	srcW, srcH := PrimaryScreenSize()
	if srcW < 2 || srcH < 2 {
		return nil, errors.New("could not query primary screen size")
	}
	dstW, dstH := OutputSize(srcW, srcH, maxW, maxH)
	if dstW < 2 || dstH < 2 {
		return nil, errors.New("invalid capture output dimensions")
	}

	screenDC, _, _ := procGetDC.Call(0)
	if screenDC == 0 {
		return nil, errors.New("GetDC(0) failed")
	}
	memDC, _, _ := procCreateCompatibleDC.Call(screenDC)
	if memDC == 0 {
		procReleaseDC.Call(0, screenDC)
		return nil, errors.New("CreateCompatibleDC failed")
	}

	var bi bitmapInfo
	bi.bmiHeader = bitmapInfoHeader{
		biSize:        uint32(unsafe.Sizeof(bi.bmiHeader)),
		biWidth:       int32(srcW),
		biHeight:      -int32(srcH), // top-down DIB
		biPlanes:      1,
		biBitCount:    32,
		biCompression: biRGB,
	}

	var bits unsafe.Pointer
	bmp, _, _ := procCreateDIBSection.Call(
		memDC,
		uintptr(unsafe.Pointer(&bi)),
		dibRGBColors,
		uintptr(unsafe.Pointer(&bits)),
		0,
		0,
	)
	if bmp == 0 || bits == nil {
		procDeleteDC.Call(memDC)
		procReleaseDC.Call(0, screenDC)
		return nil, errors.New("CreateDIBSection failed")
	}
	oldObj, _, _ := procSelectObject.Call(memDC, bmp)

	return &ScreenCapturer{
		srcW:    srcW,
		srcH:    srcH,
		dstW:    dstW,
		dstH:    dstH,
		screenDC: screenDC,
		memDC:   memDC,
		bitmap:  bmp,
		oldObj:  oldObj,
		bits:    bits,
		bgraLen: srcW * srcH * 4,
		conv:    NewNV12Converter(srcW, srcH, dstW, dstH),
		nv12Buf: make([]byte, dstW*dstH*3/2),
	}, nil
}

func (c *ScreenCapturer) Size() (int, int)       { return c.dstW, c.dstH }
func (c *ScreenCapturer) SourceSize() (int, int) { return c.srcW, c.srcH }
func (c *ScreenCapturer) BackendName() string    { return "GDI BitBlt" }

func (c *ScreenCapturer) CaptureNext(_ uint32, _ bool) ([]byte, int64, int64, error) {
	t0 := time.Now()
	curW, curH := PrimaryScreenSize()
	if curW != c.srcW || curH != c.srcH {
		return nil, 0, 0, fmt.Errorf("%w (%dx%d -> %dx%d)", errDisplayModeChanged, c.srcW, c.srcH, curW, curH)
	}
	ok, _, _ := procBitBlt.Call(
		c.memDC,
		0, 0, uintptr(c.srcW), uintptr(c.srcH),
		c.screenDC,
		0, 0,
		srcCopy|captureBlt,
	)
	if ok == 0 {
		return nil, 0, 0, errors.New("BitBlt screen capture failed")
	}
	captureNs := time.Since(t0).Nanoseconds()
	tNV12 := time.Now()
	bgra := unsafe.Slice((*byte)(c.bits), c.bgraLen)
	c.conv.Convert(bgra, c.srcW*4, c.nv12Buf)
	nv12Ns := time.Since(tNV12).Nanoseconds()
	return c.nv12Buf, captureNs, nv12Ns, nil
}

func (c *ScreenCapturer) CaptureNV12() ([]byte, error) {
	nv12, _, _, err := c.CaptureNext(0, true)
	return nv12, err
}

func NewBestCapturer(maxW, maxH int, forceGDI bool) (DesktopCapturer, error) {
	return NewBestCapturerForDisplay(0, maxW, maxH, forceGDI)
}

func NewBestCapturerForDisplay(displayIndex, maxW, maxH int, forceGDI bool) (DesktopCapturer, error) {
	if !forceGDI {
		dxgi, err := NewDXGICapturerForDisplay(displayIndex, maxW, maxH)
		if err == nil {
			return dxgi, nil
		}
		hostLogf("DXGI Desktop Duplication unavailable (%v); falling back to GDI BitBlt", err)
	}
	return NewScreenCapturer(maxW, maxH)
}

func (c *ScreenCapturer) Close() {
	if c.oldObj != 0 && c.memDC != 0 {
		procSelectObject.Call(c.memDC, c.oldObj)
		c.oldObj = 0
	}
	if c.bitmap != 0 {
		procDeleteObject.Call(c.bitmap)
		c.bitmap = 0
	}
	if c.memDC != 0 {
		procDeleteDC.Call(c.memDC)
		c.memDC = 0
	}
	if c.screenDC != 0 {
		procReleaseDC.Call(0, c.screenDC)
		c.screenDC = 0
	}
}

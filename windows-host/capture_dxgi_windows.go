//go:build windows

package main

import (
	"errors"
	"fmt"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

var (
	modD3D11              = syscall.NewLazyDLL("d3d11.dll")
	procD3D11CreateDevice = modD3D11.NewProc("D3D11CreateDevice")
)

var (
	iidIDXGIDevice       = guid{0x54ec77fa, 0x1377, 0x44e6, [8]byte{0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c}}
	iidIDXGIOutput1      = guid{0x00cddea8, 0x939b, 0x4b83, [8]byte{0xa3, 0x40, 0xa6, 0x85, 0x22, 0x66, 0x66, 0xcc}}
	iidID3D11Texture2D   = guid{0x6f15aaf2, 0xd208, 0x4e89, [8]byte{0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c}}
	iidID3D10Multithread = guid{0x9b7e4e00, 0x342c, 0x4106, [8]byte{0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0}}
)

const (
	d3dDriverTypeHardware       = 1
	d3d11CreateDeviceBGRADefine = 0x20
	d3d11SDKVersion             = 7

	dxgiFormatB8G8R8A8UNORM     = 87
	dxgiFormatB8G8R8A8UNORMSRGB = 91

	d3d11UsageStaging   = 3
	d3d11CPUAccessRead  = 0x20000
	d3d11MapRead        = 1
	dxgiErrorWaitTime    = 0x887A0027
	dxgiErrorAccessLost  = 0x887A0026
	dxgiErrorInvalidCall = 0x887A0001
	dxgiRotationMaxOK    = 1 // 0=UNSPECIFIED, 1=IDENTITY
)

type dxgiOutduplPointerPosition struct {
	x       int32
	y       int32
	visible int32
}

// 48-byte DXGI_OUTDUPL_FRAME_INFO on Win64.
type dxgiOutduplFrameInfo struct {
	lastPresentTime           int64
	lastMouseUpdateTime       int64
	accumulatedFrames         uint32
	rectsCoalesced            int32
	protectedContentMaskedOut int32
	pointerPosition           dxgiOutduplPointerPosition
	totalMetadataBufferSize   uint32
	pointerShapeBufferSize    uint32
}

// 44-byte D3D11_TEXTURE2D_DESC.
type d3d11Texture2DDesc struct {
	width          uint32
	height         uint32
	mipLevels      uint32
	arraySize      uint32
	format         uint32
	sampleCount    uint32
	sampleQuality  uint32
	usage          uint32
	bindFlags      uint32
	cpuAccessFlags uint32
	miscFlags      uint32
}

// 16-byte D3D11_MAPPED_SUBRESOURCE on Win64.
type d3d11MappedSubresource struct {
	pData      unsafe.Pointer
	rowPitch   uint32
	depthPitch uint32
}

type dxgiModeDesc struct {
	width            uint32
	height           uint32
	refreshNum       uint32
	refreshDen       uint32
	format           uint32
	scanlineOrdering uint32
	scaling          uint32
}

// 36-byte DXGI_OUTDUPL_DESC.
type dxgiOutduplDesc struct {
	modeDesc                   dxgiModeDesc
	rotation                   uint32
	desktopImageInSystemMemory int32
}

// Compile-time Win64 ABI struct size checks.
var (
	_ [48]byte = [unsafe.Sizeof(dxgiOutduplFrameInfo{})]byte{}
	_ [44]byte = [unsafe.Sizeof(d3d11Texture2DDesc{})]byte{}
	_ [16]byte = [unsafe.Sizeof(d3d11MappedSubresource{})]byte{}
	_ [36]byte = [unsafe.Sizeof(dxgiOutduplDesc{})]byte{}
)

type DXGICapturer struct {
	srcW, srcH  int
	dstW, dstH  int
	originX     int
	originY     int
	deviceName  string
	displayHz   float64

	device     unsafe.Pointer
	context    unsafe.Pointer
	output1    unsafe.Pointer
	dupl       unsafe.Pointer
	stagingTex unsafe.Pointer
	stagingW   uint32
	stagingH   uint32
	stagingFmt uint32

	conv         *NV12Converter
	cleanNV12Buf []byte
	nv12Buf      []byte

	hasFrame        bool
	lastPointerX    int32
	lastPointerY    int32
	lastPointerVis  bool
	hasPointerVis     bool
	gpuPriorityRaised bool
	accessLostSince   time.Time

	cursorMu        sync.Mutex
	localCursorMode bool
	onCursorUpdate  func(x, y float32, kind LocalCursorKind, visible bool, priority bool)
	lastCursorPoll  time.Time
	hasEmittedCur   bool
	lastEmitX       float32
	lastEmitY       float32
	lastEmitKind    LocalCursorKind
	lastEmitVis     bool
	gpuProc         *DXGIGPUProcessor
}

func NewDXGICapturer(maxW, maxH int) (*DXGICapturer, error) {
	return NewDXGICapturerForDisplay(0, maxW, maxH)
}

func NewDXGICapturerForDisplay(displayIndex, maxW, maxH int) (*DXGICapturer, error) {
	if err := procD3D11CreateDevice.Find(); err != nil {
		return nil, fmt.Errorf("d3d11.dll unavailable: %w", err)
	}

	c := &DXGICapturer{}
	cleanup := func() { c.Close() }

	outputs := enumDXGIOutputsOrdered(true)
	var selectedAdapter, selectedOutput unsafe.Pointer
	var selectedInfo DisplayInfo
	if len(outputs) > 0 {
		pick := displayIndex
		if pick < 0 || pick >= len(outputs) {
			pick = 0
		}
		for i, entry := range outputs {
			if i == pick {
				selectedAdapter = entry.adapter
				selectedOutput = entry.output
				selectedInfo = entry.info
			} else {
				comRelease(entry.output)
				comRelease(entry.adapter)
			}
		}
		defer func() {
			if selectedOutput != nil {
				comRelease(selectedOutput)
			}
			if selectedAdapter != nil {
				comRelease(selectedAdapter)
			}
		}()
	}

	// CRITICAL: When passing an explicit IDXGIAdapter*, D3D_DRIVER_TYPE must be 0 (UNKNOWN), not HARDWARE.
	driverType := uintptr(d3dDriverTypeHardware)
	if selectedAdapter != nil {
		driverType = 0
	}

	var device, ctx unsafe.Pointer
	var featureLevel uint32
	hr, _, _ := procD3D11CreateDevice.Call(
		uintptr(selectedAdapter),
		driverType,
		0, // no software rasterizer
		d3d11CreateDeviceBGRADefine|d3d11CreateDeviceVideoSupport,
		0, // default feature levels
		0,
		d3d11SDKVersion,
		uintptr(unsafe.Pointer(&device)),
		uintptr(unsafe.Pointer(&featureLevel)),
		uintptr(unsafe.Pointer(&ctx)),
	)
	if hrFailed(hr) || device == nil || ctx == nil {
		// Retry without video support flag for CPU NV12 fallback compatibility.
		hr, _, _ = procD3D11CreateDevice.Call(
			uintptr(selectedAdapter),
			driverType,
			0,
			d3d11CreateDeviceBGRADefine,
			0,
			0,
			d3d11SDKVersion,
			uintptr(unsafe.Pointer(&device)),
			uintptr(unsafe.Pointer(&featureLevel)),
			uintptr(unsafe.Pointer(&ctx)),
		)
	}
	if hrFailed(hr) || device == nil || ctx == nil {
		return nil, fmt.Errorf("D3D11CreateDevice failed: 0x%08x", uint32(hr))
	}
	c.device = device
	c.context = ctx

	// Enable D3D11 multithread protection (ID3D10Multithread::SetMultithreadProtected slot 5).
	var mt unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(c.device, 0),
		uintptr(c.device),
		uintptr(unsafe.Pointer(&iidID3D10Multithread)),
		uintptr(unsafe.Pointer(&mt)),
	)
	if !hrFailed(hr) && mt != nil {
		_, _, _ = syscall.SyscallN(comSlot(mt, 5), uintptr(mt), 1)
		comRelease(mt)
	}

	var dxgiDev unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(c.device, 0),
		uintptr(c.device),
		uintptr(unsafe.Pointer(&iidIDXGIDevice)),
		uintptr(unsafe.Pointer(&dxgiDev)),
	)
	if hrFailed(hr) || dxgiDev == nil {
		cleanup()
		return nil, fmt.Errorf("QueryInterface(IDXGIDevice) failed: 0x%08x", uint32(hr))
	}
	defer comRelease(dxgiDev)

	// Best-effort GPU priority boost (IDXGIDevice::SetGPUThreadPriority slot 10)
	// so capture/NVENC is not starved by uncapped 3D games hitting ~98% GPU.
	hrPrio, _, _ := syscall.SyscallN(comSlot(dxgiDev, 10), uintptr(dxgiDev), uintptr(7))
	if !hrFailed(hrPrio) {
		c.gpuPriorityRaised = true
		hostLogf("DXGI GPU thread priority raised to +7")
	} else {
		hostLogf("DXGI GPU thread priority +7 unavailable (hr=0x%08x; using default GPU priority)", uint32(hrPrio))
	}

	var output unsafe.Pointer
	if selectedOutput != nil {
		output = selectedOutput
	} else {
		var adapter unsafe.Pointer
		hr, _, _ = syscall.SyscallN(comSlot(dxgiDev, 7), uintptr(dxgiDev), uintptr(unsafe.Pointer(&adapter))) // GetAdapter
		if hrFailed(hr) || adapter == nil {
			cleanup()
			return nil, fmt.Errorf("IDXGIDevice::GetAdapter failed: 0x%08x", uint32(hr))
		}
		defer comRelease(adapter)

		hr, _, _ = syscall.SyscallN(comSlot(adapter, 7), uintptr(adapter), 0, uintptr(unsafe.Pointer(&output))) // EnumOutputs(0)
		if hrFailed(hr) || output == nil {
			cleanup()
			return nil, fmt.Errorf("IDXGIAdapter::EnumOutputs(0) failed: 0x%08x", uint32(hr))
		}
		defer comRelease(output)
	}

	var output1 unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(output, 0),
		uintptr(output),
		uintptr(unsafe.Pointer(&iidIDXGIOutput1)),
		uintptr(unsafe.Pointer(&output1)),
	)
	if hrFailed(hr) || output1 == nil {
		cleanup()
		return nil, fmt.Errorf("QueryInterface(IDXGIOutput1) failed: 0x%08x", uint32(hr))
	}
	c.output1 = output1
	c.originX = selectedInfo.Left
	c.originY = selectedInfo.Top
	c.deviceName = selectedInfo.DeviceName

	if err := c.createDuplication(); err != nil {
		cleanup()
		return nil, err
	}

	var desc dxgiOutduplDesc
	_, _, _ = syscall.SyscallN(comSlot(c.dupl, 7), uintptr(c.dupl), uintptr(unsafe.Pointer(&desc))) // GetDesc
	if desc.rotation > dxgiRotationMaxOK {
		cleanup()
		return nil, fmt.Errorf("unsupported display rotation %d for DXGI duplication", desc.rotation)
	}
	if desc.modeDesc.refreshDen > 0 && desc.modeDesc.refreshNum > 0 {
		c.displayHz = float64(desc.modeDesc.refreshNum) / float64(desc.modeDesc.refreshDen)
	} else if cur, ok := queryCurrentDisplayMode(c.deviceName); ok && cur.RefreshHz > 0 {
		c.displayHz = float64(cur.RefreshHz)
	}
	srcW := int(desc.modeDesc.width)
	srcH := int(desc.modeDesc.height)
	if srcW < 2 || srcH < 2 {
		srcW, srcH = PrimaryScreenSize()
	}
	dstW, dstH := OutputSize(srcW, srcH, maxW, maxH)
	if dstW < 2 || dstH < 2 {
		cleanup()
		return nil, errors.New("invalid DXGI capture output dimensions")
	}
	c.srcW = srcW
	c.srcH = srcH
	c.dstW = dstW
	c.dstH = dstH
	c.conv = NewNV12Converter(srcW, srcH, dstW, dstH)
	bufSize := dstW * dstH * 3 / 2
	c.cleanNV12Buf = make([]byte, bufSize)
	c.nv12Buf = make([]byte, bufSize)
	return c, nil
}

func (c *DXGICapturer) createDuplication() error {
	if c.dupl != nil {
		comRelease(c.dupl)
		c.dupl = nil
	}
	var dupl unsafe.Pointer
	hr, _, _ := syscall.SyscallN(
		comSlot(c.output1, 22), // IDXGIOutput1::DuplicateOutput
		uintptr(c.output1),
		uintptr(c.device),
		uintptr(unsafe.Pointer(&dupl)),
	)
	if hrFailed(hr) || dupl == nil {
		return fmt.Errorf("IDXGIOutput1::DuplicateOutput failed: 0x%08x", uint32(hr))
	}
	c.dupl = dupl
	if c.srcW > 0 && c.srcH > 0 {
		var desc dxgiOutduplDesc
		_, _, _ = syscall.SyscallN(comSlot(c.dupl, 7), uintptr(c.dupl), uintptr(unsafe.Pointer(&desc))) // GetDesc
		if desc.modeDesc.width >= 2 && desc.modeDesc.height >= 2 &&
			(int(desc.modeDesc.width) != c.srcW || int(desc.modeDesc.height) != c.srcH) {
			return fmt.Errorf("%w (%dx%d -> %dx%d)", errDisplayModeChanged, c.srcW, c.srcH, desc.modeDesc.width, desc.modeDesc.height)
		}
	}
	return nil
}

func (c *DXGICapturer) ensureStagingTexture(desc d3d11Texture2DDesc) error {
	if desc.format != dxgiFormatB8G8R8A8UNORM && desc.format != dxgiFormatB8G8R8A8UNORMSRGB {
		return fmt.Errorf("unsupported DXGI surface format %d (expected BGRA8)", desc.format)
	}
	if int(desc.width) != c.srcW || int(desc.height) != c.srcH {
		return fmt.Errorf("%w (%dx%d -> %dx%d)", errDisplayModeChanged, c.srcW, c.srcH, desc.width, desc.height)
	}
	if c.stagingTex != nil && c.stagingW == desc.width && c.stagingH == desc.height && c.stagingFmt == desc.format {
		return nil
	}
	if c.stagingTex != nil {
		comRelease(c.stagingTex)
		c.stagingTex = nil
	}

	stagingDesc := d3d11Texture2DDesc{
		width:          desc.width,
		height:         desc.height,
		mipLevels:      1,
		arraySize:      1,
		format:         desc.format,
		sampleCount:    1,
		sampleQuality:  0,
		usage:          d3d11UsageStaging,
		bindFlags:      0,
		cpuAccessFlags: d3d11CPUAccessRead,
		miscFlags:      0,
	}
	var staging unsafe.Pointer
	hr, _, _ := syscall.SyscallN(
		comSlot(c.device, 5), // ID3D11Device::CreateTexture2D
		uintptr(c.device),
		uintptr(unsafe.Pointer(&stagingDesc)),
		0,
		uintptr(unsafe.Pointer(&staging)),
	)
	if hrFailed(hr) || staging == nil {
		return fmt.Errorf("CreateTexture2D(staging) failed: 0x%08x", uint32(hr))
	}
	c.stagingTex = staging
	c.stagingW = desc.width
	c.stagingH = desc.height
	c.stagingFmt = desc.format
	return nil
}

func (c *DXGICapturer) Size() (int, int)          { return c.dstW, c.dstH }
func (c *DXGICapturer) SourceSize() (int, int)    { return c.srcW, c.srcH }
func (c *DXGICapturer) DesktopOrigin() (int, int) { return c.originX, c.originY }
func (c *DXGICapturer) DisplayHz() float64        { return c.displayHz }
func (c *DXGICapturer) GPUPriorityRaised() bool   { return c.gpuPriorityRaised }
func (c *DXGICapturer) BackendName() string {
	if c.gpuProc != nil {
		return "DXGI Zero-Copy GPU"
	}
	return "DXGI Duplication"
}

func (c *DXGICapturer) SetLocalCursorMode(enabled bool) {
	c.cursorMu.Lock()
	c.localCursorMode = enabled
	c.cursorMu.Unlock()
}

func (c *DXGICapturer) isLocalCursorMode() bool {
	c.cursorMu.Lock()
	v := c.localCursorMode
	c.cursorMu.Unlock()
	return v
}

func (c *DXGICapturer) SetOnCursorUpdate(fn func(x, y float32, kind LocalCursorKind, visible bool, priority bool)) {
	c.cursorMu.Lock()
	c.onCursorUpdate = fn
	c.cursorMu.Unlock()
}

func (c *DXGICapturer) cursorPollState() (localMode, lastEmitVis, hasEmitted bool, sinceLastPoll time.Duration) {
	c.cursorMu.Lock()
	localMode = c.localCursorMode
	lastEmitVis = c.lastEmitVis
	hasEmitted = c.hasEmittedCur
	if !c.lastCursorPoll.IsZero() {
		sinceLastPoll = time.Since(c.lastCursorPoll)
	}
	c.cursorMu.Unlock()
	return
}

func (c *DXGICapturer) EnableGPUZeroCopy(fps int) (unsafe.Pointer, error) {
	if c.gpuProc != nil {
		return c.gpuProc.Manager(), nil
	}
	proc, err := NewDXGIGPUProcessor(c.device, c.context, c.srcW, c.srcH, c.dstW, c.dstH, fps)
	if err != nil {
		return nil, err
	}
	c.gpuProc = proc
	return proc.Manager(), nil
}

func (c *DXGICapturer) DisableGPUZeroCopy() {
	if c.gpuProc != nil {
		c.gpuProc.Close()
		c.gpuProc = nil
	}
}

func (c *DXGICapturer) maybeEmitCursor() {
	c.cursorMu.Lock()
	if !c.localCursorMode || c.onCursorUpdate == nil {
		c.cursorMu.Unlock()
		return
	}
	c.lastCursorPoll = time.Now()
	originX, originY, srcW, srcH := c.originX, c.originY, c.srcW, c.srcH
	c.cursorMu.Unlock()

	x, y, kind, vis, ok := QueryWindowsCursor(originX, originY, srcW, srcH)
	if !ok {
		return
	}

	c.cursorMu.Lock()
	if !c.localCursorMode || c.onCursorUpdate == nil {
		c.cursorMu.Unlock()
		return
	}
	if c.hasEmittedCur && !c.lastEmitVis && !vis {
		c.cursorMu.Unlock()
		return
	}
	priority := !c.hasEmittedCur || vis != c.lastEmitVis
	emit := priority || x != c.lastEmitX || y != c.lastEmitY || kind != c.lastEmitKind
	var cb func(x, y float32, kind LocalCursorKind, visible bool, priority bool)
	if emit {
		c.hasEmittedCur = true
		c.lastEmitX = x
		c.lastEmitY = y
		c.lastEmitKind = kind
		c.lastEmitVis = vis
		cb = c.onCursorUpdate
	}
	c.cursorMu.Unlock()
	if emit && cb != nil {
		cb(x, y, kind, vis, priority)
	}
}

func (c *DXGICapturer) EmitCursorNow() {
	c.cursorMu.Lock()
	c.hasEmittedCur = false
	c.cursorMu.Unlock()
	c.maybeEmitCursor()
}

func (c *DXGICapturer) composeOutputWithCursor() []byte {
	copy(c.nv12Buf, c.cleanNV12Buf)
	if !c.isLocalCursorMode() && c.lastPointerVis {
		px := int(c.lastPointerX) * c.dstW / c.srcW
		py := int(c.lastPointerY) * c.dstH / c.srcH
		DrawNV12Cursor(c.nv12Buf, c.dstW, c.dstH, px, py)
	}
	return c.nv12Buf
}

func (c *DXGICapturer) D3D11Device() unsafe.Pointer {
	return c.device
}

func (c *DXGICapturer) NV12RingTextures() ([]unsafe.Pointer, bool) {
	if c.gpuProc == nil {
		return nil, false
	}
	return c.gpuProc.NV12RingTextures(), true
}

func (c *DXGICapturer) captureNextNV12SlotInternal(timeoutMs uint32, forceFrame bool) (slot int, reused bool, capNs int64, err error) {
	if c.gpuProc == nil {
		return -1, false, 0, errors.New("GPU zero-copy processor not enabled")
	}
	t0 := time.Now()
	if c.dupl == nil {
		if err := c.createDuplication(); err != nil {
			if errors.Is(err, errDisplayModeChanged) {
				return -1, false, 0, err
			}
			if captureAccessLostExpired(&c.accessLostSince, time.Now(), dxgiAccessLostTimeout) {
				return -1, false, 0, err
			}
			return -1, false, 0, errCaptureRecovering
		}
		c.accessLostSince = time.Time{}
	}

	deadline := time.Now().Add(time.Duration(timeoutMs) * time.Millisecond)
	const maxDrain = 64
	cursorDirty := false

	var desktopRes unsafe.Pointer
	var frameInfo dxgiOutduplFrameInfo
	var hr uintptr
	acquired := false
	for attempt := 0; attempt < maxDrain; attempt++ {
		localMode, lastEmitVis, hasEmitted, sincePoll := c.cursorPollState()
		var waitMs uint32
		rem := time.Until(deadline)
		if rem > 0 {
			waitMs = uint32((rem + time.Millisecond - 1) / time.Millisecond)
		}
		frameInfo = dxgiOutduplFrameInfo{}
		desktopRes = nil
		hr, _, _ = syscall.SyscallN(
			comSlot(c.dupl, 8),
			uintptr(c.dupl),
			uintptr(waitMs),
			uintptr(unsafe.Pointer(&frameInfo)),
			uintptr(unsafe.Pointer(&desktopRes)),
		)
		if uint32(hr) == dxgiErrorWaitTime {
			if shouldPollCursor(false, false, lastEmitVis, hasEmitted, sincePoll) {
				c.maybeEmitCursor()
			}
			if !localMode && cursorDirty && c.hasFrame {
				if idx, rerr := c.gpuProc.RecompositeCursor(c.lastPointerVis, int(c.lastPointerX), int(c.lastPointerY)); rerr == nil {
					return idx, false, time.Since(t0).Nanoseconds(), nil
				}
			}
			if forceFrame && c.hasFrame {
				if idx, ok := c.gpuProc.LastNV12Slot(); ok {
					return idx, true, time.Since(t0).Nanoseconds(), nil
				}
			}
			return -1, false, 0, errNoNewFrame
		}
		if uint32(hr) == dxgiErrorAccessLost || uint32(hr) == dxgiErrorInvalidCall {
			comRelease(c.dupl)
			c.dupl = nil
			if captureAccessLostExpired(&c.accessLostSince, time.Now(), dxgiAccessLostTimeout) {
				return -1, false, 0, errors.New("DXGI desktop duplication access lost")
			}
			if err := c.createDuplication(); err != nil {
				if errors.Is(err, errDisplayModeChanged) {
					return -1, false, 0, err
				}
				return -1, false, 0, errCaptureRecovering
			}
			c.accessLostSince = time.Time{}
			return -1, false, 0, errNoNewFrame
		}
		if hrFailed(hr) {
			return -1, false, 0, fmt.Errorf("AcquireNextFrame failed: 0x%08x", uint32(hr))
		}
		c.accessLostSince = time.Time{}

		if frameInfo.lastMouseUpdateTime != 0 {
			vis := frameInfo.pointerPosition.visible != 0
			x := frameInfo.pointerPosition.x
			y := frameInfo.pointerPosition.y
			visChanged := !c.hasPointerVis || vis != c.lastPointerVis
			if !localMode && cursorStateChanged(c.lastPointerVis, c.lastPointerX, c.lastPointerY, vis, x, y) {
				cursorDirty = true
			}
			c.lastPointerX = x
			c.lastPointerY = y
			c.lastPointerVis = vis
			c.hasPointerVis = true
			if shouldPollCursor(true, visChanged, lastEmitVis, hasEmitted, sincePoll) {
				c.maybeEmitCursor()
			}
		} else if shouldPollCursor(false, false, lastEmitVis, hasEmitted, sincePoll) {
			c.maybeEmitCursor()
		}

		desktopUpdated := frameInfo.lastPresentTime != 0 || !c.hasFrame
		if !desktopUpdated {
			if desktopRes != nil {
				comRelease(desktopRes)
				desktopRes = nil
			}
			_, _, _ = syscall.SyscallN(comSlot(c.dupl, 14), uintptr(c.dupl))
			if attempt+1 < maxDrain && ((!localMode && cursorDirty) || time.Now().Before(deadline)) {
				continue
			}
			if !localMode && cursorDirty && c.hasFrame {
				if idx, rerr := c.gpuProc.RecompositeCursor(c.lastPointerVis, int(c.lastPointerX), int(c.lastPointerY)); rerr == nil {
					return idx, false, time.Since(t0).Nanoseconds(), nil
				}
			}
			if forceFrame && c.hasFrame {
				if idx, ok := c.gpuProc.LastNV12Slot(); ok {
					return idx, true, time.Since(t0).Nanoseconds(), nil
				}
			}
			return -1, false, 0, errNoNewFrame
		}
		acquired = true
		break
	}
	if !acquired {
		localMode := c.isLocalCursorMode()
		if !localMode && cursorDirty && c.hasFrame {
			if idx, rerr := c.gpuProc.RecompositeCursor(c.lastPointerVis, int(c.lastPointerX), int(c.lastPointerY)); rerr == nil {
				return idx, false, time.Since(t0).Nanoseconds(), nil
			}
		}
		if forceFrame && c.hasFrame {
			if idx, ok := c.gpuProc.LastNV12Slot(); ok {
				return idx, true, time.Since(t0).Nanoseconds(), nil
			}
		}
		return -1, false, 0, errNoNewFrame
	}

	frameAcquired := true
	releaseFrame := func() {
		if frameAcquired {
			frameAcquired = false
			_, _, _ = syscall.SyscallN(comSlot(c.dupl, 14), uintptr(c.dupl))
		}
	}
	defer releaseFrame()

	if desktopRes == nil {
		return -1, false, 0, errNoNewFrame
	}

	var tex unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(desktopRes, 0),
		uintptr(desktopRes),
		uintptr(unsafe.Pointer(&iidID3D11Texture2D)),
		uintptr(unsafe.Pointer(&tex)),
	)
	if hrFailed(hr) || tex == nil {
		comRelease(desktopRes)
		return -1, false, 0, fmt.Errorf("QueryInterface(ID3D11Texture2D) failed: 0x%08x", uint32(hr))
	}

	var texDesc d3d11Texture2DDesc
	_, _, _ = syscall.SyscallN(comSlot(tex, 10), uintptr(tex), uintptr(unsafe.Pointer(&texDesc)))
	if int(texDesc.width) != c.srcW || int(texDesc.height) != c.srcH {
		comRelease(tex)
		comRelease(desktopRes)
		return -1, false, 0, fmt.Errorf("%w (%dx%d -> %dx%d)", errDisplayModeChanged, c.srcW, c.srcH, texDesc.width, texDesc.height)
	}

	localMode := c.isLocalCursorMode()
	idx, convErr := c.gpuProc.ConvertToNV12SlotWithCursor(tex, !localMode && c.lastPointerVis, int(c.lastPointerX), int(c.lastPointerY))
	comRelease(tex)
	comRelease(desktopRes)
	releaseFrame()
	if convErr != nil {
		return -1, false, 0, convErr
	}
	c.hasFrame = true
	return idx, false, time.Since(t0).Nanoseconds(), nil
}

// CaptureNextNV12Slot acquires a desktop texture and converts it directly on the GPU into an NV12 ring slot
// without allocating a per-frame COM IMFSample or IMFMediaBuffer.
func (c *DXGICapturer) CaptureNextNV12Slot(timeoutMs uint32, forceFrame bool) (int, int64, error) {
	slot, _, capNs, err := c.captureNextNV12SlotInternal(timeoutMs, forceFrame)
	return slot, capNs, err
}

// CaptureNextGPU acquires a desktop texture and converts it directly on the GPU to an NV12 IMFSample.
func (c *DXGICapturer) CaptureNextGPU(timeoutMs uint32, forceFrame bool, timestampUs, durationUs uint64) (unsafe.Pointer, int64, error) {
	slot, _, capNs, err := c.captureNextNV12SlotInternal(timeoutMs, forceFrame)
	if err != nil {
		return nil, capNs, err
	}
	sample, werr := c.gpuProc.wrapTextureSample(c.gpuProc.nv12Tex[slot], timestampUs, durationUs)
	if werr != nil {
		return nil, capNs, werr
	}
	return sample, capNs, nil
}

func (c *DXGICapturer) CaptureNext(timeoutMs uint32, forceFrame bool) ([]byte, int64, int64, error) {
	t0 := time.Now()
	if c.dupl == nil {
		if err := c.createDuplication(); err != nil {
			if errors.Is(err, errDisplayModeChanged) {
				return nil, 0, 0, err
			}
			if captureAccessLostExpired(&c.accessLostSince, time.Now(), dxgiAccessLostTimeout) {
				return nil, 0, 0, err
			}
			return nil, 0, 0, errCaptureRecovering
		}
		c.accessLostSince = time.Time{}
	}

	deadline := time.Now().Add(time.Duration(timeoutMs) * time.Millisecond)
	const maxDrain = 64
	cursorDirty := false

	var desktopRes unsafe.Pointer
	var frameInfo dxgiOutduplFrameInfo
	var hr uintptr
	acquired := false
	for attempt := 0; attempt < maxDrain; attempt++ {
		localMode, lastEmitVis, hasEmitted, sincePoll := c.cursorPollState()
		var waitMs uint32
		if shouldWaitFullDeadline(cursorDirty, localMode, false) {
			rem := time.Until(deadline)
			if rem > 0 {
				waitMs = uint32((rem + time.Millisecond - 1) / time.Millisecond)
			}
		}
		frameInfo = dxgiOutduplFrameInfo{}
		desktopRes = nil
		hr, _, _ = syscall.SyscallN(
			comSlot(c.dupl, 8), // IDXGIOutputDuplication::AcquireNextFrame
			uintptr(c.dupl),
			uintptr(waitMs),
			uintptr(unsafe.Pointer(&frameInfo)),
			uintptr(unsafe.Pointer(&desktopRes)),
		)
		if uint32(hr) == dxgiErrorWaitTime {
			if shouldPollCursor(false, false, lastEmitVis, hasEmitted, sincePoll) {
				c.maybeEmitCursor()
			}
			if localMode {
				if forceFrame && c.hasFrame {
					return c.composeOutputWithCursor(), time.Since(t0).Nanoseconds(), 0, nil
				}
				return nil, 0, 0, errNoNewFrame
			}
			if (cursorDirty || forceFrame) && c.hasFrame {
				return c.composeOutputWithCursor(), time.Since(t0).Nanoseconds(), 0, nil
			}
			return nil, 0, 0, errNoNewFrame
		}
		if uint32(hr) == dxgiErrorAccessLost || uint32(hr) == dxgiErrorInvalidCall {
			comRelease(c.dupl)
			c.dupl = nil
			if captureAccessLostExpired(&c.accessLostSince, time.Now(), dxgiAccessLostTimeout) {
				return nil, 0, 0, errors.New("DXGI desktop duplication access lost")
			}
			if err := c.createDuplication(); err != nil {
				if errors.Is(err, errDisplayModeChanged) {
					return nil, 0, 0, err
				}
				return nil, 0, 0, errCaptureRecovering
			}
			c.accessLostSince = time.Time{}
			return nil, 0, 0, errNoNewFrame
		}
		if hrFailed(hr) {
			return nil, 0, 0, fmt.Errorf("AcquireNextFrame failed: 0x%08x", uint32(hr))
		}
		c.accessLostSince = time.Time{}

		mouseUpdated := frameInfo.lastMouseUpdateTime != 0
		if mouseUpdated {
			vis := frameInfo.pointerPosition.visible != 0
			x := frameInfo.pointerPosition.x
			y := frameInfo.pointerPosition.y
			visChanged := !c.hasPointerVis || vis != c.lastPointerVis
			if !localMode && cursorStateChanged(c.lastPointerVis, c.lastPointerX, c.lastPointerY, vis, x, y) {
				cursorDirty = true
			}
			c.lastPointerX = x
			c.lastPointerY = y
			c.lastPointerVis = vis
			c.hasPointerVis = true
			if shouldPollCursor(true, visChanged, lastEmitVis, hasEmitted, sincePoll) {
				c.maybeEmitCursor()
			}
		} else if shouldPollCursor(false, false, lastEmitVis, hasEmitted, sincePoll) {
			c.maybeEmitCursor()
		}

		desktopUpdated := frameInfo.lastPresentTime != 0 || !c.hasFrame
		if !desktopUpdated {
			if desktopRes != nil {
				comRelease(desktopRes)
				desktopRes = nil
			}
			_, _, _ = syscall.SyscallN(comSlot(c.dupl, 14), uintptr(c.dupl)) // ReleaseFrame
			if attempt+1 < maxDrain && ((!localMode && cursorDirty) || time.Now().Before(deadline)) {
				continue
			}
			if localMode {
				if forceFrame && c.hasFrame {
					return c.composeOutputWithCursor(), time.Since(t0).Nanoseconds(), 0, nil
				}
				return nil, 0, 0, errNoNewFrame
			}
			if (cursorDirty || forceFrame) && c.hasFrame {
				return c.composeOutputWithCursor(), time.Since(t0).Nanoseconds(), 0, nil
			}
			return nil, 0, 0, errNoNewFrame
		}
		acquired = true
		break
	}
	if !acquired {
		if (cursorDirty || forceFrame) && c.hasFrame {
			return c.composeOutputWithCursor(), time.Since(t0).Nanoseconds(), 0, nil
		}
		return nil, 0, 0, errNoNewFrame
	}

	// ReleaseFrame MUST be called when AcquireNextFrame returned S_OK.
	frameAcquired := true
	releaseFrame := func() {
		if frameAcquired {
			frameAcquired = false
			_, _, _ = syscall.SyscallN(comSlot(c.dupl, 14), uintptr(c.dupl)) // ReleaseFrame
		}
	}
	defer releaseFrame()

	if desktopRes == nil {
		return nil, 0, 0, errNoNewFrame
	}

	var tex unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(desktopRes, 0),
		uintptr(desktopRes),
		uintptr(unsafe.Pointer(&iidID3D11Texture2D)),
		uintptr(unsafe.Pointer(&tex)),
	)
	if hrFailed(hr) || tex == nil {
		comRelease(desktopRes)
		return nil, 0, 0, fmt.Errorf("QueryInterface(ID3D11Texture2D) failed: 0x%08x", uint32(hr))
	}

	var texDesc d3d11Texture2DDesc
	_, _, _ = syscall.SyscallN(comSlot(tex, 10), uintptr(tex), uintptr(unsafe.Pointer(&texDesc))) // GetDesc
	if err := c.ensureStagingTexture(texDesc); err != nil {
		comRelease(tex)
		comRelease(desktopRes)
		return nil, 0, 0, err
	}

	// Copy on GPU, then immediately release the desktop texture and DXGI frame so DWM never stalls.
	_, _, _ = syscall.SyscallN(comSlot(c.context, 47), uintptr(c.context), uintptr(c.stagingTex), uintptr(tex)) // CopyResource
	comRelease(tex)
	comRelease(desktopRes)
	releaseFrame()

	var mapped d3d11MappedSubresource
	hr, _, _ = syscall.SyscallN(
		comSlot(c.context, 14), // ID3D11DeviceContext::Map
		uintptr(c.context),
		uintptr(c.stagingTex),
		0,
		d3d11MapRead,
		0,
		uintptr(unsafe.Pointer(&mapped)),
	)
	if hrFailed(hr) || mapped.pData == nil {
		return nil, 0, 0, fmt.Errorf("ID3D11DeviceContext::Map failed: 0x%08x", uint32(hr))
	}

	captureNs := time.Since(t0).Nanoseconds()
	tNV12 := time.Now()
	stride := int(mapped.rowPitch)
	bgraLen := stride * c.srcH
	if bgraLen > 0 && stride >= c.srcW*4 {
		bgra := unsafe.Slice((*byte)(mapped.pData), bgraLen)
		c.conv.Convert(bgra, stride, c.cleanNV12Buf)
		c.hasFrame = true
	}
	_, _, _ = syscall.SyscallN(comSlot(c.context, 15), uintptr(c.context), uintptr(c.stagingTex), 0) // Unmap
	if !c.hasFrame {
		return nil, captureNs, 0, errors.New("DXGI staging map returned invalid row pitch")
	}

	out := c.composeOutputWithCursor()
	nv12Ns := time.Since(tNV12).Nanoseconds()
	return out, captureNs, nv12Ns, nil
}

func (c *DXGICapturer) Close() {
	if c.gpuProc != nil {
		c.gpuProc.Close()
		c.gpuProc = nil
	}
	if c.stagingTex != nil {
		comRelease(c.stagingTex)
		c.stagingTex = nil
	}
	if c.dupl != nil {
		comRelease(c.dupl)
		c.dupl = nil
	}
	if c.output1 != nil {
		comRelease(c.output1)
		c.output1 = nil
	}
	if c.context != nil {
		comRelease(c.context)
		c.context = nil
	}
	if c.device != nil {
		comRelease(c.device)
		c.device = nil
	}
}

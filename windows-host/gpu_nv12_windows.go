//go:build windows

package main

import (
	"fmt"
	"runtime"
	"syscall"
	"unsafe"
)

var (
	procMFCreateDXGIDeviceManager = modMfplat.NewProc("MFCreateDXGIDeviceManager")
	procMFCreateDXGISurfaceBuffer = modMfplat.NewProc("MFCreateDXGISurfaceBuffer")

	iidID3D11VideoDevice  = guid{0x10EC4D5B, 0x975A, 0x4689, [8]byte{0xB9, 0xE4, 0xD0, 0xAA, 0xC3, 0x0F, 0xE3, 0x33}}
	iidID3D11VideoContext = guid{0x61F21C45, 0x3C0E, 0x4A74, [8]byte{0x9C, 0xEA, 0x67, 0x10, 0x0D, 0x9A, 0xB5, 0xE4}}
)

const (
	d3d11CreateDeviceVideoSupport = 0x800
	dxgiFormatNV12                = 103
	d3d11UsageDefault             = 0
	d3d11BindRenderTarget         = 0x20
	d3d11VPViewDimTexture2D       = 1
	d3d11VPUsagePlaybackNormal    = 0
	gpuNV12RingSize               = 6

	// D3D11_VIDEO_PROCESSOR_COLOR_SPACE bitfield:
	// BT.709 matrix (1 << 2) | Nominal_Range 16..235 (2 << 4) = 0x24.
	d3d11VPColorSpaceBGRAFull  = uint32(0)
	d3d11VPColorSpaceRec709Ltd = uint32((1 << 2) | (2 << 4))
)

// 40-byte D3D11_VIDEO_PROCESSOR_CONTENT_DESC.
type d3d11VideoProcessorContentDesc struct {
	inputFrameFormat   uint32
	inputFrameRateNum  uint32
	inputFrameRateDen  uint32
	inputWidth         uint32
	inputHeight        uint32
	outputFrameRateNum uint32
	outputFrameRateDen uint32
	outputWidth        uint32
	outputHeight       uint32
	usage              uint32
}

// 16-byte D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC.
type d3d11VideoProcessorInputViewDesc struct {
	fourCC        uint32
	viewDimension uint32
	mipSlice      uint32
	arraySlice    uint32
}

// 16-byte D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC.
type d3d11VideoProcessorOutputViewDesc struct {
	viewDimension   uint32
	mipSlice        uint32
	firstArraySlice uint32
	arraySize       uint32
}

// 72-byte D3D11_VIDEO_PROCESSOR_STREAM on Win64.
type d3d11VideoProcessorStream struct {
	enable               uint32
	outputIndex          uint32
	inputFrameOrField    uint32
	pastFrames           uint32
	futureFrames         uint32
	_pad                 uint32
	ppPastSurfaces       uintptr
	pInputSurface        unsafe.Pointer
	ppFutureSurfaces     uintptr
	ppPastSurfacesRight  uintptr
	pInputSurfaceRight   unsafe.Pointer
	ppFutureSurfacesRight uintptr
}

// 16-byte Win32 RECT.
type d3dRect struct {
	left   int32
	top    int32
	right  int32
	bottom int32
}

// 24-byte D3D11_BOX.
type d3d11Box struct {
	left   uint32
	top    uint32
	front  uint32
	right  uint32
	bottom uint32
	back   uint32
}

var (
	_ [40]byte = [unsafe.Sizeof(d3d11VideoProcessorContentDesc{})]byte{}
	_ [16]byte = [unsafe.Sizeof(d3d11VideoProcessorInputViewDesc{})]byte{}
	_ [16]byte = [unsafe.Sizeof(d3d11VideoProcessorOutputViewDesc{})]byte{}
	_ [72]byte = [unsafe.Sizeof(d3d11VideoProcessorStream{})]byte{}
	_ [16]byte = [unsafe.Sizeof(d3dRect{})]byte{}
	_ [24]byte = [unsafe.Sizeof(d3d11Box{})]byte{}
)

// DXGIGPUProcessor converts captured BGRA ID3D11Texture2D frames into a ring of GPU-resident
// NV12 textures using ID3D11VideoProcessor (Rec.709 limited range) and wraps them in
// IMFSample objects via MFCreateDXGISurfaceBuffer for true zero-copy NVENC encoding.
type DXGIGPUProcessor struct {
	device  unsafe.Pointer
	context unsafe.Pointer

	videoDevice  unsafe.Pointer
	videoContext unsafe.Pointer
	vpEnum       unsafe.Pointer
	vp           unsafe.Pointer

	dxgiManager unsafe.Pointer
	resetToken  uint32

	srcW, srcH int
	dstW, dstH int

	srcTex      unsafe.Pointer
	cleanSrcTex unsafe.Pointer
	srcView     unsafe.Pointer
	cursorSpans []bgraCursorSpan
	nv12Tex     [gpuNV12RingSize]unsafe.Pointer
	outViews    [gpuNV12RingSize]unsafe.Pointer
	ringIdx     int
	lastIdx     int
	hasLast     bool
}

func NewDXGIGPUProcessor(device, context unsafe.Pointer, srcW, srcH, dstW, dstH, fps int) (*DXGIGPUProcessor, error) {
	if device == nil || context == nil {
		return nil, fmt.Errorf("nil D3D11 device/context")
	}
	if err := procMFCreateDXGIDeviceManager.Find(); err != nil {
		return nil, fmt.Errorf("MFCreateDXGIDeviceManager unavailable: %w", err)
	}
	if err := procMFCreateDXGISurfaceBuffer.Find(); err != nil {
		return nil, fmt.Errorf("MFCreateDXGISurfaceBuffer unavailable: %w", err)
	}
	if fps <= 0 {
		fps = 60
	}

	p := &DXGIGPUProcessor{
		device:  device,
		context: context,
		srcW:    srcW,
		srcH:    srcH,
		dstW:    dstW,
		dstH:    dstH,
	}
	cleanup := func() { p.Close() }

	var vdev unsafe.Pointer
	hr, _, _ := syscall.SyscallN(comSlot(device, 0), uintptr(device), uintptr(unsafe.Pointer(&iidID3D11VideoDevice)), uintptr(unsafe.Pointer(&vdev)))
	if hrFailed(hr) || vdev == nil {
		return nil, fmt.Errorf("QueryInterface(ID3D11VideoDevice) failed: 0x%08x", uint32(hr))
	}
	p.videoDevice = vdev

	var vctx unsafe.Pointer
	hr, _, _ = syscall.SyscallN(comSlot(context, 0), uintptr(context), uintptr(unsafe.Pointer(&iidID3D11VideoContext)), uintptr(unsafe.Pointer(&vctx)))
	if hrFailed(hr) || vctx == nil {
		cleanup()
		return nil, fmt.Errorf("QueryInterface(ID3D11VideoContext) failed: 0x%08x", uint32(hr))
	}
	p.videoContext = vctx

	desc := d3d11VideoProcessorContentDesc{
		inputFrameFormat:   0, // progressive
		inputFrameRateNum:  uint32(fps),
		inputFrameRateDen:  1,
		inputWidth:         uint32(srcW),
		inputHeight:        uint32(srcH),
		outputFrameRateNum: uint32(fps),
		outputFrameRateDen: 1,
		outputWidth:        uint32(dstW),
		outputHeight:       uint32(dstH),
		usage:              d3d11VPUsagePlaybackNormal,
	}
	var vpEnum unsafe.Pointer
	hr, _, _ = syscall.SyscallN(comSlot(p.videoDevice, 10), uintptr(p.videoDevice), uintptr(unsafe.Pointer(&desc)), uintptr(unsafe.Pointer(&vpEnum))) // CreateVideoProcessorEnumerator
	if hrFailed(hr) || vpEnum == nil {
		cleanup()
		return nil, fmt.Errorf("CreateVideoProcessorEnumerator failed: 0x%08x", uint32(hr))
	}
	p.vpEnum = vpEnum

	var vp unsafe.Pointer
	hr, _, _ = syscall.SyscallN(comSlot(p.videoDevice, 4), uintptr(p.videoDevice), uintptr(p.vpEnum), 0, uintptr(unsafe.Pointer(&vp))) // CreateVideoProcessor
	if hrFailed(hr) || vp == nil {
		cleanup()
		return nil, fmt.Errorf("CreateVideoProcessor failed: 0x%08x", uint32(hr))
	}
	p.vp = vp

	// Configure Rec.709 color spaces & explicit scaling rects.
	outCS := d3d11VPColorSpaceRec709Ltd
	inCS := d3d11VPColorSpaceBGRAFull
	srcRect := d3dRect{0, 0, int32(srcW), int32(srcH)}
	dstRect := d3dRect{0, 0, int32(dstW), int32(dstH)}
	_, _, _ = syscall.SyscallN(comSlot(p.videoContext, 15), uintptr(p.videoContext), uintptr(p.vp), uintptr(unsafe.Pointer(&outCS)))            // VideoProcessorSetOutputColorSpace
	_, _, _ = syscall.SyscallN(comSlot(p.videoContext, 27), uintptr(p.videoContext), uintptr(p.vp), 0, 0)                                       // VideoProcessorSetStreamFrameFormat (progressive)
	_, _, _ = syscall.SyscallN(comSlot(p.videoContext, 28), uintptr(p.videoContext), uintptr(p.vp), 0, uintptr(unsafe.Pointer(&inCS)))          // VideoProcessorSetStreamColorSpace
	_, _, _ = syscall.SyscallN(comSlot(p.videoContext, 30), uintptr(p.videoContext), uintptr(p.vp), 0, 1, uintptr(unsafe.Pointer(&srcRect)))    // VideoProcessorSetStreamSourceRect
	_, _, _ = syscall.SyscallN(comSlot(p.videoContext, 31), uintptr(p.videoContext), uintptr(p.vp), 0, 1, uintptr(unsafe.Pointer(&dstRect)))    // VideoProcessorSetStreamDestRect
	runtime.KeepAlive(outCS)
	runtime.KeepAlive(inCS)
	runtime.KeepAlive(srcRect)
	runtime.KeepAlive(dstRect)

	// Allocate one GPU-local BGRA texture + persistent InputView so DXGI duplication textures
	// can be GPU->GPU copied without bind-flag incompatibilities or per-frame view creation.
	srcDesc := d3d11Texture2DDesc{
		width:         uint32(srcW),
		height:        uint32(srcH),
		mipLevels:     1,
		arraySize:     1,
		format:        dxgiFormatB8G8R8A8UNORM,
		sampleCount:   1,
		sampleQuality: 0,
		usage:         d3d11UsageDefault,
		bindFlags:     0,
	}
	var localSrc unsafe.Pointer
	hr, _, _ = syscall.SyscallN(comSlot(device, 5), uintptr(device), uintptr(unsafe.Pointer(&srcDesc)), 0, uintptr(unsafe.Pointer(&localSrc)))
	if hrFailed(hr) || localSrc == nil {
		cleanup()
		return nil, fmt.Errorf("CreateTexture2D(srcBGRA) failed: 0x%08x", uint32(hr))
	}
	p.srcTex = localSrc

	ivDesc := d3d11VideoProcessorInputViewDesc{
		viewDimension: d3d11VPViewDimTexture2D,
	}
	var localIV unsafe.Pointer
	hr, _, _ = syscall.SyscallN(comSlot(p.videoDevice, 8), uintptr(p.videoDevice), uintptr(localSrc), uintptr(p.vpEnum), uintptr(unsafe.Pointer(&ivDesc)), uintptr(unsafe.Pointer(&localIV)))
	if hrFailed(hr) || localIV == nil {
		cleanup()
		return nil, fmt.Errorf("CreateVideoProcessorInputView(srcBGRA) failed: 0x%08x", uint32(hr))
	}
	p.srcView = localIV

	for i := 0; i < gpuNV12RingSize; i++ {
		texDesc := d3d11Texture2DDesc{
			width:         uint32(dstW),
			height:        uint32(dstH),
			mipLevels:     1,
			arraySize:     1,
			format:        dxgiFormatNV12,
			sampleCount:   1,
			sampleQuality: 0,
			usage:         d3d11UsageDefault,
			bindFlags:     d3d11BindRenderTarget,
		}
		var tex unsafe.Pointer
		hr, _, _ = syscall.SyscallN(comSlot(device, 5), uintptr(device), uintptr(unsafe.Pointer(&texDesc)), 0, uintptr(unsafe.Pointer(&tex))) // CreateTexture2D
		if hrFailed(hr) || tex == nil {
			cleanup()
			return nil, fmt.Errorf("CreateTexture2D(NV12[%d]) failed: 0x%08x", i, uint32(hr))
		}
		p.nv12Tex[i] = tex

		ovDesc := d3d11VideoProcessorOutputViewDesc{
			viewDimension: d3d11VPViewDimTexture2D,
		}
		var ov unsafe.Pointer
		hr, _, _ = syscall.SyscallN(comSlot(p.videoDevice, 9), uintptr(p.videoDevice), uintptr(tex), uintptr(p.vpEnum), uintptr(unsafe.Pointer(&ovDesc)), uintptr(unsafe.Pointer(&ov))) // CreateVideoProcessorOutputView
		if hrFailed(hr) || ov == nil {
			cleanup()
			return nil, fmt.Errorf("CreateVideoProcessorOutputView[%d] failed: 0x%08x", i, uint32(hr))
		}
		p.outViews[i] = ov
	}

	var resetToken uint32
	var mgr unsafe.Pointer
	hr, _, _ = procMFCreateDXGIDeviceManager.Call(uintptr(unsafe.Pointer(&resetToken)), uintptr(unsafe.Pointer(&mgr)))
	if hrFailed(hr) || mgr == nil {
		cleanup()
		return nil, fmt.Errorf("MFCreateDXGIDeviceManager failed: 0x%08x", uint32(hr))
	}
	p.dxgiManager = mgr
	p.resetToken = resetToken

	// IMFDXGIDeviceManager::ResetDevice is slot 7 (alphabetical after OpenDeviceHandle).
	hr, _, _ = syscall.SyscallN(comSlot(p.dxgiManager, 7), uintptr(p.dxgiManager), uintptr(device), uintptr(resetToken))
	if hrFailed(hr) {
		cleanup()
		return nil, fmt.Errorf("IMFDXGIDeviceManager::ResetDevice failed: 0x%08x", uint32(hr))
	}
	cursorScale := 1
	if srcH >= 1300 {
		cursorScale = 2
	}
	p.cursorSpans = buildArrowCursorSpans(cursorScale)
	return p, nil
}

func (p *DXGIGPUProcessor) Manager() unsafe.Pointer { return p.dxgiManager }

func (p *DXGIGPUProcessor) wrapTextureSample(tex unsafe.Pointer, timestampUs, durationUs uint64) (unsafe.Pointer, error) {
	var buf unsafe.Pointer
	hr, _, _ := procMFCreateDXGISurfaceBuffer.Call(
		uintptr(unsafe.Pointer(&iidID3D11Texture2D)),
		uintptr(tex),
		0,
		0,
		uintptr(unsafe.Pointer(&buf)),
	)
	if hrFailed(hr) || buf == nil {
		return nil, fmt.Errorf("MFCreateDXGISurfaceBuffer failed: 0x%08x", uint32(hr))
	}
	nv12Bytes := uint32(p.dstW * p.dstH * 3 / 2)
	_, _, _ = syscall.SyscallN(comSlot(buf, 6), uintptr(buf), uintptr(nv12Bytes)) // IMFMediaBuffer::SetCurrentLength
	var sample unsafe.Pointer
	hr, _, _ = procMFCreateSample.Call(uintptr(unsafe.Pointer(&sample)))
	if hrFailed(hr) || sample == nil {
		comRelease(buf)
		return nil, fmt.Errorf("MFCreateSample(GPU) failed: 0x%08x", uint32(hr))
	}
	_, _, _ = syscall.SyscallN(comSlot(sample, 42), uintptr(sample), uintptr(buf)) // AddBuffer
	comRelease(buf)
	_, _, _ = syscall.SyscallN(comSlot(sample, 36), uintptr(sample), uintptr(timestampUs*10))
	_, _, _ = syscall.SyscallN(comSlot(sample, 38), uintptr(sample), uintptr(durationUs*10))
	return sample, nil
}

func (p *DXGIGPUProcessor) ensureCleanSrcTex() error {
	if p.cleanSrcTex != nil {
		return nil
	}
	srcDesc := d3d11Texture2DDesc{
		width:         uint32(p.srcW),
		height:        uint32(p.srcH),
		mipLevels:     1,
		arraySize:     1,
		format:        dxgiFormatB8G8R8A8UNORM,
		sampleCount:   1,
		sampleQuality: 0,
		usage:         d3d11UsageDefault,
		bindFlags:     0,
	}
	var tex unsafe.Pointer
	hr, _, _ := syscall.SyscallN(comSlot(p.device, 5), uintptr(p.device), uintptr(unsafe.Pointer(&srcDesc)), 0, uintptr(unsafe.Pointer(&tex)))
	if hrFailed(hr) || tex == nil {
		return fmt.Errorf("CreateTexture2D(cleanSrcBGRA) failed: 0x%08x", uint32(hr))
	}
	p.cleanSrcTex = tex
	return nil
}

func (p *DXGIGPUProcessor) compositeCursorOnSrcTex(px, py int) {
	if p.srcTex == nil || len(p.cursorSpans) == 0 {
		return
	}
	for _, span := range p.cursorSpans {
		l, t, r, b, pixels, ok := clipCursorSpan(span, px, py, p.srcW, p.srcH)
		if !ok || len(pixels) == 0 {
			continue
		}
		box := d3d11Box{
			left:   l,
			top:    t,
			front:  0,
			right:  r,
			bottom: b,
			back:   1,
		}
		_, _, _ = syscall.SyscallN(
			comSlot(p.context, 48), // ID3D11DeviceContext::UpdateSubresource
			uintptr(p.context),
			uintptr(p.srcTex),
			0,
			uintptr(unsafe.Pointer(&box)),
			uintptr(unsafe.Pointer(&pixels[0])),
			uintptr(len(pixels)),
			0,
		)
		runtime.KeepAlive(box)
		runtime.KeepAlive(pixels)
	}
}

func (p *DXGIGPUProcessor) bltSrcToNextNV12Slot() (int, error) {
	idx := p.ringIdx
	p.ringIdx = (p.ringIdx + 1) % gpuNV12RingSize

	stream := d3d11VideoProcessorStream{
		enable:        1,
		pInputSurface: p.srcView,
	}
	hr, _, _ := syscall.SyscallN(
		comSlot(p.videoContext, 53), // VideoProcessorBlt
		uintptr(p.videoContext),
		uintptr(p.vp),
		uintptr(p.outViews[idx]),
		0,
		1,
		uintptr(unsafe.Pointer(&stream)),
	)
	runtime.KeepAlive(stream)
	if hrFailed(hr) {
		return -1, fmt.Errorf("VideoProcessorBlt failed: 0x%08x", uint32(hr))
	}

	p.lastIdx = idx
	p.hasLast = true
	return idx, nil
}

// ConvertToNV12SlotWithCursor blts a BGRA ID3D11Texture2D into the next GPU NV12 ring texture,
// optionally compositing the host arrow cursor when Local Cursor mode is disabled.
func (p *DXGIGPUProcessor) ConvertToNV12SlotWithCursor(srcTex unsafe.Pointer, drawCursor bool, px, py int) (int, error) {
	if p.srcTex == nil || p.srcView == nil {
		return -1, fmt.Errorf("GPU source texture not initialized")
	}
	if !drawCursor {
		// GPU->GPU copy from DXGI duplication texture into our persistent DEFAULT BGRA texture.
		_, _, _ = syscall.SyscallN(comSlot(p.context, 47), uintptr(p.context), uintptr(p.srcTex), uintptr(srcTex)) // CopyResource
		return p.bltSrcToNextNV12Slot()
	}
	if p.ensureCleanSrcTex() == nil {
		_, _, _ = syscall.SyscallN(comSlot(p.context, 47), uintptr(p.context), uintptr(p.cleanSrcTex), uintptr(srcTex))
		_, _, _ = syscall.SyscallN(comSlot(p.context, 47), uintptr(p.context), uintptr(p.srcTex), uintptr(p.cleanSrcTex))
	} else {
		_, _, _ = syscall.SyscallN(comSlot(p.context, 47), uintptr(p.context), uintptr(p.srcTex), uintptr(srcTex))
	}
	p.compositeCursorOnSrcTex(px, py)
	return p.bltSrcToNextNV12Slot()
}

// RecompositeCursor re-blts the saved clean desktop BGRA frame with updated cursor state.
func (p *DXGIGPUProcessor) RecompositeCursor(drawCursor bool, px, py int) (int, error) {
	if p.cleanSrcTex == nil || p.srcTex == nil || p.srcView == nil {
		return -1, fmt.Errorf("clean GPU source texture not initialized")
	}
	_, _, _ = syscall.SyscallN(comSlot(p.context, 47), uintptr(p.context), uintptr(p.srcTex), uintptr(p.cleanSrcTex))
	if drawCursor {
		p.compositeCursorOnSrcTex(px, py)
	}
	return p.bltSrcToNextNV12Slot()
}

// ConvertToNV12Slot blts a BGRA ID3D11Texture2D into the next GPU NV12 ring texture and returns its slot index.
func (p *DXGIGPUProcessor) ConvertToNV12Slot(srcTex unsafe.Pointer) (int, error) {
	return p.ConvertToNV12SlotWithCursor(srcTex, false, 0, 0)
}

// ConvertToSample blts a BGRA ID3D11Texture2D to the next GPU NV12 ring texture and returns an IMFSample.
func (p *DXGIGPUProcessor) ConvertToSample(srcTex unsafe.Pointer, timestampUs, durationUs uint64) (unsafe.Pointer, error) {
	idx, err := p.ConvertToNV12Slot(srcTex)
	if err != nil {
		return nil, err
	}
	return p.wrapTextureSample(p.nv12Tex[idx], timestampUs, durationUs)
}

func (p *DXGIGPUProcessor) LastNV12Slot() (int, bool) {
	if !p.hasLast || p.nv12Tex[p.lastIdx] == nil {
		return -1, false
	}
	return p.lastIdx, true
}

func (p *DXGIGPUProcessor) NV12RingTextures() []unsafe.Pointer {
	out := make([]unsafe.Pointer, gpuNV12RingSize)
	copy(out, p.nv12Tex[:])
	return out
}

func (p *DXGIGPUProcessor) LastSample(timestampUs, durationUs uint64) (unsafe.Pointer, bool, error) {
	idx, ok := p.LastNV12Slot()
	if !ok {
		return nil, false, nil
	}
	s, err := p.wrapTextureSample(p.nv12Tex[idx], timestampUs, durationUs)
	if err != nil {
		return nil, false, err
	}
	return s, true, nil
}

func (p *DXGIGPUProcessor) Close() {
	if p.srcView != nil {
		comRelease(p.srcView)
		p.srcView = nil
	}
	if p.srcTex != nil {
		comRelease(p.srcTex)
		p.srcTex = nil
	}
	if p.cleanSrcTex != nil {
		comRelease(p.cleanSrcTex)
		p.cleanSrcTex = nil
	}
	for i := 0; i < gpuNV12RingSize; i++ {
		if p.outViews[i] != nil {
			comRelease(p.outViews[i])
			p.outViews[i] = nil
		}
		if p.nv12Tex[i] != nil {
			comRelease(p.nv12Tex[i])
			p.nv12Tex[i] = nil
		}
	}
	if p.dxgiManager != nil {
		comRelease(p.dxgiManager)
		p.dxgiManager = nil
	}
	if p.vp != nil {
		comRelease(p.vp)
		p.vp = nil
	}
	if p.vpEnum != nil {
		comRelease(p.vpEnum)
		p.vpEnum = nil
	}
	if p.videoContext != nil {
		comRelease(p.videoContext)
		p.videoContext = nil
	}
	if p.videoDevice != nil {
		comRelease(p.videoDevice)
		p.videoDevice = nil
	}
}

//go:build windows

package main

import (
	"fmt"
	"runtime"
	"strings"
	"syscall"
	"unsafe"
)

var (
	modOle32  = syscall.NewLazyDLL("ole32.dll")
	modMfplat = syscall.NewLazyDLL("mfplat.dll")

	procCoInitializeEx    = modOle32.NewProc("CoInitializeEx")
	procCoUninitialize    = modOle32.NewProc("CoUninitialize")
	procCoCreateInstance  = modOle32.NewProc("CoCreateInstance")
	procMFStartup         = modMfplat.NewProc("MFStartup")
	procMFShutdown        = modMfplat.NewProc("MFShutdown")
	procMFCreateMediaType = modMfplat.NewProc("MFCreateMediaType")
	procMFCreateSample    = modMfplat.NewProc("MFCreateSample")
	procMFCreateMemBuffer = modMfplat.NewProc("MFCreateMemoryBuffer")
)

type guid struct {
	Data1 uint32
	Data2 uint16
	Data3 uint16
	Data4 [8]byte
}

var (
	clsidCMSH264EncoderMFT = guid{0x6ca50344, 0x051a, 0x4ded, [8]byte{0x97, 0x79, 0xa4, 0x33, 0x05, 0x16, 0x5e, 0x35}}
	iidIMFTransform        = guid{0xbf94c121, 0x5b05, 0x4e6f, [8]byte{0x80, 0x00, 0xba, 0x59, 0x89, 0x61, 0x41, 0x4d}}
	iidICodecAPI           = guid{0x901db4c7, 0x31ce, 0x41a2, [8]byte{0x85, 0xdc, 0x8f, 0xa0, 0xbf, 0x41, 0xb8, 0xda}}

	mfMediaTypeVideo      = guid{0x73646976, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfVideoFormatNV12     = guid{0x3231564e, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfVideoFormatH264     = guid{0x34363248, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfMTMajorType         = guid{0x48eba18e, 0xf8c9, 0x4687, [8]byte{0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f}}
	mfMTSubtype           = guid{0xf7e34c9a, 0x42e8, 0x4714, [8]byte{0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5}}
	mfMTFrameSize         = guid{0x1652c33d, 0xd6b2, 0x4012, [8]byte{0xb8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xa3, 0x7d}}
	mfMTFrameRate         = guid{0xc459a2e8, 0x3d2c, 0x4e44, [8]byte{0xb1, 0x32, 0xfe, 0xe5, 0x15, 0x6c, 0x7b, 0xb0}}
	mfMTPixelAspectRatio  = guid{0xc6376a1e, 0x8d0a, 0x4027, [8]byte{0xbe, 0x45, 0x6d, 0x9a, 0x0a, 0xd3, 0x9b, 0xb6}}
	mfMTDefaultStride     = guid{0x644b4e48, 0x1e02, 0x4516, [8]byte{0xb0, 0xeb, 0xc0, 0x1c, 0xa9, 0xd4, 0x9a, 0xc6}}
	mfMTAvgBitrate        = guid{0x20332624, 0xfb0d, 0x4d9e, [8]byte{0xbd, 0x0d, 0xcb, 0xf6, 0x78, 0x6c, 0x10, 0x2e}}
	mfMTInterlaceMode     = guid{0xe2724bb8, 0xe676, 0x4806, [8]byte{0xb4, 0xb2, 0xa8, 0xd6, 0xef, 0xb4, 0x4c, 0xcd}}
	mfMTMPEG2Profile      = guid{0xad76a80b, 0x2d5c, 0x4e0b, [8]byte{0xb3, 0x75, 0x64, 0xe5, 0x20, 0x13, 0x70, 0x36}}
	mfSampleExtCleanPoint = guid{0x9cdf01d8, 0xa0f0, 0x43ba, [8]byte{0xb0, 0x77, 0xea, 0xa0, 0x6c, 0xbd, 0x72, 0x8a}}

	codecAPILowLatency      = guid{0x9d3ecd55, 0x89e8, 0x490a, [8]byte{0x97, 0x0a, 0x0c, 0x95, 0x48, 0xd5, 0xa5, 0x6e}}
	codecAPIForceKeyFrame   = guid{0x398c1b98, 0x8353, 0x475a, [8]byte{0x9e, 0xf2, 0x8f, 0x26, 0x5d, 0x26, 0x03, 0x45}}
	codecAPIMPVGOPSize      = guid{0x95f31b26, 0x95a4, 0x41aa, [8]byte{0x93, 0x03, 0x24, 0x6a, 0x7f, 0xc6, 0xee, 0xf1}}
	codecAPIDefaultBPics    = guid{0x8d390aac, 0xdc5c, 0x4200, [8]byte{0xb5, 0x7f, 0x81, 0x4d, 0x04, 0xba, 0xba, 0xb2}}
	codecAPIRateControlMode = guid{0x1c0608e9, 0x370c, 0x4710, [8]byte{0x8a, 0x58, 0xcb, 0x61, 0x81, 0xc4, 0x24, 0x23}}
	codecAPIMaxBitRate      = guid{0x9651eae4, 0x39b9, 0x4ebf, [8]byte{0x85, 0xef, 0xd7, 0xf4, 0x44, 0xec, 0x74, 0x65}}
)

const (
	mfVersion = 0x00020070 // MF_VERSION

	coinitMultithreaded = 0x0
	clsctxInprocServer  = 0x1

	mfVideoInterlaceProgressive = 2
	eAVEncH264VProfileBase      = 66
	eAVEncH264VProfileMain      = 77
	eAVEncH264VProfileHigh      = 100

	eAVEncCommonRateControlModeCBR         = 0
	eAVEncCommonRateControlModeLowDelayVBR = 4

	mftMessageNotifyBeginStreaming   = 0x10000000
	mftMessageNotifyStartOfStream    = 0x10000003
	mftMessageCommandDrain           = 0x00000001
	mftOutputStreamProvidesSamples   = 0x00000100
	mftOutputStreamCanProvideSamples = 0x00000200

	mfETransformNeedMoreInput = 0xC00D6D72
	mfETransformStreamChange  = 0xC00D6D61
	mfENotAccepting           = 0xC00D36B5

	vtBool = 11
	vtUI4  = 19
)

type mftOutputStreamInfo struct {
	dwFlags     uint32
	cbSize      uint32
	cbAlignment uint32
}

type mftOutputDataBuffer struct {
	dwStreamID uint32
	pSample    unsafe.Pointer
	dwStatus   uint32
	pEvents    unsafe.Pointer
}

// 24-byte VARIANT on amd64.
type winVariant struct {
	vt        uint16
	reserved1 uint16
	reserved2 uint16
	reserved3 uint16
	val       uint64
	pad       uint64
}

func comSlot(obj unsafe.Pointer, slot int) uintptr {
	vtbl := *(*unsafe.Pointer)(obj)
	return (*[64]uintptr)(vtbl)[slot]
}

func comRelease(obj unsafe.Pointer) {
	if obj != nil {
		_, _, _ = syscall.SyscallN(comSlot(obj, 2), uintptr(obj))
	}
}

func hrFailed(hr uintptr) bool { return int32(hr) < 0 }

func packPair(hi, lo uint32) uint64 { return (uint64(hi) << 32) | uint64(lo) }

type MFH264Encoder struct {
	width           int
	height          int
	fps             int
	bitrate         int
	profileName     string
	mft             unsafe.Pointer
	codecAPI        unsafe.Pointer
	inStreamID      uint32
	outStreamID     uint32
	providesSamples bool
	outBufSize      uint32
	lowLatencyOK    bool
	zeroBFramesOK   bool
	rateCtrlOK      bool
	packer          H264Packer
	loggedPackWait  bool
	comInited       bool
	mfStarted       bool
}

func NewMFH264Encoder(width, height, fps, bitrate int, profile string) (*MFH264Encoder, error) {
	e := &MFH264Encoder{width: width, height: height, fps: fps, bitrate: bitrate}
	cleanup := func() { e.Close() }

	hr, _, _ := procCoInitializeEx.Call(0, coinitMultithreaded)
	if hr == 0 || hr == 1 {
		e.comInited = true
	} else if hr != 0x80010106 { // RPC_E_CHANGED_MODE
		return nil, fmt.Errorf("CoInitializeEx failed: 0x%08x", uint32(hr))
	}

	hr, _, _ = procMFStartup.Call(mfVersion, 0)
	if hrFailed(hr) {
		cleanup()
		return nil, fmt.Errorf("MFStartup failed: 0x%08x", uint32(hr))
	}
	e.mfStarted = true

	var mft unsafe.Pointer
	hr, _, _ = procCoCreateInstance.Call(
		uintptr(unsafe.Pointer(&clsidCMSH264EncoderMFT)),
		0,
		clsctxInprocServer,
		uintptr(unsafe.Pointer(&iidIMFTransform)),
		uintptr(unsafe.Pointer(&mft)),
	)
	if hrFailed(hr) || mft == nil {
		cleanup()
		return nil, fmt.Errorf("create H.264 encoder MFT failed: 0x%08x", uint32(hr))
	}
	e.mft = mft

	var inID, outID uint32
	hr, _, _ = syscall.SyscallN(
		comSlot(e.mft, 5), // IMFTransform::GetStreamIDs
		uintptr(e.mft),
		1, uintptr(unsafe.Pointer(&inID)),
		1, uintptr(unsafe.Pointer(&outID)),
	)
	if hr == 0 {
		e.inStreamID = inID
		e.outStreamID = outID
	}

	// Query ICodecAPI and apply properties both before AND after SetOutputType/SetInputType,
	// because CMSH264EncoderMFT can reset low-latency / B-frame / rate-control state during type negotiation.
	var codecAPI unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(e.mft, 0), // IUnknown::QueryInterface
		uintptr(e.mft),
		uintptr(unsafe.Pointer(&iidICodecAPI)),
		uintptr(unsafe.Pointer(&codecAPI)),
	)
	if !hrFailed(hr) && codecAPI != nil {
		e.codecAPI = codecAPI
		e.applyCodecAPISettings()
	}

	// Set output media type first according to requested H.264 profile.
	switch strings.ToLower(strings.TrimSpace(profile)) {
	case "base", "baseline":
		if err := e.setOutputType(eAVEncH264VProfileBase); err != nil {
			cleanup()
			return nil, err
		}
		e.profileName = "Base"
	case "main":
		if err := e.setOutputType(eAVEncH264VProfileMain); err != nil {
			cleanup()
			return nil, err
		}
		e.profileName = "Main"
	case "", "high":
		if err := e.setOutputType(eAVEncH264VProfileHigh); err != nil {
			if err2 := e.setOutputType(eAVEncH264VProfileMain); err2 != nil {
				cleanup()
				return nil, err
			}
			e.profileName = "Main"
		} else {
			e.profileName = "High"
		}
	default:
		cleanup()
		return nil, fmt.Errorf("unsupported --profile %q (use high, main, or base)", profile)
	}

	if err := e.setInputType(); err != nil {
		cleanup()
		return nil, err
	}

	// Re-apply ICodecAPI settings AFTER type negotiation so they stick for active encoding.
	e.applyCodecAPISettings()
	e.refreshOutputStreamInfo()

	_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageNotifyBeginStreaming, 0)
	_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageNotifyStartOfStream, 0)
	return e, nil
}

func (e *MFH264Encoder) applyCodecAPISettings() {
	if e.codecAPI == nil {
		return
	}
	e.lowLatencyOK = e.setCodecBool(&codecAPILowLatency, true) == nil
	e.zeroBFramesOK = e.setCodecU32(&codecAPIDefaultBPics, 0) == nil
	_ = e.setCodecU32(&codecAPIMPVGOPSize, uint32(e.fps*10))

	rcErr := e.setCodecU32(&codecAPIRateControlMode, eAVEncCommonRateControlModeLowDelayVBR)
	if rcErr != nil {
		rcErr = e.setCodecU32(&codecAPIRateControlMode, eAVEncCommonRateControlModeCBR)
	}
	maxBrErr := e.setCodecU32(&codecAPIMaxBitRate, uint32(e.bitrate))
	e.rateCtrlOK = rcErr == nil && maxBrErr == nil
}

func (e *MFH264Encoder) Summary() string {
	return fmt.Sprintf("profile=%s providesSamples=%v outBufSize=%d codecAPI=%v lowLatency=%v zeroB=%v rateCtrl=%v",
		e.profileName, e.providesSamples, e.outBufSize, e.codecAPI != nil,
		e.lowLatencyOK, e.zeroBFramesOK, e.rateCtrlOK)
}

func (e *MFH264Encoder) refreshOutputStreamInfo() {
	var outInfo mftOutputStreamInfo
	hr, _, _ := syscall.SyscallN(
		comSlot(e.mft, 7), // IMFTransform::GetOutputStreamInfo
		uintptr(e.mft),
		uintptr(e.outStreamID),
		uintptr(unsafe.Pointer(&outInfo)),
	)
	if !hrFailed(hr) {
		e.providesSamples = (outInfo.dwFlags & (mftOutputStreamProvidesSamples | mftOutputStreamCanProvideSamples)) != 0
		e.outBufSize = outInfo.cbSize
	}
	minBuf := uint32(e.width * e.height)
	if e.outBufSize < minBuf {
		e.outBufSize = minBuf
	}
}

func (e *MFH264Encoder) setOutputType(profile uint32) error {
	var mt unsafe.Pointer
	hr, _, _ := procMFCreateMediaType.Call(uintptr(unsafe.Pointer(&mt)))
	if hrFailed(hr) || mt == nil {
		return fmt.Errorf("MFCreateMediaType(out) failed: 0x%08x", uint32(hr))
	}
	defer comRelease(mt)

	_, _, _ = syscall.SyscallN(comSlot(mt, 24), uintptr(mt), uintptr(unsafe.Pointer(&mfMTMajorType)), uintptr(unsafe.Pointer(&mfMediaTypeVideo)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 24), uintptr(mt), uintptr(unsafe.Pointer(&mfMTSubtype)), uintptr(unsafe.Pointer(&mfVideoFormatH264)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTAvgBitrate)), uintptr(uint32(e.bitrate)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTInterlaceMode)), uintptr(mfVideoInterlaceProgressive))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTFrameSize)), uintptr(packPair(uint32(e.width), uint32(e.height))))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTFrameRate)), uintptr(packPair(uint32(e.fps), 1)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTPixelAspectRatio)), uintptr(packPair(1, 1)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTMPEG2Profile)), uintptr(profile))

	hr, _, _ = syscall.SyscallN(comSlot(e.mft, 16), uintptr(e.mft), uintptr(e.outStreamID), uintptr(mt), 0) // SetOutputType
	if hrFailed(hr) {
		return fmt.Errorf("SetOutputType(profile=%d) failed: 0x%08x", profile, uint32(hr))
	}
	return nil
}

func (e *MFH264Encoder) negotiateStreamChangeOutputType() error {
	var availMT unsafe.Pointer
	hr, _, _ := syscall.SyscallN(
		comSlot(e.mft, 14), // IMFTransform::GetOutputAvailableType
		uintptr(e.mft),
		uintptr(e.outStreamID),
		0,
		uintptr(unsafe.Pointer(&availMT)),
	)
	if !hrFailed(hr) && availMT != nil {
		defer comRelease(availMT)
		hrSet, _, _ := syscall.SyscallN(comSlot(e.mft, 16), uintptr(e.mft), uintptr(e.outStreamID), uintptr(availMT), 0)
		if !hrFailed(hrSet) {
			e.applyCodecAPISettings()
			e.refreshOutputStreamInfo()
			return nil
		}
	}
	if err := e.setOutputType(eAVEncH264VProfileMain); err != nil {
		return err
	}
	e.applyCodecAPISettings()
	e.refreshOutputStreamInfo()
	return nil
}

func (e *MFH264Encoder) setInputType() error {
	var mt unsafe.Pointer
	hr, _, _ := procMFCreateMediaType.Call(uintptr(unsafe.Pointer(&mt)))
	if hrFailed(hr) || mt == nil {
		return fmt.Errorf("MFCreateMediaType(in) failed: 0x%08x", uint32(hr))
	}
	defer comRelease(mt)

	_, _, _ = syscall.SyscallN(comSlot(mt, 24), uintptr(mt), uintptr(unsafe.Pointer(&mfMTMajorType)), uintptr(unsafe.Pointer(&mfMediaTypeVideo)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 24), uintptr(mt), uintptr(unsafe.Pointer(&mfMTSubtype)), uintptr(unsafe.Pointer(&mfVideoFormatNV12)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTInterlaceMode)), uintptr(mfVideoInterlaceProgressive))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTFrameSize)), uintptr(packPair(uint32(e.width), uint32(e.height))))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTFrameRate)), uintptr(packPair(uint32(e.fps), 1)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTPixelAspectRatio)), uintptr(packPair(1, 1)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTDefaultStride)), uintptr(uint32(e.width)))

	hr, _, _ = syscall.SyscallN(comSlot(e.mft, 15), uintptr(e.mft), uintptr(e.inStreamID), uintptr(mt), 0) // SetInputType
	if hrFailed(hr) {
		return fmt.Errorf("SetInputType(NV12) failed: 0x%08x", uint32(hr))
	}
	return nil
}

func (e *MFH264Encoder) setCodecBool(api *guid, enabled bool) error {
	if e.codecAPI == nil {
		return fmt.Errorf("no ICodecAPI")
	}
	v := winVariant{vt: vtBool}
	if enabled {
		v.val = 0xffff
	}
	hr, _, _ := syscall.SyscallN(
		comSlot(e.codecAPI, 9), // ICodecAPI::SetValue
		uintptr(e.codecAPI),
		uintptr(unsafe.Pointer(api)),
		uintptr(unsafe.Pointer(&v)),
	)
	runtime.KeepAlive(v)
	if hrFailed(hr) {
		return fmt.Errorf("ICodecAPI SetValue failed: 0x%08x", uint32(hr))
	}
	return nil
}

func (e *MFH264Encoder) setCodecU32(api *guid, val uint32) error {
	if e.codecAPI == nil {
		return fmt.Errorf("no ICodecAPI")
	}
	v := winVariant{vt: vtUI4, val: uint64(val)}
	hr, _, _ := syscall.SyscallN(
		comSlot(e.codecAPI, 9), // ICodecAPI::SetValue
		uintptr(e.codecAPI),
		uintptr(unsafe.Pointer(api)),
		uintptr(unsafe.Pointer(&v)),
	)
	runtime.KeepAlive(v)
	if hrFailed(hr) {
		return fmt.Errorf("ICodecAPI SetValue failed: 0x%08x", uint32(hr))
	}
	return nil
}

func (e *MFH264Encoder) ForceKeyframe() {
	_ = e.setCodecU32(&codecAPIForceKeyFrame, 1)
}

func createContiguousSample(data []byte, timestampUs, durationUs uint64) (unsafe.Pointer, error) {
	var buf unsafe.Pointer
	hr, _, _ := procMFCreateMemBuffer.Call(uintptr(len(data)), uintptr(unsafe.Pointer(&buf)))
	if hrFailed(hr) || buf == nil {
		return nil, fmt.Errorf("MFCreateMemoryBuffer failed: 0x%08x", uint32(hr))
	}
	var lockedPtr unsafe.Pointer
	hr, _, _ = syscall.SyscallN(
		comSlot(buf, 3), // IMFMediaBuffer::Lock
		uintptr(buf),
		uintptr(unsafe.Pointer(&lockedPtr)),
		0, 0,
	)
	if hrFailed(hr) || lockedPtr == nil {
		comRelease(buf)
		return nil, fmt.Errorf("IMFMediaBuffer::Lock failed: 0x%08x", uint32(hr))
	}
	dst := unsafe.Slice((*byte)(lockedPtr), len(data))
	copy(dst, data)
	_, _, _ = syscall.SyscallN(comSlot(buf, 4), uintptr(buf))                         // Unlock
	_, _, _ = syscall.SyscallN(comSlot(buf, 6), uintptr(buf), uintptr(uint32(len(data)))) // SetCurrentLength

	var sample unsafe.Pointer
	hr, _, _ = procMFCreateSample.Call(uintptr(unsafe.Pointer(&sample)))
	if hrFailed(hr) || sample == nil {
		comRelease(buf)
		return nil, fmt.Errorf("MFCreateSample failed: 0x%08x", uint32(hr))
	}
	_, _, _ = syscall.SyscallN(comSlot(sample, 42), uintptr(sample), uintptr(buf)) // AddBuffer
	comRelease(buf)

	_, _, _ = syscall.SyscallN(comSlot(sample, 36), uintptr(sample), uintptr(timestampUs*10)) // SetSampleTime
	_, _, _ = syscall.SyscallN(comSlot(sample, 38), uintptr(sample), uintptr(durationUs*10))  // SetSampleDuration
	return sample, nil
}

func createEmptySample(capacity uint32) (unsafe.Pointer, error) {
	var buf unsafe.Pointer
	hr, _, _ := procMFCreateMemBuffer.Call(uintptr(capacity), uintptr(unsafe.Pointer(&buf)))
	if hrFailed(hr) || buf == nil {
		return nil, fmt.Errorf("MFCreateMemoryBuffer(out) failed: 0x%08x", uint32(hr))
	}
	var sample unsafe.Pointer
	hr, _, _ = procMFCreateSample.Call(uintptr(unsafe.Pointer(&sample)))
	if hrFailed(hr) || sample == nil {
		comRelease(buf)
		return nil, fmt.Errorf("MFCreateSample(out) failed: 0x%08x", uint32(hr))
	}
	_, _, _ = syscall.SyscallN(comSlot(sample, 42), uintptr(sample), uintptr(buf))
	comRelease(buf)
	return sample, nil
}

func extractSampleBytes(sample unsafe.Pointer) ([]byte, bool, uint64, error) {
	var clean uint32
	_, _, _ = syscall.SyscallN(
		comSlot(sample, 7), // IMFAttributes::GetUINT32
		uintptr(sample),
		uintptr(unsafe.Pointer(&mfSampleExtCleanPoint)),
		uintptr(unsafe.Pointer(&clean)),
	)
	var sampleTime int64
	hrTime, _, _ := syscall.SyscallN(
		comSlot(sample, 35), // IMFSample::GetSampleTime
		uintptr(sample),
		uintptr(unsafe.Pointer(&sampleTime)),
	)

	var buf unsafe.Pointer
	hr, _, _ := syscall.SyscallN(
		comSlot(sample, 41), // IMFSample::ConvertToContiguousBuffer
		uintptr(sample),
		uintptr(unsafe.Pointer(&buf)),
	)
	if hrFailed(hr) || buf == nil {
		return nil, false, 0, fmt.Errorf("ConvertToContiguousBuffer failed: 0x%08x", uint32(hr))
	}
	defer comRelease(buf)

	var ptr unsafe.Pointer
	var curLen uint32
	hr, _, _ = syscall.SyscallN(
		comSlot(buf, 3), // IMFMediaBuffer::Lock
		uintptr(buf),
		uintptr(unsafe.Pointer(&ptr)),
		0,
		uintptr(unsafe.Pointer(&curLen)),
	)
	if hrFailed(hr) || ptr == nil {
		return nil, false, 0, fmt.Errorf("output Lock failed: 0x%08x", uint32(hr))
	}
	out := make([]byte, curLen)
	copy(out, unsafe.Slice((*byte)(ptr), int(curLen)))
	_, _, _ = syscall.SyscallN(comSlot(buf, 4), uintptr(buf)) // Unlock

	tsUs := uint64(0)
	if !hrFailed(hrTime) && sampleTime > 0 {
		tsUs = uint64(sampleTime) / 10
	}
	return out, clean != 0, tsUs, nil
}

func (e *MFH264Encoder) Encode(nv12 []byte, timestampUs, durationUs uint64) ([]VideoPacket, error) {
	sample, err := createContiguousSample(nv12, timestampUs, durationUs)
	if err != nil {
		return nil, err
	}
	defer comRelease(sample)

	hr, _, _ := syscall.SyscallN(
		comSlot(e.mft, 24), // IMFTransform::ProcessInput
		uintptr(e.mft),
		uintptr(e.inStreamID),
		uintptr(sample),
		0,
	)
	if uint32(hr) == mfENotAccepting {
		packets, derr := e.drainOutputs(timestampUs)
		if derr != nil {
			return packets, derr
		}
		hr, _, _ = syscall.SyscallN(
			comSlot(e.mft, 24),
			uintptr(e.mft),
			uintptr(e.inStreamID),
			uintptr(sample),
			0,
		)
		if hrFailed(hr) {
			return packets, fmt.Errorf("ProcessInput retry failed: 0x%08x", uint32(hr))
		}
		more, err := e.drainOutputs(timestampUs)
		return append(packets, more...), err
	}
	if hrFailed(hr) {
		return nil, fmt.Errorf("ProcessInput failed: 0x%08x", uint32(hr))
	}
	return e.drainOutputs(timestampUs)
}

func (e *MFH264Encoder) drainOutputs(fallbackTimestampUs uint64) ([]VideoPacket, error) {
	var packets []VideoPacket
	streamChanges := 0
	for iter := 0; iter < 32; iter++ {
		var outBuf mftOutputDataBuffer
		outBuf.dwStreamID = e.outStreamID
		if !e.providesSamples {
			s, err := createEmptySample(e.outBufSize)
			if err != nil {
				return packets, err
			}
			outBuf.pSample = s
		}
		var status uint32
		hr, _, _ := syscall.SyscallN(
			comSlot(e.mft, 25), // IMFTransform::ProcessOutput
			uintptr(e.mft),
			0, 1,
			uintptr(unsafe.Pointer(&outBuf)),
			uintptr(unsafe.Pointer(&status)),
		)
		runtime.KeepAlive(outBuf)
		if outBuf.pEvents != nil {
			comRelease(outBuf.pEvents)
			outBuf.pEvents = nil
		}
		if uint32(hr) == mfETransformNeedMoreInput {
			if outBuf.pSample != nil {
				comRelease(outBuf.pSample)
			}
			return packets, nil
		}
		if uint32(hr) == mfETransformStreamChange {
			if outBuf.pSample != nil {
				comRelease(outBuf.pSample)
			}
			streamChanges++
			if streamChanges > 4 {
				return packets, fmt.Errorf("ProcessOutput repeated MF_E_TRANSFORM_STREAM_CHANGE")
			}
			if err := e.negotiateStreamChangeOutputType(); err != nil {
				return packets, err
			}
			continue
		}
		if hrFailed(hr) {
			if outBuf.pSample != nil {
				comRelease(outBuf.pSample)
			}
			return packets, fmt.Errorf("ProcessOutput failed: 0x%08x", uint32(hr))
		}
		if outBuf.pSample != nil {
			raw, clean, tsUs, err := extractSampleBytes(outBuf.pSample)
			comRelease(outBuf.pSample)
			if err != nil {
				return packets, err
			}
			if tsUs == 0 {
				tsUs = fallbackTimestampUs
			}
			pkt, ok, perr := e.packer.Pack(raw, uint16(e.width), uint16(e.height), tsUs, clean)
			if perr != nil {
				if !e.loggedPackWait {
					e.loggedPackWait = true
					hostLogf("Encoder waiting for H.264 IDR/parameter sets (%v); requesting keyframe", perr)
				}
				e.ForceKeyframe()
				continue
			}
			if ok {
				packets = append(packets, pkt)
			}
		}
	}
	return packets, nil
}

func (e *MFH264Encoder) Close() {
	if e.mft != nil {
		_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageCommandDrain, 0)
	}
	if e.codecAPI != nil {
		comRelease(e.codecAPI)
		e.codecAPI = nil
	}
	if e.mft != nil {
		comRelease(e.mft)
		e.mft = nil
	}
	if e.mfStarted {
		procMFShutdown.Call()
		e.mfStarted = false
	}
	if e.comInited {
		procCoUninitialize.Call()
		e.comInited = false
	}
}

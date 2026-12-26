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
	procCoTaskMemFree     = modOle32.NewProc("CoTaskMemFree")
	procMFStartup         = modMfplat.NewProc("MFStartup")
	procMFShutdown        = modMfplat.NewProc("MFShutdown")
	procMFCreateMediaType = modMfplat.NewProc("MFCreateMediaType")
	procMFCreateSample    = modMfplat.NewProc("MFCreateSample")
	procMFCreateMemBuffer = modMfplat.NewProc("MFCreateMemoryBuffer")
	procMFTEnumEx         = modMfplat.NewProc("MFTEnumEx")
)

type guid struct {
	Data1 uint32
	Data2 uint16
	Data3 uint16
	Data4 [8]byte
}

// 32-byte MFT_REGISTER_TYPE_INFO.
type mftRegisterTypeInfo struct {
	guidMajorType guid
	guidSubtype   guid
}

var (
	clsidCMSH264EncoderMFT    = guid{0x6ca50344, 0x051a, 0x4ded, [8]byte{0x97, 0x79, 0xa4, 0x33, 0x05, 0x16, 0x5e, 0x35}}
	iidIMFTransform           = guid{0xbf94c121, 0x5b05, 0x4e6f, [8]byte{0x80, 0x00, 0xba, 0x59, 0x89, 0x61, 0x41, 0x4d}}
	iidICodecAPI              = guid{0x901db4c7, 0x31ce, 0x41a2, [8]byte{0x85, 0xdc, 0x8f, 0xa0, 0xbf, 0x41, 0xb8, 0xda}}
	iidIMFMediaEventGenerator = guid{0x2cd0bd52, 0xbcd5, 0x4b89, [8]byte{0xb6, 0x2c, 0xea, 0xdc, 0x0c, 0x03, 0x1e, 0x7d}}

	mftCategoryVideoEncoder = guid{0xf79eac7d, 0xe545, 0x4387, [8]byte{0xbd, 0xee, 0xd6, 0x47, 0xd7, 0xbd, 0xe4, 0x2a}}
	mfTransformAsync        = guid{0xf81a699a, 0x649a, 0x497d, [8]byte{0x8c, 0x73, 0x29, 0xf8, 0xfe, 0xd6, 0xad, 0x7a}}
	mfTransformAsyncUnlock  = guid{0xe5666d6b, 0x3422, 0x4eb6, [8]byte{0xa4, 0x21, 0xda, 0x7d, 0xb1, 0xf8, 0xe2, 0x07}}
	mftFriendlyNameAttr     = guid{0x314ffbae, 0x5b41, 0x4c95, [8]byte{0x9c, 0x19, 0x4e, 0x7d, 0x58, 0x6f, 0xac, 0xe3}}

	mfMediaTypeVideo      = guid{0x73646976, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfVideoFormatNV12     = guid{0x3231564e, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfVideoFormatH264     = guid{0x34363248, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfVideoFormatHEVC     = guid{0x43564548, 0x0000, 0x0010, [8]byte{0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
	mfSAD3D11Aware        = guid{0x206b4fc8, 0xfcf9, 0x4c51, [8]byte{0xaf, 0xe3, 0x97, 0x64, 0x36, 0x9e, 0x33, 0xa0}}
	mfMTVideoPrimaries    = guid{0xdbfbe4d7, 0x0740, 0x4ee0, [8]byte{0x81, 0x92, 0x85, 0x0a, 0xb0, 0xe2, 0x19, 0x35}}
	mfMTYUVMatrix         = guid{0x3e23d450, 0x2c75, 0x4d25, [8]byte{0xa0, 0x0e, 0xb9, 0x16, 0x70, 0xd1, 0x23, 0x27}}
	mfMTTransferFunction  = guid{0x5fb0fce9, 0xbe5c, 0x4935, [8]byte{0xa8, 0x11, 0xec, 0x83, 0x8f, 0x8e, 0xed, 0x93}}
	mfMTVideoNominalRange = guid{0xc21b8ee5, 0xb956, 0x4071, [8]byte{0x8d, 0xaf, 0x32, 0x5e, 0xdf, 0x5c, 0xab, 0x11}}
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
	codecAPIMeanBitRate     = guid{0xf7222374, 0x2144, 0x4815, [8]byte{0xb5, 0x50, 0xa3, 0x7f, 0x8e, 0x12, 0xee, 0x52}}
	codecAPIMaxBitRate      = guid{0x9651eae4, 0x39b9, 0x4ebf, [8]byte{0x85, 0xef, 0xd7, 0xf4, 0x44, 0xec, 0x74, 0x65}}
	codecAPIBufferSize      = guid{0x0db96574, 0xb6a4, 0x4c8b, [8]byte{0x81, 0x06, 0x37, 0x73, 0xde, 0x03, 0x10, 0xcd}}
	codecAPIQualityVsSpeed  = guid{0x98332df8, 0x03cd, 0x476b, [8]byte{0x89, 0xfa, 0x3f, 0x9e, 0x44, 0x2d, 0xec, 0x9f}}
)

const (
	mfVersion = 0x00020070 // MF_VERSION

	coinitMultithreaded = 0x0
	clsctxInprocServer  = 0x1

	mftEnumFlagHardware      = 0x00000004
	mftEnumFlagSortAndFilter = 0x00000040

	meTransformNeedInput     = 601
	meTransformHaveOutput    = 602
	meTransformDrainComplete = 603
	mfEventFlagNoWait        = 1
	mfENoEventsAvailable     = 0xC00D3E80

	mfVideoInterlaceProgressive = 2
	eAVEncH264VProfileBase      = 66
	eAVEncH264VProfileMain      = 77
	eAVEncH264VProfileHigh      = 100
	eAVEncH265VProfileMain420_8 = 1

	eAVEncCommonRateControlModeCBR         = 0
	eAVEncCommonRateControlModeLowDelayVBR = 4

	mftMessageSetD3DManager        = 0x00000002
	mftMessageNotifyBeginStreaming = 0x10000000
	mftMessageNotifyStartOfStream    = 0x10000003
	mftMessageNotifyEndOfStream      = 0x10000004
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

// Compile-time Win64 ABI struct size checks.
var (
	_ [32]byte = [unsafe.Sizeof(mftRegisterTypeInfo{})]byte{}
	_ [24]byte = [unsafe.Sizeof(winVariant{})]byte{}
)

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

func mfGetFriendlyName(attrs unsafe.Pointer) string {
	if attrs == nil {
		return ""
	}
	var pwsz *uint16
	var cch uint32
	hr, _, _ := syscall.SyscallN(
		comSlot(attrs, 13), // IMFAttributes::GetAllocatedString
		uintptr(attrs),
		uintptr(unsafe.Pointer(&mftFriendlyNameAttr)),
		uintptr(unsafe.Pointer(&pwsz)),
		uintptr(unsafe.Pointer(&cch)),
	)
	if hrFailed(hr) || pwsz == nil {
		return ""
	}
	defer procCoTaskMemFree.Call(uintptr(unsafe.Pointer(pwsz)))
	if cch == 0 {
		return ""
	}
	return strings.TrimSpace(syscall.UTF16ToString(unsafe.Slice(pwsz, int(cch))))
}

type MFH264Encoder struct {
	width            int
	height           int
	fps              int
	bitrate          int
	codec            VideoCodec
	strictHEVC       bool
	dxgiManager      unsafe.Pointer
	zeroCopyGPU      bool
	profileName      string
	friendlyName     string
	isHardware       bool
	isAsync          bool
	activate         unsafe.Pointer
	mft              unsafe.Pointer
	eventGen         unsafe.Pointer
	codecAPI         unsafe.Pointer
	inStreamID       uint32
	outStreamID      uint32
	needInputCount   int
	providesSamples  bool
	outBufSize       uint32
	lowLatencyOK     bool
	zeroBFramesOK    bool
	rateCtrlOK       bool
	rcModeName       string
	meanBrOK         bool
	maxBrOK          bool
	vbvBytes         uint32
	gopFrames        uint32
	qualityVsSpeedOK bool
	packer           H264Packer
	hevcPacker       HEVCPacker
	loggedPackWait   bool
	comInited        bool
	mfStarted        bool
}

func NewMFH264Encoder(width, height, fps, bitrate int, profile string) (*MFH264Encoder, error) {
	return NewMFEncoder(width, height, fps, bitrate, CodecH264, profile, nil, false, true)
}

func NewMFH264EncoderWithOptions(width, height, fps, bitrate int, profile string, forceSW bool) (*MFH264Encoder, error) {
	return NewMFEncoder(width, height, fps, bitrate, CodecH264, profile, nil, forceSW, true)
}

func NewMFEncoder(width, height, fps, bitrate int, codec VideoCodec, profile string, dxgiManager unsafe.Pointer, forceSW bool, strictHEVC bool) (*MFH264Encoder, error) {
	e := &MFH264Encoder{
		width:       width,
		height:      height,
		fps:         fps,
		bitrate:     bitrate,
		codec:       codec,
		strictHEVC:  strictHEVC,
		dxgiManager: dxgiManager,
	}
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

	if !forceSW {
		if err := e.tryCreateHardwareMFT(profile); err == nil {
			return e, nil
		} else {
			if codec == CodecHEVC || dxgiManager != nil {
				cleanup()
				return nil, err
			}
			hostLogf("Hardware H.264 MFT unavailable (%v); falling back to software CMSH264EncoderMFT", err)
			e.resetTransformState()
		}
	}
	if codec == CodecHEVC {
		cleanup()
		return nil, fmt.Errorf("software HEVC encoder not enabled")
	}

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
	e.friendlyName = "Microsoft H.264 Software Encoder"
	e.isHardware = false
	e.isAsync = false

	if err := e.configureAndStartMFT(profile); err != nil {
		cleanup()
		return nil, err
	}
	return e, nil
}

func (e *MFH264Encoder) resetTransformState() {
	if e.eventGen != nil {
		comRelease(e.eventGen)
		e.eventGen = nil
	}
	if e.codecAPI != nil {
		comRelease(e.codecAPI)
		e.codecAPI = nil
	}
	if e.mft != nil {
		comRelease(e.mft)
		e.mft = nil
	}
	if e.activate != nil {
		_, _, _ = syscall.SyscallN(comSlot(e.activate, 34), uintptr(e.activate)) // IMFActivate::ShutdownObject
		comRelease(e.activate)
		e.activate = nil
	}
	e.isHardware = false
	e.isAsync = false
	e.zeroCopyGPU = false
	e.friendlyName = ""
	e.needInputCount = 0
	e.inStreamID = 0
	e.outStreamID = 0
	e.providesSamples = false
	e.outBufSize = 0
	e.lowLatencyOK = false
	e.zeroBFramesOK = false
	e.rateCtrlOK = false
	e.qualityVsSpeedOK = false
}

func (e *MFH264Encoder) tryCreateHardwareMFT(profile string) error {
	if err := procMFTEnumEx.Find(); err != nil {
		return fmt.Errorf("MFTEnumEx unavailable: %w", err)
	}

	outSubtype := mfVideoFormatH264
	codecLabel := "H.264"
	if e.codec == CodecHEVC {
		outSubtype = mfVideoFormatHEVC
		codecLabel = "HEVC"
	}
	inType := mftRegisterTypeInfo{guidMajorType: mfMediaTypeVideo, guidSubtype: mfVideoFormatNV12}
	outType := mftRegisterTypeInfo{guidMajorType: mfMediaTypeVideo, guidSubtype: outSubtype}

	var ppActivate *unsafe.Pointer
	var count uint32
	flags := uint32(mftEnumFlagHardware | mftEnumFlagSortAndFilter)
	hr, _, _ := procMFTEnumEx.Call(
		uintptr(unsafe.Pointer(&mftCategoryVideoEncoder)),
		uintptr(flags),
		uintptr(unsafe.Pointer(&inType)),
		uintptr(unsafe.Pointer(&outType)),
		uintptr(unsafe.Pointer(&ppActivate)),
		uintptr(unsafe.Pointer(&count)),
	)
	if hrFailed(hr) {
		return fmt.Errorf("MFTEnumEx(%s) failed: 0x%08x", codecLabel, uint32(hr))
	}
	if ppActivate == nil || count == 0 {
		if ppActivate != nil {
			procCoTaskMemFree.Call(uintptr(unsafe.Pointer(ppActivate)))
		}
		return fmt.Errorf("no hardware NV12->%s MFTs found", codecLabel)
	}

	activates := unsafe.Slice(ppActivate, int(count))
	defer func() {
		for _, act := range activates {
			if act != nil {
				comRelease(act)
			}
		}
		procCoTaskMemFree.Call(uintptr(unsafe.Pointer(ppActivate)))
	}()

	names := make([]string, len(activates))
	var order []int
	var others []int
	for i, act := range activates {
		if act == nil {
			continue
		}
		names[i] = mfGetFriendlyName(act)
		if strings.Contains(strings.ToLower(names[i]), "nvidia") {
			order = append(order, i)
		} else {
			others = append(others, i)
		}
	}
	order = append(order, others...)
	hostLogf("Enumerated %d hardware %s MFT(s): %v", len(activates), codecLabel, names)

	var lastErr error
	for _, idx := range order {
		act := activates[idx]
		name := names[idx]
		if name == "" {
			name = fmt.Sprintf("Hardware %s MFT #%d", codecLabel, idx)
		}
		if err := e.activateHardwareCandidate(act, name, profile); err == nil {
			// Take ownership of the chosen IMFActivate so Close() can call ShutdownObject.
			activates[idx] = nil
			return nil
		} else {
			if e.activate == act {
				// resetTransformState() shuts down and releases e.activate; prevent double-release in defer.
				activates[idx] = nil
			}
			hostLogf("Hardware MFT candidate %q skipped: %v", name, err)
			lastErr = err
			e.resetTransformState()
		}
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("no usable hardware %s MFT", codecLabel)
	}
	return lastErr
}

func (e *MFH264Encoder) activateHardwareCandidate(act unsafe.Pointer, name, profile string) error {
	var mft unsafe.Pointer
	hr, _, _ := syscall.SyscallN(
		comSlot(act, 33), // IMFActivate::ActivateObject
		uintptr(act),
		uintptr(unsafe.Pointer(&iidIMFTransform)),
		uintptr(unsafe.Pointer(&mft)),
	)
	if hrFailed(hr) || mft == nil {
		return fmt.Errorf("ActivateObject failed: 0x%08x", uint32(hr))
	}
	e.activate = act
	e.mft = mft
	e.friendlyName = name
	e.isHardware = true

	// Check and unlock asynchronous MFT before calling GetStreamIDs or type negotiation.
	var attrs unsafe.Pointer
	var d3d11Aware uint32
	hr, _, _ = syscall.SyscallN(comSlot(e.mft, 8), uintptr(e.mft), uintptr(unsafe.Pointer(&attrs))) // GetAttributes
	if !hrFailed(hr) && attrs != nil {
		var asyncFlag uint32
		hrA, _, _ := syscall.SyscallN(
			comSlot(attrs, 7), // IMFAttributes::GetUINT32
			uintptr(attrs),
			uintptr(unsafe.Pointer(&mfTransformAsync)),
			uintptr(unsafe.Pointer(&asyncFlag)),
		)
		if !hrFailed(hrA) && asyncFlag != 0 {
			hrU, _, _ := syscall.SyscallN(
				comSlot(attrs, 21), // IMFAttributes::SetUINT32
				uintptr(attrs),
				uintptr(unsafe.Pointer(&mfTransformAsyncUnlock)),
				1,
			)
			if hrFailed(hrU) {
				comRelease(attrs)
				return fmt.Errorf("MF_TRANSFORM_ASYNC_UNLOCK failed: 0x%08x", uint32(hrU))
			}
			e.isAsync = true
		}
		_, _, _ = syscall.SyscallN(
			comSlot(attrs, 7),
			uintptr(attrs),
			uintptr(unsafe.Pointer(&mfSAD3D11Aware)),
			uintptr(unsafe.Pointer(&d3d11Aware)),
		)
		comRelease(attrs)
	}

	if e.isAsync {
		var eventGen unsafe.Pointer
		hr, _, _ = syscall.SyscallN(
			comSlot(e.mft, 0),
			uintptr(e.mft),
			uintptr(unsafe.Pointer(&iidIMFMediaEventGenerator)),
			uintptr(unsafe.Pointer(&eventGen)),
		)
		if hrFailed(hr) || eventGen == nil {
			return fmt.Errorf("QueryInterface(IMFMediaEventGenerator) failed: 0x%08x", uint32(hr))
		}
		e.eventGen = eventGen
	}

	if e.dxgiManager != nil {
		if d3d11Aware == 0 {
			return fmt.Errorf("MFT is not MF_SA_D3D11_AWARE")
		}
		hrD3D, _, _ := syscall.SyscallN(
			comSlot(e.mft, 23), // ProcessMessage
			uintptr(e.mft),
			mftMessageSetD3DManager,
			uintptr(e.dxgiManager),
		)
		if hrFailed(hrD3D) {
			return fmt.Errorf("MFT_MESSAGE_SET_D3D_MANAGER failed: 0x%08x", uint32(hrD3D))
		}
		e.zeroCopyGPU = true
	}
	return e.configureAndStartMFT(profile)
}

func (e *MFH264Encoder) configureAndStartMFT(profile string) error {
	var inID, outID uint32
	hr, _, _ := syscall.SyscallN(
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
	// because MFTs can reset low-latency / B-frame / rate-control state during type negotiation.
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

	// Set output media type first according to codec and profile.
	if e.codec == CodecHEVC {
		if err := e.setOutputType(eAVEncH265VProfileMain420_8); err != nil {
			if err2 := e.setOutputType(0); err2 != nil {
				return err
			}
		}
		e.profileName = "Main"
	} else {
		switch strings.ToLower(strings.TrimSpace(profile)) {
		case "base", "baseline":
			if err := e.setOutputType(eAVEncH264VProfileBase); err != nil {
				return err
			}
			e.profileName = "Base"
		case "main":
			if err := e.setOutputType(eAVEncH264VProfileMain); err != nil {
				return err
			}
			e.profileName = "Main"
		case "", "high":
			if err := e.setOutputType(eAVEncH264VProfileHigh); err != nil {
				if err2 := e.setOutputType(eAVEncH264VProfileMain); err2 != nil {
					return err
				}
				e.profileName = "Main"
			} else {
				e.profileName = "High"
			}
		default:
			return fmt.Errorf("unsupported --profile %q (use high, main, or base)", profile)
		}
	}

	if err := e.setInputType(); err != nil {
		return err
	}

	// Re-apply ICodecAPI settings AFTER type negotiation so they stick for active encoding.
	e.applyCodecAPISettings()
	if e.codec == CodecHEVC && !e.lowLatencyOK && !e.zeroBFramesOK {
		hostLogf("Warning: HEVC MFT %q did not confirm lowLatency or zeroB; continuing to match 08:15 behavior", e.friendlyName)
	}
	e.refreshOutputStreamInfo()

	_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageNotifyBeginStreaming, 0)
	_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageNotifyStartOfStream, 0)
	return nil
}

func (e *MFH264Encoder) applyVBVBufferSize(bps int) uint32 {
	for _, vbv := range encoderVBVBufferLadder(bps, e.fps) {
		if e.setCodecU32(&codecAPIBufferSize, vbv) == nil {
			return vbv
		}
	}
	return 0
}

func (e *MFH264Encoder) applyCodecAPISettings() {
	if e.codecAPI == nil {
		return
	}
	// 0 = maximum encoding speed / lowest latency.
	// Preserve accepted pre-negotiation capability flags if a post-negotiation call fails.
	if e.setCodecU32(&codecAPIQualityVsSpeed, 0) == nil {
		e.qualityVsSpeedOK = true
	}
	if e.setCodecBool(&codecAPILowLatency, true) == nil {
		e.lowLatencyOK = true
	}
	if e.setCodecU32(&codecAPIDefaultBPics, 0) == nil {
		e.zeroBFramesOK = true
	}
	for _, gop := range encoderGOPLadder(e.fps) {
		if e.setCodecU32(&codecAPIMPVGOPSize, gop) == nil {
			e.gopFrames = gop
			break
		}
	}

	// Prefer strict CBR for predictable per-frame UDP burst sizes; fall back to LowDelayVBR.
	rcErr := e.setCodecU32(&codecAPIRateControlMode, eAVEncCommonRateControlModeCBR)
	if rcErr == nil {
		e.rcModeName = "CBR"
	} else {
		rcErr = e.setCodecU32(&codecAPIRateControlMode, eAVEncCommonRateControlModeLowDelayVBR)
		if rcErr == nil {
			e.rcModeName = "LowDelayVBR"
		}
	}
	maxBrErr := e.setCodecU32(&codecAPIMaxBitRate, uint32(e.bitrate))
	if maxBrErr == nil {
		e.maxBrOK = true
	}
	meanBrErr := e.setCodecU32(&codecAPIMeanBitRate, uint32(e.bitrate))
	if meanBrErr == nil {
		e.meanBrOK = true
	}
	if rcErr == nil && (meanBrErr == nil || maxBrErr == nil) {
		e.rateCtrlOK = true
	}
	if vbv := e.applyVBVBufferSize(e.bitrate); vbv > 0 {
		e.vbvBytes = vbv
	}
}

func (e *MFH264Encoder) Bitrate() int { return e.bitrate }

// SetBitrate dynamically adjusts mean, max, and VBV buffer size via ICodecAPI.
// Must only be called on the stream loop goroutine that owns e.
func (e *MFH264Encoder) SetBitrate(bps int) bool {
	if e == nil || e.codecAPI == nil || bps <= 0 {
		return false
	}
	var meanErr, maxErr error
	if bps > e.bitrate {
		maxErr = e.setCodecU32(&codecAPIMaxBitRate, uint32(bps))
		meanErr = e.setCodecU32(&codecAPIMeanBitRate, uint32(bps))
	} else {
		meanErr = e.setCodecU32(&codecAPIMeanBitRate, uint32(bps))
		maxErr = e.setCodecU32(&codecAPIMaxBitRate, uint32(bps))
	}
	if meanErr == nil || maxErr == nil {
		e.bitrate = bps
		if vbv := e.applyVBVBufferSize(bps); vbv > 0 {
			e.vbvBytes = vbv
		}
		return true
	}
	return false
}

func (e *MFH264Encoder) Codec() VideoCodec    { return e.codec }
func (e *MFH264Encoder) IsZeroCopyGPU() bool  { return e.zeroCopyGPU }
func (e *MFH264Encoder) IsDirectNVENC() bool  { return false }
func (e *MFH264Encoder) SupportsRPI() bool    { return false }
func (e *MFH264Encoder) InvalidateRefFrames(_ []uint64) error {
	return fmt.Errorf("RPI unsupported on Media Foundation encoder")
}
func (e *MFH264Encoder) EncodeNV12Slot(_ int, _, _ uint64) ([]VideoPacket, error) {
	return nil, fmt.Errorf("NV12 ring slot encode unsupported on Media Foundation encoder")
}

func (e *MFH264Encoder) Summary() string {
	mode := "SW-sync"
	if e.isHardware && e.isAsync {
		mode = "HW-async"
	} else if e.isHardware {
		mode = "HW-sync"
	} else if e.isAsync {
		mode = "SW-async"
	}
	path := "CPU-NV12"
	if e.zeroCopyGPU {
		path = "GPU-zero-copy"
	}
	codecName := "H.264"
	if e.codec == CodecHEVC {
		codecName = "HEVC"
	}
	rc := e.rcModeName
	if rc == "" {
		rc = "default"
	}
	return fmt.Sprintf("encoder=%q codec=%s path=%s mode=%s profile=%s providesSamples=%v outBufSize=%d codecAPI=%v qVsS=%v lowLatency=%v zeroB=%v rateCtrl=%v rc=%s meanBr=%v maxBr=%v vbv=%dB gop=%d",
		e.friendlyName, codecName, path, mode, e.profileName, e.providesSamples, e.outBufSize, e.codecAPI != nil,
		e.qualityVsSpeedOK, e.lowLatencyOK, e.zeroBFramesOK, e.rateCtrlOK, rc, e.meanBrOK, e.maxBrOK, e.vbvBytes, e.gopFrames)
}

func (e *MFH264Encoder) ShortSummary() string {
	lower := strings.ToLower(e.friendlyName)
	vendor := "SW"
	switch {
	case strings.Contains(lower, "nvidia"):
		vendor = "NVIDIA"
	case strings.Contains(lower, "intel"):
		vendor = "Intel"
	case strings.Contains(lower, "amd") || strings.Contains(lower, "radeon"):
		vendor = "AMD"
	case e.isHardware:
		vendor = "HW"
	}
	path := "CPU"
	if e.zeroCopyGPU {
		path = "GPU"
	}
	if e.codec == CodecHEVC {
		return fmt.Sprintf("HEVC (H.265) · %s %s", vendor, path)
	}
	return fmt.Sprintf("H.264 · %s %s (%s)", vendor, path, e.profileName)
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
	err := e.setOutputTypeWithAttrs(profile, true)
	if err == nil {
		return nil
	}
	return e.setOutputTypeWithAttrs(profile, false)
}

func (e *MFH264Encoder) setOutputTypeWithAttrs(profile uint32, withColorAttrs bool) error {
	var mt unsafe.Pointer
	hr, _, _ := procMFCreateMediaType.Call(uintptr(unsafe.Pointer(&mt)))
	if hrFailed(hr) || mt == nil {
		return fmt.Errorf("MFCreateMediaType(out) failed: 0x%08x", uint32(hr))
	}
	defer comRelease(mt)

	outSubtype := mfVideoFormatH264
	if e.codec == CodecHEVC {
		outSubtype = mfVideoFormatHEVC
	}
	_, _, _ = syscall.SyscallN(comSlot(mt, 24), uintptr(mt), uintptr(unsafe.Pointer(&mfMTMajorType)), uintptr(unsafe.Pointer(&mfMediaTypeVideo)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 24), uintptr(mt), uintptr(unsafe.Pointer(&mfMTSubtype)), uintptr(unsafe.Pointer(&outSubtype)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTAvgBitrate)), uintptr(uint32(e.bitrate)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTInterlaceMode)), uintptr(mfVideoInterlaceProgressive))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTFrameSize)), uintptr(packPair(uint32(e.width), uint32(e.height))))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTFrameRate)), uintptr(packPair(uint32(e.fps), 1)))
	_, _, _ = syscall.SyscallN(comSlot(mt, 22), uintptr(mt), uintptr(unsafe.Pointer(&mfMTPixelAspectRatio)), uintptr(packPair(1, 1)))
	if withColorAttrs {
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTVideoPrimaries)), 2)    // BT.709
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTYUVMatrix)), 1)         // BT.709
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTTransferFunction)), 5)  // BT.709
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTVideoNominalRange)), 2) // 16..235
	}
	if profile != 0 {
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTMPEG2Profile)), uintptr(profile))
	}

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
	if e.codec == CodecHEVC {
		if err := e.setOutputType(eAVEncH265VProfileMain420_8); err != nil {
			if err2 := e.setOutputType(0); err2 != nil {
				return err
			}
		}
	} else if err := e.setOutputType(eAVEncH264VProfileMain); err != nil {
		return err
	}
	e.applyCodecAPISettings()
	e.refreshOutputStreamInfo()
	return nil
}

func (e *MFH264Encoder) setInputType() error {
	err := e.setInputTypeWithAttrs(true)
	if err == nil {
		return nil
	}
	return e.setInputTypeWithAttrs(false)
}

func (e *MFH264Encoder) setInputTypeWithAttrs(withColorAttrs bool) error {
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
	if withColorAttrs {
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTVideoPrimaries)), 2)
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTYUVMatrix)), 1)
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTTransferFunction)), 5)
		_, _, _ = syscall.SyscallN(comSlot(mt, 21), uintptr(mt), uintptr(unsafe.Pointer(&mfMTVideoNominalRange)), 2)
	}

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
	_, _, _ = syscall.SyscallN(comSlot(buf, 4), uintptr(buf))                             // Unlock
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

func (e *MFH264Encoder) packOutput(raw []byte, tsUs uint64, clean bool) (VideoPacket, bool, error) {
	if e.codec == CodecHEVC {
		return e.hevcPacker.Pack(raw, uint16(e.width), uint16(e.height), tsUs, clean)
	}
	return e.packer.Pack(raw, uint16(e.width), uint16(e.height), tsUs, clean)
}

func (e *MFH264Encoder) EncodeSample(sample unsafe.Pointer, timestampUs, durationUs uint64) ([]VideoPacket, error) {
	if e.isAsync {
		return e.encodeSampleAsync(sample, timestampUs)
	}
	hr, _, _ := syscall.SyscallN(
		comSlot(e.mft, 24),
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

func (e *MFH264Encoder) Encode(nv12 []byte, timestampUs, durationUs uint64) ([]VideoPacket, error) {
	sample, err := createContiguousSample(nv12, timestampUs, durationUs)
	if err != nil {
		return nil, err
	}
	defer comRelease(sample)
	return e.EncodeSample(sample, timestampUs, durationUs)
}

func (e *MFH264Encoder) nextEvent(flags uint32) (uint32, bool, error) {
	var ev unsafe.Pointer
	hr, _, _ := syscall.SyscallN(
		comSlot(e.eventGen, 3), // IMFMediaEventGenerator::GetEvent
		uintptr(e.eventGen),
		uintptr(flags),
		uintptr(unsafe.Pointer(&ev)),
	)
	if uint32(hr) == mfENoEventsAvailable {
		return 0, false, nil
	}
	if hrFailed(hr) || ev == nil {
		return 0, false, fmt.Errorf("GetEvent failed: 0x%08x", uint32(hr))
	}
	defer comRelease(ev)

	var evType uint32
	hr, _, _ = syscall.SyscallN(comSlot(ev, 33), uintptr(ev), uintptr(unsafe.Pointer(&evType))) // IMFMediaEvent::GetType
	if hrFailed(hr) {
		return 0, false, fmt.Errorf("IMFMediaEvent::GetType failed: 0x%08x", uint32(hr))
	}
	return evType, true, nil
}

func (e *MFH264Encoder) encodeSampleAsync(sample unsafe.Pointer, timestampUs uint64) ([]VideoPacket, error) {
	var packets []VideoPacket
	drainNoWait := func() error {
		for i := 0; i < 64; i++ {
			evType, ok, err := e.nextEvent(mfEventFlagNoWait)
			if err != nil {
				return err
			}
			if !ok {
				return nil
			}
			switch evType {
			case meTransformNeedInput:
				e.needInputCount++
			case meTransformHaveOutput:
				pkt, hasPkt, perr := e.pullOutput(timestampUs)
				if perr != nil {
					return perr
				}
				if hasPkt {
					packets = append(packets, pkt)
				}
			}
		}
		return nil
	}

	if err := drainNoWait(); err != nil {
		return packets, err
	}

	for wait := 0; e.needInputCount == 0 && wait < 64; wait++ {
		evType, ok, err := e.nextEvent(0)
		if err != nil {
			return packets, err
		}
		if !ok {
			continue
		}
		switch evType {
		case meTransformNeedInput:
			e.needInputCount++
		case meTransformHaveOutput:
			pkt, hasPkt, perr := e.pullOutput(timestampUs)
			if perr != nil {
				return packets, perr
			}
			if hasPkt {
				packets = append(packets, pkt)
			}
		case meTransformDrainComplete:
			return packets, nil
		}
	}
	if e.needInputCount == 0 {
		return packets, fmt.Errorf("async MFT did not emit METransformNeedInput")
	}

	e.needInputCount--
	hr, _, _ := syscall.SyscallN(
		comSlot(e.mft, 24), // IMFTransform::ProcessInput
		uintptr(e.mft),
		uintptr(e.inStreamID),
		uintptr(sample),
		0,
	)
	if uint32(hr) == mfENotAccepting {
		return packets, fmt.Errorf("async MFT returned MF_E_NOTACCEPTING after METransformNeedInput")
	}
	if hrFailed(hr) {
		return packets, fmt.Errorf("ProcessInput(async) failed: 0x%08x", uint32(hr))
	}

	// Wait for either the encoded output frame or an early NeedInput (priming).
	for wait := 0; wait < 64; wait++ {
		evType, ok, err := e.nextEvent(0)
		if err != nil {
			return packets, err
		}
		if !ok {
			continue
		}
		switch evType {
		case meTransformHaveOutput:
			pkt, hasPkt, perr := e.pullOutput(timestampUs)
			if perr != nil {
				return packets, perr
			}
			if hasPkt {
				packets = append(packets, pkt)
			}
			if err := drainNoWait(); err != nil {
				return packets, err
			}
			return packets, nil
		case meTransformNeedInput:
			e.needInputCount++
			if err := drainNoWait(); err != nil {
				return packets, err
			}
			return packets, nil
		case meTransformDrainComplete:
			return packets, nil
		}
	}
	return packets, nil
}

func (e *MFH264Encoder) pullOutput(fallbackTimestampUs uint64) (VideoPacket, bool, error) {
	for streamChanges := 0; streamChanges <= 4; streamChanges++ {
		var outBuf mftOutputDataBuffer
		outBuf.dwStreamID = e.outStreamID
		if !e.providesSamples {
			s, err := createEmptySample(e.outBufSize)
			if err != nil {
				return VideoPacket{}, false, err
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
			return VideoPacket{}, false, nil
		}
		if uint32(hr) == mfETransformStreamChange {
			if outBuf.pSample != nil {
				comRelease(outBuf.pSample)
			}
			if err := e.negotiateStreamChangeOutputType(); err != nil {
				return VideoPacket{}, false, err
			}
			continue
		}
		if hrFailed(hr) {
			if outBuf.pSample != nil {
				comRelease(outBuf.pSample)
			}
			return VideoPacket{}, false, fmt.Errorf("ProcessOutput failed: 0x%08x", uint32(hr))
		}
		if outBuf.pSample == nil {
			return VideoPacket{}, false, nil
		}
		raw, clean, tsUs, err := extractSampleBytes(outBuf.pSample)
		comRelease(outBuf.pSample)
		if err != nil {
			return VideoPacket{}, false, err
		}
		if tsUs == 0 {
			tsUs = fallbackTimestampUs
		}
		pkt, ok, perr := e.packOutput(raw, tsUs, clean)
		if perr != nil {
			if !e.loggedPackWait {
				e.loggedPackWait = true
				hostLogf("Encoder waiting for IDR/parameter sets (%v); requesting keyframe", perr)
			}
			e.ForceKeyframe()
			return VideoPacket{}, false, nil
		}
		return pkt, ok, nil
	}
	return VideoPacket{}, false, fmt.Errorf("ProcessOutput repeated MF_E_TRANSFORM_STREAM_CHANGE")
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
			pkt, ok, perr := e.packOutput(raw, tsUs, clean)
			if perr != nil {
				if !e.loggedPackWait {
					e.loggedPackWait = true
					hostLogf("Encoder waiting for IDR/parameter sets (%v); requesting keyframe", perr)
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
		_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageNotifyEndOfStream, uintptr(e.inStreamID))
		_, _, _ = syscall.SyscallN(comSlot(e.mft, 23), uintptr(e.mft), mftMessageCommandDrain, 0)
	}
	if e.eventGen != nil {
		comRelease(e.eventGen)
		e.eventGen = nil
	}
	if e.codecAPI != nil {
		comRelease(e.codecAPI)
		e.codecAPI = nil
	}
	if e.mft != nil {
		comRelease(e.mft)
		e.mft = nil
	}
	if e.activate != nil {
		_, _, _ = syscall.SyscallN(comSlot(e.activate, 34), uintptr(e.activate)) // IMFActivate::ShutdownObject
		comRelease(e.activate)
		e.activate = nil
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

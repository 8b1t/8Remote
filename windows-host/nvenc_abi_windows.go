//go:build windows

package main

import (
	"encoding/binary"
	"syscall"
	"unsafe"
)

var (
	modNVEnc                        = syscall.NewLazyDLL("nvEncodeAPI64.dll")
	procNVEncGetMaxSupportedVersion = modNVEnc.NewProc("NvEncodeAPIGetMaxSupportedVersion")
	procNVEncCreateInstance         = modNVEnc.NewProc("NvEncodeAPICreateInstance")
)

const (
	nvencMinDriverVersion  = uint32((13 << 4) | 0) // 0xd0 (API 13.0)
	nvencAPIVersion        = uint32(13)            // 0x0000000d
	nvencInfiniteGOPLength = uint32(0xffffffff)

	nvencFunctionListVer              = uint32(0x7002000d)
	nvencCapsParamVer                 = uint32(0x7001000d)
	nvencOpenEncodeSessionExParamsVer = uint32(0x7001000d)
	nvencPresetConfigVer              = uint32(0xf005000d)
	nvencConfigVer                    = uint32(0xf009000d)
	nvencInitializeParamsVer          = uint32(0xf007000d)
	nvencReconfigureParamsVer         = uint32(0xf002000d)
	nvencCreateBitstreamBufferVer     = uint32(0x7001000d)
	nvencLockBitstreamVer             = uint32(0xf002000d)
	nvencRegisterResourceVer          = uint32(0x7005000d)
	nvencMapInputResourceVer          = uint32(0x7004000d)
	nvencPicParamsVer                 = uint32(0xf007000d)

	nvencStatusSuccess             = uint32(0)
	nvencStatusErrInvalidParam     = uint32(8)
	nvencStatusErrUnsupportedParam = uint32(12)
	nvencStatusErrInvalidVersion   = uint32(15)
	nvencStatusErrNeedMoreInput    = uint32(17)

	nvencDeviceTypeDirectX        = uint32(0)
	nvencInputResourceTypeDirectX = uint32(0)
	nvencBufferFormatUndefined    = uint32(0x0)
	nvencBufferFormatNV12         = uint32(0x1)
	nvencBufferUsageInputImage    = uint32(0x0)

	nvencTuningInfoUltraLowLatency = uint32(3)
	nvencRCModeCBR                 = uint32(0x2)
	nvencMultiPassDisabled         = uint32(0x0)

	nvencPicStructFrame = uint32(0x1)
	nvencPicTypeP       = uint32(0x0)
	nvencPicTypeI       = uint32(0x2)
	nvencPicTypeIDR     = uint32(0x3)

	nvencPicFlagForceIntra   = uint32(0x1)
	nvencPicFlagForceIDR     = uint32(0x2)
	nvencPicFlagOutputSPSPPS = uint32(0x4)
	nvencPicFlagEOS          = uint32(0x8)

	nvencCapsSupportRefPicInvalidation = uint32(28)
)

var (
	nvencCodecH264GUID = guid{0x6bc82762, 0x4e63, 0x4ca4, [8]byte{0xaa, 0x85, 0x1e, 0x50, 0xf3, 0x21, 0xf6, 0xbf}}
	nvencCodecHEVCGUID = guid{0x790cdc88, 0x4522, 0x4d7b, [8]byte{0x94, 0x25, 0xbd, 0xa9, 0x97, 0x5f, 0x76, 0x03}}

	nvencPresetP1GUID = guid{0xfc0a8d3e, 0x45f8, 0x4cf8, [8]byte{0x80, 0xc7, 0x29, 0x88, 0x71, 0x59, 0x0e, 0xbf}}
	nvencPresetP2GUID = guid{0xf581cfb8, 0x88d6, 0x4381, [8]byte{0x93, 0xf0, 0xdf, 0x13, 0xf9, 0xc2, 0x7d, 0xab}}

	nvencH264ProfileBaselineGUID = guid{0x0727bcaa, 0x78c4, 0x4c83, [8]byte{0x8c, 0x2f, 0xef, 0x3d, 0xff, 0x26, 0x7c, 0x6a}}
	nvencH264ProfileMainGUID     = guid{0x60b5c1d4, 0x67fe, 0x4790, [8]byte{0x94, 0xd5, 0xc4, 0x72, 0x6d, 0x7b, 0x6e, 0x6d}}
	nvencH264ProfileHighGUID     = guid{0xe7cbc309, 0x4f7a, 0x4b89, [8]byte{0xaf, 0x2a, 0xd5, 0x37, 0xc9, 0x2b, 0xe3, 0x10}}
	nvencHEVCProfileMainGUID     = guid{0xb514c39a, 0xb55b, 0x40fa, [8]byte{0x87, 0x8f, 0xf1, 0x25, 0x3b, 0x4d, 0xfd, 0xec}}
)

type nvencFunctionList struct {
	Version                        uint32
	Reserved                       uint32
	NvEncOpenEncodeSession         uintptr
	NvEncGetEncodeGUIDCount        uintptr
	NvEncGetEncodeProfileGUIDCount uintptr
	NvEncGetEncodeProfileGUIDs     uintptr
	NvEncGetEncodeGUIDs            uintptr
	NvEncGetInputFormatCount       uintptr
	NvEncGetInputFormats           uintptr
	NvEncGetEncodeCaps             uintptr
	NvEncGetEncodePresetCount      uintptr
	NvEncGetEncodePresetGUIDs      uintptr
	NvEncGetEncodePresetConfig     uintptr
	NvEncInitializeEncoder         uintptr
	NvEncCreateInputBuffer         uintptr
	NvEncDestroyInputBuffer        uintptr
	NvEncCreateBitstreamBuffer     uintptr
	NvEncDestroyBitstreamBuffer    uintptr
	NvEncEncodePicture             uintptr
	NvEncLockBitstream             uintptr
	NvEncUnlockBitstream           uintptr
	NvEncLockInputBuffer           uintptr
	NvEncUnlockInputBuffer         uintptr
	NvEncGetEncodeStats            uintptr
	NvEncGetSequenceParams         uintptr
	NvEncRegisterAsyncEvent        uintptr
	NvEncUnregisterAsyncEvent      uintptr
	NvEncMapInputResource          uintptr
	NvEncUnmapInputResource        uintptr
	NvEncDestroyEncoder            uintptr
	NvEncInvalidateRefFrames       uintptr
	NvEncOpenEncodeSessionEx       uintptr
	NvEncRegisterResource          uintptr
	NvEncUnregisterResource        uintptr
	NvEncReconfigureEncoder        uintptr
	Reserved1                      uintptr
	NvEncCreateMVBuffer            uintptr
	NvEncDestroyMVBuffer           uintptr
	NvEncRunMotionEstimationOnly   uintptr
	NvEncGetLastErrorString        uintptr
	NvEncSetIOCudaStreams          uintptr
	NvEncGetEncodePresetConfigEx   uintptr
	NvEncGetSequenceParamEx        uintptr
	NvEncRestoreEncoderState       uintptr
	NvEncLookaheadPicture          uintptr
	Reserved2                      [277]uintptr
}

type nvencCapsParam struct {
	Version     uint32
	CapsToQuery uint32
	Reserved    [62]uint32
}

type nvencOpenEncodeSessionExParams struct {
	Version    uint32
	DeviceType uint32
	Device     uintptr
	Reserved   uintptr
	APIVersion uint32
	Reserved1  [253]uint32
	Reserved2  [64]uintptr
}

type nvencQP struct {
	InterP uint32
	InterB uint32
	Intra  uint32
}

type nvencRCParams struct {
	Version                uint32
	RateControlMode        uint32
	ConstQP                nvencQP
	AverageBitRate         uint32
	MaxBitRate             uint32
	VbvBufferSize          uint32
	VbvInitialDelay        uint32
	BitFields              uint32
	MinQP                  nvencQP
	MaxQP                  nvencQP
	InitialRCQP            nvencQP
	TemporalLayerIdxMask   uint32
	TemporalLayerQP        [8]uint8
	TargetQuality          uint8
	TargetQualityLSB       uint8
	LookaheadDepth         uint16
	LowDelayKeyFrameScale  uint8
	YDcQPIndexOffset       int8
	UDcQPIndexOffset       int8
	VDcQPIndexOffset       int8
	QpMapMode              uint32
	MultiPass              uint32
	AlphaLayerBitrateRatio uint32
	CbQPIndexOffset        int8
	CrQPIndexOffset        int8
	Reserved2              uint16
	LookaheadLevel         uint32
	Reserved               [3]uint32
}

type nvencConfig struct {
	Version            uint32
	ProfileGUID        guid
	GopLength          uint32
	FrameIntervalP     int32
	MonoChromeEncoding uint32
	FrameFieldMode     uint32
	MvPrecision        uint32
	RCParams           nvencRCParams
	EncodeCodecConfig  [224]uint64
	Reserved           [278]uint32
	Reserved2          [64]uintptr
}

func (c *nvencConfig) patchH264CodecConfig(idrPeriod, maxNumRefFrames uint32) {
	b := unsafe.Slice((*byte)(unsafe.Pointer(&c.EncodeCodecConfig[0])), 1792)
	flags := binary.LittleEndian.Uint32(b[0:4])
	flags &^= uint32(1 << 7) // clear disableSPSPPS
	flags |= uint32(1 << 12) // set repeatSPSPPS
	binary.LittleEndian.PutUint32(b[0:4], flags)
	binary.LittleEndian.PutUint32(b[8:12], idrPeriod)
	binary.LittleEndian.PutUint32(b[60:64], maxNumRefFrames)
}

func (c *nvencConfig) patchHEVCCodecConfig(idrPeriod, maxNumRefFramesInDPB uint32) {
	b := unsafe.Slice((*byte)(unsafe.Pointer(&c.EncodeCodecConfig[0])), 1792)
	flags := binary.LittleEndian.Uint32(b[16:20])
	flags &^= uint32(1 << 6) // clear disableSPSPPS
	flags |= uint32(1 << 7)  // set repeatSPSPPS
	binary.LittleEndian.PutUint32(b[16:20], flags)
	binary.LittleEndian.PutUint32(b[20:24], idrPeriod)
	binary.LittleEndian.PutUint32(b[32:36], maxNumRefFramesInDPB)
}

type nvencPresetConfig struct {
	Version   uint32
	Reserved  uint32
	PresetCfg nvencConfig
	Reserved1 [256]uint32
	Reserved2 [64]uintptr
}

type nvencInitializeParams struct {
	Version                 uint32
	EncodeGUID              guid
	PresetGUID              guid
	EncodeWidth             uint32
	EncodeHeight            uint32
	DarWidth                uint32
	DarHeight               uint32
	FrameRateNum            uint32
	FrameRateDen            uint32
	EnableEncodeAsync       uint32
	EnablePTD               uint32
	BitFields               uint32
	PrivDataSize            uint32
	Reserved                uint32
	PrivData                uintptr
	EncodeConfig            uintptr
	MaxEncodeWidth          uint32
	MaxEncodeHeight         uint32
	MaxMEHintCountsPerBlock [8]uint32
	TuningInfo              uint32
	BufferFormat            uint32
	Reserved1               [286]uint32
	Reserved2               [64]uintptr
}

type nvencReconfigureParams struct {
	Version            uint32
	Reserved           uint32
	ReInitEncodeParams nvencInitializeParams
	BitFields          uint32
	Reserved2          uint32
}

type nvencCreateBitstreamBuffer struct {
	Version            uint32
	Size               uint32
	MemoryHeap         uint32
	Reserved           uint32
	BitstreamBuffer    uintptr
	BitstreamBufferPtr uintptr
	Reserved1          [58]uint32
	Reserved2          [64]uintptr
}

type nvencLockBitstream struct {
	Version              uint32
	BitFields            uint32
	OutputBitstream      uintptr
	SliceOffsets         uintptr
	FrameIdx             uint32
	HwEncodeStatus       uint32
	NumSlices            uint32
	BitstreamSizeInBytes uint32
	OutputTimeStamp      uint64
	OutputDuration       uint64
	BitstreamBufferPtr   uintptr
	PictureType          uint32
	PictureStruct        uint32
	FrameAvgQP           uint32
	FrameSatd            uint32
	LtrFrameIdx          uint32
	LtrFrameBitmap       uint32
	Tail                 [182]uint64
}

type nvencRegisterResource struct {
	Version            uint32
	ResourceType       uint32
	Width              uint32
	Height             uint32
	Pitch              uint32
	SubResourceIndex   uint32
	ResourceToRegister uintptr
	RegisteredResource uintptr
	BufferFormat       uint32
	BufferUsage        uint32
	Tail               [186]uint64
}

type nvencMapInputResource struct {
	Version            uint32
	SubResourceIndex   uint32
	InputResource      uintptr
	RegisteredResource uintptr
	MappedResource     uintptr
	MappedBufferFmt    uint32
	Reserved1          [251]uint32
	Reserved2          [63]uintptr
}

type nvencPicParams struct {
	Version         uint32
	InputWidth      uint32
	InputHeight     uint32
	InputPitch      uint32
	EncodePicFlags  uint32
	FrameIdx        uint32
	InputTimeStamp  uint64
	InputDuration   uint64
	InputBuffer     uintptr
	OutputBitstream uintptr
	CompletionEvent uintptr
	BufferFmt       uint32
	PictureStruct   uint32
	PictureType     uint32
	_pad            uint32
	Tail            [410]uint64
}

// Compile-time Win64 ABI size and offset assertions for NVIDIA Video Codec SDK 13.0.
var (
	_ [2568]byte = [unsafe.Sizeof(nvencFunctionList{})]byte{}
	_ [96]byte   = [unsafe.Offsetof(nvencFunctionList{}.NvEncInitializeEncoder)]byte{}
	_ [120]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncCreateBitstreamBuffer)]byte{}
	_ [128]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncDestroyBitstreamBuffer)]byte{}
	_ [136]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncEncodePicture)]byte{}
	_ [144]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncLockBitstream)]byte{}
	_ [152]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncUnlockBitstream)]byte{}
	_ [208]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncMapInputResource)]byte{}
	_ [216]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncUnmapInputResource)]byte{}
	_ [224]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncDestroyEncoder)]byte{}
	_ [232]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncInvalidateRefFrames)]byte{}
	_ [240]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncOpenEncodeSessionEx)]byte{}
	_ [248]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncRegisterResource)]byte{}
	_ [256]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncUnregisterResource)]byte{}
	_ [264]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncReconfigureEncoder)]byte{}
	_ [272]byte  = [unsafe.Offsetof(nvencFunctionList{}.Reserved1)]byte{}
	_ [304]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncGetLastErrorString)]byte{}
	_ [320]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncGetEncodePresetConfigEx)]byte{}
	_ [344]byte  = [unsafe.Offsetof(nvencFunctionList{}.NvEncLookaheadPicture)]byte{}
	_ [352]byte  = [unsafe.Offsetof(nvencFunctionList{}.Reserved2)]byte{}

	_ [256]byte = [unsafe.Sizeof(nvencCapsParam{})]byte{}
	_ [8]byte   = [unsafe.Offsetof(nvencCapsParam{}.Reserved)]byte{}

	_ [1552]byte = [unsafe.Sizeof(nvencOpenEncodeSessionExParams{})]byte{}
	_ [24]byte   = [unsafe.Offsetof(nvencOpenEncodeSessionExParams{}.APIVersion)]byte{}
	_ [1040]byte = [unsafe.Offsetof(nvencOpenEncodeSessionExParams{}.Reserved2)]byte{}

	_ [12]byte  = [unsafe.Sizeof(nvencQP{})]byte{}
	_ [128]byte = [unsafe.Sizeof(nvencRCParams{})]byte{}
	_ [28]byte  = [unsafe.Offsetof(nvencRCParams{}.VbvBufferSize)]byte{}
	_ [92]byte  = [unsafe.Offsetof(nvencRCParams{}.LowDelayKeyFrameScale)]byte{}
	_ [100]byte = [unsafe.Offsetof(nvencRCParams{}.MultiPass)]byte{}
	_ [116]byte = [unsafe.Offsetof(nvencRCParams{}.Reserved)]byte{}

	_ [3584]byte = [unsafe.Sizeof(nvencConfig{})]byte{}
	_ [40]byte   = [unsafe.Offsetof(nvencConfig{}.RCParams)]byte{}
	_ [168]byte  = [unsafe.Offsetof(nvencConfig{}.EncodeCodecConfig)]byte{}
	_ [1960]byte = [unsafe.Offsetof(nvencConfig{}.Reserved)]byte{}
	_ [3072]byte = [unsafe.Offsetof(nvencConfig{}.Reserved2)]byte{}

	_ [5128]byte = [unsafe.Sizeof(nvencPresetConfig{})]byte{}
	_ [8]byte    = [unsafe.Offsetof(nvencPresetConfig{}.PresetCfg)]byte{}
	_ [3592]byte = [unsafe.Offsetof(nvencPresetConfig{}.Reserved1)]byte{}
	_ [4616]byte = [unsafe.Offsetof(nvencPresetConfig{}.Reserved2)]byte{}

	_ [1800]byte = [unsafe.Sizeof(nvencInitializeParams{})]byte{}
	_ [88]byte   = [unsafe.Offsetof(nvencInitializeParams{}.EncodeConfig)]byte{}
	_ [96]byte   = [unsafe.Offsetof(nvencInitializeParams{}.MaxEncodeWidth)]byte{}
	_ [136]byte  = [unsafe.Offsetof(nvencInitializeParams{}.TuningInfo)]byte{}
	_ [140]byte  = [unsafe.Offsetof(nvencInitializeParams{}.BufferFormat)]byte{}
	_ [1288]byte = [unsafe.Offsetof(nvencInitializeParams{}.Reserved2)]byte{}

	_ [1816]byte = [unsafe.Sizeof(nvencReconfigureParams{})]byte{}
	_ [8]byte    = [unsafe.Offsetof(nvencReconfigureParams{}.ReInitEncodeParams)]byte{}
	_ [1808]byte = [unsafe.Offsetof(nvencReconfigureParams{}.BitFields)]byte{}
	_ [1812]byte = [unsafe.Offsetof(nvencReconfigureParams{}.Reserved2)]byte{}

	_ [776]byte = [unsafe.Sizeof(nvencCreateBitstreamBuffer{})]byte{}
	_ [16]byte  = [unsafe.Offsetof(nvencCreateBitstreamBuffer{}.BitstreamBuffer)]byte{}
	_ [264]byte = [unsafe.Offsetof(nvencCreateBitstreamBuffer{}.Reserved2)]byte{}

	_ [1544]byte = [unsafe.Sizeof(nvencLockBitstream{})]byte{}
	_ [8]byte    = [unsafe.Offsetof(nvencLockBitstream{}.OutputBitstream)]byte{}
	_ [36]byte   = [unsafe.Offsetof(nvencLockBitstream{}.BitstreamSizeInBytes)]byte{}
	_ [40]byte   = [unsafe.Offsetof(nvencLockBitstream{}.OutputTimeStamp)]byte{}
	_ [56]byte   = [unsafe.Offsetof(nvencLockBitstream{}.BitstreamBufferPtr)]byte{}
	_ [64]byte   = [unsafe.Offsetof(nvencLockBitstream{}.PictureType)]byte{}
	_ [88]byte   = [unsafe.Offsetof(nvencLockBitstream{}.Tail)]byte{}

	_ [1536]byte = [unsafe.Sizeof(nvencRegisterResource{})]byte{}
	_ [24]byte   = [unsafe.Offsetof(nvencRegisterResource{}.ResourceToRegister)]byte{}
	_ [32]byte   = [unsafe.Offsetof(nvencRegisterResource{}.RegisteredResource)]byte{}
	_ [40]byte   = [unsafe.Offsetof(nvencRegisterResource{}.BufferFormat)]byte{}
	_ [44]byte   = [unsafe.Offsetof(nvencRegisterResource{}.BufferUsage)]byte{}

	_ [1544]byte = [unsafe.Sizeof(nvencMapInputResource{})]byte{}
	_ [16]byte   = [unsafe.Offsetof(nvencMapInputResource{}.RegisteredResource)]byte{}
	_ [24]byte   = [unsafe.Offsetof(nvencMapInputResource{}.MappedResource)]byte{}
	_ [32]byte   = [unsafe.Offsetof(nvencMapInputResource{}.MappedBufferFmt)]byte{}
	_ [1040]byte = [unsafe.Offsetof(nvencMapInputResource{}.Reserved2)]byte{}

	_ [3360]byte = [unsafe.Sizeof(nvencPicParams{})]byte{}
	_ [40]byte   = [unsafe.Offsetof(nvencPicParams{}.InputBuffer)]byte{}
	_ [48]byte   = [unsafe.Offsetof(nvencPicParams{}.OutputBitstream)]byte{}
	_ [56]byte   = [unsafe.Offsetof(nvencPicParams{}.CompletionEvent)]byte{}
	_ [64]byte   = [unsafe.Offsetof(nvencPicParams{}.BufferFmt)]byte{}
	_ [68]byte   = [unsafe.Offsetof(nvencPicParams{}.PictureStruct)]byte{}
	_ [72]byte   = [unsafe.Offsetof(nvencPicParams{}.PictureType)]byte{}
	_ [80]byte   = [unsafe.Offsetof(nvencPicParams{}.Tail)]byte{}
)

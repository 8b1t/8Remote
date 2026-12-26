//go:build windows

package main

import (
	"errors"
	"fmt"
	"runtime"
	"strings"
	"syscall"
	"unsafe"
)

// VideoEncoder is implemented by both direct NVENCEncoder and fallback MFH264Encoder.
type VideoEncoder interface {
	Codec() VideoCodec
	Bitrate() int
	SetBitrate(bps int) bool
	IsZeroCopyGPU() bool
	IsDirectNVENC() bool
	SupportsRPI() bool
	ForceKeyframe()
	InvalidateRefFrames(timestamps []uint64) error
	Encode(nv12 []byte, tsUs, durUs uint64) ([]VideoPacket, error)
	EncodeSample(sample unsafe.Pointer, tsUs, durUs uint64) ([]VideoPacket, error)
	EncodeNV12Slot(slot int, tsUs, durUs uint64) ([]VideoPacket, error)
	Summary() string
	ShortSummary() string
	Close()
}

var (
	_ VideoEncoder = (*MFH264Encoder)(nil)
	_ VideoEncoder = (*NVENCEncoder)(nil)
)

// NVENCEncoder drives nvEncodeAPI64.dll directly on the D3D11 device with zero-copy
// NV12 ring registration, strict CBR single-frame VBV, zero B-frames, and optional RPI.
type NVENCEncoder struct {
	width          int
	height         int
	fps            int
	bitrate        int
	vbvBits        uint32
	lowDelayScale  uint8
	codec          VideoCodec
	profileName    string
	presetName     string
	driverVersion  uint32
	rpiSupported   bool
	fn             nvencFunctionList
	encoder        uintptr
	encConfig      nvencConfig
	initParams     nvencInitializeParams
	bitstreamBuf   uintptr
	registeredRes  []uintptr
	forceIDR       bool
	frameIdx       uint32
	packer         H264Packer
	hevcPacker     HEVCPacker
	loggedPackWait bool
}

func nvencReadCString(ptr uintptr) string {
	if ptr == 0 || procRtlMoveMemory.Find() != nil {
		return ""
	}
	const maxLen = 256
	var out [maxLen]byte
	n := 0
	for n < maxLen {
		_, _, _ = procRtlMoveMemory.Call(uintptr(unsafe.Pointer(&out[n])), ptr+uintptr(n), 1)
		if out[n] == 0 {
			break
		}
		n++
	}
	return strings.TrimSpace(string(out[:n]))
}

func (e *NVENCEncoder) lastErrorString() string {
	if e.encoder == 0 || e.fn.NvEncGetLastErrorString == 0 {
		return ""
	}
	p, _, _ := syscall.SyscallN(e.fn.NvEncGetLastErrorString, e.encoder)
	return nvencReadCString(p)
}

func (e *NVENCEncoder) formatStatus(op string, status uintptr) error {
	code := uint32(status)
	if detail := e.lastErrorString(); detail != "" {
		return fmt.Errorf("%s failed: status=%d (%s)", op, code, detail)
	}
	return fmt.Errorf("%s failed: status=%d", op, code)
}

type nvencStageError struct {
	code string
	err  error
}

func (e *nvencStageError) Error() string { return e.err.Error() }
func (e *nvencStageError) Unwrap() error { return e.err }

func wrapNVENCStage(code string, err error) error {
	return &nvencStageError{code: sanitizeNvencErrCode(code), err: err}
}

func nvencErrorCode(err error) string {
	if err == nil {
		return ""
	}
	var se *nvencStageError
	if errors.As(err, &se) && se.code != "" {
		return se.code
	}
	return "err"
}

func NewNVENCEncoder(d3d11Device unsafe.Pointer, nv12Ring []unsafe.Pointer, width, height, fps, bitrate int, codec VideoCodec, profile string) (*NVENCEncoder, error) {
	if d3d11Device == nil || len(nv12Ring) == 0 {
		return nil, wrapNVENCStage("no-ring", errors.New("NVENC requires a D3D11 device and non-empty NV12 texture ring"))
	}
	for i, tex := range nv12Ring {
		if tex == nil {
			return nil, wrapNVENCStage("no-ring", fmt.Errorf("NVENC NV12 ring slot %d is nil", i))
		}
	}
	if err := modNVEnc.Load(); err != nil {
		return nil, wrapNVENCStage("dll", fmt.Errorf("nvEncodeAPI64.dll unavailable: %w", err))
	}
	if err := procNVEncGetMaxSupportedVersion.Find(); err != nil {
		return nil, wrapNVENCStage("dll", fmt.Errorf("NvEncodeAPIGetMaxSupportedVersion unavailable: %w", err))
	}
	if err := procNVEncCreateInstance.Find(); err != nil {
		return nil, wrapNVENCStage("dll", fmt.Errorf("NvEncodeAPICreateInstance unavailable: %w", err))
	}

	var maxVer uint32
	st, _, _ := procNVEncGetMaxSupportedVersion.Call(uintptr(unsafe.Pointer(&maxVer)))
	if uint32(st) != nvencStatusSuccess {
		return nil, wrapNVENCStage(fmt.Sprintf("maxver:%d", uint32(st)), fmt.Errorf("NvEncodeAPIGetMaxSupportedVersion failed: status=%d", uint32(st)))
	}
	if maxVer < nvencMinDriverVersion {
		return nil, wrapNVENCStage(fmt.Sprintf("ver:%d.%d", maxVer>>4, maxVer&0xf), fmt.Errorf("NVENC driver API %d.%d < required 13.0", maxVer>>4, maxVer&0xf))
	}

	e := &NVENCEncoder{
		width:         width,
		height:        height,
		fps:           fps,
		bitrate:       bitrate,
		codec:         codec,
		driverVersion: maxVer,
	}
	e.fn.Version = nvencFunctionListVer
	st, _, _ = procNVEncCreateInstance.Call(uintptr(unsafe.Pointer(&e.fn)))
	if uint32(st) != nvencStatusSuccess {
		return nil, wrapNVENCStage(fmt.Sprintf("create:%d", uint32(st)), fmt.Errorf("NvEncodeAPICreateInstance failed: status=%d", uint32(st)))
	}
	for _, entry := range []struct {
		name string
		ptr  uintptr
	}{
		{"nvEncOpenEncodeSessionEx", e.fn.NvEncOpenEncodeSessionEx},
		{"nvEncGetEncodeCaps", e.fn.NvEncGetEncodeCaps},
		{"nvEncGetEncodePresetConfigEx", e.fn.NvEncGetEncodePresetConfigEx},
		{"nvEncInitializeEncoder", e.fn.NvEncInitializeEncoder},
		{"nvEncReconfigureEncoder", e.fn.NvEncReconfigureEncoder},
		{"nvEncCreateBitstreamBuffer", e.fn.NvEncCreateBitstreamBuffer},
		{"nvEncDestroyBitstreamBuffer", e.fn.NvEncDestroyBitstreamBuffer},
		{"nvEncRegisterResource", e.fn.NvEncRegisterResource},
		{"nvEncUnregisterResource", e.fn.NvEncUnregisterResource},
		{"nvEncMapInputResource", e.fn.NvEncMapInputResource},
		{"nvEncUnmapInputResource", e.fn.NvEncUnmapInputResource},
		{"nvEncEncodePicture", e.fn.NvEncEncodePicture},
		{"nvEncLockBitstream", e.fn.NvEncLockBitstream},
		{"nvEncUnlockBitstream", e.fn.NvEncUnlockBitstream},
		{"nvEncInvalidateRefFrames", e.fn.NvEncInvalidateRefFrames},
		{"nvEncDestroyEncoder", e.fn.NvEncDestroyEncoder},
	} {
		if entry.ptr == 0 {
			return nil, wrapNVENCStage("fn-missing", fmt.Errorf("NVENC function list missing %s", entry.name))
		}
	}

	openParams := nvencOpenEncodeSessionExParams{
		Version:    nvencOpenEncodeSessionExParamsVer,
		DeviceType: nvencDeviceTypeDirectX,
		Device:     uintptr(d3d11Device),
		APIVersion: nvencAPIVersion,
	}
	st, _, _ = syscall.SyscallN(
		e.fn.NvEncOpenEncodeSessionEx,
		uintptr(unsafe.Pointer(&openParams)),
		uintptr(unsafe.Pointer(&e.encoder)),
	)
	runtime.KeepAlive(openParams)
	if uint32(st) != nvencStatusSuccess || e.encoder == 0 {
		e.encoder = 0
		return nil, wrapNVENCStage(fmt.Sprintf("open:%d", uint32(st)), fmt.Errorf("nvEncOpenEncodeSessionEx failed: status=%d", uint32(st)))
	}
	cleanup := func() { e.Close() }

	codecGUID := nvencCodecH264GUID
	var profileGUID guid
	if codec == CodecHEVC {
		codecGUID = nvencCodecHEVCGUID
		profileGUID = nvencHEVCProfileMainGUID
		e.profileName = "Main"
	} else {
		switch strings.ToLower(strings.TrimSpace(profile)) {
		case "base", "baseline":
			profileGUID = nvencH264ProfileBaselineGUID
			e.profileName = "Base"
		case "main":
			profileGUID = nvencH264ProfileMainGUID
			e.profileName = "Main"
		case "", "high":
			profileGUID = nvencH264ProfileHighGUID
			e.profileName = "High"
		default:
			cleanup()
			return nil, fmt.Errorf("unsupported --profile %q (use high, main, or base)", profile)
		}
	}

	// Query Reference Picture Invalidation hardware capability (GUID passed by pointer on Win64).
	capsParam := nvencCapsParam{
		Version:     nvencCapsParamVer,
		CapsToQuery: nvencCapsSupportRefPicInvalidation,
	}
	var capsVal int32
	codecForCaps := codecGUID
	st, _, _ = syscall.SyscallN(
		e.fn.NvEncGetEncodeCaps,
		e.encoder,
		uintptr(unsafe.Pointer(&codecForCaps)),
		uintptr(unsafe.Pointer(&capsParam)),
		uintptr(unsafe.Pointer(&capsVal)),
	)
	runtime.KeepAlive(codecForCaps)
	runtime.KeepAlive(capsParam)
	e.rpiSupported = uint32(st) == nvencStatusSuccess && capsVal != 0

	// Query driver defaults for Ultra Low Latency (P2 preferred, P1 fallback).
	var presetCfg nvencPresetConfig
	var chosenPreset guid
	var lastPresetErr error
	var lastPresetCode string
	for _, cand := range []struct {
		name string
		g    guid
	}{
		{"P2", nvencPresetP2GUID},
		{"P1", nvencPresetP1GUID},
	} {
		presetCfg = nvencPresetConfig{
			Version: nvencPresetConfigVer,
			PresetCfg: nvencConfig{
				Version: nvencConfigVer,
			},
		}
		codecArg := codecGUID
		presetArg := cand.g
		st, _, _ = syscall.SyscallN(
			e.fn.NvEncGetEncodePresetConfigEx,
			e.encoder,
			uintptr(unsafe.Pointer(&codecArg)),
			uintptr(unsafe.Pointer(&presetArg)),
			uintptr(nvencTuningInfoUltraLowLatency),
			uintptr(unsafe.Pointer(&presetCfg)),
		)
		runtime.KeepAlive(codecArg)
		runtime.KeepAlive(presetArg)
		runtime.KeepAlive(presetCfg)
		if uint32(st) == nvencStatusSuccess {
			chosenPreset = cand.g
			e.presetName = cand.name
			lastPresetErr = nil
			lastPresetCode = ""
			break
		}
		lastPresetCode = fmt.Sprintf("preset:%d", uint32(st))
		lastPresetErr = e.formatStatus("nvEncGetEncodePresetConfigEx("+cand.name+")", st)
	}
	if lastPresetErr != nil {
		cleanup()
		return nil, wrapNVENCStage(lastPresetCode, lastPresetErr)
	}

	policy := computeNVENCRatePolicy(bitrate, fps)
	e.vbvBits = policy.VbvBufferBits
	e.lowDelayScale = policy.LowDelayKeyFrameScale

	e.encConfig = presetCfg.PresetCfg
	e.encConfig.Version = nvencConfigVer
	e.encConfig.ProfileGUID = profileGUID
	e.encConfig.GopLength = nvencInfiniteGOPLength
	e.encConfig.FrameIntervalP = 1 // zero B-frames
	e.encConfig.RCParams.RateControlMode = nvencRCModeCBR
	e.encConfig.RCParams.AverageBitRate = policy.AverageBitRate
	e.encConfig.RCParams.MaxBitRate = policy.MaxBitRate
	e.encConfig.RCParams.VbvBufferSize = policy.VbvBufferBits
	e.encConfig.RCParams.VbvInitialDelay = policy.VbvInitialDelayBits
	e.encConfig.RCParams.LowDelayKeyFrameScale = policy.LowDelayKeyFrameScale
	e.encConfig.RCParams.MultiPass = nvencMultiPassDisabled
	e.encConfig.RCParams.LookaheadDepth = 0

	if codec == CodecHEVC {
		e.encConfig.patchHEVCCodecConfig(nvencInfiniteGOPLength, nvencDPBRefFrames)
	} else {
		e.encConfig.patchH264CodecConfig(nvencInfiniteGOPLength, nvencDPBRefFrames)
	}

	e.initParams = nvencInitializeParams{
		Version:           nvencInitializeParamsVer,
		EncodeGUID:        codecGUID,
		PresetGUID:        chosenPreset,
		EncodeWidth:       uint32(width),
		EncodeHeight:      uint32(height),
		DarWidth:          uint32(width),
		DarHeight:         uint32(height),
		FrameRateNum:      uint32(fps),
		FrameRateDen:      1,
		EnableEncodeAsync: 0,
		EnablePTD:         1,
		EncodeConfig:      uintptr(unsafe.Pointer(&e.encConfig)),
		MaxEncodeWidth:    uint32(width),
		MaxEncodeHeight:   uint32(height),
		TuningInfo:        nvencTuningInfoUltraLowLatency,
		BufferFormat:      nvencBufferFormatUndefined,
	}
	st, _, _ = syscall.SyscallN(
		e.fn.NvEncInitializeEncoder,
		e.encoder,
		uintptr(unsafe.Pointer(&e.initParams)),
	)
	runtime.KeepAlive(e.encConfig)
	runtime.KeepAlive(e.initParams)
	if uint32(st) != nvencStatusSuccess {
		err := wrapNVENCStage(fmt.Sprintf("init:%d", uint32(st)), e.formatStatus("nvEncInitializeEncoder", st))
		cleanup()
		return nil, err
	}

	var createBS nvencCreateBitstreamBuffer
	createBS.Version = nvencCreateBitstreamBufferVer
	st, _, _ = syscall.SyscallN(
		e.fn.NvEncCreateBitstreamBuffer,
		e.encoder,
		uintptr(unsafe.Pointer(&createBS)),
	)
	runtime.KeepAlive(createBS)
	if uint32(st) != nvencStatusSuccess || createBS.BitstreamBuffer == 0 {
		err := wrapNVENCStage(fmt.Sprintf("bsbuf:%d", uint32(st)), e.formatStatus("nvEncCreateBitstreamBuffer", st))
		cleanup()
		return nil, err
	}
	e.bitstreamBuf = createBS.BitstreamBuffer

	e.registeredRes = make([]uintptr, 0, len(nv12Ring))
	for i, tex := range nv12Ring {
		reg := nvencRegisterResource{
			Version:            nvencRegisterResourceVer,
			ResourceType:       nvencInputResourceTypeDirectX,
			Width:              uint32(width),
			Height:             uint32(height),
			Pitch:              0,
			SubResourceIndex:   0,
			ResourceToRegister: uintptr(tex),
			BufferFormat:       nvencBufferFormatNV12,
			BufferUsage:        nvencBufferUsageInputImage,
		}
		st, _, _ = syscall.SyscallN(
			e.fn.NvEncRegisterResource,
			e.encoder,
			uintptr(unsafe.Pointer(&reg)),
		)
		runtime.KeepAlive(reg)
		if uint32(st) != nvencStatusSuccess || reg.RegisteredResource == 0 {
			err := wrapNVENCStage(fmt.Sprintf("reg:%d", uint32(st)), e.formatStatus(fmt.Sprintf("nvEncRegisterResource[%d]", i), st))
			cleanup()
			return nil, err
		}
		e.registeredRes = append(e.registeredRes, reg.RegisteredResource)
	}
	return e, nil
}

func (e *NVENCEncoder) Codec() VideoCodec { return e.codec }
func (e *NVENCEncoder) Bitrate() int      { return e.bitrate }
func (e *NVENCEncoder) IsZeroCopyGPU() bool {
	return true
}
func (e *NVENCEncoder) IsDirectNVENC() bool {
	return true
}
func (e *NVENCEncoder) SupportsRPI() bool {
	return e.rpiSupported
}
func (e *NVENCEncoder) ForceKeyframe() {
	e.forceIDR = true
}

func (e *NVENCEncoder) InvalidateRefFrames(timestamps []uint64) error {
	if !e.rpiSupported {
		return errors.New("NVENC RPI not supported")
	}
	if e.encoder == 0 {
		return errors.New("NVENC encoder closed")
	}
	for _, ts := range timestamps {
		if ts == 0 {
			return errors.New("invalid zero RPI reference timestamp")
		}
		st, _, _ := syscall.SyscallN(e.fn.NvEncInvalidateRefFrames, e.encoder, uintptr(ts))
		if uint32(st) != nvencStatusSuccess {
			return e.formatStatus(fmt.Sprintf("nvEncInvalidateRefFrames(%d)", ts), st)
		}
	}
	return nil
}

func (e *NVENCEncoder) SetBitrate(bps int) bool {
	if e == nil || e.encoder == 0 || bps <= 0 {
		return false
	}
	prevRC := e.encConfig.RCParams
	prevVBV := e.vbvBits
	prevScale := e.lowDelayScale

	policy := computeNVENCRatePolicy(bps, e.fps)
	e.encConfig.RCParams.AverageBitRate = policy.AverageBitRate
	e.encConfig.RCParams.MaxBitRate = policy.MaxBitRate
	e.encConfig.RCParams.VbvBufferSize = policy.VbvBufferBits
	e.encConfig.RCParams.VbvInitialDelay = policy.VbvInitialDelayBits
	e.encConfig.RCParams.LowDelayKeyFrameScale = policy.LowDelayKeyFrameScale
	e.initParams.EncodeConfig = uintptr(unsafe.Pointer(&e.encConfig))

	reconf := nvencReconfigureParams{
		Version:            nvencReconfigureParamsVer,
		ReInitEncodeParams: e.initParams,
		BitFields:          0,
	}
	st, _, _ := syscall.SyscallN(
		e.fn.NvEncReconfigureEncoder,
		e.encoder,
		uintptr(unsafe.Pointer(&reconf)),
	)
	runtime.KeepAlive(e.encConfig)
	runtime.KeepAlive(e.initParams)
	runtime.KeepAlive(reconf)
	if uint32(st) != nvencStatusSuccess {
		e.encConfig.RCParams = prevRC
		e.vbvBits = prevVBV
		e.lowDelayScale = prevScale
		return false
	}
	e.bitrate = bps
	e.vbvBits = policy.VbvBufferBits
	e.lowDelayScale = policy.LowDelayKeyFrameScale
	return true
}

func (e *NVENCEncoder) Encode(_ []byte, _, _ uint64) ([]VideoPacket, error) {
	return nil, errors.New("NVENC direct encoder requires GPU NV12 slot input")
}

func (e *NVENCEncoder) EncodeSample(_ unsafe.Pointer, _, _ uint64) ([]VideoPacket, error) {
	return nil, errors.New("NVENC direct encoder requires GPU NV12 slot input")
}

func (e *NVENCEncoder) EncodeNV12Slot(slot int, tsUs, durUs uint64) ([]VideoPacket, error) {
	if e.encoder == 0 || e.bitstreamBuf == 0 {
		return nil, errors.New("NVENC encoder closed")
	}
	if slot < 0 || slot >= len(e.registeredRes) || e.registeredRes[slot] == 0 {
		return nil, fmt.Errorf("invalid NVENC NV12 slot %d", slot)
	}

	mapParams := nvencMapInputResource{
		Version:            nvencMapInputResourceVer,
		RegisteredResource: e.registeredRes[slot],
	}
	st, _, _ := syscall.SyscallN(
		e.fn.NvEncMapInputResource,
		e.encoder,
		uintptr(unsafe.Pointer(&mapParams)),
	)
	runtime.KeepAlive(mapParams)
	if uint32(st) != nvencStatusSuccess || mapParams.MappedResource == 0 {
		return nil, wrapNVENCStage(fmt.Sprintf("map:%d", uint32(st)), e.formatStatus("nvEncMapInputResource", st))
	}
	defer func() {
		_, _, _ = syscall.SyscallN(e.fn.NvEncUnmapInputResource, e.encoder, mapParams.MappedResource)
	}()

	bufFmt := mapParams.MappedBufferFmt
	if bufFmt == nvencBufferFormatUndefined {
		bufFmt = nvencBufferFormatNV12
	}
	var flags uint32
	if e.forceIDR {
		flags = nvencPicFlagForceIDR | nvencPicFlagOutputSPSPPS
		e.forceIDR = false
	}

	pic := nvencPicParams{
		Version:         nvencPicParamsVer,
		InputWidth:      uint32(e.width),
		InputHeight:     uint32(e.height),
		InputPitch:      0,
		EncodePicFlags:  flags,
		FrameIdx:        e.frameIdx,
		InputTimeStamp:  tsUs,
		InputDuration:   durUs,
		InputBuffer:     mapParams.MappedResource,
		OutputBitstream: e.bitstreamBuf,
		CompletionEvent: 0,
		BufferFmt:       bufFmt,
		PictureStruct:   nvencPicStructFrame,
	}
	st, _, _ = syscall.SyscallN(
		e.fn.NvEncEncodePicture,
		e.encoder,
		uintptr(unsafe.Pointer(&pic)),
	)
	runtime.KeepAlive(pic)
	if uint32(st) == nvencStatusErrNeedMoreInput {
		e.frameIdx++
		return nil, nil
	}
	if uint32(st) != nvencStatusSuccess {
		return nil, wrapNVENCStage(fmt.Sprintf("enc:%d", uint32(st)), e.formatStatus("nvEncEncodePicture", st))
	}
	e.frameIdx++

	lock := nvencLockBitstream{
		Version:         nvencLockBitstreamVer,
		OutputBitstream: e.bitstreamBuf,
	}
	st, _, _ = syscall.SyscallN(
		e.fn.NvEncLockBitstream,
		e.encoder,
		uintptr(unsafe.Pointer(&lock)),
	)
	runtime.KeepAlive(lock)
	if uint32(st) != nvencStatusSuccess {
		return nil, wrapNVENCStage(fmt.Sprintf("lock:%d", uint32(st)), e.formatStatus("nvEncLockBitstream", st))
	}

	size := lock.BitstreamSizeInBytes
	ptr := lock.BitstreamBufferPtr
	var raw []byte
	var copyErr error
	if size > 0 && size <= MaxFrameBytes && ptr != 0 {
		raw = make([]byte, size)
		if err := procRtlMoveMemory.Find(); err != nil {
			copyErr = wrapNVENCStage("copy", fmt.Errorf("RtlMoveMemory unavailable: %w", err))
		} else {
			_, _, _ = procRtlMoveMemory.Call(uintptr(unsafe.Pointer(&raw[0])), ptr, uintptr(size))
		}
	} else if size > MaxFrameBytes {
		copyErr = wrapNVENCStage("large", fmt.Errorf("NVENC bitstream frame too large: %d bytes", size))
	} else {
		copyErr = wrapNVENCStage("empty", fmt.Errorf("NVENC LockBitstream returned empty payload (size=%d ptr=0x%x)", size, ptr))
	}
	_, _, _ = syscall.SyscallN(e.fn.NvEncUnlockBitstream, e.encoder, e.bitstreamBuf)
	if copyErr != nil {
		return nil, copyErr
	}

	isClean := lock.PictureType == nvencPicTypeIDR || lock.PictureType == nvencPicTypeI
	outTs := lock.OutputTimeStamp
	if outTs == 0 {
		outTs = tsUs
	}
	var pkt VideoPacket
	var ok bool
	var perr error
	if e.codec == CodecHEVC {
		pkt, ok, perr = e.hevcPacker.Pack(raw, uint16(e.width), uint16(e.height), outTs, isClean)
	} else {
		pkt, ok, perr = e.packer.Pack(raw, uint16(e.width), uint16(e.height), outTs, isClean)
	}
	if perr != nil {
		if !e.loggedPackWait {
			e.loggedPackWait = true
			hostLogf("NVENC waiting for IDR/parameter sets (%v); requesting keyframe", perr)
		}
		e.ForceKeyframe()
		return nil, nil
	}
	if !ok {
		return nil, nil
	}
	return []VideoPacket{pkt}, nil
}

func (e *NVENCEncoder) Summary() string {
	codecName := "H.264"
	if e.codec == CodecHEVC {
		codecName = "HEVC"
	}
	return fmt.Sprintf("encoder=%q codec=%s preset=%s tuning=ULL profile=%s rc=CBR vbv=%dB scale=%d dpb=%d rpi=%v api=%d.%d",
		"NVENC Direct (D3D11 NV12)", codecName, e.presetName, e.profileName,
		e.vbvBits/8, e.lowDelayScale, nvencDPBRefFrames, e.rpiSupported, e.driverVersion>>4, e.driverVersion&0xf)
}

func (e *NVENCEncoder) ShortSummary() string {
	if e.codec == CodecHEVC {
		return "HEVC (H.265) · NVENC Direct"
	}
	return fmt.Sprintf("H.264 · NVENC Direct (%s)", e.profileName)
}

func (e *NVENCEncoder) Close() {
	if e.encoder != 0 {
		for i, reg := range e.registeredRes {
			if reg != 0 {
				_, _, _ = syscall.SyscallN(e.fn.NvEncUnregisterResource, e.encoder, reg)
				e.registeredRes[i] = 0
			}
		}
		e.registeredRes = nil
		if e.bitstreamBuf != 0 {
			_, _, _ = syscall.SyscallN(e.fn.NvEncDestroyBitstreamBuffer, e.encoder, e.bitstreamBuf)
			e.bitstreamBuf = 0
		}
		_, _, _ = syscall.SyscallN(e.fn.NvEncDestroyEncoder, e.encoder)
		e.encoder = 0
	}
}

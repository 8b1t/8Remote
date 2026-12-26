//go:build windows

package main

import (
	"sync"
	"syscall"
	"unicode/utf16"
	"unsafe"
)

var (
	modDXGI                      = syscall.NewLazyDLL("dxgi.dll")
	procCreateDXGIFactory1       = modDXGI.NewProc("CreateDXGIFactory1")
	procEnumDisplaySettingsExW   = modUser32.NewProc("EnumDisplaySettingsExW")
	procChangeDisplaySettingsExW = modUser32.NewProc("ChangeDisplaySettingsExW")

	iidIDXGIFactory1 = guid{0x770aae78, 0xf26f, 0x4dba, [8]byte{0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87}}
)

const (
	dxgiErrorNotFound   = 0x887A0002
	enumCurrentSettings = ^uint32(0) // -1
	cdsTest             = 0x00000002
	cdsFullscreen       = 0x00000004

	dmBitsPerPelField  = 0x00040000
	dmPelsWidthField   = 0x00080000
	dmPelsHeightField  = 0x00100000
	dmDisplayFreqField = 0x00400000
)

// Exact 96-byte DXGI_OUTPUT_DESC on Win64.
type dxgiOutputDesc struct {
	deviceName         [32]uint16
	left               int32
	top                int32
	right              int32
	bottom             int32
	attachedToDesktop  int32
	rotation           uint32
	monitor            uintptr
}

// Exact 220-byte DEVMODEW on Win64.
type winDevModeW struct {
	dmDeviceName         [32]uint16
	dmSpecVersion        uint16
	dmDriverVersion      uint16
	dmSize               uint16
	dmDriverExtra        uint16
	dmFields             uint32
	dmPositionX          int32
	dmPositionY          int32
	dmDisplayOrientation uint32
	dmDisplayFixedOutput uint32
	dmColor              int16
	dmDuplex             int16
	dmYResolution        int16
	dmTTOption           int16
	dmCollate            int16
	dmFormName           [32]uint16
	dmLogPixels          uint16
	dmBitsPerPel         uint32
	dmPelsWidth          uint32
	dmPelsHeight         uint32
	dmDisplayFlags       uint32
	dmDisplayFrequency   uint32
	dmICMMethod          uint32
	dmICMIntent          uint32
	dmMediaType          uint32
	dmDitherType         uint32
	dmReserved1          uint32
	dmReserved2          uint32
	dmPanningWidth       uint32
	dmPanningHeight      uint32
}

var (
	_ [96]byte  = [unsafe.Sizeof(dxgiOutputDesc{})]byte{}
	_ [220]byte = [unsafe.Sizeof(winDevModeW{})]byte{}
)

func utf16ArrayToString(buf []uint16) string {
	for i, c := range buf {
		if c == 0 {
			return string(utf16.Decode(buf[:i]))
		}
	}
	return string(utf16.Decode(buf))
}

func queryCurrentDisplayMode(deviceName string) (DisplayMode, bool) {
	if procEnumDisplaySettingsExW.Find() != nil {
		return DisplayMode{}, false
	}
	var devPtr uintptr
	if deviceName != "" {
		devPtr = uintptr(unsafe.Pointer(utf16Ptr(deviceName)))
	}
	var dm winDevModeW
	dm.dmSize = uint16(unsafe.Sizeof(dm))
	r, _, _ := procEnumDisplaySettingsExW.Call(devPtr, uintptr(enumCurrentSettings), uintptr(unsafe.Pointer(&dm)), 0)
	if r == 0 {
		return DisplayMode{}, false
	}
	return DisplayMode{
		Width:      int(dm.dmPelsWidth),
		Height:     int(dm.dmPelsHeight),
		RefreshHz:  int(dm.dmDisplayFrequency),
		BitsPerPel: int(dm.dmBitsPerPel),
	}, true
}

func enumDisplayModes(deviceName string) []DisplayMode {
	if procEnumDisplaySettingsExW.Find() != nil {
		return nil
	}
	var devPtr uintptr
	if deviceName != "" {
		devPtr = uintptr(unsafe.Pointer(utf16Ptr(deviceName)))
	}
	modes := make([]DisplayMode, 0, 64)
	for i := uint32(0); i < 4096; i++ {
		var dm winDevModeW
		dm.dmSize = uint16(unsafe.Sizeof(dm))
		r, _, _ := procEnumDisplaySettingsExW.Call(devPtr, uintptr(i), uintptr(unsafe.Pointer(&dm)), 0)
		if r == 0 {
			break
		}
		if dm.dmPelsWidth >= 320 && dm.dmPelsHeight >= 240 && dm.dmDisplayFrequency > 0 {
			modes = append(modes, DisplayMode{
				Width:      int(dm.dmPelsWidth),
				Height:     int(dm.dmPelsHeight),
				RefreshHz:  int(dm.dmDisplayFrequency),
				BitsPerPel: int(dm.dmBitsPerPel),
			})
		}
	}
	return modes
}

type dxgiOutputEntry struct {
	info    DisplayInfo
	adapter unsafe.Pointer
	output  unsafe.Pointer
}

func enumDXGIOutputsOrdered(keepCOM bool) []dxgiOutputEntry {
	if procCreateDXGIFactory1.Find() != nil {
		return nil
	}
	var factory unsafe.Pointer
	hr, _, _ := procCreateDXGIFactory1.Call(uintptr(unsafe.Pointer(&iidIDXGIFactory1)), uintptr(unsafe.Pointer(&factory)))
	if hrFailed(hr) || factory == nil {
		return nil
	}
	defer comRelease(factory)

	var primary, others []dxgiOutputEntry
	for ai := uint32(0); ai < 16; ai++ {
		var adapter unsafe.Pointer
		hr, _, _ = syscall.SyscallN(comSlot(factory, 12), uintptr(factory), uintptr(ai), uintptr(unsafe.Pointer(&adapter))) // EnumAdapters1
		if uint32(hr) == dxgiErrorNotFound {
			break
		}
		if hrFailed(hr) || adapter == nil {
			continue
		}
		usedAdapter := false
		for oi := uint32(0); oi < 16; oi++ {
			var output unsafe.Pointer
			hr, _, _ = syscall.SyscallN(comSlot(adapter, 7), uintptr(adapter), uintptr(oi), uintptr(unsafe.Pointer(&output))) // EnumOutputs
			if uint32(hr) == dxgiErrorNotFound {
				break
			}
			if hrFailed(hr) || output == nil {
				continue
			}
			var desc dxgiOutputDesc
			hrDesc, _, _ := syscall.SyscallN(comSlot(output, 7), uintptr(output), uintptr(unsafe.Pointer(&desc))) // GetDesc
			if hrFailed(hrDesc) || desc.attachedToDesktop == 0 {
				comRelease(output)
				continue
			}
			name := utf16ArrayToString(desc.deviceName[:])
			w := int(desc.right - desc.left)
			h := int(desc.bottom - desc.top)
			hz := 0
			if cur, ok := queryCurrentDisplayMode(name); ok {
				if cur.Width > 0 && cur.Height > 0 {
					w, h = cur.Width, cur.Height
				}
				hz = cur.RefreshHz
			}
			isPrimary := desc.left == 0 && desc.top == 0
			entry := dxgiOutputEntry{
				info: DisplayInfo{
					DeviceName: name,
					Left:       int(desc.left),
					Top:        int(desc.top),
					Width:      w,
					Height:     h,
					RefreshHz:  hz,
					IsPrimary:  isPrimary,
				},
			}
			if keepCOM {
				comAddRef(adapter)
				entry.adapter = adapter
				entry.output = output
				usedAdapter = true
			} else {
				comRelease(output)
			}
			if isPrimary {
				primary = append(primary, entry)
			} else {
				others = append(others, entry)
			}
		}
		_ = usedAdapter
		comRelease(adapter)
	}

	out := make([]dxgiOutputEntry, 0, len(primary)+len(others))
	out = append(out, primary...)
	out = append(out, others...)
	for i := range out {
		out[i].info.Index = i
	}
	return out
}

func comAddRef(ptr unsafe.Pointer) {
	if ptr == nil {
		return
	}
	_, _, _ = syscall.SyscallN(comSlot(ptr, 1), uintptr(ptr))
}

func EnumWindowsDisplays() []DisplayInfo {
	entries := enumDXGIOutputsOrdered(false)
	out := make([]DisplayInfo, len(entries))
	for i, e := range entries {
		out[i] = e.info
	}
	return out
}

var (
	matchedDisplayMu     sync.Mutex
	matchedDisplayDevice string
)

func restoreDisplayDevice(deviceName string) {
	if procChangeDisplaySettingsExW.Find() != nil {
		return
	}
	var devPtr uintptr
	if deviceName != "" {
		devPtr = uintptr(unsafe.Pointer(utf16Ptr(deviceName)))
	}
	_, _, _ = procChangeDisplaySettingsExW.Call(devPtr, 0, 0, 0, 0)
	hostLogf("Restored display mode on %s", deviceName)
}

func RestoreAnyMatchedDisplay() {
	matchedDisplayMu.Lock()
	dev := matchedDisplayDevice
	matchedDisplayDevice = ""
	matchedDisplayMu.Unlock()
	if dev != "" {
		restoreDisplayDevice(dev)
	}
}

func applyTemporaryDisplayMode(deviceName string, viewerW, viewerH, targetHz int, allowResChange bool) (func(), DisplayMode, bool) {
	noop := func() {}
	if deviceName == "" || procChangeDisplaySettingsExW.Find() != nil {
		return noop, DisplayMode{}, false
	}
	cur, ok := queryCurrentDisplayMode(deviceName)
	if !ok {
		return noop, DisplayMode{}, false
	}
	modes := enumDisplayModes(deviceName)
	chosen, changed := selectTargetDisplayMode(modes, cur, viewerW, viewerH, targetHz, allowResChange)
	if !changed {
		return noop, cur, false
	}

	var dm winDevModeW
	dm.dmSize = uint16(unsafe.Sizeof(dm))
	dm.dmBitsPerPel = uint32(chosen.BitsPerPel)
	dm.dmPelsWidth = uint32(chosen.Width)
	dm.dmPelsHeight = uint32(chosen.Height)
	dm.dmDisplayFrequency = uint32(chosen.RefreshHz)
	dm.dmFields = dmBitsPerPelField | dmPelsWidthField | dmPelsHeightField | dmDisplayFreqField

	devPtr := uintptr(unsafe.Pointer(utf16Ptr(deviceName)))
	testRes, _, _ := procChangeDisplaySettingsExW.Call(devPtr, uintptr(unsafe.Pointer(&dm)), 0, cdsTest, 0)
	if int32(testRes) != 0 {
		hostLogf("Display mode test rejected for %s (%dx%d@%dHz, code=%d); keeping current mode",
			deviceName, chosen.Width, chosen.Height, chosen.RefreshHz, int32(testRes))
		return noop, cur, false
	}
	applyRes, _, _ := procChangeDisplaySettingsExW.Call(devPtr, uintptr(unsafe.Pointer(&dm)), 0, cdsFullscreen, 0)
	if int32(applyRes) != 0 {
		hostLogf("Display mode switch failed for %s (%dx%d@%dHz, code=%d); keeping current mode",
			deviceName, chosen.Width, chosen.Height, chosen.RefreshHz, int32(applyRes))
		return noop, cur, false
	}

	matchedDisplayMu.Lock()
	matchedDisplayDevice = deviceName
	matchedDisplayMu.Unlock()

	var once sync.Once
	restore := func() {
		once.Do(func() {
			matchedDisplayMu.Lock()
			if matchedDisplayDevice == deviceName {
				matchedDisplayDevice = ""
			}
			matchedDisplayMu.Unlock()
			restoreDisplayDevice(deviceName)
		})
	}
	return restore, chosen, true
}

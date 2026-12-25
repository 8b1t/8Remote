//go:build windows

package main

import (
	"errors"
	"sync"
	"syscall"
	"unsafe"
)

var (
	modSetupAPI = syscall.NewLazyDLL("setupapi.dll")

	procSetupDiGetClassDevsW          = modSetupAPI.NewProc("SetupDiGetClassDevsW")
	procSetupDiEnumDeviceInterfaces   = modSetupAPI.NewProc("SetupDiEnumDeviceInterfaces")
	procSetupDiGetDeviceInterfaceDetW = modSetupAPI.NewProc("SetupDiGetDeviceInterfaceDetailW")
	procSetupDiDestroyDeviceInfoList  = modSetupAPI.NewProc("SetupDiDestroyDeviceInfoList")
	procCreateFileW                   = modKernel32.NewProc("CreateFileW")
	procCloseHandle                   = modKernel32.NewProc("CloseHandle")
	procDeviceIoControl               = modKernel32.NewProc("DeviceIoControl")

	guidDevInterfaceViGEm = guid{0x96E42B22, 0xF5E9, 0x42F8, [8]byte{0xB0, 0x43, 0xED, 0x0F, 0x93, 0x2F, 0x01, 0x4F}}
)

const (
	digcfPresent         = 0x00000002
	digcfDeviceInterface = 0x00000010

	genericRead          = 0x80000000
	genericWrite         = 0x40000000
	fileShareRead        = 0x00000001
	fileShareWrite       = 0x00000002
	openExisting         = 3
	fileAttributeNormal  = 0x00000080

	ioctlViGEmPluginTarget = 0x002AA004 // CTL_CODE(0x2A, 0x801, METHOD_BUFFERED, FILE_WRITE_DATA)
	ioctlViGEmUnplugTarget = 0x002AA008 // CTL_CODE(0x2A, 0x802, METHOD_BUFFERED, FILE_WRITE_DATA)
	ioctlViGEmCheckVersion = 0x002AA00C // CTL_CODE(0x2A, 0x803, METHOD_BUFFERED, FILE_WRITE_DATA)
	ioctlXUSBSubmitReport  = 0x002AA808 // CTL_CODE(0x2A, 0xA02, METHOD_BUFFERED, FILE_WRITE_DATA)

	vigemCommonVersion = 0x0001
	vigemTargetX360    = 0
	x360VendorID       = 0x045E
	x360ProductID      = 0x028E
	maxGamepadSlots    = 4
)

// 32-byte SP_DEVICE_INTERFACE_DATA on Win64.
type spDeviceInterfaceData struct {
	cbSize             uint32
	interfaceClassGUID guid
	flags              uint32
	reserved           uintptr
}

type vigemCheckVersion struct {
	size    uint32
	version uint32
}

type vigemPluginTarget struct {
	size       uint32
	serialNo   uint32
	targetType uint32
	vendorID   uint16
	productID  uint16
}

type vigemUnplugTarget struct {
	size     uint32
	serialNo uint32
}

type xusbReport struct {
	buttons      uint16
	leftTrigger  uint8
	rightTrigger uint8
	thumbLX      int16
	thumbLY      int16
	thumbRX      int16
	thumbRY      int16
}

type xusbSubmitReport struct {
	size     uint32
	serialNo uint32
	report   xusbReport
}

var (
	_ [32]byte = [unsafe.Sizeof(spDeviceInterfaceData{})]byte{}
	_ [8]byte  = [unsafe.Sizeof(vigemCheckVersion{})]byte{}
	_ [16]byte = [unsafe.Sizeof(vigemPluginTarget{})]byte{}
	_ [8]byte  = [unsafe.Sizeof(vigemUnplugTarget{})]byte{}
	_ [20]byte = [unsafe.Sizeof(xusbSubmitReport{})]byte{}
)

type ViGEmGamepad struct {
	mu      sync.Mutex
	handle  syscall.Handle
	plugged [maxGamepadSlots]bool
	ready   bool
}

func findViGEmDevicePath() (string, error) {
	if err := procSetupDiGetClassDevsW.Find(); err != nil {
		return "", err
	}
	hDevInfo, _, _ := procSetupDiGetClassDevsW.Call(
		uintptr(unsafe.Pointer(&guidDevInterfaceViGEm)),
		0,
		0,
		digcfPresent|digcfDeviceInterface,
	)
	if hDevInfo == 0 || hDevInfo == ^uintptr(0) {
		return "", errors.New("ViGEmBus device interface not present")
	}
	defer procSetupDiDestroyDeviceInfoList.Call(hDevInfo)

	did := spDeviceInterfaceData{cbSize: uint32(unsafe.Sizeof(spDeviceInterfaceData{}))}
	r, _, _ := procSetupDiEnumDeviceInterfaces.Call(
		hDevInfo,
		0,
		uintptr(unsafe.Pointer(&guidDevInterfaceViGEm)),
		0,
		uintptr(unsafe.Pointer(&did)),
	)
	if r == 0 {
		return "", errors.New("ViGEmBus driver not installed")
	}

	var reqSize uint32
	_, _, _ = procSetupDiGetDeviceInterfaceDetW.Call(
		hDevInfo,
		uintptr(unsafe.Pointer(&did)),
		0,
		0,
		uintptr(unsafe.Pointer(&reqSize)),
		0,
	)
	if reqSize < 8 || reqSize > 4096 {
		return "", errors.New("invalid ViGEmBus device path size")
	}
	buf := make([]byte, reqSize)
	// cbSize on Win64 SP_DEVICE_INTERFACE_DETAIL_DATA_W is 8.
	*(*uint32)(unsafe.Pointer(&buf[0])) = 8
	r, _, _ = procSetupDiGetDeviceInterfaceDetW.Call(
		hDevInfo,
		uintptr(unsafe.Pointer(&did)),
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(reqSize),
		0,
		0,
	)
	if r == 0 {
		return "", errors.New("SetupDiGetDeviceInterfaceDetailW failed")
	}
	utf16Slice := unsafe.Slice((*uint16)(unsafe.Pointer(&buf[4])), int(reqSize-4)/2)
	return syscall.UTF16ToString(utf16Slice), nil
}

func OpenViGEmGamepad() *ViGEmGamepad {
	path, err := findViGEmDevicePath()
	if err != nil {
		return &ViGEmGamepad{}
	}
	p, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return &ViGEmGamepad{}
	}
	h, _, _ := procCreateFileW.Call(
		uintptr(unsafe.Pointer(p)),
		genericRead|genericWrite,
		fileShareRead|fileShareWrite,
		0,
		openExisting,
		fileAttributeNormal,
		0,
	)
	if h == 0 || h == ^uintptr(0) {
		return &ViGEmGamepad{}
	}
	ver := vigemCheckVersion{size: uint32(unsafe.Sizeof(vigemCheckVersion{})), version: vigemCommonVersion}
	var bytesRet uint32
	r, _, _ := procDeviceIoControl.Call(
		h,
		ioctlViGEmCheckVersion,
		uintptr(unsafe.Pointer(&ver)),
		unsafe.Sizeof(ver),
		0, 0,
		uintptr(unsafe.Pointer(&bytesRet)),
		0,
	)
	if r == 0 {
		_, _, _ = procCloseHandle.Call(h)
		return &ViGEmGamepad{}
	}
	return &ViGEmGamepad{handle: syscall.Handle(h), ready: true}
}

func (g *ViGEmGamepad) Ready() bool {
	if g == nil {
		return false
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.ready
}

func (g *ViGEmGamepad) Apply(st GamepadState) error {
	if g == nil || st.Slot >= maxGamepadSlots {
		return nil
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.ready {
		return nil
	}
	serial := uint32(st.Slot + 1)
	if !g.plugged[st.Slot] {
		plug := vigemPluginTarget{
			size:       uint32(unsafe.Sizeof(vigemPluginTarget{})),
			serialNo:   serial,
			targetType: vigemTargetX360,
			vendorID:   x360VendorID,
			productID:  x360ProductID,
		}
		var ret uint32
		r, _, _ := procDeviceIoControl.Call(
			uintptr(g.handle),
			ioctlViGEmPluginTarget,
			uintptr(unsafe.Pointer(&plug)),
			unsafe.Sizeof(plug),
			0, 0,
			uintptr(unsafe.Pointer(&ret)),
			0,
		)
		if r == 0 {
			return errors.New("ViGEmBus plugin target failed")
		}
		g.plugged[st.Slot] = true
	}
	sub := xusbSubmitReport{
		size:     uint32(unsafe.Sizeof(xusbSubmitReport{})),
		serialNo: serial,
		report: xusbReport{
			buttons:      st.Buttons,
			leftTrigger:  st.LeftTrigger,
			rightTrigger: st.RightTrigger,
			thumbLX:      st.LX,
			thumbLY:      st.LY,
			thumbRX:      st.RX,
			thumbRY:      st.RY,
		},
	}
	var ret uint32
	r, _, _ := procDeviceIoControl.Call(
		uintptr(g.handle),
		ioctlXUSBSubmitReport,
		uintptr(unsafe.Pointer(&sub)),
		unsafe.Sizeof(sub),
		0, 0,
		uintptr(unsafe.Pointer(&ret)),
		0,
	)
	if r == 0 {
		return errors.New("ViGEmBus submit report failed")
	}
	return nil
}

func (g *ViGEmGamepad) ReleaseAll() {
	if g == nil {
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.ready {
		return
	}
	for slot := 0; slot < maxGamepadSlots; slot++ {
		if !g.plugged[slot] {
			continue
		}
		serial := uint32(slot + 1)
		sub := xusbSubmitReport{size: uint32(unsafe.Sizeof(xusbSubmitReport{})), serialNo: serial}
		var ret uint32
		_, _, _ = procDeviceIoControl.Call(
			uintptr(g.handle),
			ioctlXUSBSubmitReport,
			uintptr(unsafe.Pointer(&sub)),
			unsafe.Sizeof(sub),
			0, 0,
			uintptr(unsafe.Pointer(&ret)),
			0,
		)
		unplug := vigemUnplugTarget{size: uint32(unsafe.Sizeof(vigemUnplugTarget{})), serialNo: serial}
		_, _, _ = procDeviceIoControl.Call(
			uintptr(g.handle),
			ioctlViGEmUnplugTarget,
			uintptr(unsafe.Pointer(&unplug)),
			unsafe.Sizeof(unplug),
			0, 0,
			uintptr(unsafe.Pointer(&ret)),
			0,
		)
		g.plugged[slot] = false
	}
}

func (g *ViGEmGamepad) Close() {
	if g == nil {
		return
	}
	g.ReleaseAll()
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.ready {
		_, _, _ = procCloseHandle.Call(uintptr(g.handle))
		g.handle = 0
		g.ready = false
	}
}

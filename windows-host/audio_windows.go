//go:build windows

package main

import (
	"encoding/binary"
	"fmt"
	"runtime"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

var (
	clsidMMDeviceEnumerator = guid{0xBCDE0395, 0xE52F, 0x467C, [8]byte{0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}}
	iidIMMDeviceEnumerator  = guid{0xA95664D2, 0x9614, 0x4F35, [8]byte{0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}}
	iidIAudioClient         = guid{0x1CB9AD4C, 0xDBFA, 0x4C32, [8]byte{0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}}
	iidIAudioCaptureClient  = guid{0xC8ADBD64, 0xE71E, 0x48A0, [8]byte{0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}}
)

const (
	audclntShareModeShared      = 0
	audclntStreamFlagsLoopback  = 0x00020000
	audclntStreamFlagsAutoConv  = 0x80000000
	audclntStreamFlagsSRCDef    = 0x08000000
	audclntBufferFlagsSilent    = 0x00000002
	audioSampleRate             = 48000
	audioChannels               = 2
	audioBitsPerSample          = 16
	audioBytesPerFrame          = 4
	audioChunkFrames          = 960 // 20 ms @ 48 kHz (3840 bytes)
	audioChunkBytes           = audioChunkFrames * audioBytesPerFrame
	wasapiBufferDuration100ns = 400000 // 40 ms
)

func buildPCM16WaveFormatEx() [18]byte {
	var wf [18]byte
	binary.LittleEndian.PutUint16(wf[0:2], 1)                                      // WAVE_FORMAT_PCM
	binary.LittleEndian.PutUint16(wf[2:4], audioChannels)                          // nChannels
	binary.LittleEndian.PutUint32(wf[4:8], audioSampleRate)                        // nSamplesPerSec
	binary.LittleEndian.PutUint32(wf[8:12], audioSampleRate*audioBytesPerFrame)    // nAvgBytesPerSec
	binary.LittleEndian.PutUint16(wf[12:14], audioBytesPerFrame)                   // nBlockAlign
	binary.LittleEndian.PutUint16(wf[14:16], audioBitsPerSample)                   // wBitsPerSample
	binary.LittleEndian.PutUint16(wf[16:18], 0)                                    // cbSize
	return wf
}

func isAllZeroPCM(pcm []byte) bool {
	for _, b := range pcm {
		if b != 0 {
			return false
		}
	}
	return true
}

// StartWASAPILoopback captures system output audio as 48 kHz Stereo PCM16LE in 10 ms chunks
// and invokes onChunk(seq, pcm) until stopCh closes. Silent chunks are suppressed after one
// trailing zero frame to save bandwidth while idle.
func StartWASAPILoopback(stopCh <-chan struct{}, isMuted func() bool, onChunk func(seq uint32, pcm []byte)) (*sync.WaitGroup, error) {
	readyCh := make(chan error, 1)
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()

		comHR, _, _ := procCoInitializeEx.Call(0, coinitMultithreaded)
		comInited := comHR == 0 || comHR == 1
		if comInited {
			defer procCoUninitialize.Call()
		}

		var enumerator unsafe.Pointer
		hr, _, _ := procCoCreateInstance.Call(
			uintptr(unsafe.Pointer(&clsidMMDeviceEnumerator)),
			0,
			clsctxInprocServer,
			uintptr(unsafe.Pointer(&iidIMMDeviceEnumerator)),
			uintptr(unsafe.Pointer(&enumerator)),
		)
		if hrFailed(hr) || enumerator == nil {
			readyCh <- fmt.Errorf("CoCreateInstance(MMDeviceEnumerator) failed: 0x%08x", uint32(hr))
			return
		}
		defer comRelease(enumerator)

		var device unsafe.Pointer
		hr, _, _ = syscall.SyscallN(
			comSlot(enumerator, 4), // GetDefaultAudioEndpoint
			uintptr(enumerator),
			0, // eRender
			0, // eConsole
			uintptr(unsafe.Pointer(&device)),
		)
		if hrFailed(hr) || device == nil {
			readyCh <- fmt.Errorf("GetDefaultAudioEndpoint failed: 0x%08x", uint32(hr))
			return
		}
		defer comRelease(device)

		var audioClient unsafe.Pointer
		hr, _, _ = syscall.SyscallN(
			comSlot(device, 3), // IMMDevice::Activate
			uintptr(device),
			uintptr(unsafe.Pointer(&iidIAudioClient)),
			clsctxInprocServer,
			0,
			uintptr(unsafe.Pointer(&audioClient)),
		)
		if hrFailed(hr) || audioClient == nil {
			readyCh <- fmt.Errorf("IMMDevice::Activate(IAudioClient) failed: 0x%08x", uint32(hr))
			return
		}
		defer comRelease(audioClient)

		wf := buildPCM16WaveFormatEx()
		flags := uint32(audclntStreamFlagsLoopback | audclntStreamFlagsAutoConv | audclntStreamFlagsSRCDef)
		hr, _, _ = syscall.SyscallN(
			comSlot(audioClient, 3), // IAudioClient::Initialize
			uintptr(audioClient),
			audclntShareModeShared,
			uintptr(flags),
			wasapiBufferDuration100ns,
			0,
			uintptr(unsafe.Pointer(&wf[0])),
			0,
		)
		runtime.KeepAlive(wf)
		if hrFailed(hr) {
			readyCh <- fmt.Errorf("IAudioClient::Initialize failed: 0x%08x", uint32(hr))
			return
		}

		var captureClient unsafe.Pointer
		hr, _, _ = syscall.SyscallN(
			comSlot(audioClient, 14), // IAudioClient::GetService
			uintptr(audioClient),
			uintptr(unsafe.Pointer(&iidIAudioCaptureClient)),
			uintptr(unsafe.Pointer(&captureClient)),
		)
		if hrFailed(hr) || captureClient == nil {
			readyCh <- fmt.Errorf("IAudioClient::GetService(IAudioCaptureClient) failed: 0x%08x", uint32(hr))
			return
		}
		defer comRelease(captureClient)

		hr, _, _ = syscall.SyscallN(comSlot(audioClient, 10), uintptr(audioClient)) // Start
		if hrFailed(hr) {
			readyCh <- fmt.Errorf("IAudioClient::Start failed: 0x%08x", uint32(hr))
			return
		}
		defer func() {
			_, _, _ = syscall.SyscallN(comSlot(audioClient, 11), uintptr(audioClient)) // Stop
		}()

		readyCh <- nil

		var seq uint32
		accum := make([]byte, 0, audioChunkBytes*2)
		var sentSilence bool
		ticker := time.NewTicker(10 * time.Millisecond)
		defer ticker.Stop()

		for {
			select {
			case <-stopCh:
				return
			case <-ticker.C:
			}

			for {
				var packetFrames uint32
				hr, _, _ = syscall.SyscallN(comSlot(captureClient, 5), uintptr(captureClient), uintptr(unsafe.Pointer(&packetFrames))) // GetNextPacketSize
				if hrFailed(hr) || packetFrames == 0 {
					break
				}
				var dataPtr unsafe.Pointer
				var framesRead uint32
				var bufFlags uint32
				hr, _, _ = syscall.SyscallN(
					comSlot(captureClient, 3), // GetBuffer
					uintptr(captureClient),
					uintptr(unsafe.Pointer(&dataPtr)),
					uintptr(unsafe.Pointer(&framesRead)),
					uintptr(unsafe.Pointer(&bufFlags)),
					0,
					0,
				)
				if hrFailed(hr) {
					break
				}
				byteCount := int(framesRead) * audioBytesPerFrame
				if byteCount > 0 {
					if (bufFlags&audclntBufferFlagsSilent) != 0 || dataPtr == nil {
						zeros := make([]byte, byteCount)
						accum = append(accum, zeros...)
					} else {
						src := unsafe.Slice((*byte)(dataPtr), byteCount)
						accum = append(accum, src...)
					}
				}
				_, _, _ = syscall.SyscallN(comSlot(captureClient, 4), uintptr(captureClient), uintptr(framesRead)) // ReleaseBuffer

				for len(accum) >= audioChunkBytes {
					chunk := make([]byte, audioChunkBytes)
					copy(chunk, accum[:audioChunkBytes])
					copy(accum, accum[audioChunkBytes:])
					accum = accum[:len(accum)-audioChunkBytes]

					if isMuted != nil && isMuted() {
						sentSilence = true
						continue
					}
					if isAllZeroPCM(chunk) {
						if sentSilence {
							continue
						}
						sentSilence = true
					} else {
						sentSilence = false
					}
					seq++
					onChunk(seq, chunk)
				}
			}
		}
	}()

	if err := <-readyCh; err != nil {
		wg.Wait()
		return nil, err
	}
	return &wg, nil
}

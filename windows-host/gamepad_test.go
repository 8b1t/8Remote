package main

import (
	"encoding/binary"
	"testing"
)

func TestGamepadPacketAndStub(t *testing.T) {
	buf := make([]byte, 19)
	copy(buf[:5], "8RGP\x01")
	buf[5] = 3
	buf[6] = 1
	binary.BigEndian.PutUint16(buf[7:9], 0x5000)
	buf[9] = 128
	buf[10] = 255
	lx, ly, rx, ry := int16(-32768), int16(32767), int16(-100), int16(200)
	binary.BigEndian.PutUint16(buf[11:13], uint16(lx))
	binary.BigEndian.PutUint16(buf[13:15], uint16(ly))
	binary.BigEndian.PutUint16(buf[15:17], uint16(rx))
	binary.BigEndian.PutUint16(buf[17:19], uint16(ry))

	st, ok := DecodeGamepadState(buf)
	if !ok {
		t.Fatal("failed to decode valid gamepad state")
	}
	if st.Slot != 1 || st.Buttons != 0x5000 || st.LeftTrigger != 128 || st.RightTrigger != 255 ||
		st.LX != -32768 || st.LY != 32767 || st.RX != -100 || st.RY != 200 {
		t.Fatalf("unexpected decoded gamepad state: %+v", st)
	}

	buf[6] = 4 // invalid slot
	if _, ok := DecodeGamepadState(buf); ok {
		t.Fatal("accepted out-of-range gamepad slot")
	}

	gp := OpenViGEmGamepad()
	defer gp.Close()
	gp.ReleaseAll()
}

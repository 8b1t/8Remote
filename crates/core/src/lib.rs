use serde::Deserialize;
use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Mutex, OnceLock};

const VERSION: u32 = 1;
const MAX_MESSAGE_BYTES: usize = 4096;
// Caps Lock, Shift, Control, Option, Command, Numeric Pad, Help and Function.
const KEYBOARD_MODIFIERS: u64 = 0x00ff_0000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
enum Status {
    Ok = 0,
    InvalidArgument = -1,
    Inactive = -2,
    InvalidMessage = -3,
    InvalidSequence = -4,
    InternalError = -5,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Kind {
    Move,
    RelativeMove,
    Down,
    Up,
    Scroll,
    KeyDown,
    KeyUp,
    Text,
    ReleaseAll,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct InputMessage {
    v: u32,
    seq: u64,
    kind: Kind,
    x: Option<f64>,
    y: Option<f64>,
    button: Option<u8>,
    key_code: Option<u16>,
    text: Option<String>,
    dx: Option<f64>,
    dy: Option<f64>,
    modifiers: Option<u64>,
}

impl InputMessage {
    fn parse(json: &[u8]) -> Result<Self, Status> {
        if json.is_empty() || json.len() > MAX_MESSAGE_BYTES {
            return Err(Status::InvalidArgument);
        }
        // Serde's struct decoder also accepts arrays. The wire format requires an object.
        if json
            .iter()
            .find(|&&byte| !matches!(byte, b' ' | b'\n' | b'\r' | b'\t'))
            != Some(&b'{')
        {
            return Err(Status::InvalidMessage);
        }
        match serde_json::from_slice::<Self>(json) {
            Ok(message) if message.is_valid() => Ok(message),
            _ => Err(Status::InvalidMessage),
        }
    }

    fn is_valid(&self) -> bool {
        let valid_if_present =
            |value: Option<f64>, min, max| value.is_none_or(|value| (min..=max).contains(&value));
        if self.v != VERSION
            || !valid_if_present(self.x, 0.0, 1.0)
            || !valid_if_present(self.y, 0.0, 1.0)
            || !valid_if_present(self.dx, -1000.0, 1000.0)
            || !valid_if_present(self.dy, -1000.0, 1000.0)
            || self.button.is_some_and(|button| button > 2)
            || self.key_code.is_some_and(|code| code > 127)
            || self.text.as_ref().is_some_and(|text| text.len() > 256)
            || self
                .modifiers
                .is_some_and(|flags| flags & !KEYBOARD_MODIFIERS != 0)
        {
            return false;
        }

        match self.kind {
            Kind::Move => self.x.is_some() && self.y.is_some(),
            Kind::RelativeMove => self.dx.is_some() && self.dy.is_some(),
            Kind::Down | Kind::Up => self.button.is_some() && self.x.is_some() == self.y.is_some(),
            Kind::Scroll => self.dx.is_some() && self.dy.is_some(),
            Kind::KeyDown | Kind::KeyUp => self.key_code.is_some(),
            Kind::Text => self.text.as_ref().is_some_and(|text| !text.is_empty()),
            Kind::ReleaseAll => true,
        }
    }
}

#[derive(Default)]
struct Guard {
    generation: u64,
    next_sequence: Option<u64>,
    held_keys: u128,
    held_buttons: u8,
}

impl Guard {
    fn begin(&mut self) -> u64 {
        self.end();
        if let Some(generation) = self.generation.checked_add(1) {
            self.generation = generation;
            self.next_sequence = Some(1);
            generation
        } else {
            0
        }
    }

    fn release_all(&mut self) {
        self.held_keys = 0;
        self.held_buttons = 0;
    }

    fn end(&mut self) {
        self.next_sequence = None;
        self.release_all();
    }

    fn validate(&mut self, json: &[u8]) -> Status {
        let Some(next_sequence) = self.next_sequence else {
            return Status::Inactive;
        };
        let message = match InputMessage::parse(json) {
            Ok(message) => message,
            Err(status) => return status,
        };
        if message.seq != next_sequence {
            return Status::InvalidSequence;
        }

        match (message.kind, message.key_code, message.button) {
            (Kind::KeyDown, Some(code), _) => self.held_keys |= 1 << code,
            (Kind::KeyUp, Some(code), _) => self.held_keys &= !(1 << code),
            (Kind::Down, _, Some(button)) => self.held_buttons |= 1 << button,
            (Kind::Up, _, Some(button)) => self.held_buttons &= !(1 << button),
            (Kind::ReleaseAll, _, _) => self.release_all(),
            _ => {}
        }

        self.next_sequence = next_sequence.checked_add(1);
        if self.next_sequence.is_none() {
            self.end();
        }
        Status::Ok
    }

    /// Checks input that came in a datagram. Datagrams get lost and overtake each other, so their numbers are
    /// a count of their own, which neither uses nor moves the ordered one; the transport refuses replays.
    /// Only kinds that hold nothing down may come this way.
    fn validate_unordered(&self, json: &[u8]) -> Status {
        if self.next_sequence.is_none() {
            return Status::Inactive;
        }
        match InputMessage::parse(json) {
            Ok(message)
                if message.seq > 0
                    && matches!(message.kind, Kind::Move | Kind::RelativeMove | Kind::Scroll) =>
            {
                Status::Ok
            }
            Ok(_) => Status::InvalidMessage,
            Err(status) => status,
        }
    }
}

#[no_mangle]
pub extern "C" fn er_guard_new() -> *mut c_void {
    catch_unwind(|| Box::into_raw(Box::new(Mutex::new(Guard::default()))).cast())
        .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// A non-null handle must be owned by the caller. No other call may be using it.
#[no_mangle]
pub unsafe extern "C" fn er_guard_free(handle: *mut c_void) {
    if !handle.is_null() {
        drop(Box::from_raw(handle.cast::<Mutex<Guard>>()));
    }
}

/// # Safety
/// A non-null handle must come from er_guard_new and remain alive for the call.
#[no_mangle]
pub unsafe extern "C" fn er_guard_begin(handle: *mut c_void) -> u64 {
    with_guard(handle, 0, 0, Guard::begin)
}

/// # Safety
/// A non-null handle must come from er_guard_new and remain alive for the call.
#[no_mangle]
pub unsafe extern "C" fn er_guard_end(handle: *mut c_void) {
    with_guard(handle, (), (), Guard::end);
}

/// # Safety
/// A non-null handle must come from er_guard_new and remain alive for the call.
/// A non-null byte pointer must be readable for length bytes when length is 1..=4096.
#[no_mangle]
pub unsafe extern "C" fn er_guard_validate_json(
    handle: *mut c_void,
    bytes: *const u8,
    length: usize,
) -> i32 {
    if bytes.is_null() || !(1..=MAX_MESSAGE_BYTES).contains(&length) {
        return Status::InvalidArgument as i32;
    }

    with_guard(
        handle,
        Status::InvalidArgument,
        Status::InternalError,
        |guard| {
            // The ABI caller supplies a readable immutable range for the duration of this call.
            guard.validate(std::slice::from_raw_parts(bytes, length))
        },
    ) as i32
}

/// # Safety
/// The same rules as for er_guard_validate_json.
#[no_mangle]
pub unsafe extern "C" fn er_guard_validate_unordered_json(
    handle: *mut c_void,
    bytes: *const u8,
    length: usize,
) -> i32 {
    if bytes.is_null() || !(1..=MAX_MESSAGE_BYTES).contains(&length) {
        return Status::InvalidArgument as i32;
    }

    with_guard(
        handle,
        Status::InvalidArgument,
        Status::InternalError,
        |guard| {
            // The ABI caller supplies a readable immutable range for the duration of this call.
            guard.validate_unordered(std::slice::from_raw_parts(bytes, length))
        },
    ) as i32
}

unsafe fn with_guard<T>(
    handle: *mut c_void,
    null_value: T,
    internal_error: T,
    operation: impl FnOnce(&mut Guard) -> T,
) -> T {
    let Some(guard) = handle.cast::<Mutex<Guard>>().as_ref() else {
        return null_value;
    };
    match catch_unwind(AssertUnwindSafe(|| {
        guard.lock().ok().map(|mut guard| operation(&mut guard))
    })) {
        Ok(Some(result)) => result,
        _ => internal_error,
    }
}

#[no_mangle]
pub extern "C" fn er_protocol_version() -> u32 {
    VERSION
}

const RS_MAX_DATA_SHARDS: usize = 160;
const RS_MAX_TOTAL_SHARDS: usize = 255;
const RS_MAX_SHARD_LEN: usize = 2048;
const RS_MAX_PAYLOAD_BYTES: usize = 2 * 1024 * 1024;

struct RsTables {
    exp: [u8; 512],
    log: [u8; 256],
    mul: Box<[u8]>,
    lo_tbl: Box<[[u8; 16]]>,
    hi_tbl: Box<[[u8; 16]]>,
}

impl RsTables {
    fn new() -> Self {
        let mut exp = [0u8; 512];
        let mut log = [0u8; 256];
        let mut x: u16 = 1;
        for i in 0..255usize {
            exp[i] = x as u8;
            exp[i + 255] = x as u8;
            log[x as usize] = i as u8;
            x <<= 1;
            if (x & 0x100) != 0 {
                x ^= 0x11d;
            }
        }
        let mut mul = vec![0u8; 256 * 256].into_boxed_slice();
        let mut lo_tbl = vec![[0u8; 16]; 256].into_boxed_slice();
        let mut hi_tbl = vec![[0u8; 16]; 256].into_boxed_slice();
        for a in 1..256usize {
            let log_a = log[a] as usize;
            let base = a << 8;
            for b in 1..256usize {
                mul[base | b] = exp[log_a + log[b] as usize];
            }
            for n in 0..16usize {
                lo_tbl[a][n] = mul[base | n];
                hi_tbl[a][n] = mul[base | (n << 4)];
            }
        }
        Self {
            exp,
            log,
            mul,
            lo_tbl,
            hi_tbl,
        }
    }

    #[inline]
    fn inv(&self, a: u8) -> u8 {
        debug_assert!(a != 0);
        self.exp[255 - self.log[a as usize] as usize]
    }

    #[inline]
    fn cauchy_coeff(&self, data_count: usize, parity_row: usize, data_col: usize) -> u8 {
        self.inv(((data_count + parity_row) ^ data_col) as u8)
    }
}

fn rs_tables() -> &'static RsTables {
    static TABLES: OnceLock<RsTables> = OnceLock::new();
    TABLES.get_or_init(RsTables::new)
}

#[cfg(target_arch = "aarch64")]
#[inline]
unsafe fn rs_mul_xor_slice(dst: &mut [u8], src: &[u8], coeff: u8, tables: &RsTables) {
    use core::arch::aarch64::*;
    let len = src.len();
    debug_assert_eq!(dst.len(), len);
    if coeff == 0 || len == 0 {
        return;
    }
    if coeff == 1 {
        let mut i = 0usize;
        while i + 16 <= len {
            let d = vld1q_u8(dst.as_ptr().add(i));
            let s = vld1q_u8(src.as_ptr().add(i));
            vst1q_u8(dst.as_mut_ptr().add(i), veorq_u8(d, s));
            i += 16;
        }
        while i < len {
            dst[i] ^= src[i];
            i += 1;
        }
        return;
    }
    let lo_lut = vld1q_u8(tables.lo_tbl[coeff as usize].as_ptr());
    let hi_lut = vld1q_u8(tables.hi_tbl[coeff as usize].as_ptr());
    let mask_0f = vdupq_n_u8(0x0f);
    let mut i = 0usize;
    while i + 16 <= len {
        let d = vld1q_u8(dst.as_ptr().add(i));
        let s = vld1q_u8(src.as_ptr().add(i));
        let lo = vandq_u8(s, mask_0f);
        let hi = vshrq_n_u8::<4>(s);
        let prod = veorq_u8(vqtbl1q_u8(lo_lut, lo), vqtbl1q_u8(hi_lut, hi));
        vst1q_u8(dst.as_mut_ptr().add(i), veorq_u8(d, prod));
        i += 16;
    }
    let base = (coeff as usize) << 8;
    while i < len {
        dst[i] ^= tables.mul[base | src[i] as usize];
        i += 1;
    }
}

#[cfg(not(target_arch = "aarch64"))]
#[inline]
fn rs_mul_xor_slice(dst: &mut [u8], src: &[u8], coeff: u8, tables: &RsTables) {
    let len = src.len();
    debug_assert_eq!(dst.len(), len);
    if coeff == 0 || len == 0 {
        return;
    }
    if coeff == 1 {
        for i in 0..len {
            dst[i] ^= src[i];
        }
        return;
    }
    let base = (coeff as usize) << 8;
    for i in 0..len {
        dst[i] ^= tables.mul[base | src[i] as usize];
    }
}

fn rs_encode_parity_impl(
    payload: &[u8],
    shard_len: usize,
    parity_count: usize,
    parity_out: &mut [u8],
) -> Status {
    let payload_len = payload.len();
    if !(1..=RS_MAX_SHARD_LEN).contains(&shard_len)
        || !(1..=RS_MAX_PAYLOAD_BYTES).contains(&payload_len)
        || parity_count == 0
    {
        return Status::InvalidArgument;
    }
    let data_count = payload_len.div_ceil(shard_len);
    if data_count > RS_MAX_DATA_SHARDS
        || data_count
            .checked_add(parity_count)
            .is_none_or(|total| total > RS_MAX_TOTAL_SHARDS)
        || parity_count.checked_mul(shard_len) != Some(parity_out.len())
    {
        return Status::InvalidArgument;
    }

    let tables = rs_tables();
    parity_out.fill(0);
    for r in 0..parity_count {
        let row = &mut parity_out[r * shard_len..(r + 1) * shard_len];
        for c in 0..data_count {
            let start = c * shard_len;
            let len = (payload_len - start).min(shard_len);
            let coeff = tables.cauchy_coeff(data_count, r, c);
            #[cfg(target_arch = "aarch64")]
            unsafe {
                rs_mul_xor_slice(&mut row[..len], &payload[start..start + len], coeff, tables);
            }
            #[cfg(not(target_arch = "aarch64"))]
            rs_mul_xor_slice(&mut row[..len], &payload[start..start + len], coeff, tables);
        }
    }
    Status::Ok
}

/// # Safety
/// `payload` must be readable for `payload_len` bytes, `parity_out` must be writable for
/// `parity_out_len` bytes, and the two ranges must not overlap.
#[no_mangle]
pub unsafe extern "C" fn er_rs_encode_parity(
    payload: *const u8,
    payload_len: usize,
    shard_len: usize,
    parity_count: usize,
    parity_out: *mut u8,
    parity_out_len: usize,
) -> i32 {
    if payload.is_null()
        || parity_out.is_null()
        || !(1..=RS_MAX_SHARD_LEN).contains(&shard_len)
        || !(1..=RS_MAX_PAYLOAD_BYTES).contains(&payload_len)
        || parity_count == 0
    {
        return Status::InvalidArgument as i32;
    }
    let data_count = payload_len.div_ceil(shard_len);
    if data_count > RS_MAX_DATA_SHARDS
        || data_count
            .checked_add(parity_count)
            .is_none_or(|total| total > RS_MAX_TOTAL_SHARDS)
        || parity_count.checked_mul(shard_len) != Some(parity_out_len)
    {
        return Status::InvalidArgument as i32;
    }

    match catch_unwind(AssertUnwindSafe(|| {
        let input = std::slice::from_raw_parts(payload, payload_len);
        let output = std::slice::from_raw_parts_mut(parity_out, parity_out_len);
        rs_encode_parity_impl(input, shard_len, parity_count, output)
    })) {
        Ok(status) => status as i32,
        Err(_) => Status::InternalError as i32,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn submit(guard: &mut Guard, seq: u64, fields: &str) -> Status {
        guard.validate(format!(r#"{{"v":1,"seq":{seq},{fields}}}"#).as_bytes())
    }

    #[test]
    fn inactive_sessions_and_sequence_gaps_are_rejected() {
        let mut guard = Guard::default();
        let release = r#""kind":"releaseAll""#;
        assert_eq!(submit(&mut guard, 1, release), Status::Inactive);
        assert_eq!(guard.begin(), 1);
        assert_eq!(submit(&mut guard, 0, release), Status::InvalidSequence);
        assert_eq!(submit(&mut guard, 2, release), Status::InvalidSequence);
        assert_eq!(submit(&mut guard, 1, release), Status::Ok);
        assert_eq!(submit(&mut guard, 1, release), Status::InvalidSequence);
        assert_eq!(submit(&mut guard, 2, release), Status::Ok);
        guard.end();
        assert_eq!(submit(&mut guard, 3, release), Status::Inactive);
        assert_eq!(guard.begin(), 2);
        assert_eq!(submit(&mut guard, 1, release), Status::Ok);
    }

    #[test]
    fn datagram_input_has_no_part_in_the_ordered_count() {
        let mut guard = Guard::default();
        let datagram = |guard: &Guard, seq: u64, fields: &str| {
            guard.validate_unordered(format!(r#"{{"v":1,"seq":{seq},{fields}}}"#).as_bytes())
        };
        let still = r#""kind":"move","x":0.5,"y":0.5"#;
        assert_eq!(datagram(&guard, 1, still), Status::Inactive);

        assert_ne!(guard.begin(), 0);
        assert_eq!(submit(&mut guard, 1, still), Status::Ok);
        // Lost, repeated and overtaken datagrams are all normal here; the transport refuses replays.
        for seq in [1, 2, 5, 4, 5, 900] {
            assert_eq!(datagram(&guard, seq, still), Status::Ok);
        }
        for (seq, fields) in [
            (6, r#""kind":"relativeMove","dx":4,"dy":-2"#),
            (7, r#""kind":"scroll","dx":0,"dy":12"#),
        ] {
            assert_eq!(datagram(&guard, seq, fields), Status::Ok);
        }

        // Nothing that is held down, typed or released may skip the ordered channel.
        for fields in [
            r#""kind":"down","button":0,"x":0.5,"y":0.5"#,
            r#""kind":"up","button":0,"x":0.5,"y":0.5"#,
            r#""kind":"keyDown","keyCode":0"#,
            r#""kind":"keyUp","keyCode":0"#,
            r#""kind":"text","text":"a""#,
            r#""kind":"releaseAll""#,
            r#""kind":"move","x":1.5,"y":0.5"#,
            r#""kind":"move","x":0.5"#,
            r#""kind":"move","x":0.5,"y":0.5,"y":0.6"#,
            r#""kind":"move","x":0.5,"y":0.5,"extra":1"#,
        ] {
            let status = datagram(&guard, 8, fields);
            assert_eq!(status, Status::InvalidMessage, "{fields}");
        }
        assert_eq!(datagram(&guard, 0, still), Status::InvalidMessage);
        for bytes in [&b""[..], &[b' '; MAX_MESSAGE_BYTES + 1]] {
            let status = guard.validate_unordered(bytes);
            assert_eq!(status, Status::InvalidArgument);
        }

        // The click after the moves is still the second ordered message.
        let click = r#""kind":"down","button":0,"x":0.5,"y":0.5"#;
        assert_eq!(submit(&mut guard, 2, click), Status::Ok);
        guard.end();
        assert_eq!(datagram(&guard, 9, still), Status::Inactive);
    }

    #[test]
    fn rejects_malformed_or_out_of_bounds_values_without_advancing() {
        let mut guard = Guard::default();
        guard.begin();
        assert_eq!(
            guard.validate(br#"[1,1,"releaseAll",null,null,null,null,null,null,null,null]"#),
            Status::InvalidMessage
        );
        for fields in [
            r#""kind":"unknown""#,
            r#""kind":"text","text":"""#,
            r#""kind":"releaseAll","extra":1"#,
            r#""kind":"releaseAll","seq":1"#,
            r#""kind":"releaseAll","v":1"#,
            r#""kind":"releaseAll","x":null,"x":null"#,
            r#""kind":"releaseAll","modifiers":256"#,
            r#""kind":"move","x":0"#,
            r#""kind":"relativeMove","dx":5"#,
            r#""kind":"relativeMove","dx":1000.01,"dy":0"#,
            r#""kind":"down","x":0.5,"button":0"#,
            r#""kind":"move","x":1.01,"y":0"#,
            r#""kind":"move","x":0,"y":-0.001"#,
            r#""kind":"move","x":1e999,"y":0"#,
            r#""kind":"move","x":NaN,"y":0"#,
            r#""kind":"down","button":3,"x":0,"y":0"#,
            r#""kind":"down","button":-1,"x":0,"y":0"#,
            r#""kind":"keyDown","keyCode":128"#,
            r#""kind":"scroll","dx":1000.01,"dy":0"#,
            r#""kind":"scroll","dx":0,"dy":-1001"#,
        ] {
            assert_eq!(
                submit(&mut guard, 1, fields),
                Status::InvalidMessage,
                "{fields}"
            );
        }
        assert_eq!(
            guard.validate(br#"{"v":2,"seq":1,"kind":"releaseAll"}"#),
            Status::InvalidMessage
        );
        assert_eq!(
            guard.validate(br#"{"v":1,"seq":-1,"kind":"releaseAll"}"#),
            Status::InvalidMessage
        );
        assert_eq!(
            guard.validate(br#"{"v":1,"seq":1,"kind":"releaseAll"}{}"#),
            Status::InvalidMessage
        );
        assert_eq!(
            submit(
                &mut guard,
                1,
                r#""kind":"move","x":0,"y":1,"modifiers":16711680"#
            ),
            Status::Ok
        );
        assert_eq!(
            submit(&mut guard, 2, r#""kind":"scroll","dx":1000,"dy":-1000"#),
            Status::Ok
        );
        assert_eq!(
            submit(&mut guard, 3, r#""kind":"relativeMove","dx":-12.5,"dy":8.25"#),
            Status::Ok
        );
        assert_eq!(
            submit(&mut guard, 4, r#""kind":"down","button":0"#),
            Status::Ok
        );
        assert_eq!(
            submit(&mut guard, 5, r#""kind":"up","button":0"#),
            Status::Ok
        );
    }

    #[test]
    fn validates_text_by_utf8_bytes_and_caps_packet_size() {
        let mut guard = Guard::default();
        guard.begin();
        let text = "🦀".repeat(64);
        assert_eq!(
            submit(&mut guard, 1, &format!(r#""kind":"text","text":"{text}é""#)),
            Status::InvalidMessage
        );
        assert_eq!(
            submit(&mut guard, 1, &format!(r#""kind":"text","text":"{text}""#)),
            Status::Ok
        );
        let mut padded = br#"{"v":1,"seq":2,"kind":"releaseAll"}"#.to_vec();
        padded.resize(MAX_MESSAGE_BYTES + 1, b' ');
        assert_eq!(guard.validate(&padded), Status::InvalidArgument);
        padded.pop();
        assert_eq!(guard.validate(&padded), Status::Ok);
    }

    #[test]
    fn held_input_state_is_bounded_and_resets() {
        let mut guard = Guard::default();
        guard.begin();
        let key_down = r#""kind":"keyDown","keyCode":127"#;
        let button_down = r#""kind":"down","button":2,"x":0,"y":1"#;
        assert_eq!(submit(&mut guard, 1, key_down), Status::Ok);
        assert_eq!(submit(&mut guard, 2, key_down), Status::Ok);
        assert_eq!(submit(&mut guard, 3, button_down), Status::Ok);
        assert_eq!(guard.held_keys, 1 << 127);
        assert_eq!(guard.held_buttons, 1 << 2);
        assert_eq!(
            submit(&mut guard, 4, r#""kind":"keyUp","keyCode":127"#),
            Status::Ok
        );
        assert_eq!(
            submit(&mut guard, 5, r#""kind":"up","button":2,"x":0,"y":1"#),
            Status::Ok
        );
        assert_eq!((guard.held_keys, guard.held_buttons), (0, 0));
        assert_eq!(submit(&mut guard, 6, key_down), Status::Ok);
        assert_eq!(submit(&mut guard, 7, r#""kind":"releaseAll""#), Status::Ok);
        assert_eq!(guard.held_keys, 0);
        assert_eq!(submit(&mut guard, 8, button_down), Status::Ok);
        guard.end();
        assert_eq!(guard.held_buttons, 0);
    }

    #[test]
    fn c_abi_lifecycle() {
        let handle = er_guard_new();
        assert!(!handle.is_null());
        assert_eq!(er_protocol_version(), 1);
        let bytes = br#"{"v":1,"seq":1,"kind":"releaseAll"}"#;
        unsafe {
            let validate = || er_guard_validate_json(handle, bytes.as_ptr(), bytes.len());
            assert_eq!(validate(), Status::Inactive as i32);
            assert_eq!(er_guard_begin(handle), 1);
            assert_eq!(
                er_guard_validate_json(handle, std::ptr::null(), 1),
                Status::InvalidArgument as i32
            );
            assert_eq!(validate(), Status::Ok as i32);
            assert_eq!(validate(), Status::InvalidSequence as i32);
            let scroll = br#"{"v":1,"seq":1,"kind":"scroll","dx":0,"dy":1}"#;
            let unordered =
                || er_guard_validate_unordered_json(handle, scroll.as_ptr(), scroll.len());
            assert_eq!(unordered(), Status::Ok as i32);
            assert_eq!(
                er_guard_validate_unordered_json(handle, std::ptr::null(), 1),
                Status::InvalidArgument as i32
            );
            er_guard_end(handle);
            assert_eq!(validate(), Status::Inactive as i32);
            assert_eq!(unordered(), Status::Inactive as i32);
            er_guard_free(handle);
        }
    }

    fn gf256_peasant_mul(mut a: u8, mut b: u8) -> u8 {
        let mut p: u8 = 0;
        for _ in 0..8 {
            if (b & 1) != 0 {
                p ^= a;
            }
            let carry = (a & 0x80) != 0;
            a <<= 1;
            if carry {
                a ^= 0x1d;
            }
            b >>= 1;
        }
        p
    }

    fn gf256_peasant_inv(a: u8) -> u8 {
        assert_ne!(a, 0);
        for candidate in 1u8..=255 {
            if gf256_peasant_mul(a, candidate) == 1 {
                return candidate;
            }
        }
        unreachable!();
    }

    fn reference_rs_encode(payload: &[u8], shard_len: usize, parity_count: usize) -> Vec<u8> {
        let data_count = payload.len().div_ceil(shard_len);
        let mut out = vec![0u8; parity_count * shard_len];
        for r in 0..parity_count {
            let row = &mut out[r * shard_len..(r + 1) * shard_len];
            for c in 0..data_count {
                let coeff = gf256_peasant_inv(((data_count + r) ^ c) as u8);
                let start = c * shard_len;
                let len = (payload.len() - start).min(shard_len);
                for i in 0..len {
                    row[i] ^= gf256_peasant_mul(coeff, payload[start + i]);
                }
            }
        }
        out
    }

    #[test]
    fn rs_encode_parity_rejects_invalid_args() {
        let src = [0x5au8; 32];
        let mut dst = [0u8; 64];
        unsafe {
            assert_eq!(
                er_rs_encode_parity(std::ptr::null(), 32, 16, 2, dst.as_mut_ptr(), 32),
                Status::InvalidArgument as i32
            );
            assert_eq!(
                er_rs_encode_parity(src.as_ptr(), 32, 16, 2, std::ptr::null_mut(), 32),
                Status::InvalidArgument as i32
            );
            assert_eq!(
                er_rs_encode_parity(src.as_ptr(), 0, 16, 1, dst.as_mut_ptr(), 16),
                Status::InvalidArgument as i32
            );
            assert_eq!(
                er_rs_encode_parity(src.as_ptr(), 32, 0, 1, dst.as_mut_ptr(), 16),
                Status::InvalidArgument as i32
            );
            assert_eq!(
                er_rs_encode_parity(src.as_ptr(), 32, 2049, 1, dst.as_mut_ptr(), 64),
                Status::InvalidArgument as i32
            );
            assert_eq!(
                er_rs_encode_parity(src.as_ptr(), 32, 16, 0, dst.as_mut_ptr(), 0),
                Status::InvalidArgument as i32
            );
            assert_eq!(
                er_rs_encode_parity(src.as_ptr(), 32, 16, 2, dst.as_mut_ptr(), 31),
                Status::InvalidArgument as i32
            );
        }
        let oversized_payload = vec![0x33u8; RS_MAX_PAYLOAD_BYTES + 1];
        let mut one_shard = vec![0u8; 2048];
        unsafe {
            assert_eq!(
                er_rs_encode_parity(
                    oversized_payload.as_ptr(),
                    oversized_payload.len(),
                    2048,
                    1,
                    one_shard.as_mut_ptr(),
                    2048,
                ),
                Status::InvalidArgument as i32
            );
        }
        let too_many_data = vec![0x11u8; 161 * 16];
        let mut small_out = vec![0u8; 16];
        unsafe {
            assert_eq!(
                er_rs_encode_parity(
                    too_many_data.as_ptr(),
                    too_many_data.len(),
                    16,
                    1,
                    small_out.as_mut_ptr(),
                    16,
                ),
                Status::InvalidArgument as i32
            );
        }
        let max_data = vec![0x22u8; 160 * 16];
        let mut too_many_parity_out = vec![0u8; 96 * 16];
        unsafe {
            assert_eq!(
                er_rs_encode_parity(
                    max_data.as_ptr(),
                    max_data.len(),
                    16,
                    96,
                    too_many_parity_out.as_mut_ptr(),
                    96 * 16,
                ),
                Status::InvalidArgument as i32
            );
        }
    }

    #[test]
    fn rs_encode_parity_matches_scalar_gf256_reference() {
        let cases = [
            (13usize, 17usize, 1usize),
            (3000, 1138, 2),
            (19000, 1138, 5),
            (159 * 1138 - 7, 1138, 32),
        ];
        for (payload_len, shard_len, parity_count) in cases {
            let payload: Vec<u8> = (0..payload_len)
                .map(|i| ((i.wrapping_mul(131)).wrapping_add(i >> 3) ^ 0x5d) as u8)
                .collect();
            let expected = reference_rs_encode(&payload, shard_len, parity_count);
            let mut actual = vec![0xaau8; parity_count * shard_len];
            let rc = unsafe {
                er_rs_encode_parity(
                    payload.as_ptr(),
                    payload.len(),
                    shard_len,
                    parity_count,
                    actual.as_mut_ptr(),
                    actual.len(),
                )
            };
            assert_eq!(rc, Status::Ok as i32);
            assert_eq!(
                actual, expected,
                "mismatch for len={payload_len} shard={shard_len} parity={parity_count}"
            );
        }
    }
}

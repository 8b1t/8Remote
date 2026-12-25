use serde::Deserialize;
use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Mutex;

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
        if json.is_empty() || json.len() > MAX_MESSAGE_BYTES {
            return Status::InvalidArgument;
        }
        // Serde's struct decoder also accepts arrays. The wire format requires an object.
        if json
            .iter()
            .find(|&&byte| !matches!(byte, b' ' | b'\n' | b'\r' | b'\t'))
            != Some(&b'{')
        {
            return Status::InvalidMessage;
        }
        let Ok(message) = serde_json::from_slice::<InputMessage>(json) else {
            return Status::InvalidMessage;
        };
        if !message.is_valid() {
            return Status::InvalidMessage;
        }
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
            er_guard_end(handle);
            assert_eq!(validate(), Status::Inactive as i32);
            er_guard_free(handle);
        }
    }
}

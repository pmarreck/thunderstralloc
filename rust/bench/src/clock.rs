//! Worker-local CPU, including system time. Shared by both benchmark drivers.
#![allow(unsafe_code)]

#[repr(C)]
struct Timespec {
    sec: i64,
    nsec: i64,
}

unsafe extern "C" {
    fn clock_gettime(clock: std::ffi::c_int, tp: *mut Timespec) -> std::ffi::c_int;
}

#[cfg(target_os = "linux")]
const CLOCK_THREAD_CPUTIME_ID: std::ffi::c_int = 3;
#[cfg(target_os = "macos")]
const CLOCK_THREAD_CPUTIME_ID: std::ffi::c_int = 16;

pub fn thread_cpu_ns() -> u64 {
    let mut t = Timespec { sec: 0, nsec: 0 };
    // SAFETY: t is a valid timespec for the duration of the call.
    let rc = unsafe { clock_gettime(CLOCK_THREAD_CPUTIME_ID, &mut t) };
    assert_eq!(rc, 0, "thread CPU clock failed");
    t.sec as u64 * 1_000_000_000 + t.nsec as u64
}

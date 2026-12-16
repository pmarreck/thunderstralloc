//! Opt-in allocation recording for Rust programs.
//!
//! [`Recording`] wraps any [`GlobalAlloc`] and reports each operation to a
//! [`Recorder`] through the thunderstralloc analysis C interface
//! (`include/thunderstralloc_analysis.h`). Recording is off until
//! [`Recording::start`] is called. The recorder's memory comes from the
//! system allocator, never the wrapped one, and recording never allocates.
//!
//! ```ignore
//! #[global_allocator]
//! static GLOBAL: Recording<System> = Recording::new(System);
//!
//! let recorder = Box::leak(Box::new(Recorder::new(Config::default())?));
//! GLOBAL.start(recorder);
//! // ... the work to profile ...
//! GLOBAL.stop();
//! std::fs::write("profile.tsa", recorder.export())?;
//! ```
#![deny(unsafe_code)]

mod ffi;

use core::ffi::c_void;
use core::ptr::{self, NonNull};
use core::sync::atomic::{AtomicPtr, Ordering};
use std::alloc::{GlobalAlloc, Layout, System};

pub use ffi::{
    ABI_VERSION, Config, LIFETIME_BUCKETS, LIVE_FULL, LOG_FULL, SIZE_BUCKETS, Summary, THREADS_FULL,
};

impl Default for Config {
    /// 64 threads, a million events (12 MiB) and a million live blocks.
    fn default() -> Self {
        Config {
            abi_version: ABI_VERSION,
            max_threads: 64,
            max_events: 1 << 20,
            max_live: 1 << 20,
        }
    }
}

/// Why a recorder could not be created.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The library implements a different interface version.
    Version,
    /// A configuration value is out of range.
    Config,
    /// The system allocator could not supply the recorder's memory.
    Memory,
}

/// A recorder and the memory it lives in.
pub struct Recorder {
    raw: NonNull<ffi::RawRecorder>,
    memory: NonNull<u8>,
    layout: Layout,
}

// SAFETY: every function of the C interface is safe to call from any thread
// (the recorder serializes itself), and the memory is owned by this value.
#[allow(unsafe_code)]
unsafe impl Send for Recorder {}
// SAFETY: as above; shared references only reach the thread-safe interface.
#[allow(unsafe_code)]
unsafe impl Sync for Recorder {}

#[allow(unsafe_code)]
impl Recorder {
    /// Create a recorder in memory from the system allocator.
    pub fn new(config: Config) -> Result<Self, Error> {
        // SAFETY: `config` is a valid, live Config.
        let bytes = unsafe { ffi::tsa_recorder_bytes(&config) };
        if bytes == 0 {
            return Err(if config.abi_version != ABI_VERSION {
                Error::Version
            } else {
                Error::Config
            });
        }
        let layout =
            Layout::from_size_align(bytes, ffi::tsa_recorder_align()).map_err(|_| Error::Config)?;
        // SAFETY: `layout` has a nonzero size.
        let memory = NonNull::new(unsafe { System.alloc(layout) }).ok_or(Error::Memory)?;
        let mut raw = ptr::null_mut();
        // SAFETY: `memory` holds `bytes` bytes at the required alignment and
        // stays allocated and untouched until this Recorder is dropped.
        let status =
            unsafe { ffi::tsa_recorder_init(&config, memory.as_ptr().cast(), bytes, &mut raw) };
        match (status, NonNull::new(raw)) {
            (ffi::OK, Some(raw)) => Ok(Recorder {
                raw,
                memory,
                layout,
            }),
            (status, _) => {
                // SAFETY: allocated above with this layout and not shared.
                unsafe { System.dealloc(memory.as_ptr(), layout) };
                Err(match status {
                    ffi::ERR_CONFIG => Error::Config,
                    ffi::ERR_MEMORY => Error::Memory,
                    ffi::ERR_VERSION => Error::Version,
                    // An undocumented code: the library implements some
                    // other interface.
                    _ => Error::Version,
                })
            }
        }
    }

    /// The counters so far.
    pub fn summary(&self) -> Summary {
        let mut out = core::mem::MaybeUninit::<Summary>::uninit();
        // SAFETY: the recorder is live and `out` has room for a Summary,
        // whose size the call checks.
        let status = unsafe {
            ffi::tsa_recorder_summary(self.raw.as_ptr(), out.as_mut_ptr(), size_of::<Summary>())
        };
        assert_eq!(
            status,
            ffi::OK,
            "the recorder library disagrees about the Summary layout"
        );
        // SAFETY: OK means every field was written.
        unsafe { out.assume_init() }
    }

    /// Mark the start of an application phase.
    pub fn phase(&self, phase: u32) {
        // SAFETY: the recorder is live.
        unsafe { ffi::tsa_record_phase(self.raw.as_ptr(), thread_token(), phase) }
    }

    /// Write the TSA1 export into `buf`: the bytes written, or the size
    /// needed when `buf` is too small.
    pub fn export_into(&self, buf: &mut [u8]) -> Result<usize, usize> {
        let mut written = 0;
        // SAFETY: the recorder is live and `buf` is writable for its length.
        let status = unsafe {
            ffi::tsa_recorder_export(self.raw.as_ptr(), buf.as_mut_ptr(), buf.len(), &mut written)
        };
        match status {
            ffi::OK => Ok(written),
            ffi::ERR_SPACE => Err(written),
            other => unreachable!("the recorder returned {other} for a live recorder"),
        }
    }

    /// The TSA1 export (docs/TRACE_FORMAT.md).
    pub fn export(&self) -> Vec<u8> {
        let mut need = 0;
        loop {
            // Allocating the buffer can itself be recorded, so leave room.
            let mut buf = vec![0; need + 4096];
            match self.export_into(&mut buf) {
                Ok(n) => {
                    buf.truncate(n);
                    return buf;
                }
                Err(n) => need = n,
            }
        }
    }

    fn raw(&self) -> *mut ffi::RawRecorder {
        self.raw.as_ptr()
    }
}

#[allow(unsafe_code)]
impl Drop for Recorder {
    fn drop(&mut self) {
        // SAFETY: allocated in `new` with this layout; nothing else refers to
        // the memory once the Recorder is gone (Recording holds 'static ones).
        unsafe { System.dealloc(self.memory.as_ptr(), self.layout) };
    }
}

/// The address of a thread-local byte: distinct for every live thread, and
/// available without allocating, even during thread exit.
fn thread_token() -> u64 {
    thread_local! { static TOKEN: u8 = const { 0 }; }
    TOKEN.try_with(|t| ptr::from_ref(t) as u64).unwrap_or(0)
}

/// A [`GlobalAlloc`] that forwards to `A` and records each operation while
/// a recorder is attached.
pub struct Recording<A> {
    inner: A,
    recorder: AtomicPtr<ffi::RawRecorder>,
}

impl<A> Recording<A> {
    pub const fn new(inner: A) -> Self {
        Recording {
            inner,
            recorder: AtomicPtr::new(ptr::null_mut()),
        }
    }

    /// Record from now on into `recorder`.
    pub fn start(&self, recorder: &'static Recorder) {
        self.recorder.store(recorder.raw(), Ordering::Release);
    }

    /// Stop recording. Blocks allocated before and released after are
    /// counted as never released.
    pub fn stop(&self) {
        self.recorder.store(ptr::null_mut(), Ordering::Release);
    }

    pub fn inner(&self) -> &A {
        &self.inner
    }
}

/// A [`GlobalAlloc`] that forwards to `A` and records every operation into
/// a borrowed recorder for as long as it exists. The borrow guarantees the
/// recorder outlives every thread that uses this allocator.
pub struct Recorded<'r, A> {
    inner: A,
    recorder: &'r Recorder,
}

impl<'r, A> Recorded<'r, A> {
    pub const fn new(inner: A, recorder: &'r Recorder) -> Self {
        Recorded { inner, recorder }
    }

    pub fn inner(&self) -> &A {
        &self.inner
    }
}

/// Record an allocation of `p` (if it succeeded).
///
/// # Safety
/// `r` is null or belongs to a live [`Recorder`].
#[allow(unsafe_code)]
unsafe fn record_alloc(r: *mut ffi::RawRecorder, p: *mut u8, layout: Layout) {
    if !r.is_null() && !p.is_null() {
        // SAFETY: `r` belongs to a live Recorder, per this function's contract.
        unsafe {
            ffi::tsa_record_alloc(
                r,
                thread_token(),
                p.cast::<c_void>(),
                layout.size(),
                layout.align(),
            )
        }
    }
}

/// Record a release. Call it before handing the block back, so the
/// address cannot be reused first.
///
/// # Safety
/// `r` is null or belongs to a live [`Recorder`].
#[allow(unsafe_code)]
unsafe fn record_free(r: *mut ffi::RawRecorder, p: *mut u8, layout: Layout) {
    if !r.is_null() {
        // SAFETY: `r` belongs to a live Recorder, per this function's contract.
        unsafe {
            ffi::tsa_record_free(
                r,
                thread_token(),
                p.cast::<c_void>(),
                layout.size(),
                layout.align(),
            )
        }
    }
}

/// Record a reallocation from `p` to `q` (if it succeeded). If the block
/// moved, the old address may already be reused; the recorder matches the
/// oldest entry for it (see the header).
///
/// # Safety
/// `r` is null or belongs to a live [`Recorder`].
#[allow(unsafe_code)]
unsafe fn record_realloc(
    r: *mut ffi::RawRecorder,
    p: *mut u8,
    layout: Layout,
    q: *mut u8,
    new_size: usize,
) {
    if !r.is_null() && !q.is_null() {
        // SAFETY: `r` belongs to a live Recorder, per this function's contract.
        unsafe {
            ffi::tsa_record_realloc(
                r,
                thread_token(),
                p.cast::<c_void>(),
                layout.size(),
                q.cast::<c_void>(),
                new_size,
                layout.align(),
            )
        }
    }
}

/// Forwarding methods shared by both wrappers. `$r` yields the recorder
/// pointer: null or from a live Recorder.
macro_rules! forward_and_record {
    ($r:expr) => {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            // SAFETY: forwarded under the caller's contract.
            let p = unsafe { self.inner.alloc(layout) };
            // SAFETY: see the macro's contract on `$r`.
            unsafe { record_alloc($r(self), p, layout) };
            p
        }

        unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
            // SAFETY: forwarded under the caller's contract.
            let p = unsafe { self.inner.alloc_zeroed(layout) };
            // SAFETY: see the macro's contract on `$r`.
            unsafe { record_alloc($r(self), p, layout) };
            p
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            // SAFETY: see the macro's contract on `$r`.
            unsafe { record_free($r(self), ptr, layout) };
            // SAFETY: forwarded under the caller's contract.
            unsafe { self.inner.dealloc(ptr, layout) }
        }

        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
            // SAFETY: forwarded under the caller's contract.
            let q = unsafe { self.inner.realloc(ptr, layout, new_size) };
            // SAFETY: see the macro's contract on `$r`.
            unsafe { record_realloc($r(self), ptr, layout, q, new_size) };
            q
        }
    };
}

// SAFETY: every method forwards to `inner` with the caller's arguments, so it
// meets the GlobalAlloc contract exactly when `inner` does. Recording only
// reads the layouts and addresses and never allocates. The recorder pointer
// is null or from a 'static Recorder.
#[allow(unsafe_code)]
unsafe impl<A: GlobalAlloc> GlobalAlloc for Recording<A> {
    forward_and_record!(|s: &Self| s.recorder.load(Ordering::Acquire));
}

// SAFETY: as above; the recorder is borrowed for this value's lifetime.
#[allow(unsafe_code)]
unsafe impl<A: GlobalAlloc> GlobalAlloc for Recorded<'_, A> {
    forward_and_record!(|s: &Self| s.recorder.raw());
}

#[cfg(test)]
mod tests;

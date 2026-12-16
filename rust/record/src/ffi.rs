//! Declarations from include/thunderstralloc_analysis.h, interface version 1.
//! `abi/check-layout` compares these structs with the header field by field.
#![allow(unsafe_code)]

use core::ffi::{c_int, c_void};

pub const ABI_VERSION: u32 = 1;
pub const LIFETIME_BUCKETS: usize = 32;
pub const SIZE_BUCKETS: usize = 64;

pub const OK: c_int = 0;
pub const ERR_VERSION: c_int = 1;
pub const ERR_CONFIG: c_int = 2;
pub const ERR_MEMORY: c_int = 3;
pub const ERR_SPACE: c_int = 4;

/// The event log filled; later events were counted only.
pub const LOG_FULL: u32 = 1;
/// The live table filled; some blocks were not tracked.
pub const LIVE_FULL: u32 = 2;
/// More threads than `max_threads`; extras share the last index.
pub const THREADS_FULL: u32 = 4;

/// Recorder capacity. See the header for the valid ranges.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Config {
    pub abi_version: u32,
    pub max_threads: u32,
    pub max_events: u64,
    pub max_live: u64,
}

/// The recorder's counters. See the header for each field's meaning.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Summary {
    pub abi_version: u32,
    pub flags: u32,
    pub allocs: u64,
    pub frees: u64,
    pub reallocs: u64,
    pub phases: u64,
    pub unknown_frees: u64,
    pub untracked_allocs: u64,
    pub live_blocks: u64,
    pub live_bytes: u64,
    pub peak_live_blocks: u64,
    pub peak_live_bytes: u64,
    pub transfers: u64,
    pub threads: u64,
    pub overaligned: u64,
    pub large: u64,
    pub events: u64,
    pub dropped_events: u64,
    pub lifetimes: [u64; LIFETIME_BUCKETS],
    pub sizes: [u64; SIZE_BUCKETS],
}

const _: () = assert!(size_of::<Summary>() == 8 + 16 * 8 + (LIFETIME_BUCKETS + SIZE_BUCKETS) * 8);

/// The opaque `tsa_recorder`.
#[repr(C)]
pub struct RawRecorder {
    _private: [u8; 0],
}

unsafe extern "C" {
    pub safe fn tsa_recorder_align() -> usize;
    pub fn tsa_recorder_bytes(config: *const Config) -> usize;
    pub fn tsa_recorder_init(
        config: *const Config,
        memory: *mut c_void,
        memory_len: usize,
        out: *mut *mut RawRecorder,
    ) -> c_int;
    pub fn tsa_record_alloc(
        r: *mut RawRecorder,
        thread: u64,
        ptr: *const c_void,
        size: usize,
        align: usize,
    );
    pub fn tsa_record_free(
        r: *mut RawRecorder,
        thread: u64,
        ptr: *const c_void,
        size: usize,
        align: usize,
    );
    pub fn tsa_record_realloc(
        r: *mut RawRecorder,
        thread: u64,
        old_ptr: *const c_void,
        old_size: usize,
        new_ptr: *const c_void,
        new_size: usize,
        align: usize,
    );
    pub fn tsa_record_phase(r: *mut RawRecorder, thread: u64, phase: u32);
    pub fn tsa_recorder_summary(r: *mut RawRecorder, out: *mut Summary, out_size: usize) -> c_int;
    pub fn tsa_recorder_export(
        r: *mut RawRecorder,
        buf: *mut u8,
        buf_len: usize,
        written: *mut usize,
    ) -> c_int;
}

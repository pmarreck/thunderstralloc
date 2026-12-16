//! Test backing allocator: counts calls and live capacity, injects failures.
#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering::Relaxed};

pub struct Counting<B> {
    inner: B,
    allocs: AtomicU64,
    frees: AtomicU64,
    live_blocks: AtomicU64,
    live_bytes: AtomicU64,
    failures: AtomicU32,
}

impl<B> Counting<B> {
    pub fn new(inner: B) -> Self {
        Self {
            inner,
            allocs: AtomicU64::new(0),
            frees: AtomicU64::new(0),
            live_blocks: AtomicU64::new(0),
            live_bytes: AtomicU64::new(0),
            failures: AtomicU32::new(0),
        }
    }
    pub fn allocs(&self) -> u64 {
        self.allocs.load(Relaxed)
    }
    pub fn frees(&self) -> u64 {
        self.frees.load(Relaxed)
    }
    pub fn live_blocks(&self) -> u64 {
        self.live_blocks.load(Relaxed)
    }
    pub fn live_bytes(&self) -> u64 {
        self.live_bytes.load(Relaxed)
    }
    pub fn fail_next(&self, n: u32) {
        self.failures.store(n, Relaxed);
    }
    fn should_fail(&self) -> bool {
        self.failures
            .try_update(Relaxed, Relaxed, |n| n.checked_sub(1))
            .is_ok()
    }
}

// SAFETY: every method forwards to the inner allocator with the caller's
// arguments unchanged and only adds atomic bookkeeping.
unsafe impl<B: GlobalAlloc> GlobalAlloc for Counting<B> {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if self.should_fail() {
            return std::ptr::null_mut();
        }
        // SAFETY: forwarded caller contract.
        let p = unsafe { self.inner.alloc(layout) };
        if !p.is_null() {
            self.allocs.fetch_add(1, Relaxed);
            self.live_blocks.fetch_add(1, Relaxed);
            self.live_bytes.fetch_add(layout.size() as u64, Relaxed);
        }
        p
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: forwarded caller contract.
        unsafe { self.inner.dealloc(ptr, layout) };
        self.frees.fetch_add(1, Relaxed);
        self.live_blocks.fetch_sub(1, Relaxed);
        self.live_bytes.fetch_sub(layout.size() as u64, Relaxed);
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        if new_size > layout.size() && self.should_fail() {
            return std::ptr::null_mut();
        }
        // SAFETY: forwarded caller contract.
        let p = unsafe { self.inner.realloc(ptr, layout, new_size) };
        if !p.is_null() {
            self.live_bytes.fetch_add(new_size as u64, Relaxed);
            self.live_bytes.fetch_sub(layout.size() as u64, Relaxed);
        }
        p
    }
}

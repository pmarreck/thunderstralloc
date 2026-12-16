//! Backing allocator that records every live block and injects failures.
//!
//! The record is the oracle's view of the backing allocator. It uses the
//! process's global allocator, which is not under test.
#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::BTreeMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering::Relaxed};

#[derive(Default)]
pub struct Recorder {
    /// Live backing blocks: address to size.
    live: Mutex<BTreeMap<usize, usize>>,
    allocs: AtomicU64,
    frees: AtomicU64,
    failures: AtomicU32,
    /// Contract violations seen by the backing allocator.
    violations: Mutex<Vec<String>>,
}

impl Recorder {
    pub fn fail_next(&self, n: u32) {
        self.failures.store(n, Relaxed);
    }

    fn should_fail(&self) -> bool {
        self.failures
            .try_update(Relaxed, Relaxed, |n| n.checked_sub(1))
            .is_ok()
    }

    pub fn allocs(&self) -> u64 {
        self.allocs.load(Relaxed)
    }

    pub fn frees(&self) -> u64 {
        self.frees.load(Relaxed)
    }

    /// A snapshot of live backing blocks, sorted by address.
    pub fn blocks(&self) -> Vec<(usize, usize)> {
        self.live
            .lock()
            .expect("recorder lock")
            .iter()
            .map(|(&a, &s)| (a, s))
            .collect()
    }

    /// Violations recorded so far, oldest first.
    pub fn violations(&self) -> Vec<String> {
        self.violations.lock().expect("recorder lock").clone()
    }

    fn violation(&self, what: String) {
        self.violations.lock().expect("recorder lock").push(what);
    }

    fn insert(&self, p: *mut u8, size: usize) {
        if self
            .live
            .lock()
            .expect("recorder lock")
            .insert(p as usize, size)
            .is_some()
        {
            self.violation(format!(
                "backing allocator returned live address {p:?} again"
            ));
        }
    }

    /// Remove a live block. False, with a recorded violation, when the
    /// release does not match one; the block is then not forwarded.
    fn remove(&self, p: *mut u8, size: usize) -> bool {
        let old = self
            .live
            .lock()
            .expect("recorder lock")
            .remove(&(p as usize));
        if old != Some(size) {
            self.violation(format!(
                "release of {p:?} with {size} bytes matches no live block ({old:?})"
            ));
            return false;
        }
        true
    }
}

// SAFETY: every method forwards to System with the caller's arguments and
// only adds bookkeeping, which never calls back into this allocator.
unsafe impl GlobalAlloc for Recorder {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if self.should_fail() {
            return std::ptr::null_mut();
        }
        // SAFETY: forwarded caller contract.
        let p = unsafe { System.alloc(layout) };
        if !p.is_null() {
            self.allocs.fetch_add(1, Relaxed);
            self.insert(p, layout.size());
        }
        p
    }

    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        if !self.remove(p, layout.size()) {
            return;
        }
        self.frees.fetch_add(1, Relaxed);
        // SAFETY: forwarded caller contract.
        unsafe { System.dealloc(p, layout) }
    }

    unsafe fn realloc(&self, p: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        if new_size > layout.size() && self.should_fail() {
            return std::ptr::null_mut();
        }
        // Hold the lock across the move so no other thread observes a gap.
        let mut live = self.live.lock().expect("recorder lock");
        if live.get(&(p as usize)) != Some(&layout.size()) {
            drop(live);
            self.violation(format!("resize of {p:?} matches no live block"));
            return std::ptr::null_mut();
        }
        // SAFETY: forwarded caller contract; the block is live with this layout.
        let q = unsafe { System.realloc(p, layout, new_size) };
        if !q.is_null() {
            live.remove(&(p as usize));
            if live.insert(q as usize, new_size).is_some() {
                drop(live);
                self.violation(format!("backing resize returned live address {q:?}"));
            }
        }
        q
    }
}

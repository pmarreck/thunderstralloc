//! Whole-program selection: a `GlobalAlloc` with one cache per thread.
//!
//! ```ignore
//! use std::alloc::System;
//! use thunderstralloc::{Policy, ThreadCached};
//!
//! #[global_allocator]
//! static GLOBAL: ThreadCached = ThreadCached::new(&System, Policy::QUARTER64);
//! ```
//!
//! Each thread's first request creates its cache in thread-local storage.
//! The cache is torn down when the thread exits. A block released on another
//! thread goes to that thread's cache, so nothing waits for its allocating
//! thread. Requests made while the cache is unavailable (reentry during
//! thread-local setup, or after the slot is destroyed at thread exit) use
//! the pool directly, which applies the same capacities.
//!
//! A `ThreadCached` must live for the whole program: use it as a `static`.
//! Dropping one that a thread has used aborts the process, because thread
//! caches may still refer to its pool.
//!
//! Raw pointers from `GlobalAlloc` and the static lifetime of the pool have
//! no safe equivalent here, so this module allows `unsafe` under the
//! crate-level deny.
#![allow(unsafe_code)]

use crate::cache::{Cache, Stats};
use crate::pool::{Policy, Pool};
use std::alloc::{GlobalAlloc, Layout};
use std::cell::{Cell, RefCell};
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};

/// A backing allocator reached through a static reference.
#[derive(Clone, Copy)]
pub struct StaticBacking(&'static (dyn GlobalAlloc + Sync));

// SAFETY: every method forwards to the referenced allocator unchanged.
unsafe impl GlobalAlloc for StaticBacking {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: forwarded caller contract.
        unsafe { self.0.alloc(layout) }
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: forwarded caller contract.
        unsafe { self.0.alloc_zeroed(layout) }
    }
    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        // SAFETY: forwarded caller contract.
        unsafe { self.0.dealloc(p, layout) }
    }
    unsafe fn realloc(&self, p: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: forwarded caller contract.
        unsafe { self.0.realloc(p, layout, new_size) }
    }
}

type ThreadCache = Cache<'static, StaticBacking>;

struct Slot {
    /// The pool this thread's cache belongs to, or null before first use.
    pool: Cell<*const Pool<StaticBacking>>,
    cache: RefCell<Option<ThreadCache>>,
}

impl Drop for Slot {
    fn drop(&mut self) {
        // Releases made while the cache is torn down go to the pool.
        BUSY.with(|b| b.set(true));
        drop(self.cache.get_mut().take());
        BUSY.with(|b| b.set(false));
    }
}

thread_local! {
    /// Set while this thread is inside the cache. It has no destructor, so
    /// it never needs registration and is available during thread exit.
    static BUSY: Cell<bool> = const { Cell::new(false) };
    static SLOT: Slot = const { Slot { pool: Cell::new(ptr::null()), cache: RefCell::new(None) } };
}

/// A process-wide allocator with one bounded cache per thread.
pub struct ThreadCached {
    pool: Pool<StaticBacking>,
    bound: AtomicBool,
}

impl ThreadCached {
    /// Create the allocator for a `static`. Panics at compile time for an
    /// invalid policy.
    pub const fn new(backing: &'static (dyn GlobalAlloc + Sync), policy: Policy) -> Self {
        match Pool::new(StaticBacking(backing), policy) {
            Ok(pool) => Self {
                pool,
                bound: AtomicBool::new(false),
            },
            Err(_) => panic!("invalid thunderstralloc policy"),
        }
    }

    pub fn pool(&self) -> &Pool<StaticBacking> {
        &self.pool
    }

    /// Counters for the calling thread's cache, if it has one.
    pub fn thread_stats(&self) -> Option<Stats> {
        self.with_cache(|c| c.stats())
    }

    /// Return the calling thread's idle blocks to the backing allocator.
    pub fn trim_thread(&self) {
        self.with_cache(|c| c.trim());
    }

    /// Run `f` on this thread's cache, creating it on first use. `None` when
    /// the cache is unavailable or bound to another `ThreadCached`.
    fn with_cache<R>(&self, f: impl FnOnce(&mut ThreadCache) -> R) -> Option<R> {
        if BUSY.with(|b| b.replace(true)) {
            return None;
        }
        let me: *const Pool<StaticBacking> = &self.pool;
        let result = SLOT
            .try_with(|slot| {
                // BUSY excludes reentry, so the borrow always succeeds.
                let mut cache = slot.cache.try_borrow_mut().ok()?;
                let bound = slot.pool.get();
                if bound.is_null() {
                    slot.pool.set(me);
                    self.bound.store(true, Relaxed);
                    // SAFETY: a used ThreadCached is never dropped (Drop
                    // aborts), so its pool outlives every thread cache.
                    let pool: &'static Pool<StaticBacking> = unsafe { &*me };
                    *cache = Some(Cache::new(pool));
                } else if bound != me {
                    return None;
                }
                Some(f(cache.as_mut()?))
            })
            .ok()
            .flatten();
        BUSY.with(|b| b.set(false));
        result
    }
}

impl Drop for ThreadCached {
    fn drop(&mut self) {
        if *self.bound.get_mut() {
            // Thread caches may still refer to this pool.
            std::process::abort();
        }
    }
}

// SAFETY: blocks follow the pool's capacity mapping whichever path serves
// them, so any thread's cache or the pool may release them.
unsafe impl GlobalAlloc for ThreadCached {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let result = match self.with_cache(|c| c.allocate(layout)) {
            Some(r) => r,
            None => self.pool.allocate(layout),
        };
        result.map_or(ptr::null_mut(), |p| p.as_ptr())
    }

    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        // SAFETY: GlobalAlloc callers pass a live, non-null block.
        let p = unsafe { NonNull::new_unchecked(p) };
        let cached = self.with_cache(|c| {
            // SAFETY: the block follows this pool's mapping with this layout.
            unsafe { c.deallocate(p, layout) }
        });
        if cached.is_none() {
            // SAFETY: as above.
            unsafe { self.pool.deallocate(p, layout) }
        }
    }

    unsafe fn realloc(&self, p: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: GlobalAlloc callers pass a live, non-null block.
        let p = unsafe { NonNull::new_unchecked(p) };
        let cached = self.with_cache(|c| {
            // SAFETY: the block follows this pool's mapping with this layout.
            unsafe { c.reallocate(p, layout, new_size) }
        });
        let result = match cached {
            Some(r) => r,
            // SAFETY: as above.
            None => unsafe { self.pool.reallocate(p, layout, new_size) },
        };
        result.map_or(ptr::null_mut(), |q| q.as_ptr())
    }
}

//! A worker cache holds idle blocks for one owner.
//!
//! The borrow checker confines a cache to one thread at a time. Blocks it
//! returns may be released through any cache of the same pool, or through the
//! pool itself, on any thread, before or after this cache is dropped.
//!
//! Idle blocks form intrusive LIFO lists: a free block's first word links to
//! the next. This keeps metadata at a fixed size per cache. Calling the
//! backing `GlobalAlloc` and linking through freed memory have no safe
//! equivalent, so this module allows `unsafe` under the crate-level deny.
#![allow(unsafe_code)]

use crate::classes::MAX_CLASSES;
use crate::pool::{self, AllocError, Pool};
use std::alloc::{GlobalAlloc, Layout};
use std::ptr::{self, NonNull};

/// Counters for one cache. Byte counts are block capacities.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stats {
    /// Cached requests served from idle blocks.
    pub hits: u64,
    /// Cached requests served by the backing allocator.
    pub misses: u64,
    /// Requests outside the cached range or alignment.
    pub passthrough: u64,
    /// Released blocks returned to the backing allocator by a limit.
    pub released: u64,
    pub idle_blocks: u64,
    pub idle_bytes: u64,
    pub peak_idle_bytes: u64,
}

/// An idle list does not match its count.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AuditError {
    pub class: u8,
}

struct Node {
    next: Option<NonNull<Node>>,
}

pub struct Cache<'p, B: GlobalAlloc> {
    pool: &'p Pool<B>,
    last: Option<(NonNull<u8>, u8)>,
    heads: [Option<NonNull<Node>>; MAX_CLASSES],
    counts: [u16; MAX_CLASSES],
    stats: Stats,
}

impl<'p, B: GlobalAlloc> Cache<'p, B> {
    pub fn new(pool: &'p Pool<B>) -> Self {
        Self {
            pool,
            last: None,
            heads: [None; MAX_CLASSES],
            counts: [0; MAX_CLASSES],
            stats: Stats::default(),
        }
    }

    pub fn pool(&self) -> &'p Pool<B> {
        self.pool
    }

    pub fn stats(&self) -> Stats {
        self.stats
    }

    /// Every idle block as (address, capacity in bytes). Each list is walked
    /// at most one node past its count, so a corrupted list is reported
    /// rather than followed.
    pub fn audit(&self) -> Result<Vec<(usize, usize)>, AuditError> {
        let mut idle = Vec::new();
        if let Some((p, class)) = self.last {
            idle.push((p.as_ptr() as usize, self.pool.class_bytes(class)));
        }
        for class in 0..MAX_CLASSES {
            let mut node = self.heads[class];
            for _ in 0..self.counts[class] {
                let Some(n) = node else {
                    return Err(AuditError { class: class as u8 });
                };
                idle.push((n.as_ptr() as usize, self.pool.class_bytes(class as u8)));
                // SAFETY: the first `counts[class]` nodes of a list are idle
                // blocks written by `put`.
                node = unsafe { n.as_ptr().read().next };
            }
            if node.is_some() {
                return Err(AuditError { class: class as u8 });
            }
        }
        Ok(idle)
    }

    /// Allocate `layout`. Zero-size requests return an aligned dangling pointer.
    pub fn allocate(&mut self, layout: Layout) -> Result<NonNull<u8>, AllocError> {
        if layout.size() == 0 {
            return Ok(pool::dangling(layout));
        }
        let Some(class) = self.pool.class_of(layout) else {
            self.stats.passthrough += 1;
            return self.pool.allocate(layout);
        };
        if let Some(p) = self.take(class) {
            self.stats.hits += 1;
            return Ok(p);
        }
        self.stats.misses += 1;
        self.pool.allocate(layout)
    }

    /// Release a block to this cache, or to the backing allocator when a
    /// limit is reached.
    ///
    /// # Safety
    /// `ptr` must come from this pool or one of its caches with `layout`
    /// (its current size after any reallocation) and must not be used again.
    pub unsafe fn deallocate(&mut self, ptr: NonNull<u8>, layout: Layout) {
        if layout.size() == 0 {
            return;
        }
        match self.pool.class_of(layout) {
            // SAFETY: the caller gives up a block of this class's capacity.
            Some(class) => unsafe { self.put(ptr, class) },
            // SAFETY: forwarded caller contract.
            None => unsafe { self.pool.deallocate(ptr, layout) },
        }
    }

    /// Resize a block, preserving its contents up to the smaller size. On
    /// failure the original block is unchanged and still owned by the caller.
    ///
    /// # Safety
    /// As for `deallocate`. On success the old pointer must not be used.
    pub unsafe fn reallocate(
        &mut self,
        ptr: NonNull<u8>,
        layout: Layout,
        new_size: usize,
    ) -> Result<NonNull<u8>, AllocError> {
        // SAFETY: forwarded caller contract.
        if let Some(result) = unsafe { self.pool.resize_in_place(ptr, layout, new_size) } {
            return result;
        }
        let new_layout =
            Layout::from_size_align(new_size, layout.align()).map_err(|_| AllocError)?;
        let fresh = self.allocate(new_layout)?;
        // SAFETY: both blocks are live and distinct, each at least this long.
        unsafe {
            if layout.size() != 0 && new_size != 0 {
                ptr::copy_nonoverlapping(ptr.as_ptr(), fresh.as_ptr(), layout.size().min(new_size));
            }
            self.deallocate(ptr, layout);
        }
        Ok(fresh)
    }

    /// Return every idle block to the backing allocator.
    pub fn trim(&mut self) {
        if let Some((p, class)) = self.last.take() {
            // SAFETY: the cache owns its idle blocks exclusively.
            unsafe { self.release(p, class) };
        }
        for class in 0..MAX_CLASSES {
            while let Some(node) = self.heads[class] {
                // SAFETY: listed nodes are idle blocks owned by this cache and
                // were linked by `put`, which wrote a valid Node.
                self.heads[class] = unsafe { node.as_ptr().read().next };
                // SAFETY: as above; the node is unlinked before release.
                unsafe { self.release(node.cast(), class as u8) };
            }
            self.counts[class] = 0;
        }
        self.stats.idle_blocks = 0;
        self.stats.idle_bytes = 0;
    }

    /// # Safety
    /// `p` is an idle block of `class` that the cache no longer lists.
    unsafe fn release(&self, p: NonNull<u8>, class: u8) {
        // SAFETY: cached blocks are allocated with the class layout.
        unsafe {
            self.pool
                .backing()
                .dealloc(p.as_ptr(), self.pool.class_layout(class))
        }
    }

    fn take(&mut self, class: u8) -> Option<NonNull<u8>> {
        if let Some((p, c)) = self.last
            && c == class
        {
            self.last = None;
            self.forget(class);
            return Some(p);
        }
        let node = self.heads[class as usize]?;
        // SAFETY: listed nodes are idle blocks written by `put`.
        self.heads[class as usize] = unsafe { node.as_ptr().read().next };
        self.counts[class as usize] -= 1;
        self.forget(class);
        Some(node.cast())
    }

    fn forget(&mut self, class: u8) {
        self.stats.idle_blocks -= 1;
        self.stats.idle_bytes -= self.pool.class_bytes(class) as u64;
    }

    fn remember(&mut self, class: u8) {
        self.stats.idle_blocks += 1;
        self.stats.idle_bytes += self.pool.class_bytes(class) as u64;
        self.stats.peak_idle_bytes = self.stats.peak_idle_bytes.max(self.stats.idle_bytes);
    }

    fn fits(&self, bytes: usize) -> bool {
        self.stats.idle_bytes.saturating_add(bytes as u64)
            <= self.pool.policy().max_idle_bytes as u64
    }

    /// # Safety
    /// `block` is a live block of `class` capacity that the caller gives up.
    unsafe fn put(&mut self, block: NonNull<u8>, class: u8) {
        let (mut p, mut c) = (block, class);
        if self.pool.policy().last {
            let bytes = self.pool.class_bytes(c) as u64;
            let displaced = self
                .last
                .map_or(0, |(_, lc)| self.pool.class_bytes(lc) as u64);
            if self.stats.idle_bytes - displaced + bytes <= self.pool.policy().max_idle_bytes as u64
            {
                let previous = self.last.replace((p, c));
                if let Some((_, pc)) = previous {
                    self.forget(pc);
                }
                self.remember(c);
                match previous {
                    Some(prev) => (p, c) = prev,
                    None => return,
                }
            }
        }
        if self.counts[c as usize] < self.pool.limit(c) && self.fits(self.pool.class_bytes(c)) {
            let node = p.cast::<Node>();
            // SAFETY: the block is at least 16 bytes, 16-byte aligned and now
            // exclusively owned by the cache.
            unsafe {
                node.as_ptr().write(Node {
                    next: self.heads[c as usize],
                })
            };
            self.heads[c as usize] = Some(node);
            self.counts[c as usize] += 1;
            self.remember(c);
            return;
        }
        self.stats.released += 1;
        // SAFETY: the block is no longer listed or live.
        unsafe { self.release(p, c) };
    }
}

impl<B: GlobalAlloc> Drop for Cache<'_, B> {
    fn drop(&mut self) {
        self.trim();
    }
}

#[cfg(test)]
mod tests {
    use super::Cache;
    use crate::classes::Spacing;
    use crate::counting::Counting;
    use crate::pool::{Policy, Pool};
    use std::alloc::{Layout, System};
    use std::ptr::NonNull;

    fn layout(size: usize) -> Layout {
        Layout::from_size_align(size, 16).unwrap()
    }

    #[test]
    fn a_released_block_is_reused_without_calling_the_backing_allocator() {
        let pool = Pool::new(Counting::new(System), Policy::QUARTER64).unwrap();
        let mut cache = Cache::new(&pool);
        let first = cache.allocate(layout(100)).unwrap();
        // SAFETY: first came from this cache with this layout.
        unsafe { cache.deallocate(first, layout(100)) };
        assert_eq!(pool.backing().frees(), 0);
        let second = cache.allocate(layout(100)).unwrap();
        assert_eq!(first, second);
        assert_eq!(pool.backing().allocs(), 1);
        // SAFETY: second came from this cache with this layout.
        unsafe { cache.deallocate(second, layout(100)) };
    }

    #[test]
    fn class_limits_and_the_idle_budget_release_excess_blocks() {
        let policy = Policy {
            spacing: Spacing::Pow2,
            blocks_per_class: 2,
            max_idle_bytes: 3 * 64 - 1,
            ..Policy::QUARTER64
        };
        let pool = Pool::new(Counting::new(System), policy).unwrap();
        let mut cache = Cache::new(&pool);
        let blocks: Vec<_> = (0..4)
            .map(|_| cache.allocate(layout(64)).unwrap())
            .collect();
        for b in blocks {
            // SAFETY: each block came from this cache with this layout.
            unsafe { cache.deallocate(b, layout(64)) };
        }
        assert_eq!(cache.stats().idle_blocks, 2);
        assert_eq!(cache.stats().released, 2);
        let small = cache.allocate(layout(32)).unwrap();
        let other = cache.allocate(layout(32)).unwrap();
        // SAFETY: both came from this cache with this layout.
        unsafe {
            cache.deallocate(small, layout(32));
            cache.deallocate(other, layout(32));
        }
        assert_eq!(cache.stats().idle_blocks, 3);
        assert_eq!(cache.stats().idle_bytes, 160);
        assert_eq!(cache.stats().released, 3);
        cache.trim();
        assert_eq!(pool.backing().live_blocks(), 0);
    }

    #[test]
    fn the_single_recent_block_is_reused_only_within_its_class() {
        let pool = Pool::new(Counting::new(System), Policy::LAST_BLOCK).unwrap();
        let mut cache = Cache::new(&pool);
        let x = cache.allocate(layout(200)).unwrap();
        // SAFETY: x came from this cache with this layout.
        unsafe { cache.deallocate(x, layout(200)) };
        let y = cache.allocate(layout(240)).unwrap();
        assert_eq!(x, y);
        // SAFETY: y came from this cache with this layout.
        unsafe { cache.deallocate(y, layout(240)) };
        let z = cache.allocate(layout(300)).unwrap();
        assert_ne!(y, z);
        // SAFETY: z came from this cache with this layout.
        unsafe { cache.deallocate(z, layout(300)) };
        assert_eq!(cache.stats().idle_blocks, 1);
        assert_eq!(cache.stats().idle_bytes, 512);
        assert_eq!(pool.backing().frees(), 1);
    }

    #[test]
    fn a_backing_failure_returns_an_error_and_preserves_the_original_block() {
        let pool = Pool::new(Counting::new(System), Policy::QUARTER64).unwrap();
        let mut cache = Cache::new(&pool);
        let p = cache.allocate(layout(100)).unwrap();
        // SAFETY: p is a live 100-byte block.
        unsafe { p.as_ptr().write_bytes(0xAB, 100) };
        pool.backing().fail_next(1);
        assert!(cache.allocate(layout(200)).is_err());
        pool.backing().fail_next(1);
        // SAFETY: p came from this cache with this layout.
        assert!(unsafe { cache.reallocate(p, layout(100), 5000) }.is_err());
        // SAFETY: a failed reallocation leaves p live and unchanged.
        let bytes = unsafe { std::slice::from_raw_parts(p.as_ptr(), 100) };
        assert!(bytes.iter().all(|&b| b == 0xAB));
        assert_eq!(cache.stats().idle_blocks, 0);
        // SAFETY: p is still owned by the caller with this layout.
        unsafe { cache.deallocate(p, layout(100)) };
        drop(cache);
        assert_eq!(pool.backing().live_blocks(), 0);
    }

    #[test]
    fn blocks_outlive_their_owner_and_are_released_without_a_new_worker() {
        let pool = Pool::new(Counting::new(System), Policy::QUARTER64).unwrap();
        let handed: Vec<NonNull<u8>> = std::thread::scope(|s| {
            s.spawn(|| {
                let mut cache = Cache::new(&pool);
                let out: Vec<_> = (0..8)
                    .map(|_| cache.allocate(layout(3000)).unwrap())
                    .collect();
                let spare = cache.allocate(layout(3000)).unwrap();
                // SAFETY: spare came from this cache with this layout.
                unsafe { cache.deallocate(spare, layout(3000)) };
                out.into_iter()
                    .map(|p| p.as_ptr() as usize)
                    .collect::<Vec<_>>()
            })
            .join()
            .unwrap()
            .into_iter()
            .map(|a| NonNull::new(a as *mut u8).unwrap())
            .collect()
        });
        // The producer's idle block left with it.
        assert_eq!(pool.backing().live_blocks(), 8);
        let mut consumer = Cache::new(&pool);
        for &p in &handed[..4] {
            // SAFETY: handed blocks came from a cache of this pool with this layout.
            unsafe { consumer.deallocate(p, layout(3000)) };
        }
        for &p in &handed[4..] {
            // SAFETY: as above.
            unsafe { pool.deallocate(p, layout(3000)) };
        }
        drop(consumer);
        assert_eq!(pool.backing().live_blocks(), 0);
        assert_eq!(pool.backing().live_bytes(), 0);
    }
}

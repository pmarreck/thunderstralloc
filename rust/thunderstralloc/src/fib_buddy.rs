//! A Fibonacci buddy allocator over one region from a backing allocator.
//!
//! Block sizes are Fibonacci numbers of 16-byte units: 1, 2, 3, 5, 8, ...
//! A free block of index k >= 2 splits into a left child of index k - 1
//! and a right child of index k - 2. Freed buddies merge back into their
//! parent. Each block records two bits, following Cranston and Thomas
//! (1975): LB says it is a left child, and IB holds one of its parent's
//! bits, so a merge restores the parent's bits without a tree. A left child
//! inherits its parent's LB, a right child its parent's IB.
//!
//! Per unit, four bits are kept outside the blocks: block start, free, LB
//! and IB. A free block holds its free-list links and size index in its
//! first 16 bytes. Requests that do not fit the region, or arrive when it is
//! full, pass to the backing allocator. A spin lock serializes region
//! operations, so the allocator may be shared between threads.
//!
//! Region memory is reached through raw pointers from the backing
//! allocator, so this module allows `unsafe` under the crate-level deny.
#![allow(unsafe_code)]

use crate::classes::{self, Spacing, UNIT};
use std::alloc::{GlobalAlloc, Layout};
use std::cell::UnsafeCell;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering::*};

const NONE: u32 = u32::MAX;
const START: u8 = 1;
const FREE: u8 = 2;
const LB: u8 = 4;
const IB: u8 = 8;

/// The first 16 bytes of a free block.
#[repr(C)]
#[derive(Clone, Copy)]
struct FreeHeader {
    next: u32,
    prev: u32,
    index: u8,
}

/// Counters for one region.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct BuddyStats {
    /// Units handed out from the region.
    pub allocated_units: u64,
    pub peak_allocated_units: u64,
    /// Requests served by the backing allocator instead of the region.
    pub overflow: u64,
    pub splits: u64,
    pub merges: u64,
}

/// The region could not be created.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RegionError;

/// The region's blocks do not tile it, or its free lists disagree.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuddyAuditError {
    Gap,
    BadIndex,
    FreeListMismatch,
}

/// Fibonacci capacity in units of index `k`.
pub fn units(k: u8) -> u32 {
    classes::capacity(Spacing::Fibonacci, k)
}

/// A block of index j can become a block of index k by splitting: every
/// index from 2 up splits into its two predecessors, but index 1 (2 units)
/// has no split.
fn can_produce(j: u8, k: u8) -> bool {
    j == k || (j >= 2 && j > k)
}

fn index_for(n: u32) -> u8 {
    classes::index(Spacing::Fibonacci, n)
}

/// Region state, guarded by the allocator's lock.
struct Region {
    base: NonNull<u8>,
    meta: Vec<u8>,
    top: u8,
    heads: [u32; classes::MAX_CLASSES],
    nonempty: u128,
    stats: BuddyStats,
}

impl Region {
    fn bits(&self, u: u32) -> u8 {
        (self.meta[(u / 2) as usize] >> ((u % 2) * 4)) & 0xF
    }

    fn set_bits(&mut self, u: u32, b: u8) {
        let shift = (u % 2) * 4;
        let byte = &mut self.meta[(u / 2) as usize];
        *byte = (*byte & !(0xF << shift)) | (b << shift);
    }

    fn header(&self, u: u32) -> *mut FreeHeader {
        // SAFETY: callers pass unit offsets inside the region.
        unsafe { self.base.as_ptr().add(u as usize * UNIT).cast() }
    }

    fn read(&self, u: u32) -> FreeHeader {
        // SAFETY: u starts a free block, whose first 16 bytes hold a header.
        unsafe { self.header(u).read() }
    }

    fn write(&self, u: u32, h: FreeHeader) {
        // SAFETY: u starts a block owned by the region (free or being freed).
        unsafe { self.header(u).write(h) }
    }

    fn push(&mut self, u: u32, k: u8) {
        let head = self.heads[k as usize];
        self.write(
            u,
            FreeHeader {
                next: head,
                prev: NONE,
                index: k,
            },
        );
        if head != NONE {
            let mut h = self.read(head);
            h.prev = u;
            self.write(head, h);
        }
        self.heads[k as usize] = u;
        self.nonempty |= 1 << k;
        let b = self.bits(u);
        self.set_bits(u, b | FREE);
    }

    fn unlink(&mut self, u: u32) {
        let h = self.read(u);
        let k = h.index as usize;
        if h.prev != NONE {
            let mut p = self.read(h.prev);
            p.next = h.next;
            self.write(h.prev, p);
        } else {
            self.heads[k] = h.next;
        }
        if h.next != NONE {
            let mut n = self.read(h.next);
            n.prev = h.prev;
            self.write(h.next, n);
        }
        if self.heads[k] == NONE {
            self.nonempty &= !(1 << k);
        }
        let b = self.bits(u);
        self.set_bits(u, b & !FREE);
    }

    fn alloc_units(&mut self, k: u8) -> Option<u32> {
        if k > self.top {
            return None;
        }
        let mut mask = self.nonempty;
        // A 2-unit block (index 1) cannot split, so it cannot serve index 0.
        if k == 0 {
            mask &= !2;
        }
        let avail = mask >> k;
        if avail == 0 {
            return None;
        }
        let mut level = k + avail.trailing_zeros() as u8;
        let mut block = self.heads[level as usize];
        self.unlink(block);
        // Split down, keeping the smallest child that can still produce
        // index k.
        while level > k && level >= 2 {
            let b = self.bits(block);
            let right = block + units(level - 1);
            let left_bits = START | LB | if b & LB != 0 { IB } else { 0 };
            let right_bits = START | if b & IB != 0 { IB } else { 0 };
            self.set_bits(block, left_bits);
            self.set_bits(right, right_bits);
            self.stats.splits += 1;
            if can_produce(level - 2, k) {
                self.push(block, level - 1);
                block = right;
                level -= 2;
            } else {
                self.push(right, level - 2);
                level -= 1;
            }
        }
        self.stats.allocated_units += units(k) as u64;
        self.stats.peak_allocated_units = self
            .stats
            .peak_allocated_units
            .max(self.stats.allocated_units);
        Some(block)
    }

    fn free_units(&mut self, offset: u32, index: u8) {
        debug_assert_eq!(self.bits(offset) & (START | FREE), START);
        self.stats.allocated_units -= units(index) as u64;
        let (mut u, mut k) = (offset, index);
        while k < self.top {
            let b = self.bits(u);
            // A left child's buddy follows it with index k - 1; a right
            // child's buddy precedes it with index k + 1.
            let is_left = b & LB != 0;
            if is_left && k == 0 {
                break;
            }
            let (buddy, buddy_index) = if is_left {
                (u + units(k), k - 1)
            } else {
                (u - units(k + 1), k + 1)
            };
            if self.bits(buddy) & (START | FREE) != START | FREE
                || self.read(buddy).index != buddy_index
            {
                break;
            }
            self.unlink(buddy);
            let (left, right) = if is_left { (u, buddy) } else { (buddy, u) };
            let (lbits, rbits) = (self.bits(left), self.bits(right));
            // The parent recovers LB from the left child's IB and IB from
            // the right child's IB.
            let parent =
                START | if lbits & IB != 0 { LB } else { 0 } | if rbits & IB != 0 { IB } else { 0 };
            self.set_bits(right, 0);
            self.set_bits(left, parent);
            self.stats.merges += 1;
            u = left;
            k = k.max(buddy_index) + 1;
        }
        self.push(u, k);
    }
}

/// A thread-safe Fibonacci buddy allocator over one region.
pub struct FibBuddy<B: GlobalAlloc> {
    backing: B,
    lock: AtomicBool,
    region: UnsafeCell<Region>,
    region_bytes: usize,
}

// SAFETY: the region is only touched while the spin lock is held, and the
// backing allocator is Sync.
unsafe impl<B: GlobalAlloc + Sync> Sync for FibBuddy<B> {}
// SAFETY: the allocator owns its region; moving it moves that ownership.
unsafe impl<B: GlobalAlloc + Send> Send for FibBuddy<B> {}

impl<B: GlobalAlloc> FibBuddy<B> {
    /// Create a region of index `top` (its size is `units(top)` units).
    pub fn new(backing: B, top: u8) -> Result<Self, RegionError> {
        let n = units(top);
        let region_bytes = n as usize * UNIT;
        let layout = Layout::from_size_align(region_bytes, UNIT).map_err(|_| RegionError)?;
        // SAFETY: the layout has nonzero size.
        let base = NonNull::new(unsafe { backing.alloc(layout) }).ok_or(RegionError)?;
        let mut region = Region {
            base,
            meta: vec![0; n.div_ceil(2) as usize],
            top,
            heads: [NONE; classes::MAX_CLASSES],
            nonempty: 0,
            stats: BuddyStats::default(),
        };
        region.set_bits(0, START);
        region.push(0, top);
        Ok(Self {
            backing,
            lock: AtomicBool::new(false),
            region: UnsafeCell::new(region),
            region_bytes,
        })
    }

    fn with<R>(&self, f: impl FnOnce(&mut Region) -> R) -> R {
        while self
            .lock
            .compare_exchange_weak(false, true, Acquire, Relaxed)
            .is_err()
        {
            std::thread::yield_now();
        }
        // SAFETY: the lock gives exclusive access to the region.
        let r = f(unsafe { &mut *self.region.get() });
        self.lock.store(false, Release);
        r
    }

    pub fn stats(&self) -> BuddyStats {
        self.with(|r| r.stats)
    }

    /// Bytes of metadata kept outside the region.
    pub fn metadata_bytes(&self) -> usize {
        self.with(|r| r.meta.len())
    }

    /// Largest free block, in units.
    pub fn largest_free(&self) -> u32 {
        self.with(|r| {
            if r.nonempty == 0 {
                0
            } else {
                units((127 - r.nonempty.leading_zeros()) as u8)
            }
        })
    }

    /// Allocate a block of index `k`, as a unit offset, or `None` when full.
    pub fn alloc_units(&self, k: u8) -> Option<u32> {
        self.with(|r| r.alloc_units(k))
    }

    /// Release the block of index `k` at unit offset `u`.
    ///
    /// # Safety
    /// `u` must be a live block of index `k` from `alloc_units`.
    pub unsafe fn free_units(&self, u: u32, k: u8) {
        self.with(|r| r.free_units(u, k))
    }

    /// Walk the region block by block. Blocks must tile it exactly, every
    /// free block must be listed once, and listed units plus allocated
    /// units must equal the region. `allocated_index` gives the index of
    /// the live block at an offset.
    pub fn audit(
        &self,
        allocated_index: impl Fn(u32) -> Option<u8>,
    ) -> Result<(), BuddyAuditError> {
        self.with(|r| {
            let total = units(r.top);
            let (mut u, mut free_units, mut used_units, mut free_blocks) = (0u32, 0u64, 0u64, 0u64);
            while u < total {
                let b = r.bits(u);
                if b & START == 0 {
                    return Err(BuddyAuditError::Gap);
                }
                let k = if b & FREE != 0 {
                    free_blocks += 1;
                    let k = r.read(u).index;
                    free_units += units(k) as u64;
                    k
                } else {
                    let k = allocated_index(u).ok_or(BuddyAuditError::BadIndex)?;
                    used_units += units(k) as u64;
                    k
                };
                if k > r.top {
                    return Err(BuddyAuditError::BadIndex);
                }
                if (u + 1..u + units(k)).any(|i| r.bits(i) & START != 0) {
                    return Err(BuddyAuditError::Gap);
                }
                u += units(k);
            }
            if u != total || used_units != r.stats.allocated_units {
                return Err(BuddyAuditError::Gap);
            }
            let mut listed = 0u64;
            for (k, &head) in r.heads.iter().enumerate() {
                let (mut node, mut guard) = (head, 0u64);
                while node != NONE {
                    guard += 1;
                    if guard > free_blocks {
                        return Err(BuddyAuditError::FreeListMismatch);
                    }
                    let h = r.read(node);
                    if h.index as usize != k || r.bits(node) & FREE == 0 {
                        return Err(BuddyAuditError::FreeListMismatch);
                    }
                    listed += units(k as u8) as u64;
                    node = h.next;
                }
            }
            if listed != free_units {
                return Err(BuddyAuditError::FreeListMismatch);
            }
            Ok(())
        })
    }

    fn base(&self) -> usize {
        // SAFETY: base never changes after construction.
        unsafe { (*self.region.get()).base.as_ptr() as usize }
    }

    fn contains(&self, p: *mut u8) -> bool {
        let a = p as usize;
        a >= self.base() && a < self.base() + self.region_bytes
    }
}

impl<B: GlobalAlloc> Drop for FibBuddy<B> {
    fn drop(&mut self) {
        let base = self.region.get_mut().base;
        let layout = Layout::from_size_align(self.region_bytes, UNIT).expect("region layout");
        // SAFETY: the region was allocated in `new` with this layout.
        unsafe { self.backing.dealloc(base.as_ptr(), layout) }
    }
}

// SAFETY: region blocks never overlap and are 16-byte aligned; requests the
// region cannot serve go to the backing allocator, and releases are routed
// by address.
unsafe impl<B: GlobalAlloc> GlobalAlloc for FibBuddy<B> {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if layout.align() <= UNIT && layout.size() <= self.region_bytes {
            let k = index_for(classes::units_for(layout.size().max(1)));
            let got = self.with(|r| {
                let u = r.alloc_units(k);
                if u.is_none() {
                    r.stats.overflow += 1;
                }
                u
            });
            if let Some(u) = got {
                // SAFETY: u is a block inside the region.
                return unsafe { (self.base() as *mut u8).add(u as usize * UNIT) };
            }
        } else {
            self.with(|r| r.stats.overflow += 1);
        }
        // SAFETY: forwarded caller contract.
        unsafe { self.backing.alloc(layout) }
    }

    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        if !self.contains(p) {
            // SAFETY: blocks outside the region came from the backing allocator.
            return unsafe { self.backing.dealloc(p, layout) };
        }
        let u = ((p as usize - self.base()) / UNIT) as u32;
        let k = index_for(classes::units_for(layout.size().max(1)));
        self.with(|r| r.free_units(u, k));
    }
}

#[cfg(test)]
mod tests;

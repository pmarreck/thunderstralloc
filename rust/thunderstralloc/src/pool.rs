//! A pool fixes the backing allocator and reuse policy shared by its caches.
//!
//! Every block a cache holds came from the pool's backing allocator with a
//! capacity derived from the request alone, so a block may be released
//! through any cache of the same pool or through the pool itself.
#![allow(unsafe_code)]

use crate::classes::{self, MAX_CLASSES, Spacing, UNIT};
use std::alloc::{GlobalAlloc, Layout, System};
use std::ptr::{self, NonNull};

/// The backing allocator could not satisfy a request. Nothing was changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AllocError;

/// The policy cannot be represented by the class tables.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PolicyError;

/// Reuse policy for every cache in a pool.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Policy {
    /// Class spacing for cached requests.
    pub spacing: Spacing,
    /// Idle blocks held per class. Zero disables the class bins.
    pub blocks_per_class: u16,
    /// Idle bytes held per class. Zero means no per-class byte cap.
    pub bytes_per_class: usize,
    /// Hold the most recently released block in front of the bins.
    pub last: bool,
    /// Largest request, in bytes, eligible for caching.
    pub max_size: usize,
    /// Idle capacity one cache may hold, in bytes.
    pub max_idle_bytes: usize,
}

impl Default for Policy {
    fn default() -> Self {
        Self::QUARTER64
    }
}

impl Policy {
    const BASE: Self = Self {
        spacing: Spacing::Quarter,
        blocks_per_class: 64,
        bytes_per_class: 0,
        last: false,
        max_size: 16 * 1024,
        max_idle_bytes: usize::MAX,
    };
    /// Pass every request to the backing allocator unchanged.
    pub const NATIVE: Self = Self {
        blocks_per_class: 0,
        ..Self::BASE
    };
    /// Hold one recently released block, reused within its class.
    pub const LAST_BLOCK: Self = Self {
        spacing: Spacing::Pow2,
        blocks_per_class: 0,
        last: true,
        ..Self::BASE
    };
    pub const POW1: Self = Self {
        spacing: Spacing::Pow2,
        blocks_per_class: 1,
        ..Self::BASE
    };
    pub const POW64: Self = Self {
        spacing: Spacing::Pow2,
        ..Self::BASE
    };
    pub const POWCAP: Self = Self {
        spacing: Spacing::Pow2,
        bytes_per_class: 32 * 1024,
        ..Self::BASE
    };
    pub const QUARTER64: Self = Self::BASE;
    pub const QUARTERCAP: Self = Self {
        bytes_per_class: 16 * 1024,
        ..Self::BASE
    };
    pub const FIB64: Self = Self {
        spacing: Spacing::Fibonacci,
        ..Self::BASE
    };
    pub const HYBRID: Self = Self {
        blocks_per_class: 16,
        last: true,
        ..Self::BASE
    };

    /// True when the policy can hold any idle block.
    pub const fn caches(&self) -> bool {
        self.last || self.blocks_per_class > 0
    }
}

/// Backing allocator plus policy. Thread-safe when the backing allocator is.
pub struct Pool<B: GlobalAlloc = System> {
    backing: B,
    policy: Policy,
    max_units: u32,
    limits: [u16; MAX_CLASSES],
    /// Backing layout of each class.
    layouts: [Layout; MAX_CLASSES],
    /// Class for each request of up to 1,024 units, or `PASSTHROUGH`.
    /// Index 0 (an empty request) always passes through.
    small: [u8; SMALL_UNITS + 1],
}

const SMALL_UNITS: usize = 1024;
const PASSTHROUGH: u8 = 0xFF;

impl<B: GlobalAlloc> Pool<B> {
    /// Usable in constants and statics.
    pub const fn new(backing: B, policy: Policy) -> Result<Self, PolicyError> {
        if policy.max_size > classes::MAX_UNITS as usize * UNIT {
            // A const fn cannot run a generic destructor; the caller's
            // backing value is simply not kept.
            std::mem::forget(backing);
            return Err(PolicyError);
        }
        let mut pool = Self {
            backing,
            policy,
            max_units: 0,
            limits: [0; MAX_CLASSES],
            layouts: [Layout::new::<u8>(); MAX_CLASSES],
            small: [PASSTHROUGH; SMALL_UNITS + 1],
        };
        if !policy.caches() || policy.max_size == 0 {
            return Ok(pool);
        }
        pool.max_units = classes::units_for(policy.max_size);
        let classes = classes::count(policy.spacing, pool.max_units);
        let mut i = 0;
        while i < classes {
            let bytes = classes::capacity(policy.spacing, i as u8) as usize * UNIT;
            let mut limit = policy.blocks_per_class as usize;
            if policy.bytes_per_class != 0 && policy.bytes_per_class / bytes < limit {
                limit = policy.bytes_per_class / bytes;
            }
            pool.limits[i] = limit as u16;
            pool.layouts[i] = match Layout::from_size_align(bytes, UNIT) {
                Ok(l) => l,
                Err(_) => panic!("class layout"),
            };
            i += 1;
        }
        let mut u = 1;
        while u <= SMALL_UNITS && u <= pool.max_units as usize {
            pool.small[u] = match pool.slow_class(u as u32) {
                Some(c) => c,
                None => PASSTHROUGH,
            };
            u += 1;
        }
        Ok(pool)
    }

    pub fn policy(&self) -> &Policy {
        &self.policy
    }

    pub fn backing(&self) -> &B {
        &self.backing
    }

    /// The class for a request, or `None` when the request passes through.
    #[inline]
    pub fn class_of(&self, layout: Layout) -> Option<u8> {
        if layout.align() > UNIT {
            return None;
        }
        let units = layout.size().div_ceil(UNIT);
        if units <= SMALL_UNITS {
            let i = self.small[units];
            return if i == PASSTHROUGH { None } else { Some(i) };
        }
        if units > self.max_units as usize {
            return None;
        }
        self.slow_class(units as u32)
    }

    const fn slow_class(&self, units: u32) -> Option<u8> {
        let i = classes::index(self.policy.spacing, units);
        if !self.policy.last && self.limits[i as usize] == 0 {
            return None;
        }
        Some(i)
    }

    /// Capacity in bytes of class `i`.
    #[inline]
    pub fn class_bytes(&self, i: u8) -> usize {
        self.layouts[i as usize].size()
    }

    #[inline]
    pub(crate) fn limit(&self, i: u8) -> u16 {
        self.limits[i as usize]
    }

    #[inline]
    pub(crate) fn class_layout(&self, i: u8) -> Layout {
        self.layouts[i as usize]
    }

    /// Allocate from the backing allocator with the capacity a cache would use.
    pub fn allocate(&self, layout: Layout) -> Result<NonNull<u8>, AllocError> {
        if layout.size() == 0 {
            return Ok(dangling(layout));
        }
        let backing_layout = match self.class_of(layout) {
            Some(i) => self.class_layout(i),
            None => layout,
        };
        // SAFETY: backing_layout has nonzero size.
        NonNull::new(unsafe { self.backing.alloc(backing_layout) }).ok_or(AllocError)
    }

    /// Release a block allocated by this pool or any of its caches.
    ///
    /// # Safety
    /// `ptr` must come from this pool or one of its caches with `layout`
    /// (its current size after any reallocation) and must not be used again.
    pub unsafe fn deallocate(&self, ptr: NonNull<u8>, layout: Layout) {
        if layout.size() == 0 {
            return;
        }
        let backing_layout = match self.class_of(layout) {
            Some(i) => self.class_layout(i),
            None => layout,
        };
        // SAFETY: the caller guarantees ptr was allocated with this mapping.
        unsafe { self.backing.dealloc(ptr.as_ptr(), backing_layout) }
    }

    /// In-place decision shared by the pool and its caches: `Some` when the
    /// block keeps its address without copying.
    ///
    /// # Safety
    /// As for `deallocate`. On `Some`, the block now has `new_size`.
    pub(crate) unsafe fn resize_in_place(
        &self,
        ptr: NonNull<u8>,
        layout: Layout,
        new_size: usize,
    ) -> Option<Result<NonNull<u8>, AllocError>> {
        let new_layout = Layout::from_size_align(new_size, layout.align()).ok()?;
        let old_class = self.class_of(layout);
        let new_class = self.class_of(new_layout);
        if layout.size() == 0 || new_size == 0 {
            return None;
        }
        if old_class.is_none() && new_class.is_none() {
            // SAFETY: both layouts are passthrough, so ptr was allocated by the
            // backing allocator with `layout`. new_size is nonzero.
            let p = unsafe { self.backing.realloc(ptr.as_ptr(), layout, new_size) };
            return Some(NonNull::new(p).ok_or(AllocError));
        }
        if old_class.is_some() && old_class == new_class {
            return Some(Ok(ptr));
        }
        None
    }

    /// Resize a block, preserving its contents up to the smaller size. On
    /// failure the original block is unchanged and still owned by the caller.
    ///
    /// # Safety
    /// As for `deallocate`. On success the old pointer must not be used.
    pub unsafe fn reallocate(
        &self,
        ptr: NonNull<u8>,
        layout: Layout,
        new_size: usize,
    ) -> Result<NonNull<u8>, AllocError> {
        // SAFETY: forwarded caller contract.
        if let Some(result) = unsafe { self.resize_in_place(ptr, layout, new_size) } {
            return result;
        }
        let new_layout =
            Layout::from_size_align(new_size, layout.align()).map_err(|_| AllocError)?;
        let fresh = self.allocate(new_layout)?;
        // SAFETY: both blocks are live and distinct, each at least this long.
        unsafe {
            ptr::copy_nonoverlapping(ptr.as_ptr(), fresh.as_ptr(), layout.size().min(new_size));
            self.deallocate(ptr, layout);
        }
        Ok(fresh)
    }
}

/// A non-null, aligned pointer for zero-size requests. Never dereferenced.
pub(crate) fn dangling(layout: Layout) -> NonNull<u8> {
    NonNull::new(ptr::without_provenance_mut(layout.align())).expect("alignment is nonzero")
}

#[cfg(test)]
mod tests {
    use super::{Policy, PolicyError, Pool};
    use crate::classes::{self, Spacing};
    use std::alloc::{Layout, System};

    fn layout(size: usize, align: usize) -> Layout {
        Layout::from_size_align(size, align).unwrap()
    }

    #[test]
    fn policies_without_storage_pass_requests_through() {
        let pool = Pool::new(System, Policy::NATIVE).unwrap();
        assert_eq!(pool.class_of(layout(100, 16)), None);
    }

    #[test]
    fn byte_caps_reduce_limits_and_can_exclude_large_classes() {
        let pool = Pool::new(System, Policy::QUARTERCAP).unwrap();
        assert_eq!(pool.limit(classes::index(Spacing::Quarter, 1)), 64);
        assert_eq!(pool.limit(classes::index(Spacing::Quarter, 1024)), 1);
        let big = Pool::new(
            System,
            Policy {
                max_size: 64 * 1024,
                ..Policy::QUARTERCAP
            },
        )
        .unwrap();
        assert_eq!(big.class_of(layout(20 * 1024, 16)), None);
    }

    #[test]
    fn over_aligned_and_oversized_requests_pass_through() {
        let pool = Pool::new(System, Policy::QUARTER64).unwrap();
        assert_eq!(pool.class_of(layout(64, 64)), None);
        assert_eq!(pool.class_of(layout(16 * 1024 + 1, 16)), None);
        assert!(pool.class_of(layout(16 * 1024, 8)).is_some());
    }

    #[test]
    fn the_class_table_agrees_with_direct_computation_for_every_cached_length() {
        let presets = [
            Policy::NATIVE,
            Policy::LAST_BLOCK,
            Policy::POW1,
            Policy::POW64,
            Policy::POWCAP,
            Policy::QUARTER64,
            Policy::QUARTERCAP,
            Policy::FIB64,
            Policy::HYBRID,
        ];
        for policy in presets {
            let pool = Pool::new(System, policy).unwrap();
            for len in 1..=16 * 1024 + 1 {
                let expect = if len > pool.max_units as usize * 16 {
                    None
                } else {
                    let i = classes::index(policy.spacing, classes::units_for(len));
                    (policy.last || pool.limit(i) > 0).then_some(i)
                };
                assert_eq!(pool.class_of(layout(len, 16)), expect, "{policy:?} {len}");
                if let Some(i) = expect {
                    assert_eq!(
                        pool.class_bytes(i),
                        classes::capacity(policy.spacing, i) as usize * 16
                    );
                }
            }
        }
    }

    #[test]
    fn a_policy_larger_than_the_class_range_is_rejected() {
        let policy = Policy {
            max_size: 17 * 1024 * 1024,
            ..Policy::QUARTER64
        };
        assert_eq!(Pool::new(System, policy).err(), Some(PolicyError));
    }
}

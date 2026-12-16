//! Concurrency and retention across cache lifetimes, through the public API.
#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::ptr::NonNull;
use std::sync::Barrier;
use std::sync::atomic::{AtomicI64, Ordering::Relaxed};
use thunderstralloc::{Cache, Policy, Pool};

/// Counts live blocks and bytes held from the system allocator.
#[derive(Default)]
struct Counting {
    blocks: AtomicI64,
    bytes: AtomicI64,
}

// SAFETY: forwards to System unchanged and only adds atomic counters.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: forwarded caller contract.
        let p = unsafe { System.alloc(layout) };
        if !p.is_null() {
            self.blocks.fetch_add(1, Relaxed);
            self.bytes.fetch_add(layout.size() as i64, Relaxed);
        }
        p
    }
    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        self.blocks.fetch_sub(1, Relaxed);
        self.bytes.fetch_sub(layout.size() as i64, Relaxed);
        // SAFETY: forwarded caller contract.
        unsafe { System.dealloc(p, layout) }
    }
    unsafe fn realloc(&self, p: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: forwarded caller contract.
        let q = unsafe { System.realloc(p, layout, new_size) };
        if !q.is_null() {
            self.bytes
                .fetch_add(new_size as i64 - layout.size() as i64, Relaxed);
        }
        q
    }
}

const BLOCKS: usize = 2048;
const RELEASERS: usize = 4;

fn size(i: usize) -> usize {
    // Cached classes, the largest class and pass-through sizes.
    (i * 7919) % 20000 + 1
}

fn layout(i: usize) -> Layout {
    Layout::from_size_align(size(i), 16).unwrap()
}

#[test]
fn remote_releases_race_the_owners_teardown_without_leaking() {
    let pool = Pool::new(Counting::default(), Policy::QUARTER64).unwrap();
    for _ in 0..8 {
        let go = Barrier::new(RELEASERS + 1);
        std::thread::scope(|s| {
            let (tx, rx) = std::sync::mpsc::channel();
            let pool = &pool;
            let go = &go;
            s.spawn(move || {
                let mut owner = Cache::new(pool);
                let addrs: Vec<usize> = (0..BLOCKS)
                    .map(|i| owner.allocate(layout(i)).unwrap().as_ptr() as usize)
                    .collect();
                tx.send(addrs).unwrap();
                go.wait();
                // Keep using the cache while releasers run, then drop it.
                for i in 0..512 {
                    let p = owner.allocate(layout(i * 3)).unwrap();
                    // SAFETY: p came from this cache with this layout.
                    unsafe { owner.deallocate(p, layout(i * 3)) };
                }
                drop(owner);
            });
            let addrs = rx.recv().unwrap();
            for k in 0..RELEASERS {
                let mine: Vec<(usize, usize)> = addrs
                    .iter()
                    .copied()
                    .enumerate()
                    .skip(k)
                    .step_by(RELEASERS)
                    .collect();
                s.spawn(move || {
                    go.wait();
                    let mut own = Cache::new(pool);
                    for (n, (i, a)) in mine.into_iter().enumerate() {
                        let p = NonNull::new(a as *mut u8).unwrap();
                        // SAFETY: each block came from a cache of this pool
                        // with this layout and is released exactly once.
                        unsafe {
                            if n % 2 == 0 {
                                pool.deallocate(p, layout(i))
                            } else {
                                own.deallocate(p, layout(i))
                            }
                        }
                    }
                });
            }
        });
        assert_eq!(pool.backing().blocks.load(Relaxed), 0);
        assert_eq!(pool.backing().bytes.load(Relaxed), 0);
    }
}

use std::ffi::{c_int, c_void};

unsafe extern "C" {
    fn mincore(addr: *mut c_void, len: usize, vec: *mut u8) -> c_int;
    fn getpagesize() -> c_int;
    fn mmap(
        addr: *mut c_void,
        len: usize,
        prot: c_int,
        flags: c_int,
        fd: c_int,
        offset: i64,
    ) -> *mut c_void;
    fn munmap(addr: *mut c_void, len: usize) -> c_int;
}

#[cfg(target_os = "linux")]
const MAP_ANONYMOUS: c_int = 0x20;
#[cfg(target_os = "macos")]
const MAP_ANONYMOUS: c_int = 0x1000;

/// Maps every block and unmaps it on release, so residency after release
/// reflects only what the cache still holds. System allocators may keep
/// freed pages themselves: macOS kept a freed 4 MiB block resident.
#[cfg(any(target_os = "linux", target_os = "macos"))]
struct Mapping;

// SAFETY: each block is its own anonymous mapping, page-aligned (enough for
// the layouts used here) and unmapped with the same length.
#[cfg(any(target_os = "linux", target_os = "macos"))]
unsafe impl GlobalAlloc for Mapping {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: an anonymous private mapping has no preconditions.
        let p = unsafe {
            mmap(
                std::ptr::null_mut(),
                layout.size(),
                3,
                0x02 | MAP_ANONYMOUS,
                -1,
                0,
            )
        };
        if p as isize == -1 {
            std::ptr::null_mut()
        } else {
            p.cast()
        }
    }
    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        // SAFETY: p is a mapping of exactly this length from alloc.
        assert_eq!(unsafe { munmap(p.cast(), layout.size()) }, 0);
    }
}

/// Resident pages spanned by a range; zero when it is no longer mapped.
fn resident_pages(addr: usize, len: usize) -> usize {
    // SAFETY: getpagesize has no preconditions.
    let page = unsafe { getpagesize() } as usize;
    let start = addr / page * page;
    let end = (addr + len).div_ceil(page) * page;
    let mut vec = vec![0u8; (end - start) / page];
    // SAFETY: start is page-aligned and vec holds one byte per page. An
    // unmapped range fails with ENOMEM without touching memory.
    let rc = unsafe { mincore(start as *mut _, end - start, vec.as_mut_ptr()) };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        assert_eq!(err.raw_os_error(), Some(12), "mincore: {err}");
        return 0;
    }
    vec.iter().map(|&v| (v & 1) as usize).sum()
}

#[test]
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn cached_large_blocks_are_resident_until_teardown_and_absent_after() {
    let pool = Pool::new(
        Mapping,
        Policy {
            max_size: 16 << 20,
            ..Policy::QUARTER64
        },
    )
    .unwrap();
    let mut cache = Cache::new(&pool);
    let mut ranges = Vec::new();
    for n in [4usize << 20, 8 << 20, 16 << 20] {
        let l = Layout::from_size_align(n, 16).unwrap();
        let p = cache.allocate(l).unwrap();
        // SAFETY: p is a live block of n bytes.
        unsafe { p.as_ptr().write_bytes(1, n) };
        ranges.push((p.as_ptr() as usize, n));
        // SAFETY: p came from this cache with this layout.
        unsafe { cache.deallocate(p, l) };
    }
    assert_eq!(cache.stats().idle_bytes, 28 << 20);
    // SAFETY: getpagesize has no preconditions.
    let page = unsafe { getpagesize() } as usize;
    // Positive control: the measurement sees idle cached pages.
    for &(a, n) in &ranges {
        assert!(resident_pages(a, n) >= n / page / 2);
    }
    drop(cache);
    for &(a, n) in &ranges {
        assert_eq!(resident_pages(a, n), 0, "{n} bytes at {a:#x}");
    }
}

#[test]
fn cache_metadata_is_fixed_and_small() {
    assert!(size_of::<Cache<'static, System>>() <= 2048);
}

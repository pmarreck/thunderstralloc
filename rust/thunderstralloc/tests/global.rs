//! ThreadCached as this test program's global allocator.
//!
//! This test has its own main (harness = false) so that only one thread
//! allocates while live counts are compared with a baseline.
#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicI64, Ordering::Relaxed};
use thunderstralloc::{Policy, ThreadCached};

/// Counts live blocks held from the system allocator.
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

static BACKING: Counting = Counting {
    blocks: AtomicI64::new(0),
    bytes: AtomicI64::new(0),
};

#[global_allocator]
static GLOBAL: &ThreadCached = &ThreadCached::new(&BACKING, Policy::QUARTER64);

/// Live backing blocks after the main thread's idle blocks are returned.
fn settled() -> (i64, i64) {
    GLOBAL.trim_thread();
    (BACKING.blocks.load(Relaxed), BACKING.bytes.load(Relaxed))
}

fn collections_reuse_blocks() {
    let before = GLOBAL.thread_stats().expect("main has a cache");
    for round in 0..200 {
        let mut v: Vec<u64> = Vec::new();
        for i in 0..100 {
            v.push(i * round);
        }
        let s: String = v
            .iter()
            .map(|n| char::from(b'a' + (n % 26) as u8))
            .collect();
        assert_eq!(s.len(), 100);
    }
    let after = GLOBAL.thread_stats().unwrap();
    assert!(
        after.hits - before.hits > 1000,
        "too few hits: {before:?} {after:?}"
    );
}

fn boxes_released_on_other_threads() {
    let base = settled();
    let boxes: Vec<Box<[u8; 200]>> = (0..1000).map(|i| Box::new([i as u8; 200])).collect();
    std::thread::spawn(move || {
        for (i, b) in boxes.into_iter().enumerate() {
            assert_eq!(b[199], i as u8);
            drop(b);
        }
    })
    .join()
    .unwrap();
    assert_eq!(
        settled(),
        base,
        "blocks released on a finished thread were kept"
    );
}

fn blocks_outlive_their_thread() {
    let base = settled();
    let handed: Vec<Vec<u8>> = std::thread::spawn(|| {
        let spare: Vec<Vec<u8>> = (0..64).map(|_| vec![7u8; 3000]).collect();
        drop(spare); // leaves idle blocks in this thread's cache
        (0..64).map(|i| vec![i as u8; 3000]).collect()
    })
    .join()
    .unwrap();
    // The thread's idle blocks left with it. Its 64 live blocks remain,
    // plus the vector that holds them.
    let (blocks, _) = settled();
    assert_eq!(blocks - base.0, 65);
    for (i, v) in handed.iter().enumerate() {
        assert!(v.iter().all(|&b| b == i as u8));
    }
    drop(handed);
    assert_eq!(settled(), base);
}

fn many_threads_churn_without_leaks() {
    let base = settled();
    for _ in 0..4 {
        let (tx, rx) = std::sync::mpsc::channel::<Vec<String>>();
        let producers: Vec<_> = (0..16)
            .map(|t| {
                let tx = tx.clone();
                std::thread::spawn(move || {
                    for n in 0..50 {
                        let batch: Vec<String> = (0..20)
                            .map(|i| format!("{t}-{n}-{i}-{}", "x".repeat(i * 13)))
                            .collect();
                        tx.send(batch).unwrap();
                    }
                })
            })
            .collect();
        drop(tx);
        let consumer = std::thread::spawn(move || rx.into_iter().map(|b| b.len()).sum::<usize>());
        for p in producers {
            p.join().unwrap();
        }
        assert_eq!(consumer.join().unwrap(), 16 * 50 * 20);
    }
    assert_eq!(settled(), base);
}

fn reallocation_preserves_contents() {
    let mut v: Vec<u32> = Vec::new();
    for i in 0..100_000u32 {
        v.push(i);
    }
    assert!(v.iter().enumerate().all(|(i, &x)| x == i as u32));
    v.truncate(10);
    v.shrink_to_fit();
    assert_eq!(v, (0..10).collect::<Vec<_>>());
}

fn main() {
    // Warm up thread spawning and output so later baselines are stable.
    std::thread::spawn(|| ()).join().unwrap();
    println!("running ThreadCached checks");
    collections_reuse_blocks();
    boxes_released_on_other_threads();
    blocks_outlive_their_thread();
    many_threads_churn_without_leaks();
    reallocation_preserves_contents();
    println!("ok: 5 ThreadCached checks passed");
}

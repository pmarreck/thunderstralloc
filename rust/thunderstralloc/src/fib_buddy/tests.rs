use super::{FibBuddy, units};
use std::alloc::{GlobalAlloc, Layout, System};

/// SplitMix64, shared with the Zig tests and the contract vectors.
pub(crate) struct SplitMix(pub u64);

impl SplitMix {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
}

/// Independent checks: live blocks are disjoint and inside the region, the
/// allocated total matches, and the region audit passes.
fn check_all(b: &FibBuddy<System>, top: u8, live: &[(u32, u8)]) {
    let mut total = 0u64;
    for (i, &(a, ak)) in live.iter().enumerate() {
        let a_end = a + units(ak);
        assert!(a_end <= units(top), "block outside the region");
        total += units(ak) as u64;
        for &(c, ck) in &live[i + 1..] {
            assert!(a_end <= c || c + units(ck) <= a, "live blocks overlap");
        }
    }
    assert_eq!(total, b.stats().allocated_units, "conservation");
    b.audit(|u| live.iter().find(|&&(o, _)| o == u).map(|&(_, k)| k))
        .expect("audit");
}

fn replay(seed: u64, top: u8, steps: u32) {
    let b = FibBuddy::new(System, top).unwrap();
    let mut live: Vec<(u32, u8)> = Vec::new();
    let mut rng = SplitMix(seed);
    for _ in 0..steps {
        let r = rng.next();
        if !live.is_empty() && r.is_multiple_of(3) {
            let i = ((r >> 8) % live.len() as u64) as usize;
            let (u, k) = live.swap_remove(i);
            // SAFETY: (u, k) is a live block from alloc_units.
            unsafe { b.free_units(u, k) };
        } else {
            let k = ((r >> 16) % (top as u64 - 1)) as u8;
            if let Some(u) = b.alloc_units(k) {
                live.push((u, k));
            }
        }
        check_all(&b, top, &live);
    }
    while let Some((u, k)) = live.pop() {
        // SAFETY: (u, k) is a live block from alloc_units.
        unsafe { b.free_units(u, k) };
    }
    check_all(&b, top, &live);
    assert_eq!(b.largest_free(), units(top), "not fully merged");
}

#[test]
fn a_split_keeps_the_smallest_child_that_fits() {
    // Index 4 is 8 units: it splits into 5 (left) and 3 (right); the 3
    // splits into 2 (left) and 1 (right), which is kept.
    let b = FibBuddy::new(System, 4).unwrap();
    assert_eq!(b.alloc_units(0), Some(7));
    assert_eq!(b.stats().splits, 2);
    assert_eq!(b.largest_free(), 5);
    assert_eq!(b.alloc_units(1), Some(5));
    // SAFETY: both are live blocks from alloc_units.
    unsafe {
        b.free_units(7, 0);
        b.free_units(5, 1);
    }
    assert_eq!(b.largest_free(), 8);
    assert_eq!(b.stats().merges, 2);
}

#[test]
fn index_0_is_never_carved_from_a_2_unit_block() {
    let b = FibBuddy::new(System, 3).unwrap();
    // The left 3 units are kept and split into 2 + 1; the 1 is used.
    assert_eq!(b.alloc_units(0), Some(2));
    // Two 2-unit blocks are free, at 0 and 3; the latest freed comes first.
    assert_eq!(b.alloc_units(1), Some(0));
    // Only the 2 units at offset 3 remain: they cannot hold index 0.
    assert_eq!(b.alloc_units(0), None);
    // SAFETY: both are live blocks from alloc_units.
    unsafe {
        b.free_units(2, 0);
        b.free_units(0, 1);
    }
    assert_eq!(b.largest_free(), 5);
}

#[test]
fn random_sequences_keep_the_region_tiled_disjoint_and_conserved_then_fully_merge() {
    for seed in [1, 2, 3, 42, 1234] {
        for top in [6, 10, 14] {
            replay(seed, top, 3000);
        }
    }
}

#[test]
fn requests_the_region_cannot_serve_go_to_the_backing_allocator() {
    let b = FibBuddy::new(System, 7).unwrap(); // 34 units
    let l = |n| Layout::from_size_align(n, 16).unwrap();
    // SAFETY: each block is released once with the layout it was allocated with.
    unsafe {
        let big = b.alloc(l(34 * 16 + 1));
        assert!(!b.contains(big));
        let whole = b.alloc(l(34 * 16));
        assert!(b.contains(whole));
        let spill = b.alloc(l(16));
        assert!(!b.contains(spill));
        assert_eq!(b.stats().overflow, 2);
        b.dealloc(spill, l(16));
        b.dealloc(whole, l(34 * 16));
        b.dealloc(big, l(34 * 16 + 1));
    }
    assert_eq!(b.largest_free(), 34);
}

#[test]
fn metadata_is_half_a_byte_per_unit() {
    let b = FibBuddy::new(System, 9).unwrap(); // 89 units
    assert_eq!(b.metadata_bytes(), 45);
}

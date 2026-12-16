//! Fibonacci buddy replay vectors, shared with the Zig runner.
//!
//! Each `vector SEED TOP STEPS HASH` line replays STEPS seeded operations
//! on a fresh region of index TOP through the public FibBuddy API: two
//! thirds allocate a random index below TOP, one third release a random
//! live block, then everything is released. HASH is FNV-1a over every
//! allocation's unit offset (or 0xFFFFFFFF when full) and the final split
//! and merge counts, each as 8 little-endian bytes. The region must merge
//! back to one block. A HASH of `?` prints the computed value.
#![allow(unsafe_code)]

use std::alloc::System;
use thunderstralloc::FibBuddy;

struct SplitMix(u64);

impl SplitMix {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
}

fn mix(h: &mut u64, w: u64) {
    for byte in w.to_le_bytes() {
        *h = (*h ^ byte as u64).wrapping_mul(0x100_0000_01b3);
    }
}

fn replay(seed: u64, top: u8, steps: u64) -> Result<u64, String> {
    let b = FibBuddy::new(System, top).map_err(|_| "cannot create region")?;
    let mut live: Vec<(u32, u8)> = Vec::new();
    let mut rng = SplitMix(seed);
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    for _ in 0..steps {
        let r = rng.next();
        if !live.is_empty() && r.is_multiple_of(3) {
            let (u, k) = live.swap_remove(((r >> 8) % live.len() as u64) as usize);
            // SAFETY: (u, k) is a live block from alloc_units.
            unsafe { b.free_units(u, k) };
        } else {
            let k = ((r >> 16) % (top as u64 - 1)) as u8;
            match b.alloc_units(k) {
                Some(u) => {
                    live.push((u, k));
                    mix(&mut hash, u as u64);
                }
                None => mix(&mut hash, 0xFFFF_FFFF),
            }
        }
    }
    while let Some((u, k)) = live.pop() {
        // SAFETY: (u, k) is a live block from alloc_units.
        unsafe { b.free_units(u, k) };
    }
    if b.largest_free() != thunderstralloc::buddy_units(top) {
        return Err("region did not merge back to one block".into());
    }
    let s = b.stats();
    mix(&mut hash, s.splits);
    mix(&mut hash, s.merges);
    Ok(hash)
}

fn number(s: &str) -> Result<u64, String> {
    let parsed = match s.strip_prefix("0x") {
        Some(hex) => u64::from_str_radix(hex, 16),
        None => s.parse(),
    };
    parsed.map_err(|_| format!("expected a number, found {s:?}"))
}

/// Check every vector in `text`.
pub fn run(text: &str) -> Result<(), String> {
    let mut n = 0;
    for (i, raw) in text.lines().enumerate() {
        let at = |e: String| format!("line {}: {e}", i + 1);
        let t: Vec<&str> = raw
            .split('#')
            .next()
            .unwrap_or("")
            .split_whitespace()
            .collect();
        match t.as_slice() {
            [] => continue,
            ["vector", seed, top, steps, want] => {
                let (seed, top, steps) = (
                    number(seed).map_err(at)?,
                    number(top).map_err(at)?,
                    number(steps).map_err(at)?,
                );
                if !(2..=90).contains(&top) {
                    return Err(at("top must be between 2 and 90".into()));
                }
                let got = replay(seed, top as u8, steps).map_err(at)?;
                if *want == "?" {
                    println!("vector {seed} {top} {steps} 0x{got:016x}");
                } else if got != number(want).map_err(at)? {
                    return Err(at(format!("hash 0x{got:016x}, expected {want}")));
                }
                n += 1;
            }
            _ => return Err(at("expected: vector SEED TOP STEPS HASH".into())),
        }
    }
    if n == 0 {
        return Err("no vectors".into());
    }
    Ok(())
}

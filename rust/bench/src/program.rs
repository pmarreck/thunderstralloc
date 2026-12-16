//! Replays an advisor program (TSR1, advisor/README.md) through one
//! subject with one allocator per recorded thread, timing the part to
//! choose on and the held-out part separately in thread CPU time.
#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout};
use std::ptr::NonNull;
use thunderstralloc::Cache;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Op {
    pub op: u8,
    pub thread: u8,
    pub align_log2: u8,
    pub slot: u32,
    pub size: u32,
}

pub struct Program {
    pub threads: u32,
    pub slots: u32,
    pub split: u32,
    pub ops: Vec<Op>,
}

const ALLOC: u8 = 1;
const FREE: u8 = 2;
const REALLOC: u8 = 3;

fn word(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}

pub fn parse(bytes: &[u8]) -> Result<Program, String> {
    if bytes.len() < 24 || &bytes[..4] != b"TSR1" {
        return Err("not a TSR1 program".into());
    }
    if word(bytes, 4) != 1 {
        return Err("unsupported TSR1 version".into());
    }
    let (threads, slots, count, split) = (
        word(bytes, 8),
        word(bytes, 12),
        word(bytes, 16),
        word(bytes, 20),
    );
    if !(1..=256).contains(&threads) || split > count || bytes.len() != 24 + count as usize * 12 {
        return Err("malformed TSR1 header".into());
    }
    let ops: Vec<Op> = bytes[24..]
        .as_chunks::<12>()
        .0
        .iter()
        .map(|b| Op {
            op: b[0],
            thread: b[1],
            align_log2: b[2],
            slot: word(b, 4),
            size: word(b, 8),
        })
        .collect();
    for (i, o) in ops.iter().enumerate() {
        if !(ALLOC..=REALLOC).contains(&o.op)
            || o.thread as u32 >= threads
            || o.slot >= slots
            || o.align_log2 > 20
        {
            return Err(format!("operation {i} is malformed"));
        }
    }
    Ok(Program {
        threads,
        slots,
        split,
        ops,
    })
}

/// One allocator per recorded thread.
pub trait Subject {
    fn alloc(&mut self, thread: usize, l: Layout) -> NonNull<u8>;
    /// # Safety
    /// `p` came from this subject with `l` and is not used again.
    unsafe fn free(&mut self, thread: usize, p: NonNull<u8>, l: Layout);
    /// # Safety
    /// As for `free`; on return the old pointer is not used again.
    unsafe fn realloc(
        &mut self,
        thread: usize,
        p: NonNull<u8>,
        l: Layout,
        new_size: usize,
    ) -> NonNull<u8>;
}

/// A global allocator shared by every recorded thread.
pub struct Global<'a>(pub &'a dyn GlobalAlloc);

impl Subject for Global<'_> {
    fn alloc(&mut self, _: usize, l: Layout) -> NonNull<u8> {
        // SAFETY: replayed layouts have nonzero size.
        NonNull::new(unsafe { self.0.alloc(l) }).expect("out of memory")
    }
    unsafe fn free(&mut self, _: usize, p: NonNull<u8>, l: Layout) {
        // SAFETY: forwarded caller contract.
        unsafe { self.0.dealloc(p.as_ptr(), l) }
    }
    unsafe fn realloc(
        &mut self,
        _: usize,
        p: NonNull<u8>,
        l: Layout,
        new_size: usize,
    ) -> NonNull<u8> {
        // SAFETY: forwarded caller contract; new_size is nonzero.
        NonNull::new(unsafe { self.0.realloc(p.as_ptr(), l, new_size) }).expect("out of memory")
    }
}

/// One cache per recorded thread over a shared pool.
pub struct Caches<'p, B: GlobalAlloc>(pub Vec<Cache<'p, B>>);

impl<B: GlobalAlloc> Subject for Caches<'_, B> {
    fn alloc(&mut self, thread: usize, l: Layout) -> NonNull<u8> {
        self.0[thread].allocate(l).expect("out of memory")
    }
    unsafe fn free(&mut self, thread: usize, p: NonNull<u8>, l: Layout) {
        // SAFETY: forwarded caller contract; any cache of the pool may release a block.
        unsafe { self.0[thread].deallocate(p, l) }
    }
    unsafe fn realloc(
        &mut self,
        thread: usize,
        p: NonNull<u8>,
        l: Layout,
        new_size: usize,
    ) -> NonNull<u8> {
        // SAFETY: forwarded caller contract.
        unsafe { self.0[thread].reallocate(p, l, new_size) }.expect("out of memory")
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Part {
    pub ops: u64,
    pub cpu_ns: u64,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Timing {
    pub choose: Part,
    pub validate: Part,
}

fn mark(slot: u32) -> u8 {
    (slot.wrapping_mul(31).wrapping_add(7)) as u8
}

/// Replay `p` once untimed, then `passes` times timed. A slot's block is
/// marked on allocation and checked on release.
pub fn replay(s: &mut dyn Subject, p: &Program, passes: usize, clock: fn() -> u64) -> Timing {
    let mut live: Vec<Option<(NonNull<u8>, Layout)>> = vec![None; p.slots as usize];
    let mut t = Timing::default();
    let check = |b: NonNull<u8>, slot: u32| {
        // SAFETY: b is a live block of at least one byte, marked at allocation.
        let first = unsafe { *b.as_ptr() };
        assert_eq!(first, mark(slot), "block contents changed while live");
    };
    for pass in 0..=passes {
        let timed = pass > 0;
        let mut begin = clock();
        for (i, o) in p.ops.iter().enumerate() {
            if i == p.split as usize {
                let now = clock();
                if timed {
                    t.choose.cpu_ns += now - begin;
                }
                begin = now;
            }
            let thread = o.thread as usize;
            let size = (o.size as usize).max(1);
            let slot = &mut live[o.slot as usize];
            match o.op {
                ALLOC => {
                    let l = Layout::from_size_align(size, 1 << o.align_log2).expect("layout");
                    let b = s.alloc(thread, l);
                    // SAFETY: b is a fresh block of at least one byte.
                    unsafe { *b.as_ptr() = mark(o.slot) };
                    *slot = Some((b, l));
                }
                FREE => {
                    let (b, l) = slot.take().expect("release of an empty slot");
                    check(b, o.slot);
                    // SAFETY: b came from s with l and is dropped here.
                    unsafe { s.free(thread, b, l) };
                }
                _ => {
                    let (b, l) = slot.take().expect("reallocation of an empty slot");
                    check(b, o.slot);
                    // SAFETY: b came from s with l; only the result is kept.
                    let q = unsafe { s.realloc(thread, b, l, size) };
                    *slot = Some((q, Layout::from_size_align(size, l.align()).expect("layout")));
                }
            }
        }
        let now = clock();
        if timed {
            if (p.split as usize) < p.ops.len() {
                t.validate.cpu_ns += now - begin;
            } else {
                t.choose.cpu_ns += now - begin;
            }
            t.choose.ops += p.split as u64;
            t.validate.ops += (p.ops.len() - p.split as usize) as u64;
        }
    }
    t
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::alloc::System;

    fn sample() -> Vec<u8> {
        // alloc slot 0 (48), alloc slot 1 (16), realloc slot 0 (200), free 1, free 0.
        let mut b = b"TSR1".to_vec();
        for v in [1u32, 2, 2, 5, 3] {
            b.extend(v.to_le_bytes());
        }
        for [op, thread, slot, size] in [
            [1u32, 0, 0, 48],
            [1, 1, 1, 16],
            [3, 0, 0, 200],
            [2, 1, 1, 16],
            [2, 0, 0, 200],
        ] {
            b.extend([op as u8, thread as u8, 4, 0]);
            b.extend(slot.to_le_bytes());
            b.extend(size.to_le_bytes());
        }
        b
    }

    #[test]
    fn a_program_parses_and_replays_through_a_global_allocator() {
        let p = parse(&sample()).unwrap();
        assert_eq!((p.threads, p.slots, p.split, p.ops.len()), (2, 2, 3, 5));
        let t = replay(&mut Global(&System), &p, 2, || 0);
        assert_eq!((t.choose.ops, t.validate.ops), (6, 4));
        let s = sample();
        assert!(parse(&s[..s.len() - 1]).is_err());
    }
}

//! Replays allocation traces through thunderstralloc policies and native
//! controls on several worker threads, measuring each worker's CPU time.
//!
//! Usage: thunderstralloc-bench cpu|memory WORKERS PASSES ROUND TRACE...
//!
//! `cpu` times PASSES passes after two warmup passes, with every worker
//! released together. `memory` replays once per worker through a counting
//! backing allocator, untimed, and reports peak held and idle capacity.
//! Each row is one worker's result as CSV on standard output.
#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::ptr::NonNull;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering::*};
use thunderstralloc::{BuddyStats, Cache, FibBuddy, Policy, Pool, Stats, ThreadCached};

#[derive(Clone, Copy)]
struct Event {
    slot: u16,
    units: u16,
}

#[derive(Clone, Copy)]
enum Kind {
    System,
    ThreadCached,
    Policy(Policy),
    /// Each worker over its own Fibonacci buddy region: alone, or under a
    /// cache policy, so the policy is held fixed while only the backing
    /// allocator changes.
    Buddy(Option<Policy>),
}

/// Region index 27: 514,229 units, about 7.8 MiB per worker.
const BUDDY_TOP: u8 = 27;

const SUBJECTS: [(&str, Kind); 14] = [
    ("system", Kind::System),
    ("threadcached", Kind::ThreadCached),
    ("native", Kind::Policy(Policy::NATIVE)),
    ("last_block", Kind::Policy(Policy::LAST_BLOCK)),
    ("pow1", Kind::Policy(Policy::POW1)),
    ("pow64", Kind::Policy(Policy::POW64)),
    ("powcap", Kind::Policy(Policy::POWCAP)),
    ("quarter64", Kind::Policy(Policy::QUARTER64)),
    ("quartercap", Kind::Policy(Policy::QUARTERCAP)),
    ("fib64", Kind::Policy(Policy::FIB64)),
    ("hybrid", Kind::Policy(Policy::HYBRID)),
    ("buddy", Kind::Buddy(None)),
    ("buddy_quarter64", Kind::Buddy(Some(Policy::QUARTER64))),
    ("buddy_fib64", Kind::Buddy(Some(Policy::FIB64))),
];

/// The whole-program front end, used explicitly rather than installed.
static THREAD_CACHED: ThreadCached = ThreadCached::new(&System, Policy::QUARTER64);

#[repr(C)]
struct Timespec {
    sec: i64,
    nsec: i64,
}

unsafe extern "C" {
    fn clock_gettime(clock: std::ffi::c_int, tp: *mut Timespec) -> std::ffi::c_int;
}

#[cfg(target_os = "linux")]
const CLOCK_THREAD_CPUTIME_ID: std::ffi::c_int = 3;
#[cfg(target_os = "macos")]
const CLOCK_THREAD_CPUTIME_ID: std::ffi::c_int = 16;

fn thread_cpu_ns() -> u64 {
    let mut t = Timespec { sec: 0, nsec: 0 };
    // SAFETY: t is a valid timespec for the duration of the call.
    let rc = unsafe { clock_gettime(CLOCK_THREAD_CPUTIME_ID, &mut t) };
    assert_eq!(rc, 0, "thread CPU clock failed");
    t.sec as u64 * 1_000_000_000 + t.nsec as u64
}

/// Counts capacity held from the system allocator in memory mode. In cpu
/// mode it only forwards, so timing excludes the shared counters.
#[derive(Default)]
struct Held {
    counting: bool,
    live: AtomicU64,
    peak: AtomicU64,
}

// SAFETY: forwards to System unchanged and only adds atomic counters.
unsafe impl GlobalAlloc for Held {
    unsafe fn alloc(&self, l: Layout) -> *mut u8 {
        // SAFETY: forwarded caller contract.
        let p = unsafe { System.alloc(l) };
        if self.counting && !p.is_null() {
            let now = self.live.fetch_add(l.size() as u64, Relaxed) + l.size() as u64;
            self.peak.fetch_max(now, Relaxed);
        }
        p
    }
    unsafe fn dealloc(&self, p: *mut u8, l: Layout) {
        if self.counting {
            self.live.fetch_sub(l.size() as u64, Relaxed);
        }
        // SAFETY: forwarded caller contract.
        unsafe { System.dealloc(p, l) }
    }
}

/// The allocation interface a replay drives.
trait Subject {
    fn alloc(&mut self, l: Layout) -> NonNull<u8>;
    /// # Safety
    /// `p` came from `alloc` with `l` and is not used again.
    unsafe fn free(&mut self, p: NonNull<u8>, l: Layout);
    fn stats(&self) -> Option<Stats> {
        None
    }
}

struct Direct<'a>(&'a dyn GlobalAlloc);

impl Subject for Direct<'_> {
    fn alloc(&mut self, l: Layout) -> NonNull<u8> {
        // SAFETY: trace layouts have nonzero size.
        NonNull::new(unsafe { self.0.alloc(l) }).expect("out of memory")
    }
    unsafe fn free(&mut self, p: NonNull<u8>, l: Layout) {
        // SAFETY: forwarded caller contract.
        unsafe { self.0.dealloc(p.as_ptr(), l) }
    }
}

impl<B: GlobalAlloc> Subject for Cache<'_, B> {
    fn alloc(&mut self, l: Layout) -> NonNull<u8> {
        self.allocate(l).expect("out of memory")
    }
    unsafe fn free(&mut self, p: NonNull<u8>, l: Layout) {
        // SAFETY: forwarded caller contract.
        unsafe { self.deallocate(p, l) }
    }
    fn stats(&self) -> Option<Stats> {
        Some(Cache::stats(self))
    }
}

struct Live {
    p: NonNull<u8>,
    layout: Layout,
    marker: u64,
}

fn ends(l: &Live) -> (u64, u64) {
    let n = l.layout.size();
    // SAFETY: the block is live and at least 16 bytes long.
    unsafe {
        (
            l.p.as_ptr().cast::<u64>().read_unaligned(),
            l.p.as_ptr().add(n - 8).cast::<u64>().read_unaligned(),
        )
    }
}

fn stamp(l: &Live) {
    let n = l.layout.size();
    // SAFETY: the block is live and at least 16 bytes long.
    unsafe {
        l.p.as_ptr().cast::<u64>().write_unaligned(l.marker);
        l.p.as_ptr()
            .add(n - 8)
            .cast::<u64>()
            .write_unaligned(l.marker);
    }
}

/// Replay `passes` timed passes after `warmup` untimed ones. Every live
/// block carries a marker in its first and last 8 bytes, checked on release.
fn replay(
    s: &mut dyn Subject,
    events: &[Event],
    warmup: usize,
    passes: usize,
    start: &AtomicU32,
    workers: u32,
) -> (u64, Option<Stats>) {
    let mut live: Vec<Option<Live>> = (0..2048).map(|_| None).collect();
    let (mut begin, mut before) = (0, None);
    let release = |s: &mut dyn Subject, old: Live| {
        assert_eq!(
            ends(&old),
            (old.marker, old.marker),
            "block contents changed while live"
        );
        // SAFETY: old came from s with this layout and is dropped here.
        unsafe { s.free(old.p, old.layout) };
    };
    for pass in 0..warmup + passes {
        if pass == warmup {
            start.fetch_add(1, AcqRel);
            while start.load(Acquire) < workers {
                std::thread::yield_now();
            }
            before = s.stats();
            begin = thread_cpu_ns();
        }
        for (i, e) in events.iter().enumerate() {
            if let Some(old) = live[e.slot as usize].take() {
                release(s, old);
            }
            let layout = Layout::from_size_align(e.units as usize * 16, 16).unwrap();
            let l = Live {
                p: s.alloc(layout),
                layout,
                marker: ((pass as u64) << 32) | (i as u64 + 1),
            };
            stamp(&l);
            live[e.slot as usize] = Some(l);
        }
        for slot in live.iter_mut() {
            if let Some(old) = slot.take() {
                release(s, old);
            }
        }
    }
    let cpu = thread_cpu_ns() - begin;
    let timed = match (before, s.stats()) {
        (Some(b), Some(a)) => Some(Stats {
            hits: a.hits - b.hits,
            misses: a.misses - b.misses,
            passthrough: a.passthrough - b.passthrough,
            released: a.released - b.released,
            ..a
        }),
        _ => None,
    };
    (cpu, timed)
}

fn load(path: &str) -> Vec<Event> {
    let raw = std::fs::read(path).unwrap_or_else(|e| panic!("{path}: {e}"));
    assert_eq!(raw.len(), 16384 * 4, "{path}: not a trace");
    let events: Vec<Event> = raw
        .as_chunks::<4>()
        .0
        .iter()
        .map(|b| Event {
            slot: u16::from_le_bytes([b[0], b[1]]),
            units: u16::from_le_bytes([b[2], b[3]]),
        })
        .collect();
    assert!(
        events
            .iter()
            .all(|e| e.slot < 2048 && (1..=1024).contains(&e.units)),
        "{path}: event out of range"
    );
    events
}

/// Peak bytes requested by live blocks, from the trace alone.
fn requested_peak(events: &[Event]) -> u64 {
    let mut sizes = [0u64; 2048];
    let (mut now, mut peak) = (0u64, 0u64);
    for e in events {
        now = now - sizes[e.slot as usize] + e.units as u64 * 16;
        sizes[e.slot as usize] = e.units as u64 * 16;
        peak = peak.max(now);
    }
    peak
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    if a.len() < 6 {
        eprintln!("usage: thunderstralloc-bench cpu|memory WORKERS PASSES ROUND TRACE...");
        std::process::exit(2);
    }
    let memory = match a[1].as_str() {
        "cpu" => false,
        "memory" => true,
        m => panic!("unknown mode {m}"),
    };
    let workers: u32 = a[2].parse().expect("WORKERS");
    let passes: usize = a[3].parse().expect("PASSES");
    let round: usize = a[4].parse().expect("ROUND");
    assert!((1..=64).contains(&workers) && passes >= 1);
    // BENCH_ONLY=NAME restricts the run to one subject, for profiling.
    let only = std::env::var("BENCH_ONLY").ok();
    for (t, path) in a[5..].iter().enumerate() {
        let events = load(path);
        let name = path.rsplit('/').next().unwrap().trim_end_matches(".bin");
        for j in 0..SUBJECTS.len() {
            // Rotate subject order across traces and rounds.
            let (subject, kind) = SUBJECTS[(j * 5 + round * 7 + t) % SUBJECTS.len()];
            if only.as_deref().is_some_and(|name| name != subject) {
                continue;
            }
            let policy = match kind {
                Kind::Policy(p) => p,
                Kind::Buddy(_) => Policy::NATIVE,
                _ if memory => continue, // direct controls hold nothing idle
                _ => Policy::NATIVE,
            };
            let pool = Pool::new(
                Held {
                    counting: memory,
                    ..Held::default()
                },
                policy,
            )
            .expect("policy");
            let held = pool.backing();
            let n = if memory { 1 } else { workers };
            let start = AtomicU32::new(0);
            let (warmup, timed) = if memory { (0, 1) } else { (2, passes) };
            let results: Vec<(u64, Option<Stats>, Option<BuddyStats>)> = std::thread::scope(|s| {
                let handles: Vec<_> = (0..n)
                    .map(|_| {
                        let (pool, events, start) = (&pool, &events, &start);
                        s.spawn(move || {
                            let (cpu, stats) = match kind {
                                Kind::System => {
                                    replay(&mut Direct(&System), events, warmup, timed, start, n)
                                }
                                Kind::ThreadCached => replay(
                                    &mut Direct(&THREAD_CACHED),
                                    events,
                                    warmup,
                                    timed,
                                    start,
                                    n,
                                ),
                                Kind::Policy(_) => {
                                    replay(&mut Cache::new(pool), events, warmup, timed, start, n)
                                }
                                Kind::Buddy(p) => {
                                    let region = FibBuddy::new(System, BUDDY_TOP).expect("region");
                                    let Some(p) = p else {
                                        let r = replay(
                                            &mut Direct(&region),
                                            events,
                                            warmup,
                                            timed,
                                            start,
                                            n,
                                        );
                                        return (r.0, r.1, Some(region.stats()));
                                    };
                                    let pool = Pool::new(region, p).expect("policy");
                                    let r = replay(
                                        &mut Cache::new(&pool),
                                        events,
                                        warmup,
                                        timed,
                                        start,
                                        n,
                                    );
                                    return (r.0, r.1, Some(pool.backing().stats()));
                                }
                            };
                            (cpu, stats, None)
                        })
                    })
                    .collect();
                handles.into_iter().map(|h| h.join().unwrap()).collect()
            });
            for (w, (cpu, stats, buddy)) in results.into_iter().enumerate() {
                let s = stats.unwrap_or_default();
                let (mut peak_held, mut residual) =
                    (held.peak.load(Relaxed), held.live.load(Relaxed));
                if let Some(b) = buddy {
                    // Held capacity is what the region handed out; the region
                    // itself is fixed. Nothing may overflow it here.
                    assert_eq!(b.overflow, 0, "buddy region overflowed");
                    (peak_held, residual) = (b.peak_allocated_units * 16, b.allocated_units * 16);
                }
                if memory {
                    println!(
                        "rust,{name},{subject},{},{},{},{peak_held},{residual},{}",
                        s.misses,
                        s.peak_idle_bytes,
                        s.idle_bytes,
                        requested_peak(&events)
                    );
                } else {
                    println!(
                        "rust,{name},{subject},{round},{workers},{w},{},{cpu},{},{}",
                        events.len() * passes,
                        s.hits,
                        s.misses
                    );
                }
            }
        }
    }
}

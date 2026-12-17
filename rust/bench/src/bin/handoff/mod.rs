//! Workers exchange batches of owned boxes. Two barriers keep allocation
//! and release separate. Each mailbox has just one writer and one reader,
//! in disjoint phases, so no mutex is acquired inside a timed batch.

use crate::clock::thread_cpu_ns;
use std::hint::black_box;
use std::sync::{Barrier, Mutex};
use thunderstralloc::ThreadCached;

const BATCH: usize = 64;
const WARM: usize = 2;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Local,
    Sparse,
    Ring,
    OneWay,
}

impl Mode {
    fn sent(self) -> usize {
        match self {
            Self::Local => 0,
            Self::Sparse => BATCH / 16,
            Self::Ring | Self::OneWay => BATCH,
        }
    }

    fn roles(self, id: usize, workers: usize) -> (bool, bool, usize) {
        match self {
            Self::Local => (true, true, id),
            Self::Sparse | Self::Ring => (true, true, (id + workers - 1) % workers),
            Self::OneWay => (id.is_multiple_of(2), !id.is_multiple_of(2), id & !1),
        }
    }
}

type Batch<const N: usize> = Mutex<Vec<Box<[u64; N]>>>;

struct Mail<const N: usize> {
    kept: Batch<N>,
    sent: Batch<N>,
}

#[derive(Default)]
struct Sample {
    inner: u64,
    total: u64,
    allocated: usize,
    freed: usize,
    remote: usize,
    hits: u64,
    misses: u64,
    idle: u64,
    trimmed: u64,
    damaged: bool,
}

type Allocator = Option<&'static ThreadCached>;

fn prepare(cache: Allocator, initialize: impl FnOnce()) {
    // The first wait can race to install a boxed pthread mutex on macOS.
    // Clear discarded setup allocations before warming the workload.
    initialize();
    if let Some(c) = cache {
        c.trim_thread();
    }
}

fn measure<const N: usize>(
    mode: Mode,
    workers: usize,
    passes: usize,
    cache: Allocator,
) -> Vec<Sample> {
    let gate = Barrier::new(workers);
    let mail: Vec<Mail<N>> = (0..workers)
        .map(|_| Mail {
            kept: Mutex::new(Vec::with_capacity(BATCH)),
            sent: Mutex::new(Vec::with_capacity(BATCH)),
        })
        .collect();
    // Only half the workers allocate in the one-way case. Double the
    // number of batches so all four cases do the same total useful work.
    let batches = if mode == Mode::OneWay {
        passes * 2
    } else {
        passes
    };
    let worker = |id: usize| {
        let (produce, consume, source) = mode.roles(id, workers);
        let local = BATCH - mode.sent();
        prepare(cache, || {
            drop(mail[id].kept.lock().unwrap());
            drop(mail[id].sent.lock().unwrap());
            gate.wait();
        });
        let mut result = Sample::default();
        let mut begin = 0;
        let mut before = None;
        for pass in 0..batches + WARM {
            let timed = pass >= WARM;
            let tag = |owner: usize| ((pass as u64) << 32) | ((owner as u64) << 16);
            if pass == WARM {
                before = cache.and_then(ThreadCached::thread_stats);
                begin = thread_cpu_ns();
            }
            if produce {
                let mut kept = mail[id].kept.lock().unwrap();
                let mut sent = mail[id].sent.lock().unwrap();
                let start = thread_cpu_ns();
                for i in 0..BATCH {
                    let block = black_box(Box::new([tag(id) | i as u64; N]));
                    if i < local {
                        kept.push(block);
                    } else {
                        sent.push(block);
                    }
                }
                let cpu = thread_cpu_ns() - start;
                if timed {
                    result.inner += cpu;
                    result.allocated += BATCH;
                }
            }
            gate.wait();
            if consume {
                let mut kept = mail[id].kept.lock().unwrap();
                let mut sent = mail[source].sent.lock().unwrap();
                let count = kept.len() + sent.len();
                let remote = if source != id { sent.len() } else { 0 };
                let start = thread_cpu_ns();
                for (i, block) in kept.drain(..).chain(sent.drain(..)).enumerate() {
                    let expected = tag(if i < local { id } else { source }) | i as u64;
                    // Report failures after the last barrier so a failed
                    // payload check cannot strand the other workers.
                    result.damaged |= block[0] != expected || block[N - 1] != expected;
                }
                let cpu = thread_cpu_ns() - start;
                if timed {
                    result.inner += cpu;
                    result.freed += count;
                    result.remote += remote;
                }
            }
            gate.wait();
        }
        result.total = thread_cpu_ns() - begin;
        if let Some(c) = cache {
            let a = c.thread_stats().unwrap();
            let b = before.unwrap();
            result.hits = a.hits - b.hits;
            result.misses = a.misses - b.misses;
            result.idle = a.idle_bytes;
            c.trim_thread();
            result.trimmed = c.thread_stats().unwrap().idle_bytes;
        }
        result
    };
    std::thread::scope(|scope| {
        let threads: Vec<_> = (0..workers)
            .map(|i| scope.spawn(move || worker(i)))
            .collect();
        threads.into_iter().map(|t| t.join().unwrap()).collect()
    })
}

fn verify(rows: &[Sample], mode: Mode, passes: usize, cached: bool) {
    let ops = passes * BATCH * rows.len();
    assert_eq!(rows.iter().map(|s| s.allocated).sum::<usize>(), ops);
    assert_eq!(rows.iter().map(|s| s.freed).sum::<usize>(), ops);
    assert_eq!(
        rows.iter().map(|s| s.remote).sum::<usize>(),
        ops / BATCH * mode.sent()
    );
    for s in rows {
        assert!(!s.damaged);
        assert_eq!(s.trimmed, 0);
        assert_eq!(
            s.hits + s.misses,
            if cached { s.allocated as u64 } else { 0 }
        );
        assert!(s.inner > 0 && s.total >= s.inner);
    }
}

pub fn run(cache: Allocator) {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let usage = "usage: handoff-{system,powcap} local|sparse|ring|oneway WORKERS 128|2048 PASSES";
    if args == ["--help"] {
        println!("{usage}");
        return;
    }
    if args == ["--about"] {
        println!("Rust thread handoff benchmark, CPU time in nanoseconds");
        return;
    }
    let invalid = || -> ! {
        eprintln!("{usage}");
        std::process::exit(2);
    };
    let [name, workers, size, passes] = args.as_slice() else {
        invalid()
    };
    let mode = match name.as_str() {
        "local" => Mode::Local,
        "sparse" => Mode::Sparse,
        "ring" => Mode::Ring,
        "oneway" => Mode::OneWay,
        _ => invalid(),
    };
    let workers = workers.parse::<usize>().unwrap_or(0);
    let passes = passes.parse::<usize>().unwrap_or(0);
    if !(1..=64).contains(&workers)
        || !(1..=1_000_000).contains(&passes)
        || (mode != Mode::Local && workers < 2)
        || (mode == Mode::OneWay && !workers.is_multiple_of(2))
    {
        invalid();
    }
    let rows = match size.as_str() {
        "128" => measure::<16>(mode, workers, passes, cache),
        "2048" => measure::<256>(mode, workers, passes, cache),
        _ => invalid(),
    };
    verify(&rows, mode, passes, cache.is_some());
    let allocator = if cache.is_some() { "powcap" } else { "system" };
    for (i, r) in rows.iter().enumerate() {
        println!(
            "{allocator},{name},{workers},{size},{i},{},{},{},{},{},{},{},{}",
            r.allocated, r.freed, r.remote, r.inner, r.total, r.hits, r.misses, r.idle
        );
    }
}

#[cfg(test)]
mod tests {
    use super::{Mode, measure, prepare, verify};
    use std::hint::black_box;

    #[test]
    fn synchronization_setup_cannot_seed_the_workload_cache() {
        std::thread::spawn(move || {
            let cache = crate::cache();
            let mut initialized = false;
            prepare(cache, || {
                // Deterministically stand in for a discarded pthread mutex.
                drop(black_box(Box::new([0u64; 8])));
                if let Some(c) = cache {
                    assert!(c.thread_stats().unwrap().idle_bytes >= 64);
                }
                initialized = true;
            });
            assert!(initialized);
            if let Some(c) = cache {
                assert_eq!(c.thread_stats().unwrap().idle_bytes, 0);
            }
        })
        .join()
        .unwrap();
    }

    #[test]
    fn ownership_and_retention_follow_the_freeing_worker() {
        let cache = crate::cache();
        for mode in [Mode::Local, Mode::Sparse, Mode::Ring, Mode::OneWay] {
            for size in [128, 2048] {
                let rows = match size {
                    128 => measure::<16>(mode, 4, 4, cache),
                    _ => measure::<256>(mode, 4, 4, cache),
                };
                verify(&rows, mode, 4, cache.is_some());
                let retained = if cache.is_some() {
                    (64 * size).min(32768)
                } else {
                    0
                };
                for (id, row) in rows.iter().enumerate() {
                    let (produce, consume, _) = mode.roles(id, rows.len());
                    assert_eq!(row.idle, if consume { retained } else { 0 });
                    assert_eq!(
                        row.hits,
                        if produce && consume {
                            4 * retained / size
                        } else {
                            0
                        }
                    );
                }
            }
        }
    }
}

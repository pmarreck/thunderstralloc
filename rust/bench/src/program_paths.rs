//! One Rust allocation path per process for a single-thread TSR1 program.
//! Explicit calls keep the harness's own allocations off the measured path.

use crate::{Held, THREAD_CACHED, program, thread_cpu_ns};
use std::alloc::{GlobalAlloc, System};
use thunderstralloc::{Cache, Policy, Pool, Stats, ThreadCached};

static CAPPED: ThreadCached = ThreadCached::new(&System, Policy::QUARTERCAP);

/// Both the advisor and the direct control must use System's real realloc.
pub fn direct_pool(policy: Policy) -> Pool<System> {
    Pool::new(System, policy).expect("policy")
}

/// Measure the allocator explicitly. The cache starts empty and belongs
/// to this subject alone, including during the untimed warm-up.
pub fn threadcached(
    allocator: &'static ThreadCached,
    p: &program::Program,
    passes: usize,
) -> Result<(program::Timing, Stats), &'static str> {
    if p.threads != 1 {
        return Err("a single recorded thread is required");
    }
    let timing = program::replay(&mut program::Global(&allocator), p, passes, thread_cpu_ns);
    let stats = allocator.thread_stats().ok_or("cache unavailable")?;
    if stats.hits + stats.misses + stats.passthrough == 0 {
        return Err("no requests reached the thread cache");
    }
    Ok((timing, stats))
}

fn direct<B: GlobalAlloc>(
    pool: &Pool<B>,
    p: &program::Program,
    passes: usize,
) -> (program::Timing, Stats) {
    let mut caches = program::Caches(vec![Cache::new(pool)]);
    let timing = program::replay(&mut caches, p, passes, thread_cpu_ns);
    (timing, caches.0[0].stats())
}

fn measure(
    p: &program::Program,
    path: &str,
    policy: &str,
    passes: usize,
) -> Result<(program::Timing, Stats), &'static str> {
    if p.threads != 1 {
        return Err("a single recorded thread is required");
    }
    if passes == 0 || p.split == 0 || p.split as usize >= p.ops.len() {
        return Err("need timed passes and both parts of a program");
    }
    let allocator = match policy {
        "quarter64" => THREAD_CACHED,
        "quartercap" => &CAPPED,
        _ => return Err("expected quarter64 or quartercap"),
    };
    let policy = *allocator.pool().policy();
    let global =
        |a: &dyn GlobalAlloc| program::replay(&mut program::Global(a), p, passes, thread_cpu_ns);
    Ok(match path {
        "system" => (global(&System), Stats::default()),
        // Retain the prior advisor path as an experimental control.
        "legacy" => direct(&Pool::new(Held::default(), policy).unwrap(), p, passes),
        "direct" => direct(&direct_pool(policy), p, passes),
        // Same type-erased backing as ThreadCached, without its TLS lookup.
        "shared" => direct(allocator.pool(), p, passes),
        "threadcached" => threadcached(allocator, p, passes)?,
        _ => return Err("expected system, legacy, direct, shared or threadcached"),
    })
}

pub fn run(args: &[String]) {
    let [path, policy, passes, file] = args else {
        eprintln!("usage: thunderstralloc-bench program-path PATH POLICY PASSES PROGRAM.tsr");
        std::process::exit(2);
    };
    let passes = passes.parse().expect("PASSES");
    let p = program::parse(&std::fs::read(file).expect("program")).expect("program");
    let (t, s) = measure(&p, path, policy, passes).unwrap_or_else(|reason| {
        eprintln!("program-path: {reason}");
        std::process::exit(2);
    });
    // Timings exclude the initial pass. Counters include it and are read
    // only after the last operation so they do not disturb either timer.
    println!(
        "{path},{policy},{},{},{},{},{},{},{},{},{}",
        t.choose.ops,
        t.choose.cpu_ns,
        t.validate.ops,
        t.validate.cpu_ns,
        s.hits,
        s.misses,
        s.passthrough,
        s.released,
        s.peak_idle_bytes,
    );
}

#[cfg(test)]
mod tests {
    use super::measure;
    use crate::program::{Op, Program};
    use thunderstralloc::Stats;

    fn sample() -> Program {
        // The cap holds only one 16 KiB block. The second part also
        // exercises a moving resize and a backing-to-backing resize.
        let ops = [
            (1, 0, 16384),
            (1, 1, 16384),
            (2, 0, 16384),
            (2, 1, 16384),
            (1, 0, 16384),
            (3, 0, 8192),
            (2, 0, 8192),
            (1, 0, 20000),
            (3, 0, 30000),
            (2, 0, 30000),
        ]
        .map(|(op, slot, size)| Op {
            op,
            thread: 0,
            align_log2: 4,
            slot,
            size,
        });
        Program {
            threads: 1,
            slots: 2,
            split: 4,
            ops: ops.into(),
        }
    }

    #[test]
    fn the_global_path_reuses_the_same_blocks_as_the_direct_cache() {
        for (policy, hits, misses, peak) in
            [("quarter64", 9, 3, 40960), ("quartercap", 7, 5, 24576)]
        {
            // A thread binds to one ThreadCached pool for its lifetime.
            std::thread::spawn(move || {
                let p = sample();
                let (_, native) = measure(&p, "system", policy, 2).unwrap();
                assert_eq!(native, Stats::default());
                let (_, expected) = measure(&p, "direct", policy, 2).unwrap();
                assert_eq!((expected.hits, expected.misses), (hits, misses));
                assert_eq!(expected.passthrough, 3);
                assert_eq!(expected.peak_idle_bytes, peak);
                for path in ["legacy", "shared", "threadcached"] {
                    let (t, s) = measure(&p, path, policy, 2).unwrap();
                    assert_eq!((t.choose.ops, t.validate.ops), (8, 12));
                    assert_eq!(s, expected, "{policy} {path}");
                }
            })
            .join()
            .unwrap();
        }
    }

    #[test]
    fn a_second_pool_cannot_reuse_the_first_threads_cache() {
        std::thread::spawn(|| {
            let p = sample();
            let (_, before) = measure(&p, "threadcached", "quarter64", 1).unwrap();
            // The second allocator must serve the full replay via its pool.
            let other = measure(&p, "threadcached", "quartercap", 1);
            assert_eq!(other.err(), Some("cache unavailable"));
            assert_eq!(super::THREAD_CACHED.thread_stats(), Some(before));
        })
        .join()
        .unwrap();
    }

    #[test]
    fn refuse_to_collapse_threads_or_emit_empty_samples() {
        let mut p = sample();
        assert!(measure(&p, "direct", "quarter64", 0).is_err());
        assert!(measure(&p, "typo", "quartercap", 1).is_err());
        assert!(measure(&p, "direct", "typo", 1).is_err());
        p.threads = 2;
        assert!(measure(&p, "threadcached", "quartercap", 1).is_err());
        p.threads = 1;
        p.split = 0;
        assert!(measure(&p, "threadcached", "quartercap", 1).is_err());
    }
}

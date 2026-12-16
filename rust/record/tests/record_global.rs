//! Recording installed as the program's global allocator, with ordinary
//! standard-library code running on several threads.
use std::alloc::System;
use thunderstralloc_record::{Config, Recorder, Recording};

#[global_allocator]
static GLOBAL: Recording<System> = Recording::new(System);

fn main() {
    let recorder: &'static Recorder = Box::leak(Box::new(
        Recorder::new(Config::default()).expect("recorder"),
    ));
    GLOBAL.start(recorder);
    recorder.phase(1);
    let mut v: Vec<u64> = Vec::new();
    for i in 0..10_000 {
        v.push(i); // grows by reallocation
    }
    let strings: Vec<String> = (0..1000).map(|i| format!("item {i}")).collect();
    let handles: Vec<_> = (0..4)
        .map(|t| {
            std::thread::spawn(move || {
                (0..500)
                    .map(|i| vec![t as u8; i])
                    .map(|v| v.len())
                    .sum::<usize>()
            })
        })
        .collect();
    let total: usize = handles.into_iter().map(|h| h.join().unwrap()).sum();
    drop(strings);
    drop(v);
    GLOBAL.stop();

    let s = recorder.summary();
    let mut failures = 0;
    let mut check = |ok: bool, what: &str| {
        if !ok {
            eprintln!("FAIL: {what}: {s:?}");
            failures += 1;
        }
    };
    check(total == 4 * (0..500).sum::<usize>(), "the work ran");
    check(
        s.allocs >= 1000 + 4 * 499,
        "every string and vector was recorded",
    );
    check(
        s.reallocs >= 10,
        "vector growth was recorded as reallocation",
    );
    check(s.threads >= 5, "the spawned threads were told apart");
    check(s.phases == 1, "the phase was recorded");
    check(s.flags == 0, "nothing overflowed");
    check(s.unknown_frees == 0, "every release matched an allocation");
    check(
        s.frees + s.live_blocks >= s.allocs,
        "every allocation is released or live",
    );
    let out = recorder.export();
    check(
        out.len() == 16 + size_of_val(&s) + 12 * s.events as usize,
        "the export holds every event",
    );
    if failures > 0 {
        std::process::exit(1);
    }
    println!(
        "record global: all checks passed ({} allocations, {} reallocations)",
        s.allocs, s.reallocs
    );
}

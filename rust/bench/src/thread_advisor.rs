//! The advisor invokes this command once per subject and round. A thread
//! can bind to just one ThreadCached pool, so policy changes need a new
//! process. The subject registry is shared with direct and fixture replay.

use crate::{Kind, SUBJECTS, program, program_paths, thread_cpu_ns};
use std::alloc::System;
use std::sync::OnceLock;
use thunderstralloc::{Stats, ThreadCached};
use thunderstralloc_record::{Config, Recorded, Recorder};

static ALLOCATOR: OnceLock<ThreadCached> = OnceLock::new();

fn subjects() -> impl Iterator<Item = (&'static str, Kind)> {
    SUBJECTS.into_iter().filter(|(_, kind)| match kind {
        Kind::System | Kind::Policy(_) | Kind::Recording => true,
        // The fixture's fixed quarter64 control is not an extra policy.
        Kind::ThreadCached | Kind::Buddy(_) => false,
    })
}

pub fn recorded(p: &program::Program, passes: usize) -> program::Timing {
    let events = (2 * (passes + 1) * p.ops.len() + 1) as u64;
    let recorder = Recorder::new(Config {
        max_events: events.min(1 << 31),
        max_live: p.slots as u64 + 64,
        ..Config::default()
    })
    .expect("recorder");
    let recorded = Recorded::new(System, &recorder);
    program::replay(&mut program::Global(&recorded), p, passes, thread_cpu_ns)
}

pub fn run(args: &[String]) -> Result<(), String> {
    if args == ["list"] {
        for (name, _) in subjects() {
            println!("{name}");
        }
        return Ok(());
    }
    let [subject, passes, file] = args else {
        return Err("expected list or SUBJECT PASSES PROGRAM.tsr".into());
    };
    let (_, kind) = subjects()
        .find(|(name, _)| name == subject)
        .ok_or("unknown subject")?;
    let passes = passes.parse::<usize>().map_err(|_| "invalid pass count")?;
    let p = program::parse(&std::fs::read(file).map_err(|e| e.to_string())?)?;
    if p.threads != 1 || passes == 0 || p.split == 0 || p.split as usize >= p.ops.len() {
        return Err("need a single recorded thread, positive passes and two nonempty parts".into());
    }
    let (t, stats) = match kind {
        Kind::System => (
            program::replay(&mut program::Global(&System), &p, passes, thread_cpu_ns),
            Stats::default(),
        ),
        Kind::Recording => (recorded(&p, passes), Stats::default()),
        Kind::Policy(policy) => {
            ALLOCATOR
                .set(ThreadCached::new(&System, policy))
                .map_err(|_| "run each policy in a fresh process")?;
            program_paths::threadcached(ALLOCATOR.get().unwrap(), &p, passes)?
        }
        Kind::ThreadCached | Kind::Buddy(_) => unreachable!("filtered by subjects"),
    };
    // Only CPU and operation totals omit the warm-up. Use the peak from
    // the real thread cache so the idle budget covers all passes.
    println!(
        "threadcached-v1,{subject},{},{},{},{},{},{},{},{}",
        t.choose.ops,
        t.choose.cpu_ns,
        t.validate.ops,
        t.validate.cpu_ns,
        stats.hits,
        stats.misses,
        stats.passthrough,
        stats.peak_idle_bytes,
    );
    Ok(())
}

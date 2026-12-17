//! Cached build of the same cross-thread allocation workload.
#![deny(unsafe_code)]

use std::alloc::System;
use thunderstralloc::{Policy, ThreadCached};

#[path = "../clock.rs"]
mod clock;
mod handoff;

#[global_allocator]
static GLOBAL: &ThreadCached = &ThreadCached::new(&System, Policy::POWCAP);

fn cache() -> Option<&'static thunderstralloc::ThreadCached> {
    Some(GLOBAL)
}

fn main() {
    handoff::run(cache());
}

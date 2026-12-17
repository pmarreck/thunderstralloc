//! Native build of the same cross-thread allocation workload.
#![deny(unsafe_code)]

use std::alloc::System;

#[path = "../clock.rs"]
mod clock;
mod handoff;

#[global_allocator]
static GLOBAL: System = System;

fn cache() -> Option<&'static thunderstralloc::ThreadCached> {
    None
}

fn main() {
    handoff::run(cache());
}

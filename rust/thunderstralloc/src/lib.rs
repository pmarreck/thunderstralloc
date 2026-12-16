//! Thunderstralloc: bounded worker-local reuse over an ordinary allocator.
//!
//! Create one [`Pool`] per backing allocator and policy, then one [`Cache`]
//! per worker, or install [`ThreadCached`] as the global allocator. See
//! docs/CONTRACT.md for ownership, alignment, failure and
//! thread-lifetime rules.
#![deny(unsafe_code)]

mod cache;
pub mod classes;
mod fib_buddy;
mod global;
mod pool;

#[cfg(test)]
mod counting;

pub use cache::{AuditError, Cache, Stats};
pub use classes::Spacing;
pub use fib_buddy::{BuddyAuditError, BuddyStats, FibBuddy, RegionError, units as buddy_units};
pub use global::{StaticBacking, ThreadCached};
pub use pool::{AllocError, Policy, PolicyError, Pool};

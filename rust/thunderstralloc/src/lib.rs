//! Thunderstralloc: bounded worker-local reuse over an ordinary allocator.
//!
//! Create one [`Pool`] per backing allocator and policy, then one [`Cache`]
//! per worker. See docs/CONTRACT.md for ownership, alignment, failure and
//! thread-lifetime rules.
#![deny(unsafe_code)]

mod cache;
pub mod classes;
mod pool;

#[cfg(test)]
mod counting;

pub use cache::{AuditError, Cache, Stats};
pub use classes::Spacing;
pub use pool::{AllocError, Policy, PolicyError, Pool};

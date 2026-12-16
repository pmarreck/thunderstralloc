//! Thunderstralloc: bounded worker-local reuse over an ordinary allocator.
//!
//! Create one `Pool` per backing allocator and policy, then one `Cache` per
//! worker thread. See docs/CONTRACT.md for ownership, alignment, failure and
//! thread-lifetime rules.

pub const classes = @import("classes.zig");
const pool = @import("pool.zig");
const cache = @import("cache.zig");

pub const Spacing = pool.Spacing;
pub const Policy = pool.Policy;
pub const PolicyError = pool.PolicyError;
pub const Pool = pool.Pool;
pub const Cache = cache.Cache;
pub const Stats = cache.Stats;
pub const Idle = cache.Idle;
pub const AuditError = cache.AuditError;

test {
    _ = classes;
    _ = pool;
    _ = cache;
    _ = @import("lifetime_test.zig");
}

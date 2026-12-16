//! A pool fixes the backing allocator and reuse policy shared by its caches.
//!
//! Every block a cache holds came from the pool's backing allocator with a
//! capacity derived from the request alone, so a block may be released
//! through any cache of the same pool or through the pool itself.

const std = @import("std");
const classes = @import("classes.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Spacing = classes.Spacing;

pub const Policy = struct {
    /// Class spacing for cached requests.
    spacing: Spacing = .quarter,
    /// Idle blocks held per class. Zero disables the class bins.
    blocks_per_class: u16 = 64,
    /// Idle bytes held per class. Zero means no per-class byte cap.
    bytes_per_class: usize = 0,
    /// Hold the most recently released block in front of the bins.
    last: bool = false,
    /// Largest request, in bytes, eligible for caching.
    max_size: usize = 16 * 1024,
    /// Idle capacity one cache may hold, in bytes.
    max_idle_bytes: usize = std.math.maxInt(usize),

    /// Pass every request to the backing allocator unchanged.
    pub const native: Policy = .{ .blocks_per_class = 0 };
    /// Hold one recently released block, reused within its class.
    pub const last_block: Policy = .{ .spacing = .pow2, .blocks_per_class = 0, .last = true };
    pub const pow1: Policy = .{ .spacing = .pow2, .blocks_per_class = 1 };
    pub const pow64: Policy = .{ .spacing = .pow2, .blocks_per_class = 64 };
    pub const powcap: Policy = .{ .spacing = .pow2, .blocks_per_class = 64, .bytes_per_class = 32 * 1024 };
    pub const quarter64: Policy = .{ .spacing = .quarter, .blocks_per_class = 64 };
    pub const quartercap: Policy = .{ .spacing = .quarter, .blocks_per_class = 64, .bytes_per_class = 16 * 1024 };
    pub const fib64: Policy = .{ .spacing = .fibonacci, .blocks_per_class = 64 };
    pub const hybrid: Policy = .{ .spacing = .quarter, .blocks_per_class = 16, .last = true };

    /// True when the policy can hold any idle block.
    pub fn caches(self: Policy) bool {
        return self.last or self.blocks_per_class > 0;
    }
};

pub const PolicyError = error{InvalidPolicy};

pub const Pool = struct {
    backing: Allocator,
    policy: Policy,
    /// Largest cached request in units, or zero when nothing is cached.
    max_units: u32,
    /// Idle block limit per class after the byte caps.
    limits: [classes.max_classes]u16,
    /// Capacity in bytes of each class.
    bytes: [classes.max_classes]u32,
    /// Class for each request of up to 1,024 units, or `passthrough`.
    /// Index 0 (an empty request) always passes through.
    small: [small_units + 1]u8,

    const small_units = 1024;
    const passthrough: u8 = 0xFF;

    pub fn init(backing: Allocator, policy: Policy) PolicyError!Pool {
        if (policy.max_size > @as(usize, classes.max_units) * classes.unit) return error.InvalidPolicy;
        var pool: Pool = .{
            .backing = backing,
            .policy = policy,
            .max_units = 0,
            .limits = @splat(0),
            .bytes = @splat(0),
            .small = @splat(passthrough),
        };
        if (!policy.caches() or policy.max_size == 0) return pool;
        pool.max_units = classes.unitsFor(policy.max_size);
        for (0..classes.count(policy.spacing, pool.max_units)) |i| {
            const bytes = @as(usize, classes.capacity(policy.spacing, @intCast(i))) * classes.unit;
            var limit: usize = policy.blocks_per_class;
            if (policy.bytes_per_class != 0) limit = @min(limit, policy.bytes_per_class / bytes);
            pool.limits[i] = @intCast(limit);
            pool.bytes[i] = @intCast(bytes);
        }
        for (1..@min(small_units, pool.max_units) + 1) |u| {
            pool.small[u] = pool.slowClass(@intCast(u)) orelse passthrough;
        }
        return pool;
    }

    fn slowClass(self: *const Pool, units: u32) ?u8 {
        const i = classes.index(self.policy.spacing, units);
        if (!self.policy.last and self.limits[i] == 0) return null;
        return i;
    }

    /// The class for a request, or null when the request passes through.
    pub inline fn classOf(self: *const Pool, len: usize, alignment: Alignment) ?u8 {
        if (alignment.compare(.gt, classes.unit_alignment)) return null;
        const units = (len + classes.unit - 1) / classes.unit;
        if (units <= small_units) {
            const i = self.small[units];
            return if (i == passthrough) null else i;
        }
        if (units > self.max_units) return null;
        return self.slowClass(@intCast(units));
    }

    /// Capacity in bytes of class `i`.
    pub inline fn classBytes(self: *const Pool, i: u8) usize {
        return self.bytes[i];
    }

    /// A thread-safe allocator that never holds idle blocks. It applies the
    /// same capacities as the pool's caches, so it may release their blocks.
    pub fn allocator(self: *const Pool) Allocator {
        return .{ .ptr = @constCast(self), .vtable = &vtable };
    }

    pub fn backingAlloc(self: *const Pool, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        if (self.classOf(len, alignment)) |i| {
            return self.backing.rawAlloc(self.classBytes(i), classes.unit_alignment, ret_addr);
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    pub fn backingFree(self: *const Pool, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        if (self.classOf(memory.len, alignment)) |i| {
            self.backing.rawFree(memory.ptr[0..self.classBytes(i)], classes.unit_alignment, ret_addr);
        } else {
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    }

    /// Resize decision shared by the pool and its caches. Cached blocks
    /// resize in place only within their class.
    pub fn resizeInPlace(self: *const Pool, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const old_class = self.classOf(memory.len, alignment);
        const new_class = self.classOf(new_len, alignment);
        if (old_class == null and new_class == null) {
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }
        return old_class != null and old_class == new_class;
    }

    pub fn remapBlock(self: *const Pool, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const old_class = self.classOf(memory.len, alignment);
        const new_class = self.classOf(new_len, alignment);
        if (old_class == null and new_class == null) {
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
        if (old_class != null and old_class == new_class) return memory.ptr;
        return null;
    }

    const vtable: Allocator.VTable = .{
        .alloc = vAlloc,
        .resize = vResize,
        .remap = vRemap,
        .free = vFree,
    };

    fn vAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *const Pool = @ptrCast(@alignCast(ctx));
        return self.backingAlloc(len, alignment, ret_addr);
    }

    fn vResize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *const Pool = @ptrCast(@alignCast(ctx));
        return self.resizeInPlace(memory, alignment, new_len, ret_addr);
    }

    fn vRemap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *const Pool = @ptrCast(@alignCast(ctx));
        return self.remapBlock(memory, alignment, new_len, ret_addr);
    }

    fn vFree(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *const Pool = @ptrCast(@alignCast(ctx));
        self.backingFree(memory, alignment, ret_addr);
    }
};

test "policies without storage pass requests through unchanged" {
    const pool = try Pool.init(std.testing.allocator, .native);
    try std.testing.expectEqual(@as(?u8, null), pool.classOf(100, .@"16"));
}

test "byte caps reduce per-class limits and can exclude large classes" {
    const pool = try Pool.init(std.testing.allocator, .quartercap);
    // 16 KiB per class: 64 blocks of 16 bytes, one 16 KiB block.
    try std.testing.expectEqual(@as(u16, 64), pool.limits[classes.index(.quarter, 1)]);
    try std.testing.expectEqual(@as(u16, 1), pool.limits[classes.index(.quarter, 1024)]);
    const big = try Pool.init(std.testing.allocator, .{ .spacing = .quarter, .bytes_per_class = 16 * 1024, .max_size = 64 * 1024 });
    try std.testing.expectEqual(@as(?u8, null), big.classOf(20 * 1024, .@"16"));
}

test "over-aligned and oversized requests pass through" {
    const pool = try Pool.init(std.testing.allocator, .quarter64);
    try std.testing.expectEqual(@as(?u8, null), pool.classOf(64, .@"64"));
    try std.testing.expectEqual(@as(?u8, null), pool.classOf(16 * 1024 + 1, .@"16"));
    try std.testing.expect(pool.classOf(16 * 1024, .@"8") != null);
}

test "the class table agrees with direct computation for every cached length" {
    inline for (.{ "native", "last_block", "pow1", "pow64", "powcap", "quarter64", "quartercap", "fib64", "hybrid" }) |name| {
        const policy = @field(Policy, name);
        const pool = try Pool.init(std.testing.allocator, policy);
        for (0..16 * 1024 + 2) |len| {
            const expect: ?u8 = blk: {
                if (len == 0 or len > @as(usize, pool.max_units) * classes.unit) break :blk null;
                const i = classes.index(policy.spacing, classes.unitsFor(len));
                if (!policy.last and pool.limits[i] == 0) break :blk null;
                break :blk i;
            };
            try std.testing.expectEqual(expect, pool.classOf(len, .@"16"));
            if (expect) |i| try std.testing.expectEqual(@as(usize, classes.capacity(policy.spacing, i)) * 16, pool.classBytes(i));
        }
    }
}

test "a policy larger than the class range is rejected" {
    try std.testing.expectError(error.InvalidPolicy, Pool.init(std.testing.allocator, .{ .max_size = 17 * 1024 * 1024 }));
}

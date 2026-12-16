//! Size-class arithmetic shared by every cache in a pool.
//!
//! Requests are measured in 16-byte units. A class maps a unit count to the
//! smallest class capacity that holds it. The mapping depends only on the
//! spacing and the request, so any cache with the same spacing computes the
//! same capacity when a block is released.

const std = @import("std");

/// Bytes per unit. Cached blocks are allocated from the backing allocator
/// with this alignment.
pub const unit: usize = 16;
pub const unit_alignment: std.mem.Alignment = .@"16";

/// Largest cacheable request, in units (16 MiB).
pub const max_units: u32 = 1 << 20;

/// Upper bound on the number of classes for any spacing up to `max_units`.
pub const max_classes = 96;

pub const Spacing = enum {
    /// One class per power of two.
    pow2,
    /// Four classes per doubling above four units.
    quarter,
    /// Fibonacci capacities: 1, 2, 3, 5, 8, 13, ... units.
    fibonacci,
};

/// Units needed for `len` bytes. Requires `1 <= len <= max_units * unit`.
pub fn unitsFor(len: usize) u32 {
    std.debug.assert(len >= 1 and len <= @as(usize, max_units) * unit);
    return @intCast((len + unit - 1) / unit);
}

/// Index of the smallest class whose capacity holds `units`.
pub fn index(spacing: Spacing, units: u32) u8 {
    std.debug.assert(units >= 1 and units <= max_units);
    return switch (spacing) {
        .pow2 => @intCast(32 - @clz(units - 1)),
        .quarter => quarterIndex(units),
        .fibonacci => fibonacciIndex(units),
    };
}

/// Capacity in units of class `i`.
pub fn capacity(spacing: Spacing, i: u8) u32 {
    return switch (spacing) {
        .pow2 => @as(u32, 1) << @intCast(i),
        .quarter => quarterCapacity(i),
        .fibonacci => fibonacci_caps[i],
    };
}

/// Number of classes needed to cover requests up to `units`.
pub fn count(spacing: Spacing, units: u32) usize {
    return @as(usize, index(spacing, units)) + 1;
}

fn quarterIndex(units: u32) u8 {
    if (units <= 4) return @intCast(units - 1);
    const k: u32 = 31 - @clz(units - 1);
    const sub = ((units - 1 - (@as(u32, 1) << @intCast(k))) >> @intCast(k - 2)) + 1;
    return @intCast(4 + (k - 2) * 4 + (sub - 1));
}

fn quarterCapacity(i: u8) u32 {
    if (i < 4) return @as(u32, i) + 1;
    const j: u32 = i - 4;
    const k = j / 4 + 2;
    const sub = j % 4 + 1;
    return (@as(u32, 1) << @intCast(k)) + (sub << @intCast(k - 2));
}

const fibonacci_caps = blk: {
    var caps: [max_classes]u32 = undefined;
    caps[0] = 1;
    caps[1] = 2;
    var n = 2;
    while (caps[n - 1] < max_units) : (n += 1) caps[n] = caps[n - 1] + caps[n - 2];
    for (n..max_classes) |i| caps[i] = std.math.maxInt(u32);
    break :blk caps;
};

fn fibonacciIndex(units: u32) u8 {
    var i: u8 = 0;
    while (fibonacci_caps[i] < units) i += 1;
    return i;
}

// Independent oracle: build each table the way the feasibility study did,
// by walking capacities upward, then compare every unit count.
fn referenceCapacities(spacing: Spacing) [1025]u32 {
    var table: [1025]u32 = undefined;
    var prev: u32 = 0;
    var cap: u32 = 1;
    for (1..1025) |n| {
        if (n > cap) {
            const next = switch (spacing) {
                .pow2 => cap * 2,
                .quarter => cap + (std.math.divCeil(u32, @as(u32, 1) << std.math.log2_int(u32, cap), 4) catch unreachable),
                .fibonacci => cap + @max(prev, 1),
            };
            prev = cap;
            cap = next;
        }
        table[n] = cap;
    }
    return table;
}

test "capacities match the feasibility study's tables up to 16 KiB" {
    inline for (.{ Spacing.pow2, Spacing.quarter, Spacing.fibonacci }) |spacing| {
        const reference = referenceCapacities(spacing);
        for (1..1025) |n| {
            const u: u32 = @intCast(n);
            try std.testing.expectEqual(reference[n], capacity(spacing, index(spacing, u)));
        }
    }
}

test "each class is the smallest that fits, across every unit count" {
    inline for (.{ Spacing.pow2, Spacing.quarter, Spacing.fibonacci }) |spacing| {
        var u: u32 = 1;
        var previous: u8 = 0;
        while (u <= max_units) : (u += 1) {
            const i = index(spacing, u);
            try std.testing.expect(i < max_classes);
            try std.testing.expect(capacity(spacing, i) >= u);
            if (i > 0) try std.testing.expect(capacity(spacing, i - 1) < u);
            try std.testing.expect(i == previous or i == previous + 1);
            previous = i;
        }
    }
}

test "known capacities" {
    try std.testing.expectEqual(@as(u32, 10), capacity(.quarter, index(.quarter, 9)));
    try std.testing.expectEqual(@as(u32, 12), capacity(.quarter, index(.quarter, 11)));
    try std.testing.expectEqual(@as(u32, 13), capacity(.fibonacci, index(.fibonacci, 9)));
    try std.testing.expectEqual(@as(u32, 16), capacity(.pow2, index(.pow2, 9)));
    try std.testing.expectEqual(@as(usize, 36), count(.quarter, 1024));
    try std.testing.expectEqual(@as(usize, 11), count(.pow2, 1024));
}

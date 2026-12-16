//! Fibonacci buddy replay vectors, shared with the Rust runner.
//!
//! Each `vector SEED TOP STEPS HASH` line replays STEPS seeded operations
//! on a fresh region of index TOP through the public FibBuddy API: two
//! thirds allocate a random index below TOP, one third release a random
//! live block, then everything is released. HASH is FNV-1a over every
//! allocation's unit offset (or 0xFFFFFFFF when full) and the final split
//! and merge counts, each as 8 little-endian bytes. The region must merge
//! back to one block. A HASH of `?` prints the computed value.

const std = @import("std");
const tsa = @import("thunderstralloc");

const SplitMix = struct {
    state: u64,
    fn next(self: *SplitMix) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }
};

fn mix(h: *u64, w: u64) void {
    var x = w;
    for (0..8) |_| {
        h.* = (h.* ^ (x & 0xFF)) *% 0x100000001b3;
        x >>= 8;
    }
}

const Held = struct { offset: u32, index: u8 };

fn replay(gpa: std.mem.Allocator, seed: u64, top: u8, steps: u64) !u64 {
    var buddy = try tsa.FibBuddy.init(gpa, top);
    defer buddy.deinit();
    var live: std.ArrayList(Held) = .empty;
    defer live.deinit(gpa);
    var rng: SplitMix = .{ .state = seed };
    var hash: u64 = 0xcbf29ce484222325;
    for (0..steps) |_| {
        const r = rng.next();
        if (live.items.len > 0 and r % 3 == 0) {
            const i: usize = @intCast((r >> 8) % live.items.len);
            const h = live.swapRemove(i);
            buddy.freeUnits(h.offset, h.index);
        } else {
            const k: u8 = @intCast((r >> 16) % (top - 1));
            if (buddy.allocUnits(k)) |u| {
                try live.append(gpa, .{ .offset = u, .index = k });
                mix(&hash, u);
            } else mix(&hash, 0xFFFFFFFF);
        }
    }
    while (live.pop()) |h| buddy.freeUnits(h.offset, h.index);
    if (buddy.largestFree() != tsa.FibBuddy.units(top)) return error.NotCoalesced;
    mix(&hash, buddy.stats.splits);
    mix(&hash, buddy.stats.merges);
    return hash;
}

/// Check every vector in `text`. Returns a failure message or null.
pub fn run(gpa: std.mem.Allocator, text: []const u8, out: *std.Io.Writer, buf: []u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const content = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        var it = std.mem.tokenizeAny(u8, content, " \t\r");
        const verb = it.next() orelse continue;
        if (!std.mem.eql(u8, verb, "vector")) return try std.fmt.bufPrint(buf, "line {d}: unknown step", .{line_no});
        const seed = try std.fmt.parseInt(u64, it.next() orelse return "missing seed", 0);
        const top = try std.fmt.parseInt(u8, it.next() orelse return "missing top", 10);
        const steps = try std.fmt.parseInt(u64, it.next() orelse return "missing steps", 10);
        const want = it.next() orelse return "missing hash";
        if (top < 2) return try std.fmt.bufPrint(buf, "line {d}: top must be at least 2", .{line_no});
        const got = replay(gpa, seed, top, steps) catch |e| return try std.fmt.bufPrint(buf, "line {d}: {t}", .{ line_no, e });
        if (std.mem.eql(u8, want, "?")) {
            try out.print("vector {d} {d} {d} 0x{x:0>16}\n", .{ seed, top, steps, got });
        } else if (got != try std.fmt.parseInt(u64, want, 0)) {
            return try std.fmt.bufPrint(buf, "line {d}: hash 0x{x:0>16}, expected {s}", .{ line_no, got, want });
        }
        n += 1;
    }
    if (n == 0) return "no vectors";
    return null;
}

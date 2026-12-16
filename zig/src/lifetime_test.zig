//! Concurrency and retention tests across cache lifetimes.

const std = @import("std");
const builtin = @import("builtin");
const Pool = @import("pool.zig").Pool;
const Cache = @import("cache.zig").Cache;
const Counting = @import("counting.zig").Counting;

const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;

fn waitFor(flag: *const Atomic(u32), value: u32) void {
    while (flag.load(.acquire) < value) std.Thread.yield() catch {};
}

const blocks_per_round = 2048;
const releasers = 4;

const Shared = struct {
    pool: *const Pool,
    owner: Cache = undefined,
    blocks: [blocks_per_round][]u8 = undefined,
    ready: Atomic(u32) = .init(0),
    go: Atomic(u32) = .init(0),

    fn size(i: usize) usize {
        // Cached classes, the largest class and pass-through sizes.
        return (i * 7919) % 20000 + 1;
    }

    fn ownerThread(self: *Shared) void {
        self.owner = Cache.init(self.pool);
        const a = self.owner.allocator();
        for (&self.blocks, 0..) |*b, i| b.* = a.alloc(u8, size(i)) catch @panic("oom");
        self.ready.store(1, .release);
        waitFor(&self.go, 1);
        // Keep using the cache while releasers run, then retire it.
        for (0..512) |i| {
            const tmp = a.alloc(u8, size(i * 3)) catch @panic("oom");
            a.free(tmp);
        }
        self.owner.deinit();
    }

    fn releaser(self: *Shared, k: usize) void {
        waitFor(&self.go, 1);
        var own = Cache.init(self.pool);
        const owner_handle = self.owner.allocator();
        var i = k;
        while (i < blocks_per_round) : (i += releasers) {
            // Alternate between the owner's handle, which may be retiring
            // concurrently, and this thread's own cache.
            if ((i / releasers) % 2 == 0) owner_handle.free(self.blocks[i]) else own.allocator().free(self.blocks[i]);
        }
        own.deinit();
    }
};

test "remote releases race the owner's teardown without leaking or double-releasing" {
    var backing = Counting.init(std.heap.smp_allocator);
    const pool = try Pool.init(backing.allocator(), .quarter64);
    for (0..8) |_| {
        var shared: Shared = .{ .pool = &pool };
        const owner = try std.Thread.spawn(.{}, Shared.ownerThread, .{&shared});
        waitFor(&shared.ready, 1);
        var threads: [releasers]std.Thread = undefined;
        for (&threads, 0..) |*t, k| t.* = try std.Thread.spawn(.{}, Shared.releaser, .{ &shared, k });
        shared.go.store(1, .release);
        owner.join();
        for (threads) |t| t.join();
        try std.testing.expectEqual(@as(u64, 0), backing.live_blocks.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), backing.live_bytes.load(.monotonic));
    }
}

/// Resident pages in the pages spanned by `r`; zero when unmapped.
fn residentPages(gpa: Allocator, r: []const u8) !usize {
    const page = std.heap.pageSize();
    const start = std.mem.alignBackward(usize, @intFromPtr(r.ptr), page);
    const end = std.mem.alignForward(usize, @intFromPtr(r.ptr) + r.len, page);
    const vec = try gpa.alloc(u8, (end - start) / page);
    defer gpa.free(vec);
    std.posix.mincore(@ptrFromInt(start), end - start, vec.ptr) catch |e| switch (e) {
        error.OutOfMemory => return 0, // the range is no longer mapped
        else => return e,
    };
    var n: usize = 0;
    for (vec) |v| n += v & 1;
    return n;
}

test "cached large blocks are resident until teardown and absent after it" {
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const pool = try Pool.init(std.heap.smp_allocator, .{ .max_size = 16 << 20 });
    var cache = Cache.init(&pool);
    const a = cache.allocator();
    var ranges: [3][]const u8 = undefined;
    for (&ranges, [_]usize{ 4 << 20, 8 << 20, 16 << 20 }) |*r, n| {
        const b = try a.alloc(u8, n);
        @memset(b, 1);
        r.* = b;
        a.free(b);
    }
    try std.testing.expectEqual(@as(u64, 28 << 20), cache.stats.idle_bytes);
    // Positive control: the measurement sees idle cached pages.
    const page = std.heap.pageSize();
    for (ranges) |r| try std.testing.expect(try residentPages(std.testing.allocator, r) >= r.len / page / 2);
    cache.deinit();
    for (ranges) |r| try std.testing.expectEqual(@as(usize, 0), try residentPages(std.testing.allocator, r));
}

test "cache metadata is fixed and small" {
    try std.testing.expect(@sizeOf(Cache) <= 2048);
}

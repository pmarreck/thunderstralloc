//! A worker cache holds idle blocks for one owner thread.
//!
//! The thread that calls `init` owns the cache. Its allocator handle may be
//! used from any thread: other threads bypass the idle blocks and use the
//! pool's thread-safe path, which applies the same capacities. After
//! `deinit` the cache holds nothing and every call takes that path, so a
//! retired cache's handle stays valid for as long as its memory does.

const std = @import("std");
const classes = @import("classes.zig");
const pool_mod = @import("pool.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Thread = std.Thread;
const Pool = pool_mod.Pool;

/// Each thread is identified by the address of its own copy of a
/// thread-local byte: one address computation, where `Thread.getCurrentId`
/// is a call into libc on macOS and is paid on every request. An address
/// is never zero, so `retired` matches no thread. A thread that exits
/// without `deinit` (outside the contract) leaves its address to be reused
/// by a later thread, which then acts as the owner; one thread at a time.
threadlocal var thread_marker: u8 = 0;
const retired: usize = 0;

inline fn currentThread() usize {
    return @intFromPtr(&thread_marker);
}

const Node = struct { next: ?*Node };

/// An idle block: its address and capacity in bytes.
pub const Idle = struct { addr: usize, bytes: usize };

pub const AuditError = error{
    /// An idle list does not match its count.
    CorruptList,
};

pub const Stats = struct {
    /// Cached requests served from idle blocks.
    hits: u64 = 0,
    /// Cached requests served by the backing allocator.
    misses: u64 = 0,
    /// Owner requests outside the cached range or alignment.
    passthrough: u64 = 0,
    /// Released blocks returned to the backing allocator by a limit.
    released: u64 = 0,
    idle_blocks: u64 = 0,
    idle_bytes: u64 = 0,
    peak_idle_bytes: u64 = 0,
};

pub const Cache = struct {
    pool: *const Pool,
    owner: std.atomic.Value(usize),
    last: ?[*]u8 = null,
    last_class: u8 = 0,
    heads: [classes.max_classes]?*Node = @splat(null),
    counts: [classes.max_classes]u16 = @splat(0),
    stats: Stats = .{},

    /// Create a cache owned by the calling thread.
    pub fn init(pool: *const Pool) Cache {
        return .{ .pool = pool, .owner = .init(currentThread()) };
    }

    /// Release idle blocks and retire the cache. Call on the owner thread
    /// before it exits. Later calls through the handle pass through.
    pub fn deinit(self: *Cache) void {
        std.debug.assert(self.isOwner());
        self.trim();
        self.owner.store(retired, .release);
    }

    pub fn allocator(self: *Cache) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Return every idle block to the backing allocator. Owner thread only.
    pub fn trim(self: *Cache) void {
        std.debug.assert(self.isOwner());
        if (self.last) |p| {
            self.releaseBlock(p, self.last_class);
            self.last = null;
        }
        for (&self.heads, &self.counts, 0..) |*head, *n, i| {
            while (head.*) |node| {
                head.* = node.next;
                self.releaseBlock(@ptrCast(node), @intCast(i));
            }
            n.* = 0;
        }
        self.stats.idle_blocks = 0;
        self.stats.idle_bytes = 0;
    }

    /// Visit every idle block. Each list is walked at most one node past its
    /// count, so a corrupted list is reported rather than followed. Owner
    /// thread only.
    pub fn audit(self: *const Cache, context: anytype, comptime visit: fn (@TypeOf(context), Idle) void) AuditError!void {
        if (self.last) |p| visit(context, .{ .addr = @intFromPtr(p), .bytes = self.pool.classBytes(self.last_class) });
        for (self.heads, self.counts, 0..) |head, n, i| {
            var node = head;
            for (0..n) |_| {
                const live = node orelse return error.CorruptList;
                visit(context, .{ .addr = @intFromPtr(live), .bytes = self.pool.classBytes(@intCast(i)) });
                node = live.next;
            }
            if (node != null) return error.CorruptList;
        }
    }

    pub fn isOwner(self: *const Cache) bool {
        return self.owner.load(.monotonic) == currentThread();
    }

    fn releaseBlock(self: *Cache, p: [*]u8, class: u8) void {
        self.pool.backing.rawFree(p[0..self.pool.classBytes(class)], classes.unit_alignment, @returnAddress());
    }

    fn take(self: *Cache, class: u8) ?[*]u8 {
        if (self.last != null and self.last_class == class) {
            const p = self.last.?;
            self.last = null;
            self.forget(class);
            return p;
        }
        const node = self.heads[class] orelse return null;
        self.heads[class] = node.next;
        self.counts[class] -= 1;
        self.forget(class);
        return @ptrCast(node);
    }

    fn forget(self: *Cache, class: u8) void {
        self.stats.idle_blocks -= 1;
        self.stats.idle_bytes -= self.pool.classBytes(class);
    }

    fn remember(self: *Cache, class: u8) void {
        self.stats.idle_blocks += 1;
        self.stats.idle_bytes += self.pool.classBytes(class);
        self.stats.peak_idle_bytes = @max(self.stats.peak_idle_bytes, self.stats.idle_bytes);
    }

    fn fits(self: *const Cache, bytes: usize) bool {
        return self.stats.idle_bytes + bytes <= self.pool.policy.max_idle_bytes;
    }

    fn put(self: *Cache, block: [*]u8, class: u8) void {
        var p = block;
        var c = class;
        if (self.pool.policy.last) {
            const bytes = self.pool.classBytes(c);
            const displaced: usize = if (self.last != null) self.pool.classBytes(self.last_class) else 0;
            if (self.stats.idle_bytes - displaced + bytes <= self.pool.policy.max_idle_bytes) {
                const previous = self.last;
                const previous_class = self.last_class;
                if (previous != null) self.forget(previous_class);
                self.last = p;
                self.last_class = c;
                self.remember(c);
                p = previous orelse return;
                c = previous_class;
            }
        }
        if (self.counts[c] < self.pool.limits[c] and self.fits(self.pool.classBytes(c))) {
            const node: *Node = @ptrCast(@alignCast(p));
            node.next = self.heads[c];
            self.heads[c] = node;
            self.counts[c] += 1;
            self.remember(c);
            return;
        }
        self.stats.released += 1;
        self.releaseBlock(p, c);
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    // The class decides first: outside the cached range every thread goes
    // to the backing allocator, so only the owner's counter needs the owner
    // check. Non-owners get exactly what `Pool.backingAlloc` and
    // `Pool.backingFree` would do, without computing the class twice.
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Cache = @ptrCast(@alignCast(ctx));
        const class = self.pool.classOf(len, alignment) orelse {
            if (self.isOwner()) self.stats.passthrough += 1;
            return self.pool.backing.rawAlloc(len, alignment, ret_addr);
        };
        if (!self.isOwner()) return self.pool.backing.rawAlloc(self.pool.classBytes(class), classes.unit_alignment, ret_addr);
        return self.allocClass(class, ret_addr);
    }

    /// The owner's cached request: an idle block, or a new one with the
    /// class's capacity.
    fn allocClass(self: *Cache, class: u8, ret_addr: usize) ?[*]u8 {
        if (self.take(class)) |p| {
            self.stats.hits += 1;
            return p;
        }
        self.stats.misses += 1;
        return self.pool.backing.rawAlloc(self.pool.classBytes(class), classes.unit_alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Cache = @ptrCast(@alignCast(ctx));
        return self.pool.resizeInPlace(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Cache = @ptrCast(@alignCast(ctx));
        return self.pool.remapBlock(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *Cache = @ptrCast(@alignCast(ctx));
        const class = self.pool.classOf(memory.len, alignment) orelse
            return self.pool.backing.rawFree(memory, alignment, ret_addr);
        if (!self.isOwner()) return self.pool.backing.rawFree(memory.ptr[0..self.pool.classBytes(class)], classes.unit_alignment, ret_addr);
        self.put(memory.ptr, class);
    }
};

const Counting = @import("counting.zig").Counting;

test "a released block is reused without calling the backing allocator" {
    var backing = Counting.init(std.testing.allocator);
    const pool = try Pool.init(backing.allocator(), .quarter64);
    var cache = Cache.init(&pool);
    defer cache.deinit();
    const a = cache.allocator();
    const first = try a.alloc(u8, 100);
    const address = first.ptr;
    a.free(first);
    try std.testing.expectEqual(@as(u64, 0), backing.frees.load(.monotonic));
    const second = try a.alloc(u8, 100);
    defer a.free(second);
    try std.testing.expectEqual(address, second.ptr);
    try std.testing.expectEqual(@as(u64, 1), backing.allocs.load(.monotonic));
}

test "class limits and the idle budget release excess blocks" {
    var backing = Counting.init(std.testing.allocator);
    const pool = try Pool.init(backing.allocator(), .{ .spacing = .pow2, .blocks_per_class = 2, .max_idle_bytes = 3 * 64 - 1 });
    var cache = Cache.init(&pool);
    defer cache.deinit();
    const a = cache.allocator();
    var blocks: [4][]u8 = undefined;
    for (&blocks) |*b| b.* = try a.alloc(u8, 64);
    for (blocks) |b| a.free(b);
    // Two fit the class limit. The other two are released.
    try std.testing.expectEqual(@as(u64, 2), cache.stats.idle_blocks);
    try std.testing.expectEqual(@as(u64, 2), cache.stats.released);
    const small = try a.alloc(u8, 32);
    const other = try a.alloc(u8, 32);
    a.free(small);
    // 128 idle + 32 fits the 191-byte budget; another 32 does not.
    a.free(other);
    try std.testing.expectEqual(@as(u64, 3), cache.stats.idle_blocks);
    try std.testing.expectEqual(@as(u64, 160), cache.stats.idle_bytes);
    try std.testing.expectEqual(@as(u64, 3), cache.stats.released);
    cache.trim();
    try std.testing.expectEqual(@as(u64, 0), backing.live_blocks.load(.monotonic));
}

test "the single recent block is reused only within its class" {
    var backing = Counting.init(std.testing.allocator);
    const pool = try Pool.init(backing.allocator(), .last_block);
    var cache = Cache.init(&pool);
    defer cache.deinit();
    const a = cache.allocator();
    const x = try a.alloc(u8, 200);
    a.free(x);
    const y = try a.alloc(u8, 240); // same pow2 class: 256 bytes
    try std.testing.expectEqual(x.ptr, y.ptr);
    a.free(y);
    const z = try a.alloc(u8, 300); // next class
    try std.testing.expect(z.ptr != y.ptr);
    a.free(z); // displaces the 256-byte block to the backing allocator
    try std.testing.expectEqual(@as(u64, 1), cache.stats.idle_blocks);
    try std.testing.expectEqual(@as(u64, 512), cache.stats.idle_bytes);
    try std.testing.expectEqual(@as(u64, 1), backing.frees.load(.monotonic));
}

test "a backing failure returns an error and preserves the original block" {
    var backing = Counting.init(std.testing.allocator);
    const pool = try Pool.init(backing.allocator(), .quarter64);
    var cache = Cache.init(&pool);
    const a = cache.allocator();
    const block = try a.alloc(u8, 100);
    @memset(block, 0xAB);
    backing.failNext(1);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 200));
    backing.failNext(1);
    try std.testing.expectError(error.OutOfMemory, a.realloc(block, 5000));
    for (block) |byte| try std.testing.expectEqual(@as(u8, 0xAB), byte);
    try std.testing.expectEqual(@as(u64, 0), cache.stats.idle_blocks);
    a.free(block);
    cache.deinit();
    try std.testing.expectEqual(@as(u64, 0), backing.live_blocks.load(.monotonic));
}

test "another thread's release bypasses the owner's idle blocks" {
    var backing = Counting.init(std.heap.smp_allocator);
    const pool = try Pool.init(backing.allocator(), .quarter64);
    var cache = Cache.init(&pool);
    defer cache.deinit();
    const a = cache.allocator();
    const block = try a.alloc(u8, 100);
    const remote = try Thread.spawn(.{}, struct {
        fn run(handle: Allocator, b: []u8) void {
            handle.free(b);
        }
    }.run, .{ a, block });
    remote.join();
    try std.testing.expectEqual(@as(u64, 0), cache.stats.idle_blocks);
    try std.testing.expectEqual(@as(u64, 0), backing.live_blocks.load(.monotonic));
}

test "blocks outlive their owner and are released without a new worker" {
    var backing = Counting.init(std.heap.smp_allocator);
    const pool = try Pool.init(backing.allocator(), .quarter64);
    var handed: [8][]u8 = undefined;
    var worker_cache: Cache = undefined;
    const producer = try Thread.spawn(.{}, struct {
        fn run(p: *const Pool, c: *Cache, out: *[8][]u8) void {
            c.* = Cache.init(p);
            const a = c.allocator();
            // Warm the cache, then hand blocks out and exit.
            for (out) |*b| b.* = a.alloc(u8, 3000) catch @panic("oom");
            const spare = a.alloc(u8, 3000) catch @panic("oom");
            a.free(spare);
            c.deinit();
        }
    }.run, .{ &pool, &worker_cache, &handed });
    producer.join();
    // The producer's idle block left with it.
    try std.testing.expectEqual(@as(u64, 8), backing.live_blocks.load(.monotonic));
    // Release through the retired handle and through the pool.
    const retired_handle = worker_cache.allocator();
    for (handed[0..4]) |b| retired_handle.free(b);
    for (handed[4..]) |b| pool.allocator().free(b);
    try std.testing.expectEqual(@as(u64, 0), backing.live_blocks.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), backing.live_bytes.load(.monotonic));
}

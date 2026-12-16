//! A Fibonacci buddy allocator over one region from a backing allocator.
//!
//! Block sizes are Fibonacci numbers of 16-byte units: 1, 2, 3, 5, 8, ...
//! A free block of index k >= 2 splits into a left child of index k - 1
//! and a right child of index k - 2. Freed buddies merge back into their
//! parent. Each block records two bits, following Cranston and Thomas
//! (1975): LB says it is a left child, and IB holds one of its parent's
//! bits, so a merge can restore the parent's bits without a tree. A left
//! child inherits its parent's LB, a right child its parent's IB.
//!
//! Per unit, four bits are kept outside the blocks: block start, free, LB
//! and IB. A free block holds its free-list links and size index in its
//! first 16 bytes. Requests that do not fit the region, or arrive when it
//! is full, pass to the backing allocator. The allocator is thread-safe:
//! a spin lock serializes region operations.

const std = @import("std");
const classes = @import("classes.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const none: u32 = std.math.maxInt(u32);

const start_bit: u4 = 1;
const free_bit: u4 = 2;
const lb_bit: u4 = 4;
const ib_bit: u4 = 8;

/// The first 16 bytes of a free block.
const FreeHeader = extern struct { next: u32, prev: u32, index: u8, _pad: [7]u8 = @splat(0) };

comptime {
    std.debug.assert(@sizeOf(FreeHeader) == classes.unit);
}

pub const Stats = struct {
    /// Units handed out from the region.
    allocated_units: u64 = 0,
    peak_allocated_units: u64 = 0,
    /// Requests served by the backing allocator instead of the region.
    overflow: u64 = 0,
    splits: u64 = 0,
    merges: u64 = 0,
};

pub const FibBuddy = struct {
    backing: Allocator,
    region: []align(16) u8,
    meta: []u8,
    /// Index of the whole region.
    top: u8,
    heads: [classes.max_classes]u32 = @splat(none),
    nonempty: u128 = 0,
    lock: std.atomic.Mutex = .unlocked,
    stats: Stats = .{},

    /// Fibonacci capacity in units of index `k`.
    pub fn units(k: u8) u32 {
        return classes.capacity(.fibonacci, k);
    }

    /// Create a region of index `top` (its size is `units(top)` units).
    pub fn init(backing: Allocator, top: u8) Allocator.Error!FibBuddy {
        const n = units(top);
        const region = try backing.alignedAlloc(u8, .@"16", @as(usize, n) * classes.unit);
        errdefer backing.free(region);
        const meta = try backing.alloc(u8, (n + 1) / 2);
        @memset(meta, 0);
        var self: FibBuddy = .{ .backing = backing, .region = region, .meta = meta, .top = top };
        self.setBits(0, start_bit);
        self.push(0, top);
        return self;
    }

    /// Release the region. Blocks still allocated from it become invalid.
    pub fn deinit(self: *FibBuddy) void {
        self.backing.free(self.meta);
        self.backing.free(self.region);
    }

    pub fn allocator(self: *FibBuddy) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Bytes of metadata kept outside the region.
    pub fn metadataBytes(self: *const FibBuddy) usize {
        return self.meta.len;
    }

    fn bits(self: *const FibBuddy, u: u32) u4 {
        return @truncate(self.meta[u / 2] >> @intCast((u % 2) * 4));
    }

    fn setBits(self: *FibBuddy, u: u32, b: u4) void {
        const shift: u3 = @intCast((u % 2) * 4);
        self.meta[u / 2] = (self.meta[u / 2] & ~(@as(u8, 0xF) << shift)) | (@as(u8, b) << shift);
    }

    fn header(self: *FibBuddy, u: u32) *FreeHeader {
        return @ptrCast(@alignCast(self.region.ptr + @as(usize, u) * classes.unit));
    }

    fn push(self: *FibBuddy, u: u32, k: u8) void {
        const h = self.header(u);
        h.* = .{ .next = self.heads[k], .prev = none, .index = k };
        if (self.heads[k] != none) self.header(self.heads[k]).prev = u;
        self.heads[k] = u;
        self.nonempty |= @as(u128, 1) << @intCast(k);
        self.setBits(u, self.bits(u) | free_bit);
    }

    fn unlink(self: *FibBuddy, u: u32) void {
        const h = self.header(u);
        const k = h.index;
        if (h.prev != none) self.header(h.prev).next = h.next else self.heads[k] = h.next;
        if (h.next != none) self.header(h.next).prev = h.prev;
        if (self.heads[k] == none) self.nonempty &= ~(@as(u128, 1) << @intCast(k));
        self.setBits(u, self.bits(u) & ~free_bit);
    }

    /// Smallest index whose capacity holds `n` units.
    fn indexFor(n: u32) u8 {
        return classes.index(.fibonacci, n);
    }

    /// Allocate a block of index `k`, as a unit offset, or null when full.
    pub fn allocUnits(self: *FibBuddy, k: u8) ?u32 {
        if (k > self.top) return null;
        var mask = self.nonempty;
        // A 2-unit block (index 1) cannot split, so it cannot serve index 0.
        if (k == 0) mask &= ~@as(u128, 2);
        const avail = mask >> @intCast(k);
        if (avail == 0) return null;
        var level: u8 = k + @as(u8, @intCast(@ctz(avail)));
        var block = self.heads[level];
        self.unlink(block);
        // Split down, keeping the smallest child that can still produce
        // index k. The left child (level - 1) inherits our LB, the right
        // (level - 2) our IB.
        while (level > k and level >= 2) {
            const b = self.bits(block);
            const right = block + units(level - 1);
            self.setBits(block, start_bit | lb_bit | (if (b & lb_bit != 0) ib_bit else 0));
            self.setBits(right, start_bit | (if (b & ib_bit != 0) ib_bit else 0));
            self.stats.splits += 1;
            if (canProduce(level - 2, k)) {
                self.push(block, level - 1);
                block = right;
                level -= 2;
            } else {
                self.push(right, level - 2);
                level -= 1;
            }
        }
        self.account(k);
        return block;
    }

    /// A block of index j can become a block of index k by splitting:
    /// every index from 2 up splits into its two predecessors, but index 1
    /// (2 units) has no split.
    fn canProduce(j: u8, k: u8) bool {
        return j == k or (j >= 2 and j > k);
    }

    fn account(self: *FibBuddy, k: u8) void {
        self.stats.allocated_units += units(k);
        self.stats.peak_allocated_units = @max(self.stats.peak_allocated_units, self.stats.allocated_units);
    }

    /// Release the block of index `k` at unit offset `u`, merging buddies.
    pub fn freeUnits(self: *FibBuddy, offset: u32, index: u8) void {
        std.debug.assert(self.bits(offset) & (start_bit | free_bit) == start_bit);
        self.stats.allocated_units -= units(index);
        var u = offset;
        var k = index;
        while (k < self.top) {
            const b = self.bits(u);
            // A left child's buddy follows it with index k - 1; a right
            // child's buddy precedes it with index k + 1.
            const is_left = b & lb_bit != 0;
            const buddy: u32 = if (is_left) u + units(k) else u - units(k + 1);
            const buddy_index: u8 = if (is_left) k -% 1 else k + 1;
            if (is_left and k == 0) break;
            const bb = self.bits(buddy);
            if (bb & (start_bit | free_bit) != start_bit | free_bit or self.header(buddy).index != buddy_index) break;
            self.unlink(buddy);
            const left = if (is_left) u else buddy;
            const right = if (is_left) buddy else u;
            const lbits = self.bits(left);
            const rbits = self.bits(right);
            // The parent recovers LB from the left child's IB and IB from
            // the right child's IB.
            const parent: u4 = start_bit | (if (lbits & ib_bit != 0) lb_bit else 0) | (if (rbits & ib_bit != 0) ib_bit else 0);
            self.setBits(right, 0);
            self.setBits(left, parent);
            self.stats.merges += 1;
            u = left;
            k = @max(k, buddy_index) + 1;
        }
        self.push(u, k);
    }

    /// Largest free block, in units.
    pub fn largestFree(self: *const FibBuddy) u32 {
        if (self.nonempty == 0) return 0;
        return units(@intCast(127 - @clz(self.nonempty)));
    }

    pub const AuditError = error{ Gap, BadIndex, FreeListMismatch };

    /// Walk the region block by block. Blocks must tile it exactly, every
    /// free block must be listed once, and listed units plus allocated
    /// units must equal the region.
    pub fn audit(self: *FibBuddy, allocated_index: *const fn (ctx: *anyopaque, offset: u32) ?u8, ctx: *anyopaque) AuditError!void {
        const total = units(self.top);
        var u: u32 = 0;
        var free_units: u64 = 0;
        var used_units: u64 = 0;
        var free_blocks: u64 = 0;
        while (u < total) {
            const b = self.bits(u);
            if (b & start_bit == 0) return error.Gap;
            var k: u8 = undefined;
            if (b & free_bit != 0) {
                k = self.header(u).index;
                free_units += units(k);
                free_blocks += 1;
            } else {
                k = allocated_index(ctx, u) orelse return error.BadIndex;
                used_units += units(k);
            }
            if (k > self.top) return error.BadIndex;
            var inner = u + 1;
            while (inner < u + units(k)) : (inner += 1) if (self.bits(inner) & start_bit != 0) return error.Gap;
            u += units(k);
        }
        if (u != total or used_units != self.stats.allocated_units) return error.Gap;
        var listed: u64 = 0;
        for (self.heads, 0..) |head, k| {
            var node = head;
            var guard: u64 = 0;
            while (node != none) : (guard += 1) {
                if (guard > free_blocks) return error.FreeListMismatch;
                const h = self.header(node);
                if (h.index != k or self.bits(node) & free_bit == 0) return error.FreeListMismatch;
                listed += units(@intCast(k));
                node = h.next;
            }
        }
        if (listed != free_units) return error.FreeListMismatch;
    }

    fn lockAcquire(self: *FibBuddy) void {
        while (!self.lock.tryLock()) std.Thread.yield() catch {};
    }

    fn contains(self: *const FibBuddy, p: [*]u8) bool {
        const a = @intFromPtr(p);
        return a >= @intFromPtr(self.region.ptr) and a < @intFromPtr(self.region.ptr) + self.region.len;
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FibBuddy = @ptrCast(@alignCast(ctx));
        if (alignment.compare(.lte, classes.unit_alignment) and len <= @as(usize, units(self.top)) * classes.unit) {
            const k = indexFor(classes.unitsFor(len));
            self.lockAcquire();
            const u = self.allocUnits(k);
            if (u == null) self.stats.overflow += 1;
            self.lock.unlock();
            if (u) |offset| return self.region.ptr + @as(usize, offset) * classes.unit;
        } else {
            self.lockAcquire();
            self.stats.overflow += 1;
            self.lock.unlock();
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FibBuddy = @ptrCast(@alignCast(ctx));
        if (!self.contains(memory.ptr)) return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        if (new_len > @as(usize, units(self.top)) * classes.unit) return false;
        return indexFor(classes.unitsFor(memory.len)) == indexFor(classes.unitsFor(new_len));
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *FibBuddy = @ptrCast(@alignCast(ctx));
        if (!self.contains(memory.ptr)) return self.backing.rawFree(memory, alignment, ret_addr);
        const offset: u32 = @intCast((@intFromPtr(memory.ptr) - @intFromPtr(self.region.ptr)) / classes.unit);
        self.lockAcquire();
        self.freeUnits(offset, indexFor(classes.unitsFor(memory.len)));
        self.lock.unlock();
    }
};

/// SplitMix64, shared with the Rust tests and the contract vectors.
pub const SplitMix = struct {
    state: u64,
    pub fn next(self: *SplitMix) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }
};

/// A live block in a replay: unit offset and index.
pub const Held = struct { offset: u32, index: u8 };

/// Replay `steps` seeded operations on a fresh region of index `top`: two
/// thirds allocate a random index below `top`, one third release a random
/// live block. Then release everything. Returns an FNV-1a hash of every
/// allocation's offset (or a full marker), and of the split and merge
/// counts. `check` runs after every step.
pub fn replayVector(gpa: Allocator, seed: u64, top: u8, steps: u32, check: ?*const fn (*FibBuddy, []const Held) anyerror!void) !u64 {
    var buddy = try FibBuddy.init(gpa, top);
    defer buddy.deinit();
    var live: std.ArrayList(Held) = .empty;
    defer live.deinit(gpa);
    var rng: SplitMix = .{ .state = seed };
    var hash: u64 = 0xcbf29ce484222325;
    const mix = struct {
        fn word(h: *u64, w: u64) void {
            var x = w;
            for (0..8) |_| {
                h.* = (h.* ^ (x & 0xFF)) *% 0x100000001b3;
                x >>= 8;
            }
        }
    }.word;
    for (0..steps) |_| {
        const r = rng.next();
        if (live.items.len > 0 and r % 3 == 0) {
            const i: usize = @intCast((r >> 8) % live.items.len);
            const h = live.items[i];
            live.items[i] = live.items[live.items.len - 1];
            live.items.len -= 1;
            buddy.freeUnits(h.offset, h.index);
        } else {
            const k: u8 = @intCast((r >> 16) % (top - 1));
            if (buddy.allocUnits(k)) |u| {
                try live.append(gpa, .{ .offset = u, .index = k });
                mix(&hash, u);
            } else mix(&hash, none);
        }
        if (check) |c| try c(&buddy, live.items);
    }
    while (live.pop()) |h| buddy.freeUnits(h.offset, h.index);
    if (check) |c| try c(&buddy, live.items);
    if (buddy.largestFree() != FibBuddy.units(top)) return error.NotCoalesced;
    mix(&hash, buddy.stats.splits);
    mix(&hash, buddy.stats.merges);
    return hash;
}

const testing = std.testing;

fn indexAt(ctx: *anyopaque, offset: u32) ?u8 {
    const live: *const []const Held = @ptrCast(@alignCast(ctx));
    for (live.*) |h| if (h.offset == offset) return h.index;
    return null;
}

/// Independent checks: live blocks are disjoint and inside the region, the
/// allocated total matches, and the region audit passes.
fn checkAll(buddy: *FibBuddy, live: []const Held) anyerror!void {
    var total: u64 = 0;
    for (live, 0..) |a, i| {
        const a_end = a.offset + FibBuddy.units(a.index);
        if (a_end > FibBuddy.units(buddy.top)) return error.OutOfRegion;
        total += FibBuddy.units(a.index);
        for (live[i + 1 ..]) |b| {
            const b_end = b.offset + FibBuddy.units(b.index);
            if (a.offset < b_end and b.offset < a_end) return error.Overlap;
        }
    }
    if (total != buddy.stats.allocated_units) return error.Conservation;
    var view = live;
    try buddy.audit(indexAt, @ptrCast(&view));
}

test "a split keeps the smallest child that fits" {
    // Index 4 is 8 units: it splits into 5 (left) and 3 (right); the 3
    // splits into 2 (left) and 1 (right), which is kept.
    var buddy = try FibBuddy.init(testing.allocator, 4);
    defer buddy.deinit();
    try testing.expectEqual(@as(?u32, 7), buddy.allocUnits(0));
    try testing.expectEqual(@as(u64, 2), buddy.stats.splits);
    try testing.expectEqual(@as(u32, 5), buddy.largestFree());
    // The 2-unit block at 5 serves the next request of index 1.
    try testing.expectEqual(@as(?u32, 5), buddy.allocUnits(1));
    buddy.freeUnits(7, 0);
    buddy.freeUnits(5, 1);
    try testing.expectEqual(@as(u32, 8), buddy.largestFree());
    try testing.expectEqual(@as(u64, 2), buddy.stats.merges);
}

test "index 0 is never carved from a 2-unit block" {
    // Index 3 (5 units) splits into 3 and 2 units. Keeping the 2-unit
    // right child would strand a request for 1 unit.
    var buddy = try FibBuddy.init(testing.allocator, 3);
    defer buddy.deinit();
    // The left 3 units are kept and split into 2 + 1; the 1 is used.
    try testing.expectEqual(@as(?u32, 2), buddy.allocUnits(0));
    // Two 2-unit blocks are free, at 0 and 3; the latest freed comes first.
    try testing.expectEqual(@as(?u32, 0), buddy.allocUnits(1));
    // Only the 2 units at offset 3 remain: they cannot hold index 0.
    try testing.expectEqual(@as(?u32, null), buddy.allocUnits(0));
    buddy.freeUnits(2, 0);
    buddy.freeUnits(0, 1);
    try testing.expectEqual(@as(u32, 5), buddy.largestFree());
}

test "random sequences keep the region tiled, disjoint and conserved, then fully merge" {
    for ([_]u64{ 1, 2, 3, 42, 1234 }) |seed| {
        for ([_]u8{ 6, 10, 14 }) |top| {
            _ = try replayVector(testing.allocator, seed, top, 3000, checkAll);
        }
    }
}

test "requests the region cannot serve go to the backing allocator" {
    var buddy = try FibBuddy.init(testing.allocator, 7); // 34 units
    defer buddy.deinit();
    const a = buddy.allocator();
    const big = try a.alloc(u8, 34 * 16 + 1);
    defer a.free(big);
    try testing.expect(!buddy.contains(big.ptr));
    const whole = try a.alloc(u8, 34 * 16);
    try testing.expect(buddy.contains(whole.ptr));
    const spill = try a.alloc(u8, 16);
    try testing.expect(!buddy.contains(spill.ptr));
    try testing.expectEqual(@as(u64, 2), buddy.stats.overflow);
    a.free(spill);
    a.free(whole);
    try testing.expectEqual(@as(u32, 34), buddy.largestFree());
}

test "metadata is half a byte per unit" {
    var buddy = try FibBuddy.init(testing.allocator, 9); // 89 units
    defer buddy.deinit();
    try testing.expectEqual(@as(usize, 45), buddy.metadataBytes());
}

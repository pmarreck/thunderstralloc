//! Test backing allocator: counts calls and live capacity, injects failures.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Atomic = std.atomic.Value;

pub const Counting = struct {
    inner: Allocator,
    allocs: Atomic(u64) = .init(0),
    frees: Atomic(u64) = .init(0),
    live_blocks: Atomic(u64) = .init(0),
    live_bytes: Atomic(u64) = .init(0),
    /// Fail this many upcoming allocations.
    failures: Atomic(u32) = .init(0),

    pub fn init(inner: Allocator) Counting {
        return .{ .inner = inner };
    }

    pub fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn failNext(self: *Counting, n: u32) void {
        self.failures.store(n, .monotonic);
    }

    fn shouldFail(self: *Counting) bool {
        var n = self.failures.load(.monotonic);
        while (n > 0) {
            n = self.failures.cmpxchgWeak(n, n - 1, .monotonic, .monotonic) orelse return true;
        }
        return false;
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        const p = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.allocs.fetchAdd(1, .monotonic);
        _ = self.live_blocks.fetchAdd(1, .monotonic);
        _ = self.live_bytes.fetchAdd(len, .monotonic);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and self.shouldFail()) return false;
        if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
        _ = self.live_bytes.fetchAdd(new_len, .monotonic);
        _ = self.live_bytes.fetchSub(memory.len, .monotonic);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and self.shouldFail()) return null;
        const p = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        _ = self.live_bytes.fetchAdd(new_len, .monotonic);
        _ = self.live_bytes.fetchSub(memory.len, .monotonic);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
        _ = self.frees.fetchAdd(1, .monotonic);
        _ = self.live_blocks.fetchSub(1, .monotonic);
        _ = self.live_bytes.fetchSub(memory.len, .monotonic);
    }
};

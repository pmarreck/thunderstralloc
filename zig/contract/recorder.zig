//! Backing allocator that records every live block and injects failures.
//!
//! The record is the oracle's view of the backing allocator. Its own storage
//! comes from `meta`, which is not under test.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Block = struct { addr: usize, size: usize };

pub const Recorder = struct {
    inner: Allocator,
    meta: Allocator,
    lock: std.atomic.Mutex = .unlocked,
    live: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    allocs: u64 = 0,
    frees: u64 = 0,
    failures: u32 = 0,
    violations: std.ArrayList([]const u8) = .empty,

    pub fn init(inner: Allocator, meta: Allocator) Recorder {
        return .{ .inner = inner, .meta = meta };
    }

    pub fn deinit(self: *Recorder) void {
        self.live.deinit(self.meta);
        for (self.violations.items) |v| self.meta.free(v);
        self.violations.deinit(self.meta);
    }

    pub fn allocator(self: *Recorder) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn acquire(self: *Recorder) void {
        while (!self.lock.tryLock()) std.Thread.yield() catch {};
    }

    pub fn failNext(self: *Recorder, n: u32) void {
        self.acquire();
        defer self.lock.unlock();
        self.failures = n;
    }

    pub fn counts(self: *Recorder) struct { allocs: u64, frees: u64 } {
        self.acquire();
        defer self.lock.unlock();
        return .{ .allocs = self.allocs, .frees = self.frees };
    }

    /// A snapshot of live blocks sorted by address. Caller frees with `meta`.
    pub fn blocks(self: *Recorder) ![]Block {
        self.acquire();
        defer self.lock.unlock();
        const out = try self.meta.alloc(Block, self.live.count());
        var it = self.live.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) out[i] = .{ .addr = e.key_ptr.*, .size = e.value_ptr.* };
        std.mem.sort(Block, out, {}, struct {
            fn lt(_: void, a: Block, b: Block) bool {
                return a.addr < b.addr;
            }
        }.lt);
        return out;
    }

    /// The first recorded violation, if any.
    pub fn violation(self: *Recorder) ?[]const u8 {
        self.acquire();
        defer self.lock.unlock();
        return if (self.violations.items.len > 0) self.violations.items[0] else null;
    }

    // Callers hold the lock.
    fn note(self: *Recorder, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.meta, fmt, args) catch return;
        self.violations.append(self.meta, msg) catch self.meta.free(msg);
    }

    fn takeFailure(self: *Recorder) bool {
        if (self.failures == 0) return false;
        self.failures -= 1;
        return true;
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.acquire();
        defer self.lock.unlock();
        if (self.takeFailure()) return null;
        const p = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.allocs += 1;
        const gop = self.live.getOrPut(self.meta, @intFromPtr(p)) catch @panic("recorder out of memory");
        if (gop.found_existing) self.note("backing allocator returned live address {x} again", .{@intFromPtr(p)});
        gop.value_ptr.* = len;
        return p;
    }

    fn matches(self: *Recorder, memory: []u8) bool {
        if (self.live.get(@intFromPtr(memory.ptr))) |size| {
            if (size == memory.len) return true;
        }
        self.note("release or resize of {x} with {d} bytes matches no live block", .{ @intFromPtr(memory.ptr), memory.len });
        return false;
    }

    // Growth fails, without using up an injected failure, while failures
    // are armed: the caller then allocates, which takes the failure.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.acquire();
        defer self.lock.unlock();
        if (!self.matches(memory)) return false;
        if (new_len > memory.len and self.failures > 0) return false;
        if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.live.putAssumeCapacity(@intFromPtr(memory.ptr), new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.acquire();
        defer self.lock.unlock();
        if (!self.matches(memory)) return null;
        if (new_len > memory.len and self.failures > 0) return null;
        const p = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        _ = self.live.remove(@intFromPtr(memory.ptr));
        const gop = self.live.getOrPut(self.meta, @intFromPtr(p)) catch @panic("recorder out of memory");
        if (gop.found_existing) self.note("backing remap returned live address {x}", .{@intFromPtr(p)});
        gop.value_ptr.* = new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.acquire();
        defer self.lock.unlock();
        if (!self.matches(memory)) return; // never forward a bad release
        _ = self.live.remove(@intFromPtr(memory.ptr));
        self.frees += 1;
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

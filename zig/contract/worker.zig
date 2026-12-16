//! A worker thread that owns one cache and performs requests on it.
//!
//! Requests pass through a one-slot mailbox synchronized by an atomic state
//! with acquire/release ordering. Waiting yields the processor; no test
//! waits on elapsed time.

const std = @import("std");
const tsa = @import("thunderstralloc");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// The standard library's reallocation sequence on raw calls: remap, or
/// allocate, copy and free. On failure the original block is untouched.
pub fn reallocate(a: Allocator, old: []u8, alignment: Alignment, new_len: usize) ?usize {
    if (a.rawRemap(old, alignment, new_len, @returnAddress())) |p| return @intFromPtr(p);
    const p = a.rawAlloc(new_len, alignment, @returnAddress()) orelse return null;
    const keep = @min(old.len, new_len);
    @memcpy(p[0..keep], old[0..keep]);
    a.rawFree(old, alignment, @returnAddress());
    return @intFromPtr(p);
}

pub const Cmd = union(enum) {
    alloc: struct { len: usize, alignment: Alignment },
    free: struct { addr: usize, len: usize, alignment: Alignment },
    realloc: struct { addr: usize, len: usize, alignment: Alignment, new_len: usize },
    stats,
    audit,
    trim,
    /// Tear the cache down and stop.
    exit,
    /// Stop without tearing the cache down: a failed scenario may have
    /// corrupted it.
    abandon,
};

pub const Reply = struct {
    ptr: ?usize = null,
    stats: tsa.Stats = .{},
    audit_failed: bool = false,
};

const idle_state = 0;
const posted = 1;
const answered = 2;

pub const Worker = struct {
    gpa: Allocator,
    pool: *const tsa.Pool,
    cache: tsa.Cache = undefined,
    thread: std.Thread = undefined,
    state: std.atomic.Value(u8) = .init(idle_state),
    cmd: Cmd = .stats,
    reply: Reply = .{},
    /// Idle blocks from the latest audit, read by the runner.
    idle: std.ArrayList(tsa.Idle) = .empty,

    pub fn start(gpa: Allocator, pool: *const tsa.Pool) !*Worker {
        const w = try gpa.create(Worker);
        w.* = .{ .gpa = gpa, .pool = pool };
        w.thread = std.Thread.spawn(.{}, serve, .{w}) catch |e| {
            gpa.destroy(w);
            return e;
        };
        return w;
    }

    /// Post a request and wait for the reply.
    pub fn ask(self: *Worker, cmd: Cmd) Reply {
        self.cmd = cmd;
        self.state.store(posted, .release);
        while (self.state.load(.acquire) != answered) std.Thread.yield() catch {};
        const reply = self.reply;
        self.state.store(idle_state, .monotonic);
        return reply;
    }

    /// Stop the worker (`exit` or `abandon`), join it and free it.
    pub fn stop(self: *Worker, how: Cmd) void {
        _ = self.ask(how);
        self.thread.join();
        self.idle.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn collect(self: *Worker, idle: tsa.Idle) void {
        self.idle.append(self.gpa, idle) catch @panic("worker out of memory");
    }

    fn serve(self: *Worker) void {
        self.cache = .init(self.pool);
        const a = self.cache.allocator();
        while (true) {
            while (self.state.load(.acquire) != posted) std.Thread.yield() catch {};
            var reply: Reply = .{};
            const stop_now = switch (self.cmd) {
                .alloc => |c| blk: {
                    if (a.rawAlloc(c.len, c.alignment, @returnAddress())) |p| reply.ptr = @intFromPtr(p);
                    break :blk false;
                },
                .free => |c| blk: {
                    a.rawFree(@as([*]u8, @ptrFromInt(c.addr))[0..c.len], c.alignment, @returnAddress());
                    break :blk false;
                },
                .realloc => |c| blk: {
                    reply.ptr = reallocate(a, @as([*]u8, @ptrFromInt(c.addr))[0..c.len], c.alignment, c.new_len);
                    break :blk false;
                },
                .stats => blk: {
                    reply.stats = self.cache.stats;
                    break :blk false;
                },
                .audit => blk: {
                    self.idle.clearRetainingCapacity();
                    self.cache.audit(self, collect) catch {
                        reply.audit_failed = true;
                    };
                    break :blk false;
                },
                .trim => blk: {
                    self.cache.trim();
                    break :blk false;
                },
                .exit => blk: {
                    self.cache.deinit();
                    break :blk true;
                },
                .abandon => true,
            };
            self.reply = reply;
            self.state.store(answered, .release);
            if (stop_now) return;
        }
    }
};

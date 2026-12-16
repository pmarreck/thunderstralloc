//! Runs one scenario against the public API and checks the oracle after
//! every step.

const std = @import("std");
const tsa = @import("thunderstralloc");
const scenario = @import("scenario.zig");
const Recorder = @import("recorder.zig").Recorder;
const worker_mod = @import("worker.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Worker = worker_mod.Worker;
const Key = scenario.Key;

const Live = struct { addr: usize, size: usize, alignment: usize, seed: u8 };

fn pattern(seed: u8, i: usize) u8 {
    return seed +% @as(u8, @truncate(i)) *% 7;
}

fn bytes(l: Live) []u8 {
    return @as([*]u8, @ptrFromInt(l.addr))[0..l.size];
}

fn fill(l: Live, from: usize) void {
    for (bytes(l)[from..], from..) |*b, i| b.* = pattern(l.seed, i);
}

fn intact(l: Live) bool {
    for (bytes(l), 0..) |b, i| if (b != pattern(l.seed, i)) return false;
    return true;
}

pub const Failure = error{ScenarioFailed} || Allocator.Error;

pub const State = struct {
    gpa: Allocator,
    recorder: *Recorder,
    pool: *const tsa.Pool,
    main: tsa.Cache,
    workers: std.StringHashMapUnmanaged(*Worker) = .empty,
    live: std.StringHashMapUnmanaged(Live) = .empty,
    addrs: std.StringHashMapUnmanaged(usize) = .empty,
    before: std.StringHashMapUnmanaged(usize) = .empty,
    seed: u8 = 0,
    message: []const u8 = "",
    message_buf: [256]u8 = undefined,

    fn fail(self: *State, comptime fmt: []const u8, args: anytype) Failure {
        self.message = std.fmt.bufPrint(&self.message_buf, fmt, args) catch "failure message too long";
        return error.ScenarioFailed;
    }

    fn worker(self: *State, name: []const u8) Failure!*Worker {
        return self.workers.get(name) orelse self.fail("no worker {s}", .{name});
    }

    fn handle(self: *State, t: scenario.Target) Failure!Allocator {
        return switch (t) {
            .main => self.main.allocator(),
            .pool => self.pool.allocator(),
            .worker => unreachable,
        };
    }

    fn alloc(self: *State, t: scenario.Target, len: usize, a: Alignment) Failure!?usize {
        if (t == .worker) return (try self.worker(t.worker)).ask(.{ .alloc = .{ .len = len, .alignment = a } }).ptr;
        const p = (try self.handle(t)).rawAlloc(len, a, @returnAddress()) orelse return null;
        return @intFromPtr(p);
    }

    fn free(self: *State, t: scenario.Target, l: Live) Failure!void {
        const a = Alignment.fromByteUnits(l.alignment);
        if (t == .worker) {
            _ = (try self.worker(t.worker)).ask(.{ .free = .{ .addr = l.addr, .len = l.size, .alignment = a } });
            return;
        }
        (try self.handle(t)).rawFree(bytes(l), a, @returnAddress());
    }

    fn realloc(self: *State, t: scenario.Target, l: Live, new_len: usize) Failure!?usize {
        const a = Alignment.fromByteUnits(l.alignment);
        if (t == .worker) return (try self.worker(t.worker)).ask(.{ .realloc = .{ .addr = l.addr, .len = l.size, .alignment = a, .new_len = new_len } }).ptr;
        return worker_mod.reallocate(try self.handle(t), bytes(l), a, new_len);
    }

    fn stats(self: *State, t: scenario.Target) Failure!tsa.Stats {
        return switch (t) {
            .main => self.main.stats,
            .pool => self.fail("the pool has no cache counters", .{}),
            .worker => |w| (try self.worker(w)).ask(.stats).stats,
        };
    }

    fn addr(self: *State, name: []const u8) Failure!usize {
        return self.addrs.get(name) orelse self.fail("{s} was never allocated", .{name});
    }

    pub fn step(self: *State, s: scenario.Step) Failure!void {
        const t = s.target;
        switch (s.op) {
            .alloc => |op| {
                if (self.live.contains(op.name)) return self.fail("{s} is already live", .{op.name});
                const result = try self.alloc(t, op.size, Alignment.fromByteUnits(op.alignment));
                if (result) |p| {
                    if (op.fails) return self.fail("allocation succeeded but was expected to fail", .{});
                    self.seed +%= 1;
                    const l: Live = .{ .addr = p, .size = op.size, .alignment = op.alignment, .seed = self.seed };
                    fill(l, 0);
                    try self.addrs.put(self.gpa, op.name, p);
                    try self.live.put(self.gpa, op.name, l);
                } else if (!op.fails) return self.fail("allocation failed", .{});
            },
            .free => |name| {
                const l = self.live.get(name) orelse return self.fail("{s} is not live", .{name});
                if (!intact(l)) return self.fail("{s} lost its contents before release", .{name});
                _ = self.live.remove(name);
                try self.free(t, l);
            },
            .realloc => |op| {
                const l = self.live.get(op.name) orelse return self.fail("{s} is not live", .{op.name});
                const result = try self.realloc(t, l, op.size);
                if (result) |p| {
                    if (op.fails) return self.fail("reallocation succeeded but was expected to fail", .{});
                    const keep = @min(l.size, op.size);
                    const moved: Live = .{ .addr = p, .size = op.size, .alignment = l.alignment, .seed = l.seed };
                    if (!intact(.{ .addr = p, .size = keep, .alignment = l.alignment, .seed = l.seed }))
                        return self.fail("{s} lost its contents when resized", .{op.name});
                    fill(moved, keep);
                    try self.live.put(self.gpa, op.name, moved);
                    try self.before.put(self.gpa, op.name, l.addr);
                    try self.addrs.put(self.gpa, op.name, p);
                } else if (!op.fails) return self.fail("reallocation failed", .{});
            },
            .trim => switch (t) {
                .main => self.main.trim(),
                .worker => |w| _ = (try self.worker(w)).ask(.trim),
                .pool => return self.fail("the pool holds nothing to trim", .{}),
            },
            .expect => |pairs| for (pairs) |pair| {
                const got = if (pair.key.isBacking()) try self.backing(pair.key) else cacheKey(try self.stats(t), pair.key);
                if (got != pair.value) return self.fail("{t}: expected {d}, found {d}", .{ pair.key, pair.value, got });
            },
            .fail => |n| self.recorder.failNext(n),
            .worker => |name| {
                if (self.workers.contains(name)) return self.fail("worker {s} already exists", .{name});
                const w = Worker.start(self.gpa, self.pool) catch |e| return self.fail("cannot start worker: {t}", .{e});
                try self.workers.put(self.gpa, name, w);
            },
            .exit => |name| {
                const w = try self.worker(name);
                _ = self.workers.remove(name);
                w.stop(.exit);
            },
            .same, .differ => |pair| {
                const x = try self.addr(pair[0]);
                const y = try self.addr(pair[1]);
                if ((x == y) != (s.op == .same)) return self.fail("{s} and {s} are at {x} and {x}", .{ pair[0], pair[1], x, y });
            },
            .moved, .stayed => |name| {
                const was = self.before.get(name) orelse return self.fail("{s} was never reallocated", .{name});
                if ((was != try self.addr(name)) != (s.op == .moved)) return self.fail("{s} did not {t}", .{ name, s.op });
            },
        }
    }

    fn backing(self: *State, key: Key) Failure!u64 {
        const blocks = try self.recorder.blocks();
        defer self.gpa.free(blocks);
        const c = self.recorder.counts();
        var total: u64 = 0;
        for (blocks) |b| total += b.size;
        return switch (key) {
            .backing_allocs => c.allocs,
            .backing_frees => c.frees,
            .backing_live_blocks => blocks.len,
            .backing_live_bytes => total,
            else => unreachable,
        };
    }

    const Collect = struct {
        list: *std.ArrayList(tsa.Idle),
        gpa: Allocator,
        failed: *bool,
        fn visit(self: Collect, idle: tsa.Idle) void {
            self.list.append(self.gpa, idle) catch {
                self.failed.* = true;
            };
        }
    };

    /// The oracle: conservation, nonoverlap and contents, from the recorder's
    /// view of the backing allocator rather than the library's arithmetic.
    pub fn check(self: *State) Failure!void {
        if (self.recorder.violation()) |v| return self.fail("{s}", .{v});
        const blocks = try self.recorder.blocks();
        defer self.gpa.free(blocks);
        if (blocks.len > 1) for (blocks[0 .. blocks.len - 1], blocks[1..]) |a, b| {
            if (a.addr + a.size > b.addr) return self.fail("backing blocks at {x} and {x} overlap", .{ a.addr, b.addr });
        };
        var sizes: std.AutoHashMapUnmanaged(usize, usize) = .empty;
        defer sizes.deinit(self.gpa);
        for (blocks) |b| try sizes.put(self.gpa, b.addr, b.size);
        var held: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer held.deinit(self.gpa);
        var it = self.live.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const l = e.value_ptr.*;
            const size = sizes.get(l.addr) orelse return self.fail("{s} is not at the start of a live backing block", .{name});
            if (size < l.size) return self.fail("{s} needs {d} bytes but its block has {d}", .{ name, l.size, size });
            if ((try held.getOrPut(self.gpa, l.addr)).found_existing) return self.fail("{s} shares a block with another live allocation", .{name});
            if (l.addr % l.alignment != 0) return self.fail("{s} is misaligned", .{name});
            if (!intact(l)) return self.fail("{s} lost its contents", .{name});
        }
        var idle_list: std.ArrayList(tsa.Idle) = .empty;
        defer idle_list.deinit(self.gpa);
        var oom = false;
        var counted = self.main.stats.idle_blocks;
        self.main.audit(Collect{ .list = &idle_list, .gpa = self.gpa, .failed = &oom }, Collect.visit) catch
            return self.fail("main cache: corrupt idle list", .{});
        var wit = self.workers.iterator();
        while (wit.next()) |e| {
            counted += e.value_ptr.*.ask(.stats).stats.idle_blocks;
            const reply = e.value_ptr.*.ask(.audit);
            if (reply.audit_failed) return self.fail("worker {s}: corrupt idle list", .{e.key_ptr.*});
            try idle_list.appendSlice(self.gpa, e.value_ptr.*.idle.items);
        }
        if (oom) return error.OutOfMemory;
        var listed: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer listed.deinit(self.gpa);
        for (idle_list.items) |idle| {
            if (sizes.get(idle.addr) != idle.bytes) return self.fail("idle block {x} of {d} bytes is not a live backing block", .{ idle.addr, idle.bytes });
            if (held.contains(idle.addr) or (try listed.getOrPut(self.gpa, idle.addr)).found_existing)
                return self.fail("idle block {x} is also in use or listed twice", .{idle.addr});
        }
        if (idle_list.items.len != counted) return self.fail("{d} idle blocks listed, {d} counted", .{ idle_list.items.len, counted });
        if (blocks.len != held.count() + idle_list.items.len)
            return self.fail("{d} backing blocks are neither in use nor idle", .{blocks.len - held.count() - idle_list.items.len});
    }

    /// Leak caches after a failure: their state is suspect.
    pub fn abandon(self: *State) void {
        var it = self.workers.valueIterator();
        while (it.next()) |w| w.*.stop(.abandon);
        self.workers.clearRetainingCapacity();
    }

    pub fn finish(self: *State) Failure!void {
        var wit = self.workers.keyIterator();
        if (wit.next()) |name| return self.fail("worker {s} never exited", .{name.*});
        var lit = self.live.keyIterator();
        if (lit.next()) |name| return self.fail("{s} is still live at the end", .{name.*});
        self.main.deinit();
    }

    pub fn deinit(self: *State) void {
        self.workers.deinit(self.gpa);
        self.live.deinit(self.gpa);
        self.addrs.deinit(self.gpa);
        self.before.deinit(self.gpa);
    }
};

fn cacheKey(s: tsa.Stats, key: Key) u64 {
    return switch (key) {
        .hits => s.hits,
        .misses => s.misses,
        .passthrough => s.passthrough,
        .released => s.released,
        .idle_blocks => s.idle_blocks,
        .idle_bytes => s.idle_bytes,
        .peak_idle_bytes => s.peak_idle_bytes,
        .backing_allocs, .backing_frees, .backing_live_blocks, .backing_live_bytes => unreachable,
    };
}

/// Run a scenario. On failure `line` and `message` describe it.
pub fn run(gpa: Allocator, s: scenario.Scenario, line: *usize, message: *[256]u8) Failure!void {
    var recorder = Recorder.init(std.heap.smp_allocator, gpa);
    defer recorder.deinit();
    const pool = tsa.Pool.init(recorder.allocator(), s.policy) catch {
        line.* = 0;
        @memcpy(message[0..14], "invalid policy");
        return error.ScenarioFailed;
    };
    var state: State = .{ .gpa = gpa, .recorder = &recorder, .pool = &pool, .main = .init(&pool) };
    defer state.deinit();
    for (s.steps) |st| {
        state.step(st) catch |e| return report(&state, st.line, e, line, message);
        state.check() catch |e| return report(&state, st.line, e, line, message);
    }
    state.finish() catch |e| return report(&state, 0, e, line, message);
}

fn report(state: *State, at: usize, e: Failure, line: *usize, message: *[256]u8) Failure {
    state.abandon();
    line.* = at;
    const text = if (e == error.OutOfMemory) "runner out of memory" else state.message;
    @memset(message, 0);
    @memcpy(message[0..@min(text.len, message.len)], text[0..@min(text.len, message.len)]);
    return e;
}

//! Replays allocation traces through thunderstralloc policies and native
//! controls on several worker threads, measuring each worker's CPU time.
//!
//! Usage: thunderstralloc-bench-zig cpu|memory WORKERS PASSES ROUND TRACE...
//!
//! `cpu` times PASSES passes after two warmup passes, with every worker
//! released together. `memory` replays once per worker through a counting
//! backing allocator, untimed, and reports peak held and idle capacity.
//! Each row is one worker's result as CSV on standard output.

const std = @import("std");
const tsa = @import("thunderstralloc");
const record = @import("thunderstralloc_record");
const program = @import("program.zig");

const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;

const Event = struct { slot: u16, units: u16 };

/// `buddy` runs each worker over its own Fibonacci buddy region: alone
/// (null) or under a cache policy, so the policy is held fixed while only
/// the backing allocator changes.
/// `recording` forwards to an allocator and records every operation through
/// the analysis C interface: the instrumentation's cost.
const Kind = union(enum) { direct: Allocator, policy: tsa.Policy, buddy: ?tsa.Policy, recording: Allocator };

/// Region index 27: 514,229 units, about 7.8 MiB per worker.
const buddy_top = 27;

const Subject = struct { name: []const u8, kind: Kind };

const subjects = [_]Subject{
    .{ .name = "smp", .kind = .{ .direct = std.heap.smp_allocator } },
    .{ .name = "c", .kind = .{ .direct = std.heap.c_allocator } },
    .{ .name = "native", .kind = .{ .policy = .native } },
    .{ .name = "last_block", .kind = .{ .policy = .last_block } },
    .{ .name = "pow1", .kind = .{ .policy = .pow1 } },
    .{ .name = "pow64", .kind = .{ .policy = .pow64 } },
    .{ .name = "powcap", .kind = .{ .policy = .powcap } },
    .{ .name = "quarter64", .kind = .{ .policy = .quarter64 } },
    .{ .name = "quartercap", .kind = .{ .policy = .quartercap } },
    .{ .name = "fib64", .kind = .{ .policy = .fib64 } },
    .{ .name = "hybrid", .kind = .{ .policy = .hybrid } },
    .{ .name = "buddy", .kind = .{ .buddy = null } },
    .{ .name = "buddy_quarter64", .kind = .{ .buddy = .quarter64 } },
    .{ .name = "buddy_fib64", .kind = .{ .buddy = .fib64 } },
    .{ .name = "recording", .kind = .{ .recording = std.heap.smp_allocator } },
};

/// Subjects run in the order j * stride + offset, which visits every
/// subject once only when stride and the subject count are coprime.
const stride = 7;
comptime {
    if (std.math.gcd(stride, subjects.len) != 1) @compileError("pick a stride coprime to the subject count");
}

fn threadCpuNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) @panic("thread CPU clock failed");
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Counts capacity held from the backing allocator, for memory mode.
const Held = struct {
    inner: Allocator,
    live: Atomic(u64) = .init(0),
    peak: Atomic(u64) = .init(0),

    fn allocator(self: *Held) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free } };
    }
    fn add(self: *Held, n: u64) void {
        const now = self.live.fetchAdd(n, .monotonic) + n;
        _ = self.peak.fetchMax(now, .monotonic);
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Held = @ptrCast(@alignCast(ctx));
        const p = self.inner.rawAlloc(len, a, ra) orelse return null;
        self.add(len);
        return p;
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Held = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(m, a, ra);
        _ = self.live.fetchSub(m.len, .monotonic);
    }
};

const Live = struct { block: []u8, marker: u64 };

fn stamp(b: []u8, marker: u64) void {
    std.mem.writeInt(u64, b[0..8], marker, .little);
    std.mem.writeInt(u64, b[b.len - 8 ..][0..8], marker, .little);
}

fn check(l: Live) void {
    const b = l.block;
    if (std.mem.readInt(u64, b[0..8], .little) != l.marker or
        std.mem.readInt(u64, b[b.len - 8 ..][0..8], .little) != l.marker) @panic("block contents changed while live");
}

const Result = struct { cpu_ns: u64 = 0, stats: ?tsa.Stats = null, buddy: ?tsa.BuddyStats = null };

/// Replay `passes` timed passes after `warmup` untimed ones. Every live
/// block carries a marker in its first and last 8 bytes, checked on release.
fn replay(a: Allocator, cache: ?*tsa.Cache, events: []const Event, warmup: usize, passes: usize, start: *Atomic(u32), workers: u32) Result {
    var before: tsa.Stats = .{};
    var live: [2048]?Live = @splat(null);
    var begin: u64 = 0;
    for (0..warmup + passes) |pass| {
        if (pass == warmup) {
            _ = start.fetchAdd(1, .acq_rel);
            while (start.load(.acquire) < workers) std.Thread.yield() catch {};
            if (cache) |c| before = c.stats;
            begin = threadCpuNs();
        }
        for (events, 0..) |e, i| {
            const slot = &live[e.slot];
            if (slot.*) |old| {
                check(old);
                a.rawFree(old.block, .@"16", 0);
            }
            const len = @as(usize, e.units) * 16;
            const p = a.rawAlloc(len, .@"16", 0) orelse @panic("out of memory");
            const marker = (@as(u64, pass) << 32) | (i + 1);
            const b = p[0..len];
            stamp(b, marker);
            slot.* = .{ .block = b, .marker = marker };
        }
        for (&live) |*slot| if (slot.*) |old| {
            check(old);
            a.rawFree(old.block, .@"16", 0);
            slot.* = null;
        };
    }
    const cpu_ns = threadCpuNs() - begin;
    const c = cache orelse return .{ .cpu_ns = cpu_ns };
    var timed = c.stats;
    timed.hits -= before.hits;
    timed.misses -= before.misses;
    timed.passthrough -= before.passthrough;
    timed.released -= before.released;
    return .{ .cpu_ns = cpu_ns, .stats = timed };
}

const Job = struct {
    subject: Subject,
    pool: ?*const tsa.Pool,
    events: []const Event,
    warmup: usize,
    passes: usize,
    start: *Atomic(u32),
    workers: u32,
    recorder: ?*const record.Recorder = null,
    result: Result = .{},

    fn run(job: *Job) void {
        switch (job.subject.kind) {
            .recording => |child| {
                var recording: record.Recording = .init(child);
                recording.start(job.recorder.?);
                job.result = replay(recording.allocator(), null, job.events, job.warmup, job.passes, job.start, job.workers);
            },
            .direct => |a| job.result = replay(a, null, job.events, job.warmup, job.passes, job.start, job.workers),
            .policy => {
                var cache = tsa.Cache.init(job.pool.?);
                job.result = replay(cache.allocator(), &cache, job.events, job.warmup, job.passes, job.start, job.workers);
                cache.deinit();
            },
            .buddy => |maybe| {
                var region = tsa.FibBuddy.init(std.heap.smp_allocator, buddy_top) catch @panic("out of memory");
                defer region.deinit();
                if (maybe) |p| {
                    const pool = tsa.Pool.init(region.allocator(), p) catch unreachable;
                    var cache = tsa.Cache.init(&pool);
                    job.result = replay(cache.allocator(), &cache, job.events, job.warmup, job.passes, job.start, job.workers);
                    cache.deinit();
                } else {
                    job.result = replay(region.allocator(), null, job.events, job.warmup, job.passes, job.start, job.workers);
                }
                job.result.buddy = region.stats;
            },
        }
    }
};

fn loadTrace(io: std.Io, gpa: Allocator, path: []const u8) ![]Event {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(raw);
    if (raw.len != 16384 * 4) return error.BadTrace;
    const events = try gpa.alloc(Event, raw.len / 4);
    for (events, 0..) |*e, i| {
        e.* = .{
            .slot = std.mem.readInt(u16, raw[i * 4 ..][0..2], .little),
            .units = std.mem.readInt(u16, raw[i * 4 + 2 ..][0..2], .little),
        };
        if (e.slot >= 2048 or e.units < 1 or e.units > 1024) return error.BadTrace;
    }
    return events;
}

/// Peak bytes requested by live blocks, from the trace alone.
fn requestedPeak(events: []const Event) u64 {
    var sizes: [2048]u64 = @splat(0);
    var now: u64 = 0;
    var peak: u64 = 0;
    for (events) |e| {
        now = now - sizes[e.slot] + @as(u64, e.units) * 16;
        sizes[e.slot] = @as(u64, e.units) * 16;
        peak = @max(peak, now);
    }
    return peak;
}

fn traceName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return if (std.mem.endsWith(u8, base, ".bin")) base[0 .. base.len - 4] else base;
}

/// A recorder for `ops` replayed allocations (each also released) on `n`
/// threads, so neither the log nor the live table can fill. Its memory
/// comes from the page allocator, never a recorded one.
fn recorderFor(ops: u64, n: u32) !record.Recorder {
    var config = record.default_config;
    config.max_events = @max(2 * ops, 1);
    config.max_live = @as(u64, n) * 2048 + 64;
    return record.Recorder.init(std.heap.page_allocator, config);
}

/// Every replayed operation must have been recorded and matched.
fn checkRecorded(r: *const record.Recorder, ops: u64) !void {
    const s = r.summary();
    if (s.allocs != ops or s.frees != ops) return error.RecordedOperations;
    if (s.flags != 0 or s.unknown_frees != 0 or s.live_blocks != 0) return error.RecorderState;
}

fn fnv1a(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| h = (h ^ b) *% 0x100000001b3;
    return h;
}

/// Replay each trace once through the recording adapter over SmpAllocator
/// and print a hash of the export, which must equal the Rust adapter's byte
/// for byte, plus counters checked against the trace.
fn recordMode(io: std.Io, gpa: Allocator, export_dir: ?[]const u8, paths: []const []const u8, out: *std.Io.Writer) !void {
    for (paths) |path| {
        const events = try loadTrace(io, gpa, path);
        defer gpa.free(events);
        var r = try recorderFor(events.len, 1);
        defer r.deinit();
        var recording: record.Recording = .init(std.heap.smp_allocator);
        recording.start(&r);
        var start: Atomic(u32) = .init(0);
        _ = replay(recording.allocator(), null, events, 0, 1, &start, 1);
        recording.stop();
        try checkRecorded(&r, events.len);
        const s = r.summary();
        if (s.peak_live_bytes != requestedPeak(events)) return error.PeakLiveBytes;
        const bytes = try r.exportAlloc(gpa);
        defer gpa.free(bytes);
        if (export_dir) |dir| {
            const file = try std.fmt.allocPrint(gpa, "{s}/{s}.tsa", .{ dir, traceName(path) });
            defer gpa.free(file);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = bytes });
        }
        try out.print("{s},{x:0>16},{d},{d},{d},{d}\n", .{ traceName(path), fnv1a(bytes), s.allocs, s.peak_live_bytes, s.peak_live_blocks, s.events });
    }
}

/// Replay an advisor program through the native control and every policy,
/// one cache per recorded thread. Prints, per subject, CPU for the part to
/// choose on and the held-out part, then (policies) peak idle bytes summed
/// over caches and peak bytes held from a counting backing, from one more
/// untimed pass.
fn programMode(io: std.Io, gpa: Allocator, only: ?[]const u8, passes: usize, round: usize, path: []const u8, out: *std.Io.Writer) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30));
    defer gpa.free(bytes);
    const p = try program.parse(gpa, bytes);
    defer gpa.free(p.ops);
    const allocators = try gpa.alloc(Allocator, p.threads);
    defer gpa.free(allocators);
    const caches = try gpa.alloc(tsa.Cache, p.threads);
    defer gpa.free(caches);
    const name = traceName(path);
    for (0..subjects.len) |j| {
        const subject = subjects[(j * stride + round) % subjects.len];
        if (only) |o| if (!std.mem.eql(u8, o, subject.name)) continue;
        switch (subject.kind) {
            .direct => |a| {
                // Both controls: SmpAllocator, and libc's malloc, which
                // programs that link libc often use.
                @memset(allocators, a);
                const t = try program.replay(gpa, p, allocators, passes);
                try printTiming(out, name, subject.name, round, t);
            },
            .policy => |policy| {
                const pool = try tsa.Pool.init(std.heap.smp_allocator, policy);
                for (caches, allocators) |*c, *a| {
                    c.* = tsa.Cache.init(&pool);
                    a.* = c.allocator();
                }
                const t = try program.replay(gpa, p, allocators, passes);
                for (caches) |*c| c.deinit();
                try printTiming(out, name, subject.name, round, t);

                var held: Held = .{ .inner = std.heap.smp_allocator };
                const counted = try tsa.Pool.init(held.allocator(), policy);
                for (caches, allocators) |*c, *a| {
                    c.* = tsa.Cache.init(&counted);
                    a.* = c.allocator();
                }
                _ = try program.replay(gpa, p, allocators, 0);
                var idle: u64 = 0;
                for (caches) |*c| idle += c.stats.peak_idle_bytes;
                for (caches) |*c| c.deinit();
                try out.print("zig,{s},{s},{d},memory,0,0,{d},{d}\n", .{ name, subject.name, round, idle, held.peak.load(.monotonic) });
            },
            .recording => |child| {
                // What recording costs on this host for this program: every
                // operation recorded through the C interface.
                const events = 2 * (passes + 1) * p.ops.len + 1;
                var config = record.default_config;
                config.max_events = @min(events, 1 << 31);
                config.max_live = @as(u64, p.slots) + 64;
                var r = try record.Recorder.init(std.heap.page_allocator, config);
                defer r.deinit();
                var recording: record.Recording = .init(child);
                recording.start(&r);
                @memset(allocators, recording.allocator());
                const t = try program.replay(gpa, p, allocators, passes);
                try printTiming(out, name, subject.name, round, t);
            },
            .buddy => continue,
        }
        try out.flush();
    }
}

fn printTiming(out: *std.Io.Writer, name: []const u8, subject: []const u8, round: usize, t: program.Timing) !void {
    try out.print("zig,{s},{s},{d},choose,{d},{d},0,0\n", .{ name, subject, round, t.choose.ops, t.choose.cpu_ns });
    try out.print("zig,{s},{s},{d},validate,{d},{d},0,0\n", .{ name, subject, round, t.validate.ops, t.validate.cpu_ns });
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 5 and std.mem.eql(u8, args[1], "program")) {
        var buf: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
        const passes = try std.fmt.parseInt(usize, args[2], 10);
        const round = try std.fmt.parseInt(usize, args[3], 10);
        try programMode(init.io, gpa, init.environ_map.get("BENCH_ONLY"), passes, round, args[4], &stdout.interface);
        return stdout.interface.flush();
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "record")) {
        var buf: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
        // record [--export DIR] TRACE...: also write each export as DIR/NAME.tsa.
        const export_dir: ?[]const u8 = if (args.len >= 4 and std.mem.eql(u8, args[2], "--export")) args[3] else null;
        try recordMode(init.io, gpa, export_dir, args[if (export_dir == null) 2 else 4..], &stdout.interface);
        return stdout.interface.flush();
    }
    if (args.len < 6) {
        std.debug.print("usage: thunderstralloc-bench-zig cpu|memory WORKERS PASSES ROUND TRACE...\n", .{});
        std.debug.print("       thunderstralloc-bench-zig record [--export DIR] TRACE...\n", .{});
        std.debug.print("       thunderstralloc-bench-zig program PASSES ROUND PROGRAM.tsr\n", .{});
        std.process.exit(2);
    }
    const memory = std.mem.eql(u8, args[1], "memory");
    if (!memory and !std.mem.eql(u8, args[1], "cpu")) return error.BadMode;
    const workers = try std.fmt.parseInt(u32, args[2], 10);
    const passes = try std.fmt.parseInt(usize, args[3], 10);
    const round = try std.fmt.parseInt(usize, args[4], 10);
    if (workers < 1 or workers > 64 or passes < 1) return error.BadArguments;

    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;

    // BENCH_ONLY=NAME restricts the run to one subject, for profiling.
    const only = init.environ_map.get("BENCH_ONLY");
    for (args[5..], 0..) |path, t| {
        const events = try loadTrace(init.io, gpa, path);
        defer gpa.free(events);
        // Rotate subject order across traces and rounds.
        for (0..subjects.len) |j| {
            const subject = subjects[(j * stride + (round * 7 + t)) % subjects.len];
            if (only) |name| if (!std.mem.eql(u8, name, subject.name)) continue;
            var held: Held = .{ .inner = std.heap.smp_allocator };
            const backing = if (memory) held.allocator() else std.heap.smp_allocator;
            var pool_storage: tsa.Pool = undefined;
            const pool: ?*const tsa.Pool = switch (subject.kind) {
                .direct, .buddy, .recording => null,
                .policy => |p| blk: {
                    pool_storage = try tsa.Pool.init(backing, p);
                    break :blk &pool_storage;
                },
            };
            switch (subject.kind) {
                // Direct controls hold nothing idle.
                .direct, .recording => if (memory) continue,
                .policy, .buddy => {},
            }
            var start: Atomic(u32) = .init(0);
            const n = if (memory) 1 else workers;
            const warmup: usize = if (memory) 0 else 2;
            const timed: usize = if (memory) 1 else passes;
            const ops = @as(u64, n) * (warmup + timed) * events.len;
            var recorder: ?record.Recorder = if (subject.kind == .recording) try recorderFor(ops, n) else null;
            defer if (recorder) |*r| r.deinit();
            const jobs = try gpa.alloc(Job, n);
            defer gpa.free(jobs);
            const threads = try gpa.alloc(std.Thread, n);
            defer gpa.free(threads);
            for (jobs, threads) |*job, *th| {
                job.* = .{ .subject = subject, .pool = pool, .events = events, .warmup = warmup, .passes = timed, .start = &start, .workers = n, .recorder = if (recorder) |*r| r else null };
                th.* = try std.Thread.spawn(.{}, Job.run, .{job});
            }
            for (threads) |th| th.join();
            if (recorder) |*r| try checkRecorded(r, ops);
            for (jobs, 0..) |job, w| {
                const s = job.result.stats orelse tsa.Stats{};
                var peak_held = held.peak.load(.monotonic);
                var residual = held.live.load(.monotonic);
                if (job.result.buddy) |b| {
                    // Held capacity is what the region handed out; the
                    // region itself is fixed. Nothing may overflow it here.
                    if (b.overflow != 0) @panic("buddy region overflowed");
                    peak_held = b.peak_allocated_units * 16;
                    residual = b.allocated_units * 16;
                }
                if (memory) {
                    try out.print("zig,{s},{s},{d},{d},{d},{d},{d},{d}\n", .{ traceName(path), subject.name, s.misses, s.peak_idle_bytes, s.idle_bytes, peak_held, residual, requestedPeak(events) });
                } else {
                    try out.print("zig,{s},{s},{d},{d},{d},{d},{d},{d},{d}\n", .{ traceName(path), subject.name, round, workers, w, events.len * passes, job.result.cpu_ns, s.hits, s.misses });
                }
            }
        }
        try out.flush();
    }
    try out.flush();
}

//! Recorder tests through the exported C functions.

const std = @import("std");
const rec = @import("recorder.zig");
const testing = std.testing;

extern fn tsa_recorder_bytes(config: ?*const rec.Config) usize;
extern fn tsa_recorder_align() usize;
extern fn tsa_recorder_init(config: ?*const rec.Config, memory: ?*anyopaque, memory_len: usize, out: ?*?*rec.Recorder) c_int;
extern fn tsa_record_alloc(r: ?*rec.Recorder, thread: u64, ptr: ?*const anyopaque, size: usize, alignment: usize) void;
extern fn tsa_record_free(r: ?*rec.Recorder, thread: u64, ptr: ?*const anyopaque, size: usize, alignment: usize) void;
extern fn tsa_record_realloc(r: ?*rec.Recorder, thread: u64, old: ?*const anyopaque, old_size: usize, new: ?*const anyopaque, new_size: usize, alignment: usize) void;
extern fn tsa_record_phase(r: ?*rec.Recorder, thread: u64, phase: u32) void;
extern fn tsa_recorder_summary(r: ?*rec.Recorder, out: ?*rec.Summary, out_size: usize) c_int;
extern fn tsa_recorder_export(r: ?*rec.Recorder, buf: ?[*]u8, buf_len: usize, written: ?*usize) c_int;

const Fixture = struct {
    memory: []align(rec.memory_align) u8,
    r: *rec.Recorder,

    fn init(max_threads: u32, max_events: u64, max_live: u64) !Fixture {
        const config: rec.Config = .{ .abi_version = 1, .max_threads = max_threads, .max_events = max_events, .max_live = max_live };
        const n = tsa_recorder_bytes(&config);
        try testing.expect(n > 0);
        const memory = try testing.allocator.alignedAlloc(u8, .fromByteUnits(rec.memory_align), n);
        var r: ?*rec.Recorder = null;
        try testing.expectEqual(@as(c_int, 0), tsa_recorder_init(&config, memory.ptr, memory.len, &r));
        return .{ .memory = memory, .r = r.? };
    }

    fn deinit(f: Fixture) void {
        testing.allocator.free(f.memory);
    }

    fn summary(f: Fixture) !rec.Summary {
        var s: rec.Summary = undefined;
        try testing.expectEqual(@as(c_int, 0), tsa_recorder_summary(f.r, &s, @sizeOf(rec.Summary)));
        return s;
    }
};

fn addr(n: usize) *const anyopaque {
    return @ptrFromInt(n * 64);
}

test "configuration and memory are validated" {
    try testing.expectEqual(@as(usize, 128), tsa_recorder_align());
    var c: rec.Config = .{ .abi_version = 2, .max_threads = 4, .max_events = 10, .max_live = 10 };
    try testing.expectEqual(@as(usize, 0), tsa_recorder_bytes(&c));
    var r: ?*rec.Recorder = null;
    var buf: [64]u8 align(16) = undefined;
    try testing.expectEqual(@as(c_int, 1), tsa_recorder_init(&c, &buf, buf.len, &r));
    c.abi_version = 1;
    c.max_threads = 0;
    try testing.expectEqual(@as(c_int, 2), tsa_recorder_init(&c, &buf, buf.len, &r));
    c.max_threads = 4;
    try testing.expectEqual(@as(c_int, 3), tsa_recorder_init(&c, &buf, buf.len, &r));
    try testing.expectEqual(@as(c_int, 3), tsa_recorder_init(&c, @as([*]u8, &buf) + 1, buf.len - 1, &r));
    try testing.expectEqual(@as(usize, 0), tsa_recorder_bytes(null));
}

test "counters track sizes, lifetimes, peaks, transfers and phases" {
    const f = try Fixture.init(8, 100, 100);
    defer f.deinit();
    // Every block grows on thread 1, so the peaks are exact.
    tsa_record_phase(f.r, 1, 7);
    tsa_record_alloc(f.r, 1, addr(1), 100, 16);
    tsa_record_alloc(f.r, 1, addr(2), 3000, 64);
    tsa_record_alloc(f.r, 1, addr(3), 20000, 16);
    tsa_record_realloc(f.r, 1, addr(3), 20000, addr(4), 30000, 16); // peak: 3 blocks, 33100 bytes
    tsa_record_free(f.r, 1, addr(1), 100, 16); // lifetime 2 of thread 1's allocations
    tsa_record_free(f.r, 2, addr(2), 3000, 64); // lifetime 1; released on another thread
    tsa_record_free(f.r, 2, addr(9), 10, 16); // never seen
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 3), s.allocs);
    try testing.expectEqual(@as(u64, 3), s.frees);
    try testing.expectEqual(@as(u64, 1), s.reallocs);
    try testing.expectEqual(@as(u64, 1), s.phases);
    try testing.expectEqual(@as(u64, 1), s.unknown_frees);
    try testing.expectEqual(@as(u64, 1), s.transfers);
    try testing.expectEqual(@as(u64, 2), s.threads);
    try testing.expectEqual(@as(u64, 1), s.overaligned);
    try testing.expectEqual(@as(u64, 1), s.large);
    try testing.expectEqual(@as(u64, 1), s.live_blocks);
    try testing.expectEqual(@as(u64, 30000), s.live_bytes);
    try testing.expectEqual(@as(u64, 3), s.peak_live_blocks);
    try testing.expectEqual(@as(u64, 33100), s.peak_live_bytes);
    try testing.expectEqual(@as(u64, 1), s.sizes[6]); // 100 bytes: [64, 128)
    try testing.expectEqual(@as(u64, 1), s.sizes[11]); // 3000: [2048, 4096)
    try testing.expectEqual(@as(u64, 1), s.sizes[14]); // 20000: [16384, 32768)
    try testing.expectEqual(@as(u64, 1), s.lifetimes[1]); // 2: [2, 4)
    try testing.expectEqual(@as(u64, 1), s.lifetimes[0]); // 1: [0, 2)
    try testing.expectEqual(@as(u64, 7), s.events); // the unknown release is not logged
    try testing.expectEqual(@as(u32, 0), s.flags);
}

test "the export holds object numbers, never addresses" {
    const f = try Fixture.init(4, 16, 16);
    defer f.deinit();
    // One block released and one still live at export.
    const secrets = [_]usize{ 0x5a5a5a5a5a5a5a40, 0x3c3c3c3c3c3c3c80 };
    tsa_record_alloc(f.r, 3, @ptrFromInt(secrets[0]), 48, 16);
    tsa_record_free(f.r, 3, @ptrFromInt(secrets[0]), 48, 16);
    tsa_record_alloc(f.r, 3, @ptrFromInt(secrets[1]), 48, 16);
    var need: usize = 0;
    try testing.expectEqual(@as(c_int, 4), tsa_recorder_export(f.r, null, 0, &need));
    try testing.expectEqual(rec.Recorder.header_bytes + 3 * 12, need);
    const buf = try testing.allocator.alloc(u8, need);
    defer testing.allocator.free(buf);
    var written: usize = 0;
    try testing.expectEqual(@as(c_int, 0), tsa_recorder_export(f.r, buf.ptr, buf.len, &written));
    try testing.expectEqual(need, written);
    try testing.expectEqualStrings("TSA1", buf[0..4]);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, buf[4..8], .little));
    try testing.expectEqual(@as(u32, rec.Recorder.header_bytes), std.mem.readInt(u32, buf[8..12], .little));
    const events = buf[rec.Recorder.header_bytes..];
    try testing.expectEqualSlices(u8, &.{ 1, 0, 4, 0 }, events[0..4]); // alloc, thread 0, align 2^4
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, events[4..8], .little)); // object 0
    try testing.expectEqual(@as(u32, 48), std.mem.readInt(u32, events[8..12], .little));
    try testing.expectEqual(@as(u8, 2), events[12]); // free
    // No 4-byte window of the export holds either half of either address,
    // in either byte order.
    for (secrets) |secret| {
        for ([_]u32{ @truncate(secret), @truncate(secret >> 32) }) |half| {
            for ([_]std.builtin.Endian{ .little, .big }) |order| {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, half, order);
                try testing.expect(std.mem.indexOf(u8, buf, &bytes) == null);
            }
        }
    }
    // A short buffer is refused without writing past it.
    var small: [8]u8 = @splat(0xEE);
    try testing.expectEqual(@as(c_int, 4), tsa_recorder_export(f.r, &small, small.len, &written));
    try testing.expect(std.mem.allEqual(u8, &small, 0xEE));
}

test "a full log and a full live table are flagged, and counting continues" {
    const f = try Fixture.init(1, 3, 2);
    defer f.deinit();
    for (1..6) |i| tsa_record_alloc(f.r, @intCast(i), addr(i), 32, 16);
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 5), s.allocs);
    try testing.expectEqual(@as(u64, 3), s.events);
    try testing.expectEqual(@as(u64, 2), s.dropped_events);
    try testing.expectEqual(@as(u64, 3), s.untracked_allocs);
    try testing.expectEqual(@as(u64, 2), s.live_blocks);
    try testing.expectEqual(rec.log_full | rec.live_full | rec.threads_full, s.flags);
}

test "the live table finds every block after heavy churn" {
    // Many inserts and removals at colliding addresses exercise the
    // backward-shift deletion: a lost entry would show as an unknown free.
    const f = try Fixture.init(1, 1, 512);
    defer f.deinit();
    var rng: std.Random.DefaultPrng = .init(99);
    var live: std.ArrayList(usize) = .empty;
    defer live.deinit(testing.allocator);
    var next: usize = 1;
    for (0..20000) |_| {
        if (live.items.len > 0 and (live.items.len >= 400 or rng.random().boolean())) {
            const i = rng.random().uintLessThan(usize, live.items.len);
            const a = live.swapRemove(i);
            tsa_record_free(f.r, 1, addr(a), 16, 16);
        } else {
            tsa_record_alloc(f.r, 1, addr(next), 16, 16);
            try live.append(testing.allocator, next);
            next += 1;
        }
    }
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 0), s.unknown_frees);
    try testing.expectEqual(@as(u64, 0), s.untracked_allocs);
    try testing.expectEqual(@as(u64, live.items.len), s.live_blocks);
}

test "concurrent recording keeps exact counts" {
    const f = try Fixture.init(16, 1, 1 << 16);
    defer f.deinit();
    const Worker = struct {
        fn run(r: *rec.Recorder, id: usize) void {
            for (0..2000) |i| {
                const a = addr(id * 100000 + i + 1);
                tsa_record_alloc(r, id, a, 64, 16);
                tsa_record_free(r, id, a, 64, 16);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Worker.run, .{ f.r, id });
    for (threads) |t| t.join();
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 16000), s.allocs);
    try testing.expectEqual(@as(u64, 16000), s.frees);
    try testing.expectEqual(@as(u64, 0), s.unknown_frees);
    try testing.expectEqual(@as(u64, 0), s.live_blocks);
    try testing.expectEqual(@as(u64, 8), s.threads);
}

test "null recorders are ignored" {
    tsa_record_alloc(null, 1, addr(1), 16, 16);
    tsa_record_free(null, 1, addr(1), 16, 16);
    tsa_record_phase(null, 1, 1);
    var s: rec.Summary = undefined;
    try testing.expectEqual(@as(c_int, 2), tsa_recorder_summary(null, &s, @sizeOf(rec.Summary)));
}

test "a moved block's old address reused before the move is recorded" {
    // Thread 1 reallocates X to Y. The allocator frees X inside realloc,
    // and thread 2 allocates X and records it before thread 1 records the
    // move. The move must still belong to thread 1's object.
    const f = try Fixture.init(4, 16, 16);
    defer f.deinit();
    tsa_record_alloc(f.r, 1, addr(1), 32, 16); // object 0 at X
    tsa_record_alloc(f.r, 2, addr(1), 48, 16); // object 1 at X, recorded first
    tsa_record_realloc(f.r, 1, addr(1), 32, addr(2), 64, 16);
    tsa_record_free(f.r, 2, addr(1), 48, 16);
    tsa_record_free(f.r, 1, addr(2), 64, 16);
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 0), s.unknown_frees);
    try testing.expectEqual(@as(u64, 0), s.transfers);
    try testing.expectEqual(@as(u64, 0), s.live_blocks);
    var buf: [rec.Recorder.header_bytes + 5 * 12]u8 = undefined;
    var written: usize = 0;
    try testing.expectEqual(@as(c_int, 0), tsa_recorder_export(f.r, &buf, buf.len, &written));
    // Objects are (owner thread index, number within that thread).
    const events = buf[rec.Recorder.header_bytes..];
    const objects = [_][2]u32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 0 }, .{ 1, 0 }, .{ 0, 0 } };
    for (objects, 0..) |want, i| {
        const got: [2]u32 = .{ events[i * 12 + 3], std.mem.readInt(u32, events[i * 12 + 4 ..][0..4], .little) };
        try testing.expectEqual(want, got);
    }
}

test "lifetimes count the allocating thread's own allocations" {
    const f = try Fixture.init(4, 64, 64);
    defer f.deinit();
    tsa_record_alloc(f.r, 1, addr(1), 16, 16);
    for (0..10) |i| tsa_record_alloc(f.r, 2, addr(100 + i), 16, 16); // not counted for thread 1
    for (0..5) |i| tsa_record_alloc(f.r, 1, addr(200 + i), 16, 16);
    tsa_record_free(f.r, 1, addr(1), 16, 16); // 5 later allocations: [4, 8)
    tsa_record_free(f.r, 1, addr(100), 16, 16); // thread 2's: 9 later, [8, 16)
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 1), s.lifetimes[2]);
    try testing.expectEqual(@as(u64, 1), s.lifetimes[3]);
    try testing.expectEqual(@as(u64, 1), s.transfers);
}

test "peaks across threads stay within the publish bound" {
    const f = try Fixture.init(4, 1, 1 << 12);
    defer f.deinit();
    // Two threads alternate 1000-byte allocations, so each lane holds up to
    // one publish batch the other cannot see.
    var true_peak: u64 = 0;
    for (0..1000) |i| {
        tsa_record_alloc(f.r, 1 + (i % 2), addr(i + 1), 1000, 16);
        true_peak = (i + 1) * 1000;
    }
    for (0..1000) |i| tsa_record_free(f.r, 1 + (i % 2), addr(i + 1), 1000, 16);
    const s = try f.summary();
    try testing.expectEqual(@as(u64, 0), s.live_bytes);
    try testing.expect(s.peak_live_bytes <= true_peak);
    try testing.expect(s.peak_live_bytes + rec.publish_bytes >= true_peak);
    try testing.expect(s.peak_live_blocks + rec.publish_blocks >= 1000);
}

test "every thread's events are exported in that thread's order" {
    const f = try Fixture.init(8, 1 << 14, 1 << 12);
    defer f.deinit();
    const Worker = struct {
        fn run(r: *rec.Recorder, id: usize) void {
            for (0..1000) |i| tsa_record_alloc(r, id + 1, addr(id * 10000 + i + 1), 32, 16);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Worker.run, .{ f.r, id });
    for (threads) |t| t.join();
    var need: usize = 0;
    _ = tsa_recorder_export(f.r, null, 0, &need);
    const buf = try testing.allocator.alloc(u8, need);
    defer testing.allocator.free(buf);
    var written: usize = 0;
    try testing.expectEqual(@as(c_int, 0), tsa_recorder_export(f.r, buf.ptr, buf.len, &written));
    const events = buf[rec.Recorder.header_bytes..written];
    try testing.expectEqual(@as(usize, 4000 * 12), events.len);
    var next: [4]u32 = @splat(0);
    var e: usize = 0;
    while (e < events.len) : (e += 12) {
        const lane = events[e + 1];
        try testing.expect(lane < 4);
        try testing.expectEqual(next[lane], std.mem.readInt(u32, events[e + 4 ..][0..4], .little));
        next[lane] += 1;
    }
    try testing.expectEqual([4]u32{ 1000, 1000, 1000, 1000 }, next);
}

test "threads beyond max_threads share the last lane without losing counts" {
    // Two lanes for eight threads: six share the second lane at once.
    const f = try Fixture.init(2, 1 << 15, 1 << 15);
    defer f.deinit();
    const Worker = struct {
        fn run(r: *rec.Recorder, id: usize) void {
            for (0..2000) |i| {
                const a = addr(id * 100000 + i + 1);
                tsa_record_alloc(r, id + 1, a, 64, 16);
                tsa_record_free(r, id + 1, a, 64, 16);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Worker.run, .{ f.r, id });
    for (threads) |t| t.join();
    const s = try f.summary();
    try testing.expectEqual([2]u64{ 16000, 16000 }, [2]u64{ s.allocs, s.frees });
    try testing.expectEqual([3]u64{ 0, 0, 0 }, [3]u64{ s.unknown_frees, s.live_blocks, s.transfers });
    try testing.expectEqual(@as(u64, 2), s.threads);
    try testing.expect(s.flags & rec.threads_full != 0);
    try testing.expectEqual(@as(u64, 32000), s.events + s.dropped_events);
}

test "releases and reallocations use the size recorded at allocation" {
    // An interposed free() knows no size: it passes 0.
    const f = try Fixture.init(4, 64, 64);
    defer f.deinit();
    tsa_record_alloc(f.r, 1, addr(1), 1000, 16);
    tsa_record_alloc(f.r, 1, addr(2), 3000, 16);
    tsa_record_realloc(f.r, 1, addr(2), 0, addr(3), 5000, 16);
    tsa_record_free(f.r, 1, addr(1), 0, 16);
    var s = try f.summary();
    try testing.expectEqual([2]u64{ 1, 5000 }, [2]u64{ s.live_blocks, s.live_bytes });
    try testing.expectEqual(@as(u64, 6000), s.peak_live_bytes);
    tsa_record_free(f.r, 1, addr(3), 0, 16);
    s = try f.summary();
    try testing.expectEqual([2]u64{ 0, 0 }, [2]u64{ s.live_blocks, s.live_bytes });
    // The logged release carries the recorded size.
    var buf: [rec.Recorder.header_bytes + 5 * 12]u8 = undefined;
    var written: usize = 0;
    try testing.expectEqual(@as(c_int, 0), tsa_recorder_export(f.r, &buf, buf.len, &written));
    try testing.expectEqual(@as(u32, 1000), std.mem.readInt(u32, buf[rec.Recorder.header_bytes + 3 * 12 + 8 ..][0..4], .little));
}

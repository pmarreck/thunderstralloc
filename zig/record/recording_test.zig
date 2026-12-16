//! The same behavior the Rust adapter's tests check, through the Zig adapter.

const std = @import("std");
const record = @import("recording.zig");
const testing = std.testing;

fn small(max: u64) record.Config {
    var config = record.default_config;
    config.max_events = max;
    config.max_live = max;
    return config;
}

test "invalid configurations are refused" {
    var wrong = record.default_config;
    wrong.abi_version += 1;
    try testing.expectError(error.Version, record.Recorder.init(testing.allocator, wrong));
    var zero = record.default_config;
    zero.max_threads = 0;
    try testing.expectError(error.Config, record.Recorder.init(testing.allocator, zero));
}

test "operations are recorded only while started" {
    // A fixed buffer resizes its last block in place, so the reallocation
    // below is deterministic.
    var buffer: [65536]u8 align(64) = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var recording: record.Recording = .init(fixed.allocator());
    const a = recording.allocator();
    var r = try record.Recorder.init(testing.allocator, small(64));
    defer r.deinit();

    const before = try a.alignedAlloc(u8, .@"8", 100);
    recording.start(&r);
    const wide = try a.alignedAlloc(u8, .@"64", 3000);
    const block = try a.alignedAlloc(u8, .@"8", 100);
    const grown = a.remap(block, 20000) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(block.ptr, grown.ptr);
    a.free(wide);
    a.free(before); // never recorded as allocated
    recording.stop();
    a.free(grown);

    const s = r.summary();
    try testing.expectEqual([4]u64{ 2, 2, 1, 1 }, [4]u64{ s.allocs, s.frees, s.reallocs, s.unknown_frees });
    try testing.expectEqual([2]u64{ 1, 20000 }, [2]u64{ s.live_blocks, s.live_bytes });
    try testing.expectEqual(@as(u64, 23000), s.peak_live_bytes);
    try testing.expectEqual([3]u64{ 1, 0, 1 }, [3]u64{ s.overaligned, s.large, s.threads });
    try testing.expectEqual(@as(u64, 2), s.sizes[6] + s.sizes[11]);
}

test "releases on another thread count as transfers" {
    var recording: record.Recording = .init(std.heap.page_allocator);
    const a = recording.allocator();
    var r = try record.Recorder.init(testing.allocator, small(64));
    defer r.deinit();
    recording.start(&r);
    const block = try a.alignedAlloc(u8, .@"16", 64);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(alloc: std.mem.Allocator, b: []align(16) u8) void {
            alloc.free(b);
        }
    }.run, .{ a, block });
    t.join();
    const s = r.summary();
    try testing.expectEqual([3]u64{ 1, 2, 0 }, [3]u64{ s.transfers, s.threads, s.live_blocks });
}

test "the export has the documented header" {
    var recording: record.Recording = .init(std.heap.page_allocator);
    const a = recording.allocator();
    var r = try record.Recorder.init(testing.allocator, small(64));
    defer r.deinit();
    recording.start(&r);
    r.phase(3);
    a.free(try a.alignedAlloc(u8, .@"16", 48));
    recording.stop();
    const out = try r.exportAlloc(testing.allocator);
    defer testing.allocator.free(out);
    const header = 16 + @sizeOf(record.Summary);
    try testing.expectEqual(header + 3 * 12, out.len);
    try testing.expectEqualStrings("TSA1", out[0..4]);
    try testing.expectEqual(@as(u32, header), std.mem.readInt(u32, out[8..12], .little));
    // Events: phase 3, alloc of object 0 (48 bytes, align 2^4), its release.
    const e = out[header..];
    try testing.expectEqualSlices(u8, &.{ 4, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0 }, e[0..12]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 4, 0, 0, 0, 0, 0, 48, 0, 0, 0 }, e[12..24]);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 4, 0, 0, 0, 0, 0, 48, 0, 0, 0 }, e[24..36]);
}

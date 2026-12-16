//! Replays an advisor program (TSR1, advisor/README.md) through one
//! subject with one allocator per recorded thread, timing the part to
//! choose on and the held-out part separately in thread CPU time.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Op = struct { op: u8, thread: u8, align_log2: u8, slot: u32, size: u32 };
pub const Program = struct { threads: u32, slots: u32, split: u32, ops: []Op };

const alloc_op = 1;
const free_op = 2;
const realloc_op = 3;

pub fn parse(gpa: Allocator, bytes: []const u8) !Program {
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..4], "TSR1")) return error.BadProgram;
    const word = struct {
        fn at(b: []const u8, i: usize) u32 {
            return std.mem.readInt(u32, b[i..][0..4], .little);
        }
    }.at;
    if (word(bytes, 4) != 1) return error.BadProgramVersion;
    const threads, const slots, const count, const split = .{ word(bytes, 8), word(bytes, 12), word(bytes, 16), word(bytes, 20) };
    if (threads < 1 or threads > 256 or split > count or bytes.len != 24 + @as(usize, count) * 12) return error.BadProgram;
    const ops = try gpa.alloc(Op, count);
    errdefer gpa.free(ops);
    for (ops, 0..) |*o, i| {
        const b = bytes[24 + i * 12 ..][0..12];
        o.* = .{ .op = b[0], .thread = b[1], .align_log2 = b[2], .slot = word(b, 4), .size = word(b, 8) };
        if (o.op < alloc_op or o.op > realloc_op or o.thread >= threads or o.slot >= slots or o.align_log2 > 20) return error.BadProgram;
    }
    return .{ .threads = threads, .slots = slots, .split = split, .ops = ops };
}

pub const Part = struct { ops: u64 = 0, cpu_ns: u64 = 0 };
pub const Timing = struct { choose: Part = .{}, validate: Part = .{} };

fn threadCpuNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) @panic("thread CPU clock failed");
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// A slot's marker fills its block's first word, or its first byte when
/// the block is shorter than a word. Programs usually write a pointer-sized
/// field first. A one-byte marker made every allocator that keeps a free
/// list in a block's first word pay a failed store-to-load forward when it
/// reused the block, which real programs rarely cause.
fn mark(slot: u32) u64 {
    return @as(u64, slot) *% 0x9e3779b97f4a7c15 +% 7;
}

fn stamp(b: []u8, slot: u32) void {
    if (b.len >= 8) std.mem.writeInt(u64, b[0..8], mark(slot), .little) else b[0] = @truncate(mark(slot));
}

/// Whether the first `len` bytes of `b` still hold the slot's marker (a
/// word, or a byte when `len` is shorter than a word).
fn marked(b: []const u8, len: usize, slot: u32) bool {
    if (len >= 8) return std.mem.readInt(u64, b[0..8], .little) == mark(slot);
    return b[0] == @as(u8, @truncate(mark(slot)));
}

/// Replay `p` once untimed, then `passes` times timed. A slot's block is
/// marked on allocation and checked on release, so a subject that hands
/// out overlapping blocks fails loudly.
pub fn replay(gpa: Allocator, p: Program, allocators: []const Allocator, passes: usize) !Timing {
    std.debug.assert(allocators.len == p.threads);
    const blocks = try gpa.alloc([]u8, p.slots);
    defer gpa.free(blocks);
    const aligns = try gpa.alloc(Alignment, p.slots);
    defer gpa.free(aligns);
    var t: Timing = .{};
    for (0..passes + 1) |pass| {
        const timed = pass > 0;
        var begin = threadCpuNs();
        for (p.ops, 0..) |o, i| {
            if (i == p.split) {
                const now = threadCpuNs();
                if (timed) t.choose.cpu_ns += now - begin;
                begin = now;
            }
            const a = allocators[o.thread];
            const len = @max(o.size, 1);
            switch (o.op) {
                alloc_op => {
                    const al: Alignment = @enumFromInt(o.align_log2);
                    const q = a.rawAlloc(len, al, 0) orelse return error.OutOfMemory;
                    blocks[o.slot] = q[0..len];
                    aligns[o.slot] = al;
                    stamp(q[0..len], o.slot);
                },
                free_op => {
                    const b = blocks[o.slot];
                    if (!marked(b, b.len, o.slot)) @panic("block contents changed while live");
                    a.rawFree(b, aligns[o.slot], 0);
                },
                else => {
                    const b = blocks[o.slot];
                    const al = aligns[o.slot];
                    if (!marked(b, b.len, o.slot)) @panic("block contents changed while live");
                    const q = a.rawRemap(b, al, len, 0) orelse moved: {
                        const fresh = a.rawAlloc(len, al, 0) orelse return error.OutOfMemory;
                        @memcpy(fresh[0..@min(b.len, len)], b[0..@min(b.len, len)]);
                        a.rawFree(b, al, 0);
                        break :moved fresh;
                    };
                    // The preserved prefix keeps the marker; then mark the
                    // block for its new size.
                    if (!marked(q[0..len], @min(b.len, len), o.slot)) @panic("reallocation lost the block's contents");
                    blocks[o.slot] = q[0..len];
                    stamp(q[0..len], o.slot);
                },
            }
        }
        const now = threadCpuNs();
        if (timed) {
            if (p.split < p.ops.len) t.validate.cpu_ns += now - begin else t.choose.cpu_ns += now - begin;
            t.choose.ops += p.split;
            t.validate.ops += p.ops.len - p.split;
        }
    }
    return t;
}

test "a program parses and replays through a general allocator" {
    // alloc slot 0 (48), alloc slot 1 (16), realloc slot 0 (200), free 1, free 0.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    const w = struct {
        fn put(l: *std.ArrayList(u8), v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .little);
            try l.appendSlice(std.testing.allocator, &b);
        }
    }.put;
    try bytes.appendSlice(std.testing.allocator, "TSR1");
    for ([_]u32{ 1, 2, 2, 5, 3 }) |v| try w(&bytes, v);
    for ([_][4]u32{ .{ 1, 0, 0, 48 }, .{ 1, 1, 1, 16 }, .{ 3, 0, 0, 200 }, .{ 2, 1, 1, 16 }, .{ 2, 0, 0, 200 } }) |o| {
        try bytes.appendSlice(std.testing.allocator, &.{ @intCast(o[0]), @intCast(o[1]), 4, 0 });
        try w(&bytes, o[2]);
        try w(&bytes, o[3]);
    }
    const p = try parse(std.testing.allocator, bytes.items);
    defer std.testing.allocator.free(p.ops);
    try std.testing.expectEqual(@as(u32, 3), p.split);
    const t = try replay(std.testing.allocator, p, &.{ std.testing.allocator, std.testing.allocator }, 2);
    try std.testing.expectEqual(@as(u64, 6), t.choose.ops);
    try std.testing.expectEqual(@as(u64, 4), t.validate.ops);
    try std.testing.expectError(error.BadProgram, parse(std.testing.allocator, bytes.items[0 .. bytes.items.len - 1]));
}

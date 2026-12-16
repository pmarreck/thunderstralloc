//! Parser for the shared scenario format described in contract/README.md.

const std = @import("std");
const tsa = @import("thunderstralloc");

pub const Key = enum {
    hits,
    misses,
    passthrough,
    released,
    idle_blocks,
    idle_bytes,
    peak_idle_bytes,
    backing_allocs,
    backing_frees,
    backing_live_blocks,
    backing_live_bytes,

    /// True for counters that belong to the whole process, not one cache.
    pub fn isBacking(k: Key) bool {
        return switch (k) {
            .backing_allocs, .backing_frees, .backing_live_blocks, .backing_live_bytes => true,
            .hits, .misses, .passthrough, .released, .idle_blocks, .idle_bytes, .peak_idle_bytes => false,
        };
    }
};

pub const Pair = struct { key: Key, value: u64 };

pub const Target = union(enum) { main, pool, worker: []const u8 };

pub const Op = union(enum) {
    alloc: struct { name: []const u8, size: usize, alignment: usize, fails: bool },
    free: []const u8,
    realloc: struct { name: []const u8, size: usize, fails: bool },
    trim,
    expect: []const Pair,
    fail: u32,
    worker: []const u8,
    exit: []const u8,
    same: [2][]const u8,
    differ: [2][]const u8,
    moved: []const u8,
    stayed: []const u8,
};

pub const Step = struct { line: usize, target: Target, op: Op };

pub const Scenario = struct { policy: tsa.Policy, steps: []const Step };

/// Parse failures carry a message in `Diagnostic`.
pub const Diagnostic = struct { line: usize = 0, message: []const u8 = "" };

const Error = error{ Invalid, OutOfMemory };

const presets = .{ "native", "last_block", "pow1", "pow64", "powcap", "quarter64", "quartercap", "fib64", "hybrid" };

fn fail(d: *Diagnostic, message: []const u8) Error {
    d.message = message;
    return error.Invalid;
}

fn number(comptime T: type, s: []const u8, d: *Diagnostic) Error!T {
    return std.fmt.parseInt(T, s, 10) catch fail(d, "expected a number");
}

fn preset(name: []const u8) ?tsa.Policy {
    inline for (presets) |p| {
        if (std.mem.eql(u8, name, p)) return @field(tsa.Policy, p);
    }
    return null;
}

fn parsePolicy(tokens: []const []const u8, d: *Diagnostic) Error!tsa.Policy {
    if (tokens.len == 0) return fail(d, "policy needs a preset");
    var p = preset(tokens[0]) orelse return fail(d, "unknown policy");
    for (tokens[1..]) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return fail(d, "expected KEY=VALUE");
        const k = kv[0..eq];
        const v = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "spacing")) {
            p.spacing = std.meta.stringToEnum(tsa.Spacing, v) orelse return fail(d, "unknown spacing");
        } else if (std.mem.eql(u8, k, "blocks")) {
            p.blocks_per_class = try number(u16, v, d);
        } else if (std.mem.eql(u8, k, "class_bytes")) {
            p.bytes_per_class = try number(usize, v, d);
        } else if (std.mem.eql(u8, k, "last")) {
            p.last = try number(u8, v, d) != 0;
        } else if (std.mem.eql(u8, k, "max_size")) {
            p.max_size = try number(usize, v, d);
        } else if (std.mem.eql(u8, k, "idle_bytes")) {
            p.max_idle_bytes = try number(usize, v, d);
        } else return fail(d, "unknown policy key");
    }
    return p;
}

fn arity(tokens: []const []const u8, n: usize, d: *Diagnostic) Error!void {
    if (tokens.len != n) return fail(d, "wrong number of arguments");
}

fn parseOp(arena: std.mem.Allocator, t: []const []const u8, d: *Diagnostic) Error!Op {
    const verb = t[0];
    if (std.mem.eql(u8, verb, "alloc")) {
        if (t.len < 3) return fail(d, "alloc needs a name and a size");
        const size = try number(usize, t[2], d);
        if (size == 0) return fail(d, "sizes must be positive");
        var alignment: usize = 16;
        var fails = false;
        for (t[3..]) |opt| {
            if (std.mem.startsWith(u8, opt, "align=")) {
                alignment = try number(usize, opt[6..], d);
            } else if (std.mem.eql(u8, opt, "fails")) {
                fails = true;
            } else return fail(d, "unexpected alloc option");
        }
        if (!std.math.isPowerOfTwo(alignment)) return fail(d, "alignment must be a power of two");
        return .{ .alloc = .{ .name = t[1], .size = size, .alignment = alignment, .fails = fails } };
    }
    if (std.mem.eql(u8, verb, "realloc")) {
        if (t.len < 3 or t.len > 4) return fail(d, "realloc takes a name, a size and optionally fails");
        const size = try number(usize, t[2], d);
        if (size == 0) return fail(d, "sizes must be positive");
        if (t.len == 4 and !std.mem.eql(u8, t[3], "fails")) return fail(d, "unexpected realloc option");
        return .{ .realloc = .{ .name = t[1], .size = size, .fails = t.len == 4 } };
    }
    if (std.mem.eql(u8, verb, "free")) {
        try arity(t, 2, d);
        return .{ .free = t[1] };
    }
    if (std.mem.eql(u8, verb, "trim")) {
        try arity(t, 1, d);
        return .trim;
    }
    if (std.mem.eql(u8, verb, "expect")) {
        if (t.len < 2) return fail(d, "expect needs at least one KEY=VALUE");
        const pairs = try arena.alloc(Pair, t.len - 1);
        for (t[1..], pairs) |kv, *pair| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return fail(d, "expected KEY=VALUE");
            pair.* = .{
                .key = std.meta.stringToEnum(Key, kv[0..eq]) orelse return fail(d, "unknown key"),
                .value = try number(u64, kv[eq + 1 ..], d),
            };
        }
        return .{ .expect = pairs };
    }
    if (std.mem.eql(u8, verb, "fail")) {
        try arity(t, 2, d);
        return .{ .fail = try number(u32, t[1], d) };
    }
    if (std.mem.eql(u8, verb, "worker")) {
        try arity(t, 2, d);
        return .{ .worker = t[1] };
    }
    if (std.mem.eql(u8, verb, "exit")) {
        try arity(t, 2, d);
        return .{ .exit = t[1] };
    }
    if (std.mem.eql(u8, verb, "same") or std.mem.eql(u8, verb, "differ")) {
        try arity(t, 3, d);
        const pair: [2][]const u8 = .{ t[1], t[2] };
        return if (verb[0] == 's') .{ .same = pair } else .{ .differ = pair };
    }
    if (std.mem.eql(u8, verb, "moved")) {
        try arity(t, 2, d);
        return .{ .moved = t[1] };
    }
    if (std.mem.eql(u8, verb, "stayed")) {
        try arity(t, 2, d);
        return .{ .stayed = t[1] };
    }
    return fail(d, "unknown step");
}

fn allowed(target: Target, op: Op) bool {
    return switch (target) {
        .main => true,
        .pool => switch (op) {
            .alloc, .free, .realloc => true,
            else => false,
        },
        .worker => switch (op) {
            .alloc, .free, .realloc, .trim => true,
            .expect => |pairs| for (pairs) |p| {
                if (p.key.isBacking()) break false;
            } else true,
            else => false,
        },
    };
}

/// Parse `text`. Slices in the result point into `text` and `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8, d: *Diagnostic) Error!Scenario {
    var policy: ?tsa.Policy = null;
    var steps: std.ArrayList(Step) = .empty;
    var tokens: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line: usize = 0;
    while (lines.next()) |raw| {
        line += 1;
        d.line = line;
        const content = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        tokens.clearRetainingCapacity();
        var it = std.mem.tokenizeAny(u8, content, " \t\r");
        while (it.next()) |tok| try tokens.append(arena, tok);
        const t = tokens.items;
        if (t.len == 0) continue;
        if (std.mem.eql(u8, t[0], "policy")) {
            if (policy != null or steps.items.len != 0) return fail(d, "policy must be the first step, once");
            policy = try parsePolicy(t[1..], d);
            continue;
        }
        if (policy == null) return fail(d, "policy must be the first step");
        var target: Target = .main;
        var rest = t;
        if (std.mem.eql(u8, t[0], "pool")) {
            target = .pool;
            rest = t[1..];
        } else if (std.mem.eql(u8, t[0], "on") and t.len > 2) {
            target = .{ .worker = t[1] };
            rest = t[2..];
        }
        if (rest.len == 0) return fail(d, "missing operation");
        const op = try parseOp(arena, rest, d);
        if (!allowed(target, op)) return fail(d, "operation not available for this target");
        try steps.append(arena, .{ .line = line, .target = target, .op = op });
    }
    d.line = 0;
    return .{ .policy = policy orelse return fail(d, "missing policy"), .steps = steps.items };
}

test "parses targets, options and comments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{};
    const s = try parse(arena.allocator(), "policy quarter64 blocks=2\non w alloc a 64 align=8 fails # c\npool free a\nexpect hits=1\n", &d);
    try std.testing.expectEqual(@as(u16, 2), s.policy.blocks_per_class);
    try std.testing.expectEqualStrings("w", s.steps[0].target.worker);
    try std.testing.expectEqual(@as(usize, 8), s.steps[0].op.alloc.alignment);
    try std.testing.expect(s.steps[0].op.alloc.fails);
    try std.testing.expect(s.steps[1].target == .pool);
    try std.testing.expectEqual(Key.hits, s.steps[2].op.expect[0].key);
}

test "rejects malformed steps" {
    const bad = [_][]const u8{
        "alloc a 1\n",
        "policy nope\n",
        "policy native\npolicy native\n",
        "policy native\nalloc a 0\n",
        "policy native\nalloc a 8 align=3\n",
        "policy native\nexpect bogus=1\n",
        "policy native\npool trim\n",
        "policy native\non w expect backing_allocs=1\n",
        "policy native\nfree\n",
        "policy native\nwiggle\n",
    };
    for (bad) |text| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var d: Diagnostic = .{};
        try std.testing.expectError(error.Invalid, parse(arena.allocator(), text, &d));
    }
}

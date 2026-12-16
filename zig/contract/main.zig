//! Runs shared contract scenarios against the public Zig API.
//!
//! Usage: thunderstralloc-contract-zig FILE...
//!
//! `.scn` files are scenarios; `.vectors` files are Fibonacci buddy replay
//! vectors.

const std = @import("std");
const scenario = @import("scenario.zig");
const run = @import("run.zig");
const vectors = @import("vectors.zig");

test {
    _ = scenario;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    if (args.len < 2) {
        try out.writeAll("usage: thunderstralloc-contract-zig SCENARIO.scn...\n");
        try out.flush();
        std.process.exit(2);
    }
    var failed: usize = 0;
    for (args[1..]) |path| {
        std.debug.print("running {s}\n", .{path});
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena.allocator(), .limited(1 << 20)) catch |e| {
            try out.print("FAIL {s}: {t}\n", .{ path, e });
            failed += 1;
            continue;
        };
        if (std.mem.endsWith(u8, path, ".vectors")) {
            var msg_buf: [256]u8 = undefined;
            if (try vectors.run(gpa, text, out, &msg_buf)) |msg| {
                try out.print("FAIL {s}: {s}\n", .{ path, msg });
                failed += 1;
            } else try out.print("ok {s}\n", .{path});
            continue;
        }
        var d: scenario.Diagnostic = .{};
        const s = scenario.parse(arena.allocator(), text, &d) catch {
            try out.print("FAIL {s}: line {d}: {s}\n", .{ path, d.line, d.message });
            failed += 1;
            continue;
        };
        var line: usize = 0;
        var message: [256]u8 = @splat(0);
        run.run(gpa, s, &line, &message) catch {
            const text_end = std.mem.indexOfScalar(u8, &message, 0) orelse message.len;
            try out.print("FAIL {s}: line {d}: {s}\n", .{ path, line, message[0..text_end] });
            try out.flush();
            failed += 1;
            continue;
        };
        try out.print("ok {s}\n", .{path});
    }
    try out.print("zig: {d} passed, {d} failed\n", .{ args.len - 1 - failed, failed });
    try out.flush();
    if (failed != 0) std.process.exit(1);
}

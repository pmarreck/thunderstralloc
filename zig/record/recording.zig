//! Opt-in allocation recording for Zig programs.
//!
//! `Recording` wraps any `std.mem.Allocator` and reports each operation to
//! a `Recorder` through the thunderstralloc analysis C interface
//! (include/thunderstralloc_analysis.h), translated from the header. This
//! module never imports the recorder's Zig source. Recording is off until
//! `start`, and recording itself never allocates.

const std = @import("std");
const c = @import("tsa_c");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Config = c.tsa_config;
pub const Summary = c.tsa_summary;
pub const abi_version: u32 = c.TSA_ABI_VERSION;
pub const log_full: u32 = c.TSA_LOG_FULL;
pub const live_full: u32 = c.TSA_LIVE_FULL;
pub const threads_full: u32 = c.TSA_THREADS_FULL;

/// 64 threads, a million events (12 MiB) and a million live blocks.
pub const default_config: Config = .{ .abi_version = abi_version, .max_threads = 64, .max_events = 1 << 20, .max_live = 1 << 20 };

pub const Error = error{ Version, Config, OutOfMemory };

/// A recorder and the memory it lives in.
pub const Recorder = struct {
    raw: *c.tsa_recorder,
    memory: []u8,
    alignment: Alignment,
    backing: Allocator,

    /// Create a recorder in memory from `backing`, which must not be an
    /// allocator that records into it.
    pub fn init(backing: Allocator, config: Config) Error!Recorder {
        const n = c.tsa_recorder_bytes(&config);
        if (n == 0) return if (config.abi_version != abi_version) error.Version else error.Config;
        // The alignment is the library's to choose, so it is known only now.
        const alignment: Alignment = .fromByteUnits(c.tsa_recorder_align());
        const memory = (backing.rawAlloc(n, alignment, @returnAddress()) orelse return error.OutOfMemory)[0..n];
        var raw: ?*c.tsa_recorder = null;
        const status = c.tsa_recorder_init(&config, memory.ptr, memory.len, &raw);
        if (status == c.TSA_OK) return .{ .raw = raw.?, .memory = memory, .alignment = alignment, .backing = backing };
        backing.rawFree(memory, alignment, @returnAddress());
        return switch (status) {
            c.TSA_ERR_CONFIG => error.Config,
            c.TSA_ERR_MEMORY => error.OutOfMemory,
            // TSA_ERR_VERSION, or a code this interface does not define.
            else => error.Version,
        };
    }

    /// Stop every `Recording` that uses this recorder first.
    pub fn deinit(self: *Recorder) void {
        self.backing.rawFree(self.memory, self.alignment, @returnAddress());
        self.* = undefined;
    }

    pub fn summary(self: *const Recorder) Summary {
        var s: Summary = undefined;
        const status = c.tsa_recorder_summary(self.raw, &s, @sizeOf(Summary));
        if (status != c.TSA_OK) @panic("the recorder library disagrees about the summary layout");
        return s;
    }

    /// Mark the start of an application phase.
    pub fn phase(self: *const Recorder, number: u32) void {
        c.tsa_record_phase(self.raw, threadToken(), number);
    }

    /// The TSA1 export (docs/TRACE_FORMAT.md), in memory from `gpa`.
    pub fn exportAlloc(self: *const Recorder, gpa: Allocator) Allocator.Error![]u8 {
        var need: usize = 0;
        while (true) {
            // Allocating the buffer can itself be recorded, so leave room.
            const buf = try gpa.alloc(u8, need + 4096);
            var written: usize = 0;
            if (c.tsa_recorder_export(self.raw, buf.ptr, buf.len, &written) == c.TSA_OK) {
                if (gpa.remap(buf, written)) |kept| return kept;
                defer gpa.free(buf);
                return gpa.dupe(u8, buf[0..written]);
            }
            gpa.free(buf);
            need = written;
        }
    }
};

fn threadToken() u64 {
    return @intCast(std.Thread.getCurrentId());
}

/// An allocator that forwards to `child` and records each operation while a
/// recorder is attached.
pub const Recording = struct {
    child: Allocator,
    recorder: std.atomic.Value(?*c.tsa_recorder) = .init(null),

    pub fn init(child: Allocator) Recording {
        return .{ .child = child };
    }

    /// Record from now on into `recorder`, which must outlive the recording.
    pub fn start(self: *Recording, recorder: *const Recorder) void {
        self.recorder.store(recorder.raw, .release);
    }

    /// Stop recording. Blocks allocated before and released after are
    /// counted as never released.
    pub fn stop(self: *Recording) void {
        self.recorder.store(null, .release);
    }

    pub fn allocator(self: *Recording) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn active(ctx: *anyopaque) struct { *Recording, ?*c.tsa_recorder } {
        const self: *Recording = @ptrCast(@alignCast(ctx));
        return .{ self, self.recorder.load(.acquire) };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self, const r = active(ctx);
        const p = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (r) |rec| c.tsa_record_alloc(rec, threadToken(), p, len, alignment.toByteUnits());
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self, const r = active(ctx);
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (r) |rec| c.tsa_record_realloc(rec, threadToken(), memory.ptr, memory.len, memory.ptr, new_len, alignment.toByteUnits());
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self, const r = active(ctx);
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        // If the block moved, the old address may already be reused; the
        // recorder matches the oldest entry for it (see the header).
        if (r) |rec| c.tsa_record_realloc(rec, threadToken(), memory.ptr, memory.len, p, new_len, alignment.toByteUnits());
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self, const r = active(ctx);
        // Record before releasing, so the address cannot be reused first.
        if (r) |rec| c.tsa_record_free(rec, threadToken(), memory.ptr, memory.len, alignment.toByteUnits());
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test {
    _ = @import("recording_test.zig");
}

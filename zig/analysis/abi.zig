//! C exports for include/thunderstralloc_analysis.h. No Zig error or panic
//! crosses this boundary: invalid input returns a result code, and null
//! recorder pointers are ignored.

const std = @import("std");
const rec = @import("recorder.zig");

const Recorder = rec.Recorder;

export fn tsa_recorder_bytes(config: ?*const rec.Config) usize {
    const c = config orelse return 0;
    return rec.bytesFor(c.*);
}

export fn tsa_recorder_align() usize {
    return rec.memory_align;
}

export fn tsa_recorder_init(config: ?*const rec.Config, memory: ?*anyopaque, memory_len: usize, out: ?*?*Recorder) c_int {
    const c = config orelse return rec.err_config;
    const o = out orelse return rec.err_config;
    // Version first: a caller built for another version may differ in
    // everything else.
    if (c.abi_version != rec.abi_version) return rec.err_version;
    if (rec.bytesFor(c.*) == 0) return rec.err_config;
    const m = memory orelse return rec.err_memory;
    if (@intFromPtr(m) % rec.memory_align != 0) return rec.err_memory;
    const bytes: [*]align(rec.memory_align) u8 = @ptrCast(@alignCast(m));
    o.* = Recorder.init(c.*, bytes[0..memory_len]) catch |e| return switch (e) {
        error.Version => rec.err_version,
        error.Config => rec.err_config,
        error.Memory => rec.err_memory,
    };
    return rec.ok;
}

export fn tsa_record_alloc(r: ?*Recorder, thread: u64, ptr: ?*const anyopaque, size: usize, alignment: usize) void {
    (r orelse return).alloc(thread, @intFromPtr(ptr), size, alignment);
}

export fn tsa_record_free(r: ?*Recorder, thread: u64, ptr: ?*const anyopaque, size: usize, alignment: usize) void {
    (r orelse return).free(thread, @intFromPtr(ptr), size, alignment);
}

export fn tsa_record_realloc(r: ?*Recorder, thread: u64, old: ?*const anyopaque, old_size: usize, new: ?*const anyopaque, new_size: usize, alignment: usize) void {
    (r orelse return).realloc(thread, @intFromPtr(old), old_size, @intFromPtr(new), new_size, alignment);
}

export fn tsa_record_phase(r: ?*Recorder, thread: u64, phase: u32) void {
    (r orelse return).phase(thread, phase);
}

export fn tsa_recorder_summary(r: ?*Recorder, out: ?*rec.Summary, out_size: usize) c_int {
    const recorder = r orelse return rec.err_config;
    const o = out orelse return rec.err_config;
    if (out_size != @sizeOf(rec.Summary)) return rec.err_version;
    o.* = recorder.snapshot();
    return rec.ok;
}

export fn tsa_recorder_export(r: ?*Recorder, buf: ?[*]u8, buf_len: usize, written: ?*usize) c_int {
    const recorder = r orelse return rec.err_config;
    const w = written orelse return rec.err_config;
    w.* = recorder.exportBytes();
    const b = buf orelse return rec.err_space;
    if (buf_len < w.*) return rec.err_space;
    w.* = recorder.exportTo(b[0..buf_len]) catch {
        // Events arrived since the size was read.
        w.* = recorder.exportBytes();
        return rec.err_space;
    };
    return rec.ok;
}

test {
    _ = @import("recorder_test.zig");
}

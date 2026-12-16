//! Allocation recorder behind include/thunderstralloc_analysis.h.
//!
//! All state lives in memory the host supplies: a header, a table of thread
//! tokens, the event log and an open-addressing table from live block
//! addresses to object numbers. Nothing here allocates. Addresses never
//! reach the event log or the export.

const std = @import("std");

pub const abi_version: u32 = 1;

pub const ok: c_int = 0;
pub const err_version: c_int = 1;
pub const err_config: c_int = 2;
pub const err_memory: c_int = 3;
pub const err_space: c_int = 4;

pub const log_full: u32 = 1;
pub const live_full: u32 = 2;
pub const threads_full: u32 = 4;

pub const Config = extern struct {
    abi_version: u32,
    max_threads: u32,
    max_events: u64,
    max_live: u64,
};

pub const lifetime_buckets = 32;
pub const size_buckets = 64;

/// Mirrors tsa_summary field for field.
pub const Summary = extern struct {
    abi_version: u32 = abi_version,
    flags: u32 = 0,
    allocs: u64 = 0,
    frees: u64 = 0,
    reallocs: u64 = 0,
    phases: u64 = 0,
    unknown_frees: u64 = 0,
    untracked_allocs: u64 = 0,
    live_blocks: u64 = 0,
    live_bytes: u64 = 0,
    peak_live_blocks: u64 = 0,
    peak_live_bytes: u64 = 0,
    transfers: u64 = 0,
    threads: u64 = 0,
    overaligned: u64 = 0,
    large: u64 = 0,
    events: u64 = 0,
    dropped_events: u64 = 0,
    lifetimes: [lifetime_buckets]u64 = @splat(0),
    sizes: [size_buckets]u64 = @splat(0),
};

pub const Op = enum(u8) { alloc = 1, free = 2, realloc = 3, phase = 4 };

/// One log entry, 12 bytes. For `phase`, `object` holds the phase number.
pub const Event = extern struct {
    op: u8,
    thread: u8,
    align_log2: u8,
    flags: u8 = 0,
    object: u32,
    size: u32,
};

const Entry = extern struct {
    key: usize, // 0 marks an empty slot
    object: u32,
    thread: u8,
    _pad: [3]u8 = @splat(0),
    birth: u64,
};

pub const memory_align = 16;

const Layout = struct { threads: usize, events: usize, table: usize, table_cap: usize, total: usize };

fn layout(c: Config) ?Layout {
    if (c.max_threads < 1 or c.max_threads > 255) return null;
    if (c.max_events < 1 or c.max_events > 1 << 31) return null;
    if (c.max_live < 1 or c.max_live > 1 << 28) return null;
    const table_cap = std.math.ceilPowerOfTwo(usize, @intCast(c.max_live * 2)) catch return null;
    var off = std.mem.alignForward(usize, @sizeOf(Recorder), @alignOf(u64));
    const threads = off;
    off = std.mem.alignForward(usize, off + c.max_threads * @sizeOf(u64), @alignOf(Event));
    const events = off;
    off = std.mem.alignForward(usize, off + @as(usize, @intCast(c.max_events)) * @sizeOf(Event), @alignOf(Entry));
    const table = off;
    off += table_cap * @sizeOf(Entry);
    return .{ .threads = threads, .events = events, .table = table, .table_cap = table_cap, .total = off };
}

/// Bytes needed for `c`, or 0 when it is invalid.
pub fn bytesFor(c: Config) usize {
    if (c.abi_version != abi_version) return 0;
    const l = layout(c) orelse return 0;
    return l.total;
}

fn bucket(x: u64, n: usize) usize {
    if (x == 0) return 0;
    return @min(63 - @clz(x), n - 1);
}

pub const Recorder = struct {
    lock: std.atomic.Mutex = .unlocked,
    max_live: u64,
    threads: []u64,
    thread_count: u32 = 0,
    events: []Event,
    table: []Entry,
    next_object: u32 = 0,
    seq: u64 = 0,
    summary: Summary = .{},

    pub fn init(c: Config, memory: []align(memory_align) u8) error{ Version, Config, Memory }!*Recorder {
        if (c.abi_version != abi_version) return error.Version;
        const l = layout(c) orelse return error.Config;
        if (memory.len < l.total) return error.Memory;
        const r: *Recorder = @ptrCast(memory.ptr);
        const table: [*]Entry = @ptrCast(@alignCast(memory.ptr + l.table));
        r.* = .{
            .max_live = c.max_live,
            .threads = @as([*]u64, @ptrCast(@alignCast(memory.ptr + l.threads)))[0..c.max_threads],
            .events = @as([*]Event, @ptrCast(@alignCast(memory.ptr + l.events)))[0..@intCast(c.max_events)],
            .table = table[0..l.table_cap],
        };
        @memset(r.table, .{ .key = 0, .object = 0, .thread = 0, .birth = 0 });
        return r;
    }

    fn acquire(self: *Recorder) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn threadIndex(self: *Recorder, token: u64) u8 {
        for (self.threads[0..self.thread_count], 0..) |t, i| if (t == token) return @intCast(i);
        if (self.thread_count < self.threads.len) {
            self.threads[self.thread_count] = token;
            self.thread_count += 1;
            self.summary.threads += 1;
            return @intCast(self.thread_count - 1);
        }
        self.summary.flags |= threads_full;
        return @intCast(self.threads.len - 1);
    }

    fn log(self: *Recorder, e: Event) void {
        if (self.summary.events < self.events.len) {
            self.events[self.summary.events] = e;
            self.summary.events += 1;
        } else {
            self.summary.dropped_events += 1;
            self.summary.flags |= log_full;
        }
    }

    fn slot(self: *const Recorder, key: usize) usize {
        const h = (key >> 4) *% 0x9E3779B97F4A7C15;
        return @intCast(h & (self.table.len - 1));
    }

    /// The oldest live entry for `key`. Linear probing places a later
    /// entry with the same key after an earlier one, since no empty slot
    /// lies between an entry and its home, and backward-shift deletion
    /// keeps that order; so the first match is the oldest. See the header
    /// for why two live entries can share an address.
    fn find(self: *const Recorder, key: usize) ?usize {
        var i = self.slot(key);
        while (self.table[i].key != 0) : (i = (i + 1) & (self.table.len - 1)) {
            if (self.table[i].key == key) return i;
        }
        return null;
    }

    fn insert(self: *Recorder, e: Entry) bool {
        if (self.summary.live_blocks >= self.max_live) return false;
        var i = self.slot(e.key);
        while (self.table[i].key != 0) i = (i + 1) & (self.table.len - 1);
        self.table[i] = e;
        return true;
    }

    /// Remove slot `i`, shifting later entries of the probe run back so
    /// lookups never stop early.
    fn remove(self: *Recorder, start: usize) void {
        const mask = self.table.len - 1;
        var hole = start;
        var j = (start + 1) & mask;
        while (self.table[j].key != 0) : (j = (j + 1) & mask) {
            const home = self.slot(self.table[j].key);
            // Move j into the hole unless its home lies cyclically in (hole, j].
            const between = if (hole <= j) (home > hole and home <= j) else (home > hole or home <= j);
            if (!between) {
                self.table[hole] = self.table[j];
                hole = j;
            }
        }
        self.table[hole].key = 0;
    }

    fn grow(self: *Recorder, bytes: u64) void {
        self.summary.live_blocks += 1;
        self.summary.live_bytes += bytes;
        self.summary.peak_live_blocks = @max(self.summary.peak_live_blocks, self.summary.live_blocks);
        self.summary.peak_live_bytes = @max(self.summary.peak_live_bytes, self.summary.live_bytes);
    }

    fn sizeField(size: usize) u32 {
        return @intCast(@min(size, std.math.maxInt(u32)));
    }

    fn alignLog2(alignment: usize) u8 {
        return if (alignment <= 1) 0 else @intCast(std.math.log2_int(usize, alignment));
    }

    fn newObject(self: *Recorder, t: u8, ptr: usize, size: usize, alignment: usize) void {
        const object = self.next_object;
        self.next_object +%= 1;
        self.seq += 1;
        if (ptr != 0 and self.insert(.{ .key = ptr, .object = object, .thread = t, .birth = self.seq })) {
            self.grow(size);
        } else {
            self.summary.untracked_allocs += 1;
            self.summary.flags |= live_full;
        }
        self.log(.{ .op = @intFromEnum(Op.alloc), .thread = t, .align_log2 = alignLog2(alignment), .object = object, .size = sizeField(size) });
    }

    pub fn alloc(self: *Recorder, thread: u64, ptr: usize, size: usize, alignment: usize) void {
        self.acquire();
        defer self.lock.unlock();
        self.summary.allocs += 1;
        self.summary.sizes[bucket(size, size_buckets)] += 1;
        if (alignment > 16) self.summary.overaligned += 1;
        if (size > 16 * 1024) self.summary.large += 1;
        self.newObject(self.threadIndex(thread), ptr, size, alignment);
    }

    pub fn free(self: *Recorder, thread: u64, ptr: usize, size: usize, alignment: usize) void {
        self.acquire();
        defer self.lock.unlock();
        self.summary.frees += 1;
        const t = self.threadIndex(thread);
        const i = self.find(ptr) orelse {
            self.summary.unknown_frees += 1;
            return;
        };
        const e = self.table[i];
        self.remove(i);
        self.summary.live_blocks -= 1;
        self.summary.live_bytes -|= size;
        self.summary.lifetimes[bucket(self.seq - e.birth, lifetime_buckets)] += 1;
        if (e.thread != t) self.summary.transfers += 1;
        self.log(.{ .op = @intFromEnum(Op.free), .thread = t, .align_log2 = alignLog2(alignment), .object = e.object, .size = sizeField(size) });
    }

    pub fn realloc(self: *Recorder, thread: u64, old: usize, old_size: usize, new: usize, new_size: usize, alignment: usize) void {
        self.acquire();
        defer self.lock.unlock();
        self.summary.reallocs += 1;
        const t = self.threadIndex(thread);
        const i = self.find(old) orelse {
            // An unknown block: record its replacement as a new object.
            self.summary.unknown_frees += 1;
            return self.newObject(t, new, new_size, alignment);
        };
        var e = self.table[i];
        self.remove(i);
        e.key = new;
        _ = self.insert(e);
        self.summary.live_bytes = self.summary.live_bytes -| old_size + new_size;
        self.summary.peak_live_bytes = @max(self.summary.peak_live_bytes, self.summary.live_bytes);
        self.log(.{ .op = @intFromEnum(Op.realloc), .thread = t, .align_log2 = alignLog2(alignment), .object = e.object, .size = sizeField(new_size) });
    }

    pub fn phase(self: *Recorder, thread: u64, number: u32) void {
        self.acquire();
        defer self.lock.unlock();
        self.summary.phases += 1;
        self.log(.{ .op = @intFromEnum(Op.phase), .thread = self.threadIndex(thread), .align_log2 = 0, .object = number, .size = 0 });
    }

    pub fn snapshot(self: *Recorder) Summary {
        self.acquire();
        defer self.lock.unlock();
        return self.summary;
    }

    pub const header_bytes = 16 + @sizeOf(Summary);

    /// Bytes `exportTo` writes.
    pub fn exportBytes(self: *Recorder) usize {
        self.acquire();
        defer self.lock.unlock();
        return header_bytes + @as(usize, @intCast(self.summary.events)) * @sizeOf(Event);
    }

    /// Write the TSA1 export into `buf`, which must hold exportBytes().
    /// All integers are little-endian.
    pub fn exportTo(self: *Recorder, buf: []u8) usize {
        self.acquire();
        defer self.lock.unlock();
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll("TSA1") catch unreachable;
        w.writeInt(u32, 1, .little) catch unreachable;
        w.writeInt(u32, header_bytes, .little) catch unreachable;
        w.writeInt(u32, @sizeOf(Event), .little) catch unreachable;
        const info = @typeInfo(Summary).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            const v = @field(self.summary, name);
            switch (@typeInfo(T)) {
                .array => for (v) |x| w.writeInt(u64, x, .little) catch unreachable,
                else => w.writeInt(T, v, .little) catch unreachable,
            }
        }
        for (self.events[0..@intCast(self.summary.events)]) |e| {
            w.writeAll(&.{ e.op, e.thread, e.align_log2, e.flags }) catch unreachable;
            w.writeInt(u32, e.object, .little) catch unreachable;
            w.writeInt(u32, e.size, .little) catch unreachable;
        }
        return w.end;
    }
};

comptime {
    std.debug.assert(@sizeOf(Event) == 12);
    std.debug.assert(@sizeOf(Summary) == 8 + 16 * 8 + (lifetime_buckets + size_buckets) * 8);
}
